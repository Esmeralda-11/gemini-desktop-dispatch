@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import os

/// Sendable wrapper around a macOS `AXUIElement` reference for Swift 6 concurrency.
public struct AXElementHandle: @unchecked Sendable, Equatable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }

    public static func == (lhs: AXElementHandle, rhs: AXElementHandle) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

/// Disposition returned by `AXClient.setValue`.
public enum AXWriteDisposition: Sendable, Equatable {
    case ok
    case deliveredUnverified(AXError)
}

/// Completion handle for an asynchronous background `AXPress` action (used for modal `NSMenu`s).
public final class AXAsyncPressToken: Sendable {
    private let state = OSAllocatedUnfairLock<(finished: Bool, error: AXError?)>(initialState: (false, nil))

    public init() {}

    public var isFinished: Bool {
        state.withLock { $0.finished }
    }

    public var resultError: AXError? {
        state.withLock { $0.error }
    }

    internal func complete(with error: AXError) {
        state.withLock { s in
            s.finished = true
            s.error = error
        }
    }
}

/// Low-level macOS Accessibility (`AXUIElement`) client for `Gemini.app`.
/// Uses batched `AXUIElementCopyMultipleAttributeValues`, background-only launching
/// (`activates = false, hides = false`), zero clipboard access, and zero disk writes.
public struct AXClient: Sendable {
    public static let geminiBundleIdentifier = "com.google.GeminiMacOS"

    private static let asyncPressQueue = DispatchQueue(
        label: "com.gdd.ax-async-press",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let nodeAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXIdentifierAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXSelectedAttribute,
        kAXHelpAttribute,
        kAXChildrenAttribute,
    ]

    internal struct WindowCandidate: Sendable, Equatable {
        let index: Int
        let size: CGSize?
        let isMinimized: Bool
    }

    public init() {}

    public func installedAppURL() -> URL? {
        let candidates = [
            "/Applications/Gemini.app",
            NSString(string: "~/Applications/Gemini.app").expandingTildeInPath,
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public func isAppInstalled() -> Bool {
        installedAppURL() != nil
    }

    public func runningApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.geminiBundleIdentifier).first {
            !$0.isTerminated
        }
    }

    public func isAXTrusted() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: false] as CFDictionary)
    }

    /// Ensures `Gemini.app` is running with a usable, non-minimized window in the background.
    /// Uses lazy wakeup: when an accessible window already exists (even if `Gemini.app` is hidden or
    /// occluded behind user windows), returns `pid` immediately with zero `unhide()` calls or sleeps.
    /// Only unminimizes, unhides, or reopens in the background when no usable window is available.
    public func ensureRunningInBackground() async throws -> pid_t {
        try Task.checkCancellation()

        if let existing = runningApp() {
            let pid = existing.processIdentifier
            let appEl = appElement(for: pid)

            if hasUsableWindow(appEl: appEl) {
                return pid
            }

            let focusSnap = FocusGuard.capture(geminiApp: existing)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: runningApp(), rehideIfWasHidden: false) }

            // Unhide BEFORE unminimizing so a hidden+minimized window does not stall 2.0s waiting while hidden.
            var didMutateWindowState = false
            if FocusGuard.isAppHidden(existing) {
                didMutateWindowState = true
                _ = AXUIElementSetAttributeValue(appEl, kAXHiddenAttribute as CFString, kCFBooleanFalse)
                _ = existing.unhide()
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: existing, rehideIfWasHidden: false)
                try await Task.sleep(nanoseconds: 100_000_000)
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: existing, rehideIfWasHidden: false)
                if hasUsableWindow(appEl: appEl) {
                    return pid
                }
            }

            if unminimizePrimaryWindowIfNeeded(appEl: appEl) {
                didMutateWindowState = true
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: existing, rehideIfWasHidden: false)
                if try await waitForAccessibleWindow(appEl: appEl, timeout: 2.0) {
                    return pid
                }
            }

            if hasUsableWindow(appEl: appEl) {
                return pid
            }
            // Only wait for window reconstruction if we actually unhid or unminimized above;
            // visible zero-window state (e.g. Cmd+W) proceeds directly to background reopen.
            if didMutateWindowState, try await waitForAccessibleWindow(appEl: appEl, timeout: 1.5) {
                return pid
            }

            // Gemini is running with 0 accessible windows (e.g. closed with Cmd+W): reopen in background.
            try await runOpenBackground()
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: existing, rehideIfWasHidden: false)
            _ = try await waitForAccessibleWindow(appEl: appEl, timeout: 4.0)
            return pid
        }

        let focusSnap = FocusGuard.capture(geminiApp: nil)
        defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: runningApp(), rehideIfWasHidden: false) }

        guard let url = installedAppURL() else {
            throw DriverError.unavailable("Gemini.app is not installed in /Applications or ~/Applications.")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = false
        config.addsToRecentItems = false

        let launched = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        let pid = launched.processIdentifier
        FocusGuard.restoreIfStolen(focusSnap, geminiApp: launched, rehideIfWasHidden: false)
        let appEl = appElement(for: pid)
        _ = try await waitForAccessibleWindow(appEl: appEl, timeout: 8.0)
        return pid
    }

    /// Attempts background window recovery for an already-running `Gemini.app` while preserving hidden state
    /// whenever `kAXWindowsAttribute` already exposes a usable window.
    public func tryRecoverWindowInBackground(for running: NSRunningApplication) async throws {
        try Task.checkCancellation()
        let appEl = appElement(for: running.processIdentifier)
        if hasUsableWindow(appEl: appEl) {
            return
        }
        let focusSnap = FocusGuard.capture(geminiApp: running)
        defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: running, rehideIfWasHidden: false) }

        if unminimizePrimaryWindowIfNeeded(appEl: appEl) {
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: running, rehideIfWasHidden: false)
            if try await waitForAccessibleWindow(appEl: appEl, timeout: 0.6) {
                return
            }
        }
        if FocusGuard.isAppHidden(running) {
            _ = AXUIElementSetAttributeValue(appEl, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            _ = running.unhide()
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: running, rehideIfWasHidden: false)
            if try await waitForAccessibleWindow(appEl: appEl, timeout: 0.6) {
                return
            }
        }
        if !hasUsableWindow(appEl: appEl) {
            try await runOpenBackground()
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: running, rehideIfWasHidden: false)
            _ = try await waitForAccessibleWindow(appEl: appEl, timeout: 1.5)
        }
    }

    private func windowCandidates(for appEl: AXUIElement) -> (windows: [AXUIElement], candidates: [WindowCandidate]) {
        guard let windows = copyAttribute(appEl, attribute: kAXWindowsAttribute) as? [AXUIElement],
              !windows.isEmpty else {
            return ([], [])
        }
        let candidates = windows.enumerated().map { idx, win in
            WindowCandidate(
                index: idx,
                size: copySize(win),
                isMinimized: isWindowMinimized(win)
            )
        }
        return (windows, candidates)
    }

    internal static func selectBestWindowIndex(from candidates: [WindowCandidate]) -> Int? {
        if let large = candidates.first(where: {
            !$0.isMinimized && ($0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false)
        }) {
            return large.index
        }
        if let usable = candidates.first(where: { !$0.isMinimized }) {
            return usable.index
        }
        return nil
    }

    private func hasUsableWindow(appEl: AXUIElement) -> Bool {
        let (_, candidates) = windowCandidates(for: appEl)
        return Self.selectBestWindowIndex(from: candidates) != nil
    }

    @discardableResult
    private func unminimizePrimaryWindowIfNeeded(appEl: AXUIElement) -> Bool {
        let (windows, candidates) = windowCandidates(for: appEl)
        guard !windows.isEmpty, Self.selectBestWindowIndex(from: candidates) == nil else {
            return false
        }
        let targetIndex = candidates.first(where: {
            $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false
        })?.index ?? 0
        let err = AXUIElementSetAttributeValue(
            windows[targetIndex],
            kAXMinimizedAttribute as CFString,
            kCFBooleanFalse
        )
        return err == .success
    }

    private func waitForAccessibleWindow(
        appEl: AXUIElement,
        timeout: TimeInterval
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if hasUsableWindow(appEl: appEl) {
                return true
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try Task.checkCancellation()
        return hasUsableWindow(appEl: appEl)
    }

    private func runOpenBackground() async throws {
        guard let url = installedAppURL() else {
            throw DriverError.unavailable("Gemini.app is not installed in /Applications or ~/Applications.")
        }
        try await Self.runProcessAsync(
            executablePath: "/usr/bin/open",
            arguments: ["-g", "-a", url.path]
        )
    }

    /// Runs a child process asynchronously using `terminationHandler` so Swift's cooperative
    /// thread pool is never blocked by synchronous `Process.waitUntilExit()`.
    internal static func runProcessAsync(executablePath: String, arguments: [String]) async throws {
        try Task.checkCancellation()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                proc.terminationHandler = { _ in
                    let shouldResume = resumed.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        cont.resume(returning: ())
                    }
                }
                do {
                    try proc.run()
                } catch {
                    let shouldResume = resumed.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            if proc.isRunning {
                proc.terminate()
            }
        }
    }

    public func appElement(for pid: pid_t) -> AXUIElement {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 3.0)
        return appEl
    }

    public func setMessagingTimeout(_ element: AXUIElement, seconds: Float) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    /// Finds a usable, non-minimized main Gemini window (preferring bounds >= 400x300),
    /// retrying transient `-25204` errors up to `maxAttempts`.
    public func findMainWindow(appEl: AXUIElement, maxAttempts: Int = 3) async throws -> AXUIElement {
        let attempts = max(1, maxAttempts)
        var lastError: AXError = .failure
        var triedUnminimize = false

        for attempt in 0..<attempts {
            try Task.checkCancellation()
            var raw: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw)
            lastError = err

            if err == .success, let windows = raw as? [AXUIElement], !windows.isEmpty {
                let candidates = windows.enumerated().map { idx, win in
                    WindowCandidate(index: idx, size: copySize(win), isMinimized: isWindowMinimized(win))
                }
                if let bestIdx = Self.selectBestWindowIndex(from: candidates) {
                    return windows[bestIdx]
                }
                // All windows are minimized: try unminimizing once in the background without activating.
                if !triedUnminimize {
                    triedUnminimize = true
                    _ = unminimizePrimaryWindowIfNeeded(appEl: appEl)
                    try await Task.sleep(nanoseconds: 150_000_000)
                    let (_, refreshedCandidates) = windowCandidates(for: appEl)
                    if let bestIdx = Self.selectBestWindowIndex(from: refreshedCandidates),
                       let refreshedWindows = copyAttribute(appEl, attribute: kAXWindowsAttribute) as? [AXUIElement],
                       bestIdx < refreshedWindows.count {
                        return refreshedWindows[bestIdx]
                    }
                }
                lastError = .cannotComplete
            }

            if attempt + 1 < attempts {
                let delayNs = UInt64(Double(attempt + 1) * 350_000_000)
                try await Task.sleep(nanoseconds: delayNs)
            }
        }
        throw DriverError.unavailable("Gemini.app window is not accessible (AXError \(lastError.rawValue)).")
    }

    /// Reads an `AXNode` subtree using batched `AXUIElementCopyMultipleAttributeValues`,
    /// retrying transient `-25204` (`cannotComplete`) errors up to `maxAttempts`.
    public func snapshotTree(
        _ root: AXUIElement,
        maxDepth: Int,
        outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false,
        maxAttempts: Int = 3
    ) async throws -> AXNode {
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if let node = buildNode(
                root,
                depth: 0,
                maxDepth: maxDepth,
                outlineRowLimit: outlineRowLimit,
                skipMessageListRows: skipMessageListRows
            ) {
                return node
            }
            if attempt + 1 < attempts {
                try await Task.sleep(nanoseconds: UInt64(Double(attempt + 1) * 350_000_000))
            }
        }
        throw DriverError.unavailable("Failed to snapshot Gemini.app accessibility tree.")
    }

    /// Jumps past `AXSplitter` inside `AXSplitGroup` to the right pane for fast composer/message inspection.
    public func findRightPaneElement(in window: AXUIElement) -> AXUIElement? {
        guard let splitGroup = findFirstElement(
            in: window,
            maxDepth: 4,
            outlineRowLimit: 1,
            skipMessageListRows: true,
            matching: { $0.role == "AXSplitGroup" }
        ) else {
            return nil
        }
        let children = copyChildren(splitGroup)
        for (idx, child) in children.enumerated() {
            if readRole(child) == "AXSplitter", idx + 1 < children.count {
                return children[idx + 1]
            }
        }
        return nil
    }

    /// Finds the `AXSplitGroup` element containing both sidebar and right pane (plus popovers).
    public func findSplitGroupElement(in window: AXUIElement) -> AXUIElement? {
        findFirstElement(
            in: window,
            maxDepth: 4,
            outlineRowLimit: 1,
            skipMessageListRows: true,
            matching: { $0.role == "AXSplitGroup" }
        )
    }

    /// Finds the first live `AXUIElement` matching `predicate`.
    public func findFirstElement(
        in root: AXUIElement,
        maxDepth: Int = 10,
        outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false,
        skipRoles: Set<String> = [],
        matching predicate: (AXNode) -> Bool
    ) -> AXUIElement? {
        var found: AXUIElement?
        walkElements(
            root,
            depth: 0,
            maxDepth: maxDepth,
            outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows,
            skipRoles: skipRoles
        ) { el, node in
            if predicate(node) {
                found = el
                return false
            }
            return true
        }
        return found
    }

    /// Finds all live `AXUIElement`s matching `predicate`.
    public func findAllElements(
        in root: AXUIElement,
        maxDepth: Int = 10,
        outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false,
        skipRoles: Set<String> = [],
        matching predicate: (AXNode) -> Bool
    ) -> [AXUIElement] {
        var matches: [AXUIElement] = []
        walkElements(
            root,
            depth: 0,
            maxDepth: maxDepth,
            outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows,
            skipRoles: skipRoles
        ) { el, node in
            if predicate(node) {
                matches.append(el)
            }
            return true
        }
        return matches
    }

    public func readShallowNode(_ element: AXUIElement) -> AXNode {
        let attrs = copyMultiple(element, attributes: Array(Self.nodeAttributes.dropLast()))
        return makeNode(from: attrs, children: nil)
    }

    public func copyElementArrayAttribute(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        (copyAttribute(element, attribute: attribute) as? [AXUIElement]) ?? []
    }

    /// Lightweight liveness check for a cached `AXWindow` handle (1 IPC call).
    public func isWindowElementAlive(_ element: AXUIElement) -> Bool {
        readRole(element) == "AXWindow"
    }

    /// Returns the live `AXUIElement` handles for the last `trailingCount` `AXRow` nodes inside
    /// `messageRoot` by scanning backwards from the end so older turns are skipped in O(1).
    public func findTrailingMessageRowElements(
        in messageRoot: AXUIElement,
        trailingCount: Int = 8
    ) -> [AXUIElement] {
        guard trailingCount > 0 else { return [] }
        guard let rowChildren = findMessageRowContainerChildren(in: messageRoot, depth: 0, maxSearchDepth: 3) else {
            return []
        }

        var trailingRowElements: [AXUIElement] = []
        trailingRowElements.reserveCapacity(trailingCount)
        var nonRowSkipped = 0
        let maxTrailingNonRows = 6

        for idx in stride(from: rowChildren.count - 1, through: 0, by: -1) {
            let child = rowChildren[idx]
            if readRole(child) == "AXRow" {
                trailingRowElements.append(child)
                if trailingRowElements.count >= trailingCount {
                    break
                }
            } else {
                nonRowSkipped += 1
                if nonRowSkipped >= maxTrailingNonRows && !trailingRowElements.isEmpty {
                    break
                }
            }
        }

        trailingRowElements.reverse()
        return trailingRowElements
    }

    /// Snapshots ONLY the last `trailingCount` `AXRow` nodes inside `messageRoot` at a bounded
    /// shallow `maxDepth` (default 8), avoiding full 25-deep traversal of historical messages.
    public func snapshotTrailingMessageRows(
        in messageRoot: AXUIElement,
        trailingCount: Int = 4,
        maxDepth: Int = 8
    ) -> [AXNode] {
        guard trailingCount > 0, maxDepth > 0 else { return [] }
        let trailingRowElements = findTrailingMessageRowElements(in: messageRoot, trailingCount: trailingCount)
        guard !trailingRowElements.isEmpty else { return [] }

        var nodes: [AXNode] = []
        nodes.reserveCapacity(trailingRowElements.count)
        for rowEl in trailingRowElements {
            if let node = buildNode(
                rowEl,
                depth: 0,
                maxDepth: maxDepth,
                outlineRowLimit: 1,
                skipMessageListRows: false
            ) {
                nodes.append(node)
            }
        }
        return nodes
    }

    private func findMessageRowContainerChildren(
        in element: AXUIElement,
        depth: Int,
        maxSearchDepth: Int
    ) -> [AXUIElement]? {
        let role = readRole(element)
        if role == kAXOutlineRole || role == "AXScrollBar" || role == "AXMenuBar" || role == "AXMenuBarItem" {
            return nil
        }
        let rawChildren = copyChildren(element)
        guard !rawChildren.isEmpty else { return nil }
        if firstChildIsAXRow(rawChildren) {
            return rawChildren
        }
        guard depth < maxSearchDepth else { return nil }
        for child in rawChildren {
            if let found = findMessageRowContainerChildren(
                in: child,
                depth: depth + 1,
                maxSearchDepth: maxSearchDepth
            ) {
                return found
            }
        }
        return nil
    }

    /// Performs `kAXPressAction` directly in the background without activating or stealing focus.
    @discardableResult
    public func press(_ element: AXUIElement) -> AXError {
        AXUIElementPerformAction(element, kAXPressAction as CFString)
    }

    /// Dispatches an AX action asynchronously on a background `DispatchQueue` so modal menus NEVER block `UIActor`.
    @discardableResult
    public func performActionAsync(_ element: AXUIElement, action: String, timeout: Float = 2.0) -> AXAsyncPressToken {
        let token = AXAsyncPressToken()
        let handle = AXElementHandle(element)
        Self.asyncPressQueue.async {
            AXUIElementSetMessagingTimeout(handle.element, timeout)
            let err = AXUIElementPerformAction(handle.element, action as CFString)
            token.complete(with: err)
        }
        return token
    }

    @discardableResult
    public func pressAsync(_ element: AXUIElement, timeout: Float = 2.0) -> AXAsyncPressToken {
        performActionAsync(element, action: kAXPressAction as String, timeout: timeout)
    }

    @discardableResult
    public func showMenuAsync(_ element: AXUIElement, timeout: Float = 1.5) -> AXAsyncPressToken {
        performActionAsync(element, action: kAXShowMenuAction as String, timeout: timeout)
    }

    @discardableResult
    public func cancel(_ element: AXUIElement) -> AXError {
        AXUIElementPerformAction(element, kAXCancelAction as CFString)
    }

    /// Finds open popup `AXMenu` surfaces strictly scoped to `Gemini.app`'s open menu/window.
    /// Explicitly excludes `AXMenuBar` and `AXMenuBarItem` so the top macOS menu bar is NEVER scanned.
    public func findOpenPopupMenus(
        appEl: AXUIElement,
        window: AXUIElement,
        anchor: AXUIElement? = nil
    ) -> [AXUIElement] {
        let menuBarRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem"]
        var found: [AXUIElement] = []

        func appendUnique(_ el: AXUIElement) {
            if !found.contains(where: { CFEqual($0, el) }) {
                found.append(el)
            }
        }

        // 1. Popup menu attached directly to the triggering button (e.g. Folder button).
        if let anchor {
            let anchorMenus = findAllElements(
                in: anchor,
                maxDepth: 4,
                outlineRowLimit: 1,
                skipMessageListRows: true,
                skipRoles: menuBarRoles.union(["AXScrollBar"])
            ) { $0.role == "AXMenu" }
            for m in anchorMenus { appendUnique(m) }
        }

        // 2. Popup menu inside the Gemini main window (e.g. depth 5 under AXSplitGroup -> AXGroup -> AXScrollArea -> AXMenu),
        //    strictly skipping global menu bar, sidebar outline, scrollbars & message list rows.
        let windowMenus = findAllElements(
            in: window,
            maxDepth: 8,
            outlineRowLimit: 1,
            skipMessageListRows: true,
            skipRoles: menuBarRoles.union([kAXOutlineRole, "AXScrollBar"])
        ) { $0.role == "AXMenu" }
        for m in windowMenus { appendUnique(m) }

        // 3. Popup menu floating directly under `appEl` or inside a floating menu child of `appEl`,
        //    STRICTLY skipping `AXMenuBar` and `AXMenuBarItem`.
        let appChildren = copyChildren(appEl)
        for child in appChildren {
            let role = readRole(child)
            if menuBarRoles.contains(role) { continue }
            if role == "AXMenu" {
                appendUnique(child)
            } else if role == "AXWindow" && !CFEqual(child, window) {
                for grandChild in copyChildren(child) {
                    let gRole = readRole(grandChild)
                    if menuBarRoles.contains(gRole) { continue }
                    if gRole == "AXMenu" {
                        appendUnique(grandChild)
                    }
                }
            }
        }

        return found
    }

    /// Reads `AXMenuItem` entries strictly inside the given popup `AXMenu` elements (never the global menu bar).
    public func findPopupMenuItems(in menus: [AXUIElement], requirePathValue: Bool = true) -> [(element: AXUIElement, node: AXNode)] {
        var results: [(element: AXUIElement, node: AXNode)] = []
        let skipRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem", "AXScrollBar"]
        for menu in menus {
            walkElements(
                menu,
                depth: 0,
                maxDepth: 5,
                outlineRowLimit: 1,
                skipMessageListRows: true,
                skipRoles: skipRoles
            ) { el, node in
                if node.role == "AXMenuItem" {
                    let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if requirePathValue {
                        if val.hasPrefix("/") || val.hasPrefix("~") {
                            results.append((el, node))
                            return false
                        }
                        return true
                    }
                    let label = (node.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !label.isEmpty && node.enabled != false {
                        results.append((el, node))
                    }
                }
                return true
            }
        }
        return results
    }

    /// Finds open modal confirmation containers (`AXSheet` or `AXDialog`) scoped to `window` or `appEl`.
    public func findOpenModalContainers(appEl: AXUIElement, window: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        func appendUnique(_ el: AXUIElement) {
            if !found.contains(where: { CFEqual($0, el) }) { found.append(el) }
        }
        let inWindow = findAllElements(
            in: window,
            maxDepth: 5,
            outlineRowLimit: 1,
            skipMessageListRows: true,
            skipRoles: ["AXMenuBar", "AXMenuBarItem", kAXOutlineRole, "AXScrollBar"]
        ) { node in
            node.role == "AXSheet" || node.role == "AXDialog" || node.subrole == "AXDialog" || node.subrole == "AXSystemDialog"
        }
        for m in inWindow { appendUnique(m) }
        for child in copyChildren(appEl) where !CFEqual(child, window) {
            let node = readShallowNode(child)
            if node.role == "AXSheet" || node.role == "AXDialog" || node.subrole == "AXDialog" || node.subrole == "AXSystemDialog" {
                appendUnique(child)
            }
        }
        return found
    }

    /// Cancels any open popup `AXMenu` or `AXPopover` inside `Gemini.app` via semantic `AXCancel`.
    @discardableResult
    public func cancelOpenMenus(
        appEl: AXUIElement,
        window: AXUIElement,
        anchor: AXUIElement? = nil
    ) -> Bool {
        var cancelled = false
        let menus = findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor)
        for menu in menus {
            setMessagingTimeout(menu, seconds: 0.8)
            if cancel(menu) == .success {
                cancelled = true
            }
        }
        return cancelled
    }

    /// Sends a PID-targeted Escape keyDown/keyUp event directly to `pid` without activating or moving the mouse.
    public func postEscapeToPid(_ pid: pid_t) {
        guard pid > 0 else { return }
        let escapeKeyCode: CGKeyCode = 53 // kVK_Escape
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: escapeKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: escapeKeyCode, keyDown: false) else {
            return
        }
        keyDown.flags = []
        keyUp.flags = []
        keyDown.postToPid(pid)
        usleep(15_000)
        keyUp.postToPid(pid)
    }

    /// Sends a PID-targeted `⇧⌘O` (`Shift+Cmd+O` = New Chat in `Gemini.app`) shortcut directly to `pid`
    /// without activating `Gemini.app` or touching the user's clipboard/focus.
    public func postNewChatShortcutToPid(_ pid: pid_t) {
        guard pid > 0 else { return }
        let oKeyCode: CGKeyCode = 31 // kVK_ANSI_O
        guard let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: oKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: oKeyCode, keyDown: false) else {
            return
        }
        let mods: CGEventFlags = [.maskCommand, .maskShift]
        keyDown.flags = mods
        keyUp.flags = mods
        keyDown.postToPid(pid)
        usleep(15_000)
        keyUp.postToPid(pid)
    }

    /// Guaranteed two-tier menu dismissal for `defer` blocks:
    /// Tier 1: semantic `AXCancel` on open popup menus.
    /// Tier 2: PID-targeted `CGEventPostToPid(pid, Escape keyDown/keyUp)` whenever a menu may still be open.
    public func dismissMenuSafely(
        appEl: AXUIElement,
        window: AXUIElement,
        anchor: AXUIElement? = nil,
        pid: pid_t,
        alwaysSendEscapeFallback: Bool = true
    ) {
        let cancelled = cancelOpenMenus(appEl: appEl, window: window, anchor: anchor)
        if alwaysSendEscapeFallback || cancelled || !findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).isEmpty {
            postEscapeToPid(pid)
        }
    }

    /// Sets `AXValue` directly via `CFString` (zero clipboard).
    /// Handles macOS `-25204` (`cannotComplete` / `APP_UNRESPONSIVE`) for >64KB prompts as `.deliveredUnverified`.
    public func setValue(_ text: String, on element: AXUIElement) throws -> AXWriteDisposition {
        let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
        if err == .success {
            return .ok
        }
        if err == .cannotComplete {
            return .deliveredUnverified(err)
        }
        throw DriverError.submissionFailed("Failed to set AXValue on Gemini input field (AXError \(err.rawValue)).")
    }

    // MARK: - Private Batched AX Helpers

    internal static func cappedChildCount(
        forRole role: String,
        totalChildren: Int,
        outlineRowLimit: Int
    ) -> Int {
        role == kAXOutlineRole ? min(totalChildren, max(0, outlineRowLimit)) : totalChildren
    }

    private func firstChildIsAXRow(_ rawChildren: [AXUIElement]) -> Bool {
        guard let first = rawChildren.first else { return false }
        return readRole(first) == "AXRow"
    }

    private func buildNode(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        outlineRowLimit: Int,
        skipMessageListRows: Bool
    ) -> AXNode? {
        let attrsToFetch = depth < maxDepth
            ? Self.nodeAttributes
            : Array(Self.nodeAttributes.dropLast())
        let (attrs, err) = copyMultipleWithError(element, attributes: attrsToFetch)
        if depth == 0 && (err == .cannotComplete || err == .apiDisabled || err == .invalidUIElement) {
            return nil
        }

        let role = attrs[kAXRoleAttribute] as? String ?? ""
        var childNodes: [AXNode]? = nil
        if depth < maxDepth, let rawChildren = attrs[kAXChildrenAttribute] as? [AXUIElement], !rawChildren.isEmpty {
            if skipMessageListRows && role == "AXGroup" && firstChildIsAXRow(rawChildren) {
                childNodes = nil
            } else {
                let limit = Self.cappedChildCount(forRole: role, totalChildren: rawChildren.count, outlineRowLimit: outlineRowLimit)
                var built: [AXNode] = []
                built.reserveCapacity(limit)
                for idx in 0..<limit {
                    if let childNode = buildNode(
                        rawChildren[idx],
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        outlineRowLimit: outlineRowLimit,
                        skipMessageListRows: skipMessageListRows
                    ) {
                        built.append(childNode)
                    }
                }
                childNodes = built.isEmpty ? nil : built
            }
        }
        return makeNode(from: attrs, children: childNodes)
    }

    private func walkElements(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        outlineRowLimit: Int,
        skipMessageListRows: Bool,
        skipRoles: Set<String> = [],
        visitor: (AXUIElement, AXNode) -> Bool
    ) {
        let attrsToFetch = depth < maxDepth
            ? Self.nodeAttributes
            : Array(Self.nodeAttributes.dropLast())
        let attrs = copyMultiple(element, attributes: attrsToFetch)
        let node = makeNode(from: attrs, children: nil)
        if !skipRoles.isEmpty && skipRoles.contains(node.role) {
            return
        }
        guard visitor(element, node) else { return }
        guard depth < maxDepth, let rawChildren = attrs[kAXChildrenAttribute] as? [AXUIElement], !rawChildren.isEmpty else {
            return
        }
        if skipMessageListRows && node.role == "AXGroup" && firstChildIsAXRow(rawChildren) {
            return
        }
        let limit = Self.cappedChildCount(forRole: node.role, totalChildren: rawChildren.count, outlineRowLimit: outlineRowLimit)
        for idx in 0..<limit {
            walkElements(
                rawChildren[idx],
                depth: depth + 1,
                maxDepth: maxDepth,
                outlineRowLimit: outlineRowLimit,
                skipMessageListRows: skipMessageListRows,
                skipRoles: skipRoles,
                visitor: visitor
            )
        }
    }

    private func copyMultiple(_ element: AXUIElement, attributes: [String]) -> [String: AnyObject] {
        copyMultipleWithError(element, attributes: attributes).0
    }

    private func copyMultipleWithError(_ element: AXUIElement, attributes: [String]) -> ([String: AnyObject], AXError) {
        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            attributes as CFArray,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &rawValues
        )
        guard err == .success, let arr = rawValues as? [AnyObject] else {
            return ([:], err)
        }
        var out: [String: AnyObject] = [:]
        out.reserveCapacity(attributes.count)
        for (idx, attr) in attributes.enumerated() where idx < arr.count {
            let value = arr[idx]
            let typeID = CFGetTypeID(value)
            if typeID == CFNullGetTypeID() {
                continue
            }
            if typeID == AXValueGetTypeID() {
                let axVal = value as! AXValue
                if AXValueGetType(axVal) == .axError {
                    continue
                }
            }
            out[attr] = value
        }
        return (out, err)
    }

    private func copyAttribute(_ element: AXUIElement, attribute: String) -> AnyObject? {
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        guard err == .success, let raw else { return nil }
        return raw
    }

    private func copyChildren(_ element: AXUIElement) -> [AXUIElement] {
        (copyAttribute(element, attribute: kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private func readRole(_ element: AXUIElement) -> String {
        (copyAttribute(element, attribute: kAXRoleAttribute) as? String) ?? ""
    }

    private func isWindowMinimized(_ element: AXUIElement) -> Bool {
        boolValue(copyAttribute(element, attribute: kAXMinimizedAttribute)) == true
    }

    private func copySize(_ element: AXUIElement) -> CGSize? {
        guard let raw = copyAttribute(element, attribute: kAXSizeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = raw as! AXValue
        guard AXValueGetType(axVal) == .cgSize else { return nil }
        var size = CGSize.zero
        AXValueGetValue(axVal, .cgSize, &size)
        return size
    }

    private func makeNode(from attrs: [String: AnyObject], children: [AXNode]?) -> AXNode {
        let role = attrs[kAXRoleAttribute] as? String ?? ""
        let subrole = nonEmptyString(attrs[kAXSubroleAttribute])
        let identifier = nonEmptyString(attrs[kAXIdentifierAttribute])
        let title = nonEmptyString(attrs[kAXTitleAttribute])
        let description = nonEmptyString(attrs[kAXDescriptionAttribute])
        let value = nonEmptyString(attrs[kAXValueAttribute])
        let enabled = boolValue(attrs[kAXEnabledAttribute])
        let selected = boolValue(attrs[kAXSelectedAttribute])
        let help = nonEmptyString(attrs[kAXHelpAttribute])
        return AXNode(
            role: role,
            subrole: subrole,
            identifier: identifier,
            title: title,
            description: description,
            value: value,
            enabled: enabled,
            selected: selected,
            help: help,
            children: children
        )
    }

    private func nonEmptyString(_ raw: AnyObject?) -> String? {
        guard let str = raw as? String, !str.isEmpty else { return nil }
        return str
    }

    private func boolValue(_ raw: AnyObject?) -> Bool? {
        guard let num = raw as? NSNumber else { return nil }
        return CFGetTypeID(num) == CFBooleanGetTypeID() ? num.boolValue : nil
    }
}
