@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import Foundation
import GDDCore

/// Sendable wrapper around a macOS `AXUIElement` reference for Swift 6 concurrency.
public struct AXElementHandle: @unchecked Sendable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }
}

/// Disposition returned by `AXClient.setValue`.
public enum AXWriteDisposition: Sendable, Equatable {
    case ok
    case deliveredUnverified(AXError)
}

/// Low-level macOS Accessibility (`AXUIElement`) client for `Gemini.app`.
/// Uses batched `AXUIElementCopyMultipleAttributeValues`, background-only launching
/// (`activates = false`), zero clipboard access, and zero disk writes.
public struct AXClient: Sendable {
    public static let geminiBundleIdentifier = "com.google.GeminiMacOS"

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

    /// Ensures `Gemini.app` is running and has an accessible window without stealing focus
    /// or unhiding an already-accessible hidden window.
    public func ensureRunningInBackground() async throws -> pid_t {
        let previousFrontmost = NSWorkspace.shared.frontmostApplication
        defer { restoreFocusIfStolen(previousFrontmost: previousFrontmost) }

        if let existing = runningApp() {
            let pid = existing.processIdentifier
            let appEl = appElement(for: pid)
            if hasAccessibleWindow(appEl: appEl) {
                return pid
            }

            // Gemini is running with 0 AX windows: try NSRunningApplication.unhide() first
            // (avoids `open -g`, which activates Gemini.app), then fall back if needed.
            let wasHidden = existing.isHidden
            _ = existing.unhide()
            restoreFocusIfStolen(previousFrontmost: previousFrontmost)

            if await waitForAccessibleWindow(appEl: appEl, timeout: 2.0, previousFrontmost: previousFrontmost) {
                if wasHidden {
                    restoreFocusIfStolen(previousFrontmost: previousFrontmost)
                    existing.hide()
                }
                return pid
            }

            try await runOpenBackground()
            restoreFocusIfStolen(previousFrontmost: previousFrontmost)
            _ = await waitForAccessibleWindow(appEl: appEl, timeout: 4.0, previousFrontmost: previousFrontmost)
            if wasHidden {
                restoreFocusIfStolen(previousFrontmost: previousFrontmost)
                existing.hide()
            }
            return pid
        }

        guard let url = installedAppURL() else {
            throw DriverError.unavailable("Gemini.app is not installed in /Applications or ~/Applications.")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false

        let launched = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        let pid = launched.processIdentifier
        restoreFocusIfStolen(previousFrontmost: previousFrontmost)

        let appEl = appElement(for: pid)
        if await waitForAccessibleWindow(appEl: appEl, timeout: 3.0, previousFrontmost: previousFrontmost) {
            restoreFocusIfStolen(previousFrontmost: previousFrontmost)
            launched.hide()
            return pid
        }

        // Some SwiftUI builds defer creating AX windows while initially hidden;
        // briefly unhide without activating, wait for window creation, then hide again.
        _ = launched.unhide()
        restoreFocusIfStolen(previousFrontmost: previousFrontmost)
        _ = await waitForAccessibleWindow(appEl: appEl, timeout: 5.0, previousFrontmost: previousFrontmost)
        restoreFocusIfStolen(previousFrontmost: previousFrontmost)
        launched.hide()
        return pid
    }

    private func hasAccessibleWindow(appEl: AXUIElement) -> Bool {
        (copyAttribute(appEl, attribute: kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == false
    }

    private func waitForAccessibleWindow(
        appEl: AXUIElement,
        timeout: TimeInterval,
        previousFrontmost: NSRunningApplication?
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if hasAccessibleWindow(appEl: appEl) {
                restoreFocusIfStolen(previousFrontmost: previousFrontmost)
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    /// Restores the prior frontmost app if macOS activated `Gemini.app` during a background launch/unhide.
    public func restoreFocusIfStolen(previousFrontmost: NSRunningApplication?) {
        guard let previousFrontmost,
              !previousFrontmost.isTerminated,
              previousFrontmost.bundleIdentifier != Self.geminiBundleIdentifier else {
            return
        }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.geminiBundleIdentifier {
            previousFrontmost.activate()
        }
    }

    private func runOpenBackground() async throws {
        guard let url = installedAppURL() else {
            throw DriverError.unavailable("Gemini.app is not installed in /Applications or ~/Applications.")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-a", url.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
    }

    public func appElement(for pid: pid_t) -> AXUIElement {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 3.0)
        return appEl
    }

    /// Finds the main Gemini window (bounds >= 400x300), retrying transient `-25204` errors.
    public func findMainWindow(appEl: AXUIElement) async throws -> AXUIElement {
        for attempt in 0..<3 {
            var raw: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw)
            if err == .success, let windows = raw as? [AXUIElement], !windows.isEmpty {
                for win in windows {
                    if let size = copySize(win), size.width >= 400, size.height >= 300 {
                        return win
                    }
                }
                return windows[0]
            }
            if err == .cannotComplete || err == .apiDisabled || err == .failure {
                if attempt < 2 {
                    let delayNs = UInt64(Double(attempt + 1) * 350_000_000)
                    try await Task.sleep(nanoseconds: delayNs)
                    continue
                }
            }
            if attempt == 2 {
                throw DriverError.unavailable("Gemini.app window is not accessible (AXError \(err.rawValue)).")
            }
            try await Task.sleep(nanoseconds: UInt64(Double(attempt + 1) * 350_000_000))
        }
        throw DriverError.unavailable("No accessible Gemini.app window found.")
    }

    /// Reads an `AXNode` subtree using batched `AXUIElementCopyMultipleAttributeValues`,
    /// retrying transient `-25204` (`cannotComplete`) errors up to 3 attempts.
    public func snapshotTree(
        _ root: AXUIElement,
        maxDepth: Int,
        outlineRowLimit: Int = 16,
        skipMessageListRows: Bool = false
    ) async throws -> AXNode {
        for attempt in 0..<3 {
            if let node = buildNode(
                root,
                depth: 0,
                maxDepth: maxDepth,
                outlineRowLimit: outlineRowLimit,
                skipMessageListRows: skipMessageListRows
            ) {
                return node
            }
            if attempt < 2 {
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
            let info = readShallowNode(child)
            if info.role == "AXSplitter", idx + 1 < children.count {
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
        matching predicate: (AXNode) -> Bool
    ) -> AXUIElement? {
        var found: AXUIElement?
        walkElements(
            root,
            depth: 0,
            maxDepth: maxDepth,
            outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows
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
        matching predicate: (AXNode) -> Bool
    ) -> [AXUIElement] {
        var matches: [AXUIElement] = []
        walkElements(
            root,
            depth: 0,
            maxDepth: maxDepth,
            outlineRowLimit: outlineRowLimit,
            skipMessageListRows: skipMessageListRows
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

    @discardableResult
    public func press(_ element: AXUIElement, restoreFocusTo previousFrontmost: NSRunningApplication? = nil) -> AXError {
        let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if let previousFrontmost {
            restoreFocusIfStolen(previousFrontmost: previousFrontmost)
        }
        return err
    }

    @discardableResult
    public func cancel(_ element: AXUIElement) -> AXError {
        AXUIElementPerformAction(element, kAXCancelAction as CFString)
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
            if skipMessageListRows && role == "AXGroup" && rawChildren.contains(where: { (readRole($0)) == "AXRow" }) {
                childNodes = nil
            } else {
                let limit = role == kAXOutlineRole ? min(rawChildren.count, outlineRowLimit) : rawChildren.count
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
        visitor: (AXUIElement, AXNode) -> Bool
    ) {
        let attrsToFetch = depth < maxDepth
            ? Self.nodeAttributes
            : Array(Self.nodeAttributes.dropLast())
        let attrs = copyMultiple(element, attributes: attrsToFetch)
        let node = makeNode(from: attrs, children: nil)
        guard visitor(element, node) else { return }
        guard depth < maxDepth, let rawChildren = attrs[kAXChildrenAttribute] as? [AXUIElement], !rawChildren.isEmpty else {
            return
        }
        if skipMessageListRows && node.role == "AXGroup" && rawChildren.contains(where: { readRole($0) == "AXRow" }) {
            return
        }
        let limit = node.role == kAXOutlineRole ? min(rawChildren.count, outlineRowLimit) : rawChildren.count
        for idx in 0..<limit {
            walkElements(
                rawChildren[idx],
                depth: depth + 1,
                maxDepth: maxDepth,
                outlineRowLimit: outlineRowLimit,
                skipMessageListRows: skipMessageListRows,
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
