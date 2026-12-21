@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import GDDCore
import os

public struct AXNode: Codable, Sendable, Equatable {
    public var role: String
    public var subrole, identifier, title, description, value: String?
    public var enabled, selected: Bool?
    public var help: String?
    public var children: [AXNode]?

    public init(
        role: String, subrole: String? = nil, identifier: String? = nil, title: String? = nil,
        description: String? = nil,
        value: String? = nil, enabled: Bool? = nil, selected: Bool? = nil, help: String? = nil,
        children: [AXNode]? = nil
    ) {
        self.role = role
        self.subrole = subrole
        self.identifier = identifier
        self.title = title
        self.description = description
        self.value = value
        self.enabled = enabled
        self.selected = selected
        self.help = help
        self.children = children
    }

    public func descendants(where predicate: (AXNode) -> Bool) -> [AXNode] {
        var result: [AXNode] = []
        collectDescendants(where: predicate, into: &result)
        return result
    }

    private func collectDescendants(where predicate: (AXNode) -> Bool, into result: inout [AXNode]) {
        if predicate(self) { result.append(self) }
        children?.forEach { $0.collectDescendants(where: predicate, into: &result) }
    }

    public func firstDescendant(where predicate: (AXNode) -> Bool) -> AXNode? {
        if predicate(self) { return self }
        for child in children ?? [] {
            if let hit = child.firstDescendant(where: predicate) { return hit }
        }
        return nil
    }

    private static func trimmed(_ items: [String?]) -> [String] {
        items.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    public var textCandidates: [String] { Self.trimmed([title, description, value]) }
    public var longestText: String? { textCandidates.max { $0.count < $1.count } }
    public var primaryLabel: String? { Self.trimmed([description, title, value]).first }
}

public struct AXElementHandle: @unchecked Sendable, Equatable {
    public let element: AXUIElement
    public init(_ element: AXUIElement) { self.element = element }

    public static func == (lhs: AXElementHandle, rhs: AXElementHandle) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

public enum AXWriteDisposition: Sendable, Equatable {
    case ok
    case deliveredUnverified(AXError)
}

public final class AXAsyncPressToken: Sendable {
    private let state = OSAllocatedUnfairLock<(finished: Bool, error: AXError?)>(
        initialState: (false, nil))
    public init() {}
    public var isFinished: Bool { state.withLock { $0.finished } }
    public var resultError: AXError? { state.withLock { $0.error } }

    internal func complete(with error: AXError) { state.withLock { $0 = (true, error) } }
}

private func appendUniqueElement(_ element: AXUIElement, to list: inout [AXUIElement]) {
    if !list.contains(where: { CFEqual($0, element) }) { list.append(element) }
}

/// Non-blocking bounded worker pool without `DispatchSemaphore.wait` so Swift cooperative threads never block.
internal final class AXBoundedWorkPool: Sendable {
    internal static let defaultMaxConcurrency = 4

    private struct State: @unchecked Sendable {
        var activeCount: Int = 0
        var pending: [@Sendable () -> Void] = []
        var headIndex: Int = 0
    }

    internal let maxConcurrency: Int
    private let queue: DispatchQueue
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    internal init(label: String, maxConcurrency: Int = AXBoundedWorkPool.defaultMaxConcurrency) {
        self.maxConcurrency = max(1, maxConcurrency)
        self.queue = DispatchQueue(label: label, qos: .userInitiated, attributes: .concurrent)
    }

    internal func enqueue(_ work: @escaping @Sendable () -> Void) {
        let startWorker = lock.withLockUnchecked { state -> Bool in
            if state.activeCount < maxConcurrency {
                state.activeCount += 1
                return true
            }
            state.pending.append(work)
            return false
        }
        guard startWorker else { return }
        queue.async { [self] in
            self.drainWorker(initial: work)
        }
    }

    private func drainWorker(initial: @escaping @Sendable () -> Void) {
        var current: (@Sendable () -> Void)? = initial
        while let job = current {
            job()
            current = lock.withLockUnchecked { state -> (@Sendable () -> Void)? in
                guard state.headIndex < state.pending.count else {
                    state.pending.removeAll(keepingCapacity: true)
                    state.headIndex = 0
                    state.activeCount = max(0, state.activeCount - 1)
                    return nil
                }
                let next = state.pending[state.headIndex]
                state.headIndex += 1
                if state.headIndex >= 32 && state.headIndex * 2 >= state.pending.count {
                    state.pending.removeFirst(state.headIndex)
                    state.headIndex = 0
                }
                return next
            }
        }
    }
}

/// Low-level macOS Accessibility (`AXUIElement`) client for `Gemini.app`.
public struct AXClient: Sendable {
    public static let geminiBundleIdentifier = "com.google.GeminiMacOS"
    public static let maxConcurrentAsyncPresses = 4
    private static let notInstalledMessage =
        "Gemini.app is not installed in /Applications or ~/Applications."
    internal static let asyncPressPool = AXBoundedWorkPool(
        label: "com.gdd.ax-async-press", maxConcurrency: maxConcurrentAsyncPresses)
    private static let nodeAttributes: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute, kAXEnabledAttribute, kAXSelectedAttribute, kAXHelpAttribute,
        kAXChildrenAttribute,
    ]
    private static let shallowNodeAttributes = Array(nodeAttributes.dropLast())
    private static let menuBarRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem"]

    internal struct WindowCandidate: Sendable, Equatable {
        let index: Int
        let size: CGSize?
        let isMinimized: Bool
        let subrole: String?
        let childCount: Int
        let hasMainChrome: Bool

        init(
            index: Int,
            size: CGSize?,
            isMinimized: Bool,
            subrole: String? = "AXStandardWindow",
            childCount: Int = 2,
            hasMainChrome: Bool = false
        ) {
            self.index = index
            self.size = size
            self.isMinimized = isMinimized
            self.subrole = subrole
            self.childCount = childCount
            self.hasMainChrome = hasMainChrome
        }
    }

    public init() {}

    public func installedAppURL() -> URL? {
        [
            "/Applications/Gemini.app",
            NSString(string: "~/Applications/Gemini.app").expandingTildeInPath,
        ]
        .first { FileManager.default.fileExists(atPath: $0) }
        .map { URL(fileURLWithPath: $0) }
    }

    public func isAppInstalled() -> Bool { installedAppURL() != nil }

    public func runningApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.geminiBundleIdentifier)
            .first {
                !$0.isTerminated
            }
    }

    public func isAXTrusted() -> Bool {
        AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary)
    }

    public func ensureRunningInBackground() async throws -> pid_t {
        try Task.checkCancellation()
        if let existing = runningApp() { return try await wakeExistingInBackground(existing) }
        let focusSnap = FocusGuard.capture(geminiApp: nil)
        defer {
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: runningApp(), rehideIfWasHidden: false)
        }
        guard let url = installedAppURL() else {
            throw DriverError.unavailable(Self.notInstalledMessage)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = false
        config.addsToRecentItems = false
        let launched = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        let pid = launched.processIdentifier
        FocusGuard.restoreIfStolen(focusSnap, geminiApp: launched, rehideIfWasHidden: false)
        _ = try await waitForAccessibleWindow(appElement(for: pid), timeout: 8.0)
        return pid
    }

    private func wakeExistingInBackground(_ existing: NSRunningApplication) async throws -> pid_t {
        let pid = existing.processIdentifier
        let appEl = appElement(for: pid)
        if hasUsableWindow(appEl) { return pid }
        let focusSnap = FocusGuard.capture(geminiApp: existing)
        defer {
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: runningApp(), rehideIfWasHidden: false)
        }
        var didMutate = false
        if FocusGuard.isAppHidden(existing) {
            didMutate = true
            unhideInBackground(existing, appEl: appEl, focusSnap: focusSnap)
            try await Task.sleep(nanoseconds: 100_000_000)
            FocusGuard.restoreIfStolen(focusSnap, geminiApp: existing, rehideIfWasHidden: false)
            if hasUsableWindow(appEl) { return pid }
        }
        let unmin = try await tryUnminimizeAndWait(
            existing, appEl: appEl, focusSnap: focusSnap, timeout: 2.0)
        if unmin.ready { return pid }
        didMutate = didMutate || unmin.mutated
        if hasUsableWindow(appEl) { return pid }
        if didMutate, try await waitForAccessibleWindow(appEl, timeout: 1.5) { return pid }
        try await reopenAndAwaitWindow(for: existing, appEl: appEl, focusSnap: focusSnap, timeout: 4.0)
        return pid
    }

    public func tryRecoverWindowInBackground(for running: NSRunningApplication) async throws {
        try Task.checkCancellation()
        let appEl = appElement(for: running.processIdentifier)
        if hasUsableWindow(appEl) { return }
        let focusSnap = FocusGuard.capture(geminiApp: running)
        defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: running, rehideIfWasHidden: false) }
        if try await tryUnminimizeAndWait(running, appEl: appEl, focusSnap: focusSnap, timeout: 0.6)
            .ready
        {
            return
        }
        if FocusGuard.isAppHidden(running) {
            unhideInBackground(running, appEl: appEl, focusSnap: focusSnap)
            if try await waitForAccessibleWindow(appEl, timeout: 0.6) { return }
        }
        if !hasUsableWindow(appEl) {
            try await reopenAndAwaitWindow(for: running, appEl: appEl, focusSnap: focusSnap, timeout: 1.5)
        }
    }

    private func tryUnminimizeAndWait(
        _ app: NSRunningApplication, appEl: AXUIElement, focusSnap: FocusSnapshot, timeout: TimeInterval
    ) async throws -> (mutated: Bool, ready: Bool) {
        guard unminimizePrimaryWindowIfNeeded(appEl) else { return (false, false) }
        FocusGuard.restoreIfStolen(focusSnap, geminiApp: app, rehideIfWasHidden: false)
        return (true, try await waitForAccessibleWindow(appEl, timeout: timeout))
    }

    private func unhideInBackground(
        _ app: NSRunningApplication, appEl: AXUIElement, focusSnap: FocusSnapshot
    ) {
        setAttribute(appEl, kAXHiddenAttribute, kCFBooleanFalse)
        _ = app.unhide()
        FocusGuard.restoreIfStolen(focusSnap, geminiApp: app, rehideIfWasHidden: false)
    }

    private func reopenAndAwaitWindow(
        for app: NSRunningApplication, appEl: AXUIElement, focusSnap: FocusSnapshot,
        timeout: TimeInterval
    ) async throws {
        guard let url = installedAppURL() else {
            throw DriverError.unavailable(Self.notInstalledMessage)
        }
        try await Self.runProcessAsync(
            executablePath: "/usr/bin/open", arguments: ["-g", "-a", url.path])
        FocusGuard.restoreIfStolen(focusSnap, geminiApp: app, rehideIfWasHidden: false)
        _ = try await waitForAccessibleWindow(appEl, timeout: timeout)
    }

    private func makeCandidates(for windows: [AXUIElement]) -> [WindowCandidate] {
        windows.enumerated().map { idx, win in
            let attrs = copyMultipleWithError(
                win,
                attributes: [kAXMinimizedAttribute, kAXSubroleAttribute, kAXTitleAttribute]
            ).0
            let size = copyAXValue(win, kAXSizeAttribute, type: .cgSize, initial: CGSize.zero)
            let isMinimized = boolValue(attrs[kAXMinimizedAttribute]) == true
            let subrole = nonEmptyString(attrs[kAXSubroleAttribute])
            let title = nonEmptyString(attrs[kAXTitleAttribute]) ?? ""
            let kids = copyChildren(win)
            let hasChrome =
                !kids.isEmpty
                && (title.localizedCaseInsensitiveContains("gemini")
                    || findSplitGroupElement(in: win) != nil)
            return WindowCandidate(
                index: idx, size: size, isMinimized: isMinimized,
                subrole: subrole, childCount: kids.count, hasMainChrome: hasChrome)
        }
    }

    internal func selectBestWindowElement(
        in windows: [AXUIElement], allowFallback: Bool = false
    ) -> AXUIElement? {
        guard !windows.isEmpty else { return nil }
        let cands = makeCandidates(for: windows)
        if let idx = Self.selectBestWindowIndex(from: cands) { return windows[idx] }
        guard allowFallback else { return nil }
        let fallbackIdx =
            cands.first(where: {
                $0.subrole != "AXUnknown" && $0.childCount > 0
                    && ($0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false)
            })?.index
            ?? cands.first(where: { $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false })?.index
            ?? 0
        return windows[fallbackIdx]
    }

    private func windowCandidates(for appEl: AXUIElement) -> (
        windows: [AXUIElement], candidates: [WindowCandidate]
    ) {
        let windows = copyElementArrayAttribute(appEl, attribute: kAXWindowsAttribute)
        return windows.isEmpty ? ([], []) : (windows, makeCandidates(for: windows))
    }

    internal static func selectBestWindowIndex(from candidates: [WindowCandidate]) -> Int? {
        let nonMin = candidates.filter { !$0.isMinimized }
        let isLarge: (WindowCandidate) -> Bool = {
            $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false
        }
        let isRealStandard: (WindowCandidate) -> Bool = {
            isLarge($0) && $0.subrole != "AXUnknown" && $0.childCount > 0
        }
        if let main = nonMin.first(where: { isRealStandard($0) && $0.hasMainChrome }) {
            return main.index
        }
        if let standard = nonMin.first(where: isRealStandard) {
            return standard.index
        }
        return nonMin.first(where: isLarge)?.index ?? nonMin.first?.index
    }

    private func hasUsableWindow(_ appEl: AXUIElement) -> Bool {
        Self.selectBestWindowIndex(from: windowCandidates(for: appEl).candidates) != nil
    }

    @discardableResult private func unminimizePrimaryWindowIfNeeded(_ appEl: AXUIElement) -> Bool {
        let (windows, candidates) = windowCandidates(for: appEl)
        guard !windows.isEmpty, Self.selectBestWindowIndex(from: candidates) == nil else {
            return false
        }
        let idx =
            candidates.first { $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false }?.index ?? 0
        return setAttribute(windows[idx], kAXMinimizedAttribute, kCFBooleanFalse) == .success
    }

    private func waitForAccessibleWindow(_ appEl: AXUIElement, timeout: TimeInterval) async throws
        -> Bool
    {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if hasUsableWindow(appEl) { return true }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try Task.checkCancellation()
        return hasUsableWindow(appEl)
    }

    internal static func runProcessAsync(executablePath: String, arguments: [String]) async throws {
        try Task.checkCancellation()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
        let claimResume: @Sendable () -> Bool = {
            resumed.withLock { done in
                guard !done else { return false }
                done = true
                return true
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                proc.terminationHandler = { _ in if claimResume() { cont.resume(returning: ()) } }
                do { try proc.run() } catch { if claimResume() { cont.resume(throwing: error) } }
            }
        } onCancel: {
            if proc.isRunning { proc.terminate() }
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

    private func retryAX<T>(maxAttempts: Int, operation: () async throws -> T?) async throws -> T? {
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            if let value = try await operation() { return value }
            if attempt + 1 < attempts {
                try await Task.sleep(nanoseconds: UInt64(Double(attempt + 1) * 350_000_000))
            }
        }
        return nil
    }

    public func findMainWindow(appEl: AXUIElement, maxAttempts: Int = 3, allowUnminimize: Bool = true)
        async throws
        -> AXUIElement
    {
        var lastError: AXError = .failure
        var triedUnminimize = false
        let found: AXUIElement? = try await retryAX(maxAttempts: maxAttempts) {
            let (raw, err) = copyAttributeWithError(appEl, kAXWindowsAttribute)
            lastError = err
            guard err == .success, let windows = raw as? [AXUIElement], !windows.isEmpty else {
                return nil
            }
            if let bestIdx = Self.selectBestWindowIndex(from: makeCandidates(for: windows)) {
                return windows[bestIdx]
            }
            if allowUnminimize && !triedUnminimize {
                triedUnminimize = true
                unminimizePrimaryWindowIfNeeded(appEl)
                try await Task.sleep(nanoseconds: 150_000_000)
                let (refreshed, candidates) = windowCandidates(for: appEl)
                if let bestIdx = Self.selectBestWindowIndex(from: candidates), bestIdx < refreshed.count {
                    return refreshed[bestIdx]
                }
            }
            lastError = .cannotComplete
            return nil
        }
        if let found { return found }
        throw DriverError.unavailable(
            "Gemini.app window is not accessible (AXError \(lastError.rawValue)).")
    }

    public func snapshotTree(
        _ root: AXUIElement, maxDepth: Int, outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false,
        maxAttempts: Int = 3
    ) async throws -> AXNode {
        if let node = try await retryAX(
            maxAttempts: maxAttempts,
            operation: {
                buildNode(
                    root, depth: 0, maxDepth: maxDepth, outlineRowLimit: outlineRowLimit,
                    skipMessageListRows: skipMessageListRows)
            })
        {
            return node
        }
        throw DriverError.unavailable("Failed to snapshot Gemini.app accessibility tree.")
    }

    public func findRightPaneElement(in window: AXUIElement) -> AXUIElement? {
        guard let splitGroup = findSplitGroupElement(in: window) else { return nil }
        let children = copyChildren(splitGroup)
        guard let idx = children.firstIndex(where: { readRole($0) == "AXSplitter" }),
            idx + 1 < children.count
        else {
            return nil
        }
        return children[idx + 1]
    }

    public func findSplitGroupElement(in window: AXUIElement) -> AXUIElement? {
        findFirstElement(in: window, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXSplitGroup"
        }
    }

    public func findFirstElement(
        in root: AXUIElement, maxDepth: Int = 10, outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false,
        skipRoles: Set<String> = [], matching predicate: (AXNode) -> Bool
    ) -> AXUIElement? {
        var found: AXUIElement?
        walkElements(
            root, depth: 0, maxDepth: maxDepth, outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows, skipRoles: skipRoles
        ) { el, node in
            guard predicate(node) else { return true }
            found = el
            return false
        }
        return found
    }

    public func findAllElements(
        in root: AXUIElement, maxDepth: Int = 10, outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false,
        skipRoles: Set<String> = [], matching predicate: (AXNode) -> Bool
    ) -> [AXUIElement] {
        var matches: [AXUIElement] = []
        walkElements(
            root, depth: 0, maxDepth: maxDepth, outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows, skipRoles: skipRoles
        ) { el, node in
            if predicate(node) { matches.append(el) }
            return true
        }
        return matches
    }

    public func readShallowNode(_ element: AXUIElement) -> AXNode {
        makeNode(
            from: copyMultipleWithError(element, attributes: Self.shallowNodeAttributes).0, children: nil)
    }

    public func copyElementArrayAttribute(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        copyAttr(element, attribute) ?? []
    }

    public func isWindowElementAlive(_ element: AXUIElement) -> Bool {
        readRole(element) == "AXWindow"
    }

    public func isWindowMinimized(_ element: AXUIElement) -> Bool {
        boolValue(copyAttributeWithError(element, kAXMinimizedAttribute).0) == true
    }

    public func visibleRowSnapshot(of outline: AXUIElement, fallbackRowLimit: Int = 50) -> (
        rows: [AXUIElement], isNativeVisible: Bool
    ) {
        let visible = copyElementArrayAttribute(outline, attribute: kAXVisibleRowsAttribute)
        if !visible.isEmpty { return (visible, true) }
        let limit = max(1, fallbackRowLimit)
        let allRows = copyElementArrayAttribute(outline, attribute: kAXRowsAttribute)
        let fallback =
            !allRows.isEmpty
            ? Array(allRows.prefix(limit))
            : findAllElements(in: outline, maxDepth: 2, outlineRowLimit: limit) { $0.role == "AXRow" }
        return (fallback, false)
    }

    public func visibleRowElements(of outline: AXUIElement, fallbackRowLimit: Int = 50)
        -> [AXUIElement]
    {
        visibleRowSnapshot(of: outline, fallbackRowLimit: fallbackRowLimit).rows
    }

    public func totalOutlineRowCount(of outline: AXUIElement) -> Int {
        let rows = copyElementArrayAttribute(outline, attribute: kAXRowsAttribute)
        return rows.isEmpty ? visibleRowElements(of: outline).count : rows.count
    }

    public func findVerticalScrollBar(for outline: AXUIElement) -> AXUIElement? {
        func verticalBar(in el: AXUIElement) -> AXUIElement? {
            if let bar = cfSafeCast(
                copyAttributeWithError(el, kAXVerticalScrollBarAttribute).0,
                expectedTypeID: AXUIElementGetTypeID(),
                as: AXUIElement.self)
            {
                return bar
            }
            return copyChildren(el).first {
                readRole($0) == "AXScrollBar"
                    && ((copyAttr($0, kAXOrientationAttribute) as String?)
                        ?? (kAXVerticalOrientationValue as String))
                        == (kAXVerticalOrientationValue as String)
            }
        }
        var cur: AXUIElement? = outline
        for _ in 0..<4 {
            guard let el = cur else { break }
            if readRole(el) == "AXScrollArea", let bar = verticalBar(in: el) { return bar }
            cur = copyParentElement(el)
        }
        return verticalBar(in: outline)
    }

    public func readScrollBarValue(_ scrollBar: AXUIElement) -> Double? {
        let raw = copyAttributeWithError(scrollBar, kAXValueAttribute).0
        let val = (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap(Double.init)
        return val.flatMap { $0.isFinite ? $0 : nil }
    }

    @discardableResult
    public func setScrollBarValue(_ value: Double, on scrollBar: AXUIElement) -> Bool {
        setAttribute(scrollBar, kAXValueAttribute, NSNumber(value: min(1.0, max(0.0, value))))
            == .success
    }

    public struct TrailingMessageRowsSnapshot: Sendable {
        public let totalRowCount: Int
        public let trailingRows: [AXNode]
        public let lastUserRowIndex: Int?

        public init(totalRowCount: Int, trailingRows: [AXNode], lastUserRowIndex: Int? = nil) {
            self.totalRowCount = totalRowCount
            self.trailingRows = trailingRows
            self.lastUserRowIndex = lastUserRowIndex
        }
    }

    /// Shallow bounded check for a user-prompt `AXHeading` descendant inside a message `AXRow`.
    private func rowContainsHeading(_ element: AXUIElement, depth: Int = 0, maxDepth: Int = 4) -> Bool {
        if readRole(element) == "AXHeading" { return true }
        guard depth < maxDepth else { return false }
        for child in copyChildren(element) {
            if rowContainsHeading(child, depth: depth + 1, maxDepth: maxDepth) { return true }
        }
        return false
    }

    /// Shallow-counts total `AXRow` children and returns the trailing row elements covering at least
    /// `trailingCount` rows AND expanding dynamically backward (up to `maxExpandedCount`) when needed
    /// to include the latest user prompt row so long multi-row replies are never silently truncated.
    public func countAndFindTrailingMessageRowElements(
        in messageRoot: AXUIElement, trailingCount: Int = 8, maxExpandedCount: Int = 48
    ) -> (totalRowCount: Int, elements: [AXUIElement], lastUserRowIndex: Int?) {
        guard trailingCount > 0,
            let rawChildren = findMessageRowContainerChildren(
                in: messageRoot, depth: 0, maxSearchDepth: 3)
        else { return (0, [], nil) }
        let allRows = rawChildren.filter { readRole($0) == "AXRow" }
        guard !allRows.isEmpty else { return (0, [], nil) }
        let cap = max(trailingCount, maxExpandedCount)
        let scanFloor = max(0, allRows.count - cap)
        var lastUserIdx: Int?
        for idx in stride(from: allRows.count - 1, through: scanFloor, by: -1) {
            if rowContainsHeading(allRows[idx]) {
                lastUserIdx = idx
                break
            }
        }
        let defaultStart = max(0, allRows.count - trailingCount)
        let sliceStart = lastUserIdx.map { min(defaultStart, $0) } ?? defaultStart
        return (allRows.count, Array(allRows[sliceStart..<allRows.count]), lastUserIdx)
    }

    public func findTrailingMessageRowElements(in messageRoot: AXUIElement, trailingCount: Int = 8)
        -> [AXUIElement]
    {
        countAndFindTrailingMessageRowElements(in: messageRoot, trailingCount: trailingCount).elements
    }

    public func snapshotTrailingMessageRows(
        in messageRoot: AXUIElement, trailingCount: Int = 4, maxDepth: Int = 8
    )
        -> [AXNode]
    {
        snapshotTrailingMessageRowsWithTotalCount(
            in: messageRoot, trailingCount: trailingCount, maxDepth: maxDepth
        ).trailingRows
    }

    public func snapshotTrailingMessageRowsWithTotalCount(
        in messageRoot: AXUIElement, trailingCount: Int = 8, maxDepth: Int = 20
    ) -> TrailingMessageRowsSnapshot {
        guard trailingCount > 0, maxDepth > 0 else {
            return TrailingMessageRowsSnapshot(totalRowCount: 0, trailingRows: [], lastUserRowIndex: nil)
        }
        let (total, elements, lastUserIdx) = countAndFindTrailingMessageRowElements(
            in: messageRoot, trailingCount: trailingCount)
        let nodes = elements.compactMap {
            buildNode($0, depth: 0, maxDepth: maxDepth, outlineRowLimit: 1, skipMessageListRows: false)
        }
        return TrailingMessageRowsSnapshot(
            totalRowCount: total, trailingRows: nodes, lastUserRowIndex: lastUserIdx)
    }

    private func findMessageRowContainerChildren(
        in element: AXUIElement, depth: Int, maxSearchDepth: Int
    )
        -> [AXUIElement]?
    {
        let role = readRole(element)
        if role == kAXOutlineRole || role == kAXTableRole || role == "AXRow" || role == "AXScrollBar"
            || Self.menuBarRoles.contains(role)
        {
            return nil
        }
        let rawChildren = copyChildren(element)
        guard !rawChildren.isEmpty else { return nil }
        if rawChildren.prefix(8).contains(where: { readRole($0) == "AXRow" }) { return rawChildren }
        guard depth < maxSearchDepth else { return nil }
        for child in rawChildren {
            if let hit = findMessageRowContainerChildren(
                in: child, depth: depth + 1, maxSearchDepth: maxSearchDepth)
            {
                return hit
            }
        }
        return nil
    }

    @discardableResult public func press(_ element: AXUIElement) -> AXError {
        performAction(element, kAXPressAction as String)
    }

    @discardableResult public func cancel(_ element: AXUIElement) -> AXError {
        performAction(element, kAXCancelAction as String)
    }

    @discardableResult public func performActionAsync(
        _ element: AXUIElement, action: String, timeout: Float = 2.0
    )
        -> AXAsyncPressToken
    {
        let token = AXAsyncPressToken()
        let handle = AXElementHandle(element)
        Self.asyncPressPool.enqueue {
            AXUIElementSetMessagingTimeout(handle.element, timeout)
            token.complete(with: AXUIElementPerformAction(handle.element, action as CFString))
        }
        return token
    }

    @discardableResult public func pressAsync(_ element: AXUIElement, timeout: Float = 2.0)
        -> AXAsyncPressToken
    {
        performActionAsync(element, action: kAXPressAction as String, timeout: timeout)
    }

    @discardableResult public func showMenuAsync(_ element: AXUIElement, timeout: Float = 1.5)
        -> AXAsyncPressToken
    {
        performActionAsync(element, action: kAXShowMenuAction as String, timeout: timeout)
    }

    private func collectUnique(_ source: [AXUIElement], into target: inout [AXUIElement]) {
        for el in source { appendUniqueElement(el, to: &target) }
    }

    public func findOpenPopupMenus(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil
    ) -> [AXUIElement] {
        var found: [AXUIElement] = []
        let skipInAnchor = Self.menuBarRoles.union(["AXScrollBar"])
        if let anchor {
            collectUnique(
                findAllElements(
                    in: anchor, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true,
                    skipRoles: skipInAnchor
                ) { $0.role == "AXMenu" }, into: &found)
            // Sidebar conversation buttons (`AXOutline/.../AXCell/AXButton`) mount context menus
            // on an ancestor container (`AXCell` / `AXRow`) inside `AXOutline`, which the window scan skips.
            var ancestor = copyParentElement(anchor)
            for _ in 0..<4 {
                guard let current = ancestor else { break }
                if readRole(current) == kAXOutlineRole { break }
                collectUnique(copyChildren(current).filter { readRole($0) == "AXMenu" }, into: &found)
                if !found.isEmpty { return found }
                ancestor = copyParentElement(current)
            }
            if !found.isEmpty { return found }
        } else if let outline = findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole })
        {
            collectUnique(
                findAllElements(
                    in: outline, maxDepth: 5, outlineRowLimit: 50, skipMessageListRows: true,
                    skipRoles: skipInAnchor
                ) { $0.role == "AXMenu" }, into: &found)
        }
        collectUnique(
            findAllElements(
                in: window, maxDepth: 12, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: skipInAnchor.union([kAXOutlineRole])
            ) { $0.role == "AXMenu" }, into: &found)
        for child in copyChildren(appEl) {
            let role = readRole(child)
            if Self.menuBarRoles.contains(role) { continue }
            if role == "AXMenu" {
                appendUniqueElement(child, to: &found)
            } else if role == "AXWindow" && !CFEqual(child, window) {
                collectUnique(copyChildren(child).filter { readRole($0) == "AXMenu" }, into: &found)
            }
        }
        return found
    }

    public func findPopupMenuItems(in menus: [AXUIElement], requirePathValue: Bool = true) -> [(
        element: AXUIElement, node: AXNode
    )] {
        var results: [(element: AXUIElement, node: AXNode)] = []
        let skipRoles = Self.menuBarRoles.union(["AXScrollBar"])
        for menu in menus {
            walkElements(
                menu, depth: 0, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: skipRoles
            ) { el, node in
                guard node.role == "AXMenuItem" else { return true }
                if requirePathValue {
                    let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard val.hasPrefix("/") || val.hasPrefix("~") else { return true }
                    results.append((el, node))
                    return false
                }
                let label = (node.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty && node.enabled != false { results.append((el, node)) }
                return true
            }
        }
        return results
    }

    public func findOpenMentionPopover(in window: AXUIElement) -> AXUIElement? {
        if let top = copyChildren(window).first(where: {
            let n = readShallowNode($0)
            return n.role == "AXPopover" && n.identifier == GeminiSelectors.mentionPopoverIdentifier
        }) {
            return top
        }
        let skip = Self.menuBarRoles.union([kAXOutlineRole, "AXScrollBar"])
        var exact: AXUIElement?
        var fallback: AXUIElement?
        walkElements(
            window, depth: 0, maxDepth: 11, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: skip
        ) { el, node in
            guard node.role == "AXPopover" else { return true }
            if node.identifier == GeminiSelectors.mentionPopoverIdentifier {
                exact = el
                return false
            }
            if fallback == nil, !(node.identifier ?? "").lowercased().contains("model") { fallback = el }
            return true
        }
        return exact ?? fallback
    }

    public func findOpenModalContainers(appEl: AXUIElement, window: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        let isModal: (AXNode) -> Bool = {
            $0.role == "AXSheet" || $0.role == "AXDialog" || $0.subrole == "AXDialog"
                || $0.subrole == "AXSystemDialog"
        }
        collectUnique(copyChildren(window).filter { isModal(readShallowNode($0)) }, into: &found)
        collectUnique(
            copyChildren(appEl).filter { !CFEqual($0, window) && isModal(readShallowNode($0)) },
            into: &found)
        if !found.isEmpty { return found }
        let skipRoles = Self.menuBarRoles.union([kAXOutlineRole, "AXScrollBar", "AXScrollArea"])
        collectUnique(
            findAllElements(
                in: window, maxDepth: 3, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: skipRoles,
                matching: isModal), into: &found)
        return found
    }

    @discardableResult public func cancelOpenMenus(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil
    )
        -> Bool
    {
        findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).reduce(false) { acc, menu in
            setMessagingTimeout(menu, seconds: 0.8)
            return (cancel(menu) == .success) || acc
        }
    }

    public static func matchesMenuBarPasteItem(
        _ node: AXNode, cmdChar: String?, cmdModifiers: Int?
    ) -> Bool {
        guard node.role == "AXMenuItem", node.enabled == true else { return false }
        if let mods = cmdModifiers, mods != 0 { return false }
        let normalizedChar = cmdChar?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if normalizedChar == "V" && (cmdModifiers ?? 0) == 0 {
            return true
        }
        return GeminiSelectors.isPasteMenuItem(node)
    }

    private static let editMenuBarTitles: Set<String> = ["edit", "编辑", "編輯"]

    /// Directly invokes `AXPress` on `Gemini.app`'s menu-bar `Edit -> Paste` item via IPC
    /// without pressing `AXMenuBarItem`, producing zero visual popup and zero focus change.
    @discardableResult
    public func pressMenuBarPasteItem(appEl: AXUIElement) -> Bool {
        guard
            let menuBar = cfSafeCast(
                copyAttributeWithError(appEl, kAXMenuBarAttribute).0,
                expectedTypeID: AXUIElementGetTypeID(),
                as: AXUIElement.self)
        else { return false }
        let barItems = copyChildren(menuBar).filter { readRole($0) == "AXMenuBarItem" }
        guard !barItems.isEmpty else { return false }
        let prioritized = barItems.sorted { lhs, rhs in
            let lMatch = Self.editMenuBarTitles.contains(
                (readShallowNode(lhs).primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased())
            let rMatch = Self.editMenuBarTitles.contains(
                (readShallowNode(rhs).primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased())
            return lMatch && !rMatch
        }
        for barItem in prioritized {
            for menu in copyChildren(barItem) where readRole(menu) == "AXMenu" {
                for item in copyChildren(menu) where readRole(item) == "AXMenuItem" {
                    let node = readShallowNode(item)
                    let cmdChar: String? = copyAttr(item, kAXMenuItemCmdCharAttribute)
                    let cmdModsNum: NSNumber? = copyAttr(item, kAXMenuItemCmdModifiersAttribute)
                    if Self.matchesMenuBarPasteItem(
                        node, cmdChar: cmdChar, cmdModifiers: cmdModsNum?.intValue)
                    {
                        setMessagingTimeout(item, seconds: 0.8)
                        return press(item) == .success
                    }
                }
            }
        }
        return false
    }

    private struct SendableCGEvent: @unchecked Sendable {
        let event: CGEvent
    }

    private static let keyPostQueue = DispatchQueue(
        label: "com.gdd.ax.keypost", qos: .userInteractive)

    internal static func makeIsolatedKeyEventPair(
        _ keyCode: CGKeyCode, flags: CGEventFlags, pid: pid_t
    ) -> (down: CGEvent, up: CGEvent)? {
        guard pid > 0 else { return nil }
        let privateSource = CGEventSource(stateID: .privateState)
        guard
            let keyDown = CGEvent(keyboardEventSource: privateSource, virtualKey: keyCode, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: privateSource, virtualKey: keyCode, keyDown: false)
        else { return nil }
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.setIntegerValueField(
            .eventSourceUserData, value: StageDisplayConstants.gddAutomationEventMagic)
        keyUp.setIntegerValueField(
            .eventSourceUserData, value: StageDisplayConstants.gddAutomationEventMagic)
        return (keyDown, keyUp)
    }

    private func makeKeyEvents(_ keyCode: CGKeyCode, flags: CGEventFlags, pid: pid_t) -> (
        down: SendableCGEvent, up: SendableCGEvent
    )? {
        guard let pair = Self.makeIsolatedKeyEventPair(keyCode, flags: flags, pid: pid) else {
            return nil
        }
        return (SendableCGEvent(event: pair.down), SendableCGEvent(event: pair.up))
    }

    private func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t) {
        guard let pair = makeKeyEvents(keyCode, flags: flags, pid: pid) else { return }
        Self.keyPostQueue.async {
            pair.down.event.postToPid(pid)
            Thread.sleep(forTimeInterval: 0.015)
            pair.up.event.postToPid(pid)
        }
    }

    private func postKeyAsync(_ keyCode: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t) async {
        guard let pair = makeKeyEvents(keyCode, flags: flags, pid: pid) else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Self.keyPostQueue.async {
                pair.down.event.postToPid(pid)
                Thread.sleep(forTimeInterval: 0.015)
                pair.up.event.postToPid(pid)
                cont.resume()
            }
        }
    }

    public func postEscapeToPid(_ pid: pid_t) { postKey(53, to: pid) }

    public func postEscapeToPidAsync(_ pid: pid_t) async { await postKeyAsync(53, to: pid) }

    public func postNewChatShortcutToPid(_ pid: pid_t) {
        postKey(31, flags: [.maskCommand, .maskShift], to: pid)
    }

    public func postPasteShortcutToPidAsync(_ pid: pid_t) async {
        await postKeyAsync(9, flags: [.maskCommand], to: pid)
    }

    private func shouldSendEscapeAfterCancel(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement?,
        alwaysSendEscapeFallback: Bool, allowEscapeFallback: Bool
    ) -> Bool {
        let cancelled = cancelOpenMenus(appEl: appEl, window: window, anchor: anchor)
        guard allowEscapeFallback else { return false }
        return (!cancelled && alwaysSendEscapeFallback)
            || !findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).isEmpty
    }

    public func dismissMenuSafely(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil, pid: pid_t,
        alwaysSendEscapeFallback: Bool = true, allowEscapeFallback: Bool = true
    ) {
        if shouldSendEscapeAfterCancel(
            appEl: appEl, window: window, anchor: anchor,
            alwaysSendEscapeFallback: alwaysSendEscapeFallback, allowEscapeFallback: allowEscapeFallback)
        {
            postEscapeToPid(pid)
        }
    }

    public func dismissMenuSafelyAsync(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil, pid: pid_t,
        alwaysSendEscapeFallback: Bool = true, allowEscapeFallback: Bool = true
    ) async {
        if shouldSendEscapeAfterCancel(
            appEl: appEl, window: window, anchor: anchor,
            alwaysSendEscapeFallback: alwaysSendEscapeFallback, allowEscapeFallback: allowEscapeFallback)
        {
            await postEscapeToPidAsync(pid)
        }
    }

    @discardableResult
    public func setFocused(_ element: AXUIElement) -> AXError {
        setAttribute(element, kAXFocusedAttribute, kCFBooleanTrue)
    }

    public func setValue(_ text: String, on element: AXUIElement) throws -> AXWriteDisposition {
        let err = setAttribute(element, kAXValueAttribute, text as CFString)
        if err == .success { return .ok }
        if err == .cannotComplete { return .deliveredUnverified(err) }
        throw DriverError.submissionFailed(
            "Failed to set AXValue on Gemini input field (AXError \(err.rawValue)).")
    }

    /// Collapses the text selection to the end of `element` (`length = 0`) so subsequent
    /// `AXSelectedText` insertions append cleanly without replacing a selected `ToolMentionSpan`.
    @discardableResult
    public func collapseSelectionToEnd(on element: AXUIElement) -> Bool {
        var charCount = 0
        if let num: NSNumber = copyAttr(element, kAXNumberOfCharactersAttribute) {
            charCount = max(0, num.intValue)
        } else if let val = readShallowNode(element).value {
            charCount = val.utf16.count
        }
        var range = CFRange(location: charCount, length: 0)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return false }
        return setAttribute(element, kAXSelectedTextRangeAttribute, axRange) == .success
    }

    /// Inserts text at the active caret/selection via `AXSelectedText` without overwriting existing
    /// rich attributes such as `ToolMentionSpan` prefixes.
    public func insertSelectedText(_ text: String, on element: AXUIElement) throws
        -> AXWriteDisposition
    {
        let err = setAttribute(element, kAXSelectedTextAttribute, text as CFString)
        if err == .success { return .ok }
        if err == .cannotComplete { return .deliveredUnverified(err) }
        throw DriverError.submissionFailed(
            "Failed to insert AXSelectedText on Gemini input field (AXError \(err.rawValue)).")
    }

    internal static func cappedChildCount(
        forRole role: String, totalChildren: Int, outlineRowLimit: Int
    ) -> Int {
        role == kAXOutlineRole ? min(totalChildren, max(0, outlineRowLimit)) : totalChildren
    }

    private func firstChildIsAXRow(_ rawChildren: [AXUIElement]) -> Bool {
        rawChildren.first.map { readRole($0) == "AXRow" } ?? false
    }

    private func traversableChildren(
        from attrs: [String: AnyObject], role: String, depth: Int, maxDepth: Int, outlineRowLimit: Int,
        skipMessageListRows: Bool
    ) -> ArraySlice<AXUIElement> {
        guard depth < maxDepth, let raw = attrs[kAXChildrenAttribute] as? [AXUIElement], !raw.isEmpty,
            !(skipMessageListRows && role == "AXGroup" && firstChildIsAXRow(raw))
        else { return [] }
        return raw.prefix(
            Self.cappedChildCount(
                forRole: role, totalChildren: raw.count, outlineRowLimit: outlineRowLimit))
    }

    private func buildNode(
        _ element: AXUIElement, depth: Int, maxDepth: Int, outlineRowLimit: Int,
        skipMessageListRows: Bool
    ) -> AXNode? {
        let (attrs, err) = copyMultipleWithError(
            element, attributes: depth < maxDepth ? Self.nodeAttributes : Self.shallowNodeAttributes)
        guard err == .success else { return nil }
        let role = attrs[kAXRoleAttribute] as? String ?? ""
        let children = traversableChildren(
            from: attrs, role: role, depth: depth, maxDepth: maxDepth, outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows
        )
        .compactMap {
            buildNode(
                $0, depth: depth + 1, maxDepth: maxDepth, outlineRowLimit: outlineRowLimit,
                skipMessageListRows: skipMessageListRows)
        }
        return makeNode(from: attrs, children: children.isEmpty ? nil : children)
    }

    private func walkElements(
        _ element: AXUIElement, depth: Int, maxDepth: Int, outlineRowLimit: Int,
        skipMessageListRows: Bool,
        skipRoles: Set<String> = [], visitor: (AXUIElement, AXNode) -> Bool
    ) {
        let attrs = copyMultipleWithError(
            element, attributes: depth < maxDepth ? Self.nodeAttributes : Self.shallowNodeAttributes
        ).0
        let node = makeNode(from: attrs, children: nil)
        guard !skipRoles.contains(node.role), visitor(element, node) else { return }
        for child in traversableChildren(
            from: attrs, role: node.role, depth: depth, maxDepth: maxDepth,
            outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows)
        {
            walkElements(
                child, depth: depth + 1, maxDepth: maxDepth, outlineRowLimit: outlineRowLimit,
                skipMessageListRows: skipMessageListRows, skipRoles: skipRoles, visitor: visitor)
        }
    }

    private func copyMultipleWithError(_ element: AXUIElement, attributes: [String]) -> (
        [String: AnyObject], AXError
    ) {
        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &rawValues)
        guard err == .success, let arr = rawValues as? [AnyObject] else { return ([:], err) }
        var out: [String: AnyObject] = [:]
        out.reserveCapacity(attributes.count)
        for (idx, attr) in attributes.enumerated() where idx < arr.count {
            let value = arr[idx]
            let typeID = CFGetTypeID(value)
            if typeID == CFNullGetTypeID() { continue }
            if let axVal = cfSafeCast(value, expectedTypeID: AXValueGetTypeID(), as: AXValue.self),
                AXValueGetType(axVal) == .axError
            {
                continue
            }
            out[attr] = value
        }
        return (out, err)
    }

    private func copyAttributeWithError(_ element: AXUIElement, _ attribute: String) -> (
        AnyObject?, AXError
    ) {
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &raw)
        return (err == .success ? raw : nil, err)
    }

    private func copyAttr<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        copyAttributeWithError(element, attribute).0 as? T
    }

    private func copyAXValue<T>(
        _ element: AXUIElement, _ attribute: String, type: AXValueType, initial: T
    ) -> T? {
        guard
            let axVal = cfSafeCast(
                copyAttributeWithError(element, attribute).0,
                expectedTypeID: AXValueGetTypeID(),
                as: AXValue.self),
            AXValueGetType(axVal) == type
        else {
            return nil
        }
        var out = initial
        return withUnsafeMutablePointer(to: &out) { AXValueGetValue(axVal, type, $0) } ? out : nil
    }

    @discardableResult private func setAttribute(
        _ element: AXUIElement, _ attribute: String, _ value: CFTypeRef
    )
        -> AXError
    {
        AXUIElementSetAttributeValue(element, attribute as CFString, value)
    }

    private func performAction(_ element: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    private func copyChildren(_ element: AXUIElement) -> [AXUIElement] {
        copyElementArrayAttribute(element, attribute: kAXChildrenAttribute)
    }

    public func parentElement(of element: AXUIElement) -> AXUIElement? {
        copyParentElement(element)
    }

    private func copyParentElement(_ element: AXUIElement) -> AXUIElement? {
        cfSafeCast(
            copyAttributeWithError(element, kAXParentAttribute).0,
            expectedTypeID: AXUIElementGetTypeID(),
            as: AXUIElement.self)
    }

    private func readRole(_ element: AXUIElement) -> String {
        copyAttr(element, kAXRoleAttribute) ?? ""
    }

    private func nonEmptyString(_ raw: AnyObject?) -> String? {
        (raw as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func boolValue(_ raw: AnyObject?) -> Bool? {
        (raw as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
    }

    private func makeNode(from attrs: [String: AnyObject], children: [AXNode]?) -> AXNode {
        AXNode(
            role: attrs[kAXRoleAttribute] as? String ?? "",
            subrole: nonEmptyString(attrs[kAXSubroleAttribute]),
            identifier: nonEmptyString(attrs[kAXIdentifierAttribute]),
            title: nonEmptyString(attrs[kAXTitleAttribute]),
            description: nonEmptyString(attrs[kAXDescriptionAttribute]),
            value: nonEmptyString(attrs[kAXValueAttribute]),
            enabled: boolValue(attrs[kAXEnabledAttribute]),
            selected: boolValue(attrs[kAXSelectedAttribute]),
            help: nonEmptyString(attrs[kAXHelpAttribute]), children: children
        )
    }
}

/// Event-driven `AXObserver` waiter backed by a single lazily-started resident `CFRunLoop` thread
/// (`com.gdd.ax-observer-shared`), avoiding per-wait OS thread creation/destruction churn (<50ms wakeup).
public enum TurnObserver {
    private final class SharedObserverThread: @unchecked Sendable {
        static let shared = SharedObserverThread()
        private static let spawnCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        static var spawnedThreadCount: Int { spawnCountLock.withLock { $0 } }

        private let runLoop: CFRunLoop

        private init() {
            final class LoopBox: @unchecked Sendable { var loop: CFRunLoop? }
            let box = LoopBox()
            let ready = DispatchSemaphore(value: 0)
            Self.spawnCountLock.withLock { $0 += 1 }
            let thread = Thread {
                let current = CFRunLoopGetCurrent()
                var ctx = CFRunLoopSourceContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil, equal: nil,
                    hash: nil,
                    schedule: nil, cancel: nil, perform: nil)
                if let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx) {
                    CFRunLoopAddSource(current, keepAlive, .defaultMode)
                }
                box.loop = current
                ready.signal()
                CFRunLoopRun()
            }
            thread.name = "com.gdd.ax-observer-shared"
            thread.qualityOfService = .userInitiated
            thread.start()
            ready.wait()
            guard let initializedLoop = box.loop else {
                preconditionFailure("SharedObserverThread failed to acquire CFRunLoop")
            }
            self.runLoop = initializedLoop
        }

        func perform(_ block: @escaping @Sendable () -> Void) {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
            CFRunLoopWakeUp(runLoop)
        }
    }

    internal static var sharedThreadSpawnCountForTesting: Int {
        SharedObserverThread.spawnedThreadCount
    }

    internal final class WaitGate: Sendable {
        private let lock = OSAllocatedUnfairLock<
            (cont: CheckedContinuation<Bool, Never>?, resolved: Bool, result: Bool)
        >(initialState: (nil, false, false))
        func install(_ cont: CheckedContinuation<Bool, Never>) {
            let immediate: Bool? = lock.withLock { state in
                guard !state.resolved else { return state.result }
                state.cont = cont
                return nil
            }
            if let immediate { cont.resume(returning: immediate) }
        }

        func finish(changed: Bool) {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock { state in
                guard !state.resolved else { return nil }
                state.resolved = true
                state.result = changed
                defer { state.cont = nil }
                return state.cont
            }
            cont?.resume(returning: changed)
        }
    }

    private final class ObserverSession: @unchecked Sendable {
        private static let callbackRegistry = CallbackTokenRegistry<ObserverSession>()
        private static let activeSessions = OSAllocatedUnfairLock<[UInt: ObserverSession]>(
            initialState: [:])

        let gate: WaitGate
        private let cancelLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        // Accessed exclusively on `SharedObserverThread`'s single CFRunLoop thread.
        private var tornDown = false
        private var observer: AXObserver?
        private var source: CFRunLoopSource?
        private var timer: CFRunLoopTimer?
        private var registered: [(handle: AXElementHandle, name: String)] = []
        private var callbackTokenPtr: UnsafeMutableRawPointer?

        init(gate: WaitGate) { self.gate = gate }

        func requestCancel() {
            cancelLock.withLock { $0 = true }
            gate.finish(changed: false)
            SharedObserverThread.shared.perform { [self] in
                teardownOnRunLoop(changed: false)
            }
        }

        func installOnRunLoop(
            pid: pid_t, handles: [AXElementHandle], notifications: [String], timeout: TimeInterval
        ) {
            guard !cancelLock.withLock({ $0 }), !tornDown, let loop = CFRunLoopGetCurrent() else {
                gate.finish(changed: false)
                return
            }
            let ptr = Self.callbackRegistry.register(self)
            let tokenKey = UInt(bitPattern: ptr)
            Self.activeSessions.withLock { $0[tokenKey] = self }
            self.callbackTokenPtr = ptr
            var createdObserver: AXObserver?
            let err = AXObserverCreate(
                pid,
                { _, _, _, refcon in
                    guard let session = ObserverSession.callbackRegistry.lookup(refcon) else {
                        return
                    }
                    session.teardownOnRunLoop(changed: true)
                }, &createdObserver)
            guard err == .success, let obs = createdObserver else {
                teardownOnRunLoop(changed: false)
                return
            }
            self.observer = obs
            let src = AXObserverGetRunLoopSource(obs)
            self.source = src
            CFRunLoopAddSource(loop, src, .defaultMode)
            registered.reserveCapacity(handles.count * notifications.count)
            for handle in handles {
                for name in notifications
                where AXObserverAddNotification(obs, handle.element, name as CFString, ptr) == .success {
                    registered.append((handle, name))
                }
            }
            guard !registered.isEmpty, !cancelLock.withLock({ $0 }) else {
                teardownOnRunLoop(changed: false)
                return
            }
            let fireTime = CFAbsoluteTimeGetCurrent() + timeout
            let tmr = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireTime, 0, 0, 0) {
                [weak self] _ in
                self?.teardownOnRunLoop(changed: false)
            }
            if let tmr {
                self.timer = tmr
                CFRunLoopAddTimer(loop, tmr, .defaultMode)
            } else {
                teardownOnRunLoop(changed: false)
            }
        }

        func teardownOnRunLoop(changed: Bool) {
            guard !tornDown else { return }
            tornDown = true
            cancelLock.withLock { $0 = true }
            let tokenKey: UInt?
            if let ptr = callbackTokenPtr {
                callbackTokenPtr = nil
                Self.callbackRegistry.unregister(ptr)
                tokenKey = UInt(bitPattern: ptr)
            } else {
                tokenKey = nil
            }
            let loop = CFRunLoopGetCurrent()
            if let tmr = timer {
                CFRunLoopTimerInvalidate(tmr)
                if let loop { CFRunLoopRemoveTimer(loop, tmr, .defaultMode) }
                timer = nil
            }
            if let obs = observer {
                for entry in registered {
                    AXObserverRemoveNotification(obs, entry.handle.element, entry.name as CFString)
                }
                registered.removeAll()
                if let src = source, let loop {
                    CFRunLoopRemoveSource(loop, src, .defaultMode)
                }
                source = nil
                observer = nil
            }
            gate.finish(changed: changed)
            if let tokenKey {
                _ = Self.activeSessions.withLock { $0.removeValue(forKey: tokenKey) }
            }
        }
    }

    public static let defaultNotifications: [String] = [
        kAXValueChangedNotification, kAXTitleChangedNotification, kAXLayoutChangedNotification,
        kAXUIElementDestroyedNotification, kAXCreatedNotification,
    ]
    public static func waitForChange(
        pid: pid_t, element: AXUIElement, notifications: [String] = defaultNotifications,
        timeout: TimeInterval
    ) async -> Bool {
        await waitForChange(
            pid: pid, elements: [element], notifications: notifications, timeout: timeout)
    }

    public static func waitForChange(
        pid: pid_t, elements: [AXUIElement], notifications: [String] = defaultNotifications,
        timeout: TimeInterval
    ) async -> Bool {
        if Task.isCancelled || elements.isEmpty || notifications.isEmpty { return false }
        let uniqueElements = elements.reduce(into: [AXUIElement]()) { appendUniqueElement($1, to: &$0) }
        let boundedTimeout = max(0.01, timeout)
        let gate = WaitGate()
        let session = ObserverSession(gate: gate)
        let handles = uniqueElements.map(AXElementHandle.init)
        SharedObserverThread.shared.perform {
            session.installOnRunLoop(
                pid: pid, handles: handles, notifications: notifications, timeout: boundedTimeout)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { gate.install($0) }
        } onCancel: {
            session.requestCancel()
        }
    }
}
