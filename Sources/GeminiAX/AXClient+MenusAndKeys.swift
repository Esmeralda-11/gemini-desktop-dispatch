@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import GDDCore

extension AXClient {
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
            // on an ancestor container (`AXCell` / `AXRow` / `AXOutline`) inside `AXOutline`,
            // which the window scan skips.
            var ancestor = copyParentElement(anchor)
            for _ in 0..<6 {
                guard let current = ancestor else { break }
                if readRole(current) == kAXOutlineRole {
                    collectUnique(
                        copyChildren(current).filter { readRole($0) == "AXMenu" }, into: &found)
                    break
                }
                collectUnique(
                    copyChildren(current).filter { readRole($0) == "AXMenu" }, into: &found)
                if !found.isEmpty { return found }
                ancestor = copyParentElement(current)
            }
            if !found.isEmpty { return found }
        } else if let outline = findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole })
        {
            collectUnique(
                copyChildren(outline).filter { readRole($0) == "AXMenu" }, into: &found)
            for row in visibleRowElements(of: outline, fallbackRowLimit: 40) {
                collectUnique(
                    findAllElements(
                        in: row, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true,
                        skipRoles: skipInAnchor
                    ) { $0.role == "AXMenu" }, into: &found)
            }
        }
        collectUnique(
            findAllElements(
                in: window, maxDepth: 12, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: skipInAnchor.union([kAXOutlineRole])
            ) { $0.role == "AXMenu" }, into: &found)
        let secondaryWindowSkipRoles: Set<String> = [
            kAXOutlineRole, "AXScrollArea", "AXWebArea", "AXMenuBar", "AXScrollBar",
        ]
        for child in copyChildren(appEl) {
            let role = readRole(child)
            if Self.menuBarRoles.contains(role) { continue }
            if role == "AXMenu" {
                appendUniqueElement(child, to: &found)
            } else if role == "AXWindow" && !CFEqual(child, window) {
                collectUnique(
                    findAllElements(
                        in: child, maxDepth: 3, outlineRowLimit: 1, skipMessageListRows: true,
                        skipRoles: secondaryWindowSkipRoles
                    ) { $0.role == "AXMenu" }, into: &found)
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
                    let val = (node.value ?? "").trimmed
                    guard val.hasPrefix("/") || val.hasPrefix("~") else { return true }
                    results.append((el, node))
                    return false
                }
                let label = (node.primaryLabel ?? "").trimmed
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
            window, depth: 0, maxDepth: 11, outlineRowLimit: 1, skipMessageListRows: true,
            skipRoles: skip
        ) { el, node in
            guard node.role == "AXPopover" else { return true }
            if node.identifier == GeminiSelectors.mentionPopoverIdentifier {
                exact = el
                return false
            }
            if fallback == nil, !(node.identifier ?? "").lowercased().contains("model") {
                fallback = el
            }
            return true
        }
        return exact ?? fallback
    }

    private static let nonInteractiveModalLayoutRoles: Set<String> = [
        "AXWindow", "AXDialog", "AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXUnknown",
    ]

    public static func isSubstantiveModalContainer(node: AXNode, isAXModal: Bool) -> Bool {
        if node.role == "AXSheet" || isAXModal { return true }
        return node.firstDescendant { descendant in
            if !descendant.textCandidates.isEmpty { return true }
            return !descendant.role.isEmpty
                && !nonInteractiveModalLayoutRoles.contains(descendant.role)
        } != nil
    }

    private func isSubstantiveModalElement(_ candidate: AXUIElement, shallow: AXNode) -> Bool {
        if shallow.role == "AXSheet" { return true }
        let modalAttr: AnyObject? = copyAttr(candidate, kAXModalAttribute)
        if boolValue(modalAttr) == true { return true }
        setMessagingTimeout(candidate, seconds: 0.8)
        let snap = snapshotNodeSync(candidate, maxDepth: 6)
        return Self.isSubstantiveModalContainer(node: snap, isAXModal: false)
    }

    public func findOpenModalContainers(appEl: AXUIElement, window: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        let isModal: (AXNode) -> Bool = {
            $0.role == "AXSheet" || $0.role == "AXDialog" || $0.subrole == "AXDialog"
                || $0.subrole == "AXSystemDialog"
        }
        collectUnique(
            copyChildren(window).filter {
                let shallow = readShallowNode($0)
                return isModal(shallow) && isSubstantiveModalElement($0, shallow: shallow)
            }, into: &found)
        collectUnique(
            copyChildren(appEl).filter {
                guard !CFEqual($0, window) else { return false }
                let shallow = readShallowNode($0)
                return isModal(shallow) && isSubstantiveModalElement($0, shallow: shallow)
            }, into: &found)
        if !found.isEmpty { return found }
        let skipRoles = Self.menuBarRoles.union([kAXOutlineRole, "AXScrollBar", "AXScrollArea"])
        collectUnique(
            findAllElements(
                in: window, maxDepth: 3, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: skipRoles,
                matching: isModal
            ).filter { isSubstantiveModalElement($0, shallow: readShallowNode($0)) }, into: &found)
        return found
    }

    @discardableResult
    public func cancelOpenMenus(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil
    ) -> Bool {
        findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).reduce(false) { acc, menu in
            setMessagingTimeout(menu, seconds: 0.8)
            return (cancel(menu) == .success) || acc
        }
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
            let keyDown = CGEvent(
                keyboardEventSource: privateSource, virtualKey: keyCode, keyDown: true),
            let keyUp = CGEvent(
                keyboardEventSource: privateSource, virtualKey: keyCode, keyDown: false)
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

    internal static func evaluateShouldSendEscapeAfterCancel(
        initialOpenMenuCount: Int, cancelOpenMenus: () -> Bool,
        remainingOpenMenuCount: () -> Int, allowEscapeFallback: Bool
    ) -> Bool {
        guard initialOpenMenuCount > 0 else { return false }
        let cancelled = cancelOpenMenus()
        return !cancelled && allowEscapeFallback && remainingOpenMenuCount() > 0
    }

    internal static func evaluateShouldSendEscapeAfterCancelAsync(
        initialOpenMenuCount: Int,
        cancelOpenMenus: () -> Bool,
        remainingOpenMenuCount: () -> Int,
        allowEscapeFallback: Bool,
        pollIntervalsNanoseconds: [UInt64] = [15_000_000, 15_000_000, 15_000_000, 15_000_000],
        sleepFn: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> Bool {
        guard initialOpenMenuCount > 0 else { return false }
        _ = cancelOpenMenus()
        guard allowEscapeFallback, remainingOpenMenuCount() > 0 else { return false }
        for stepNs in pollIntervalsNanoseconds {
            if stepNs > 0 { await sleepFn(stepNs) }
            if remainingOpenMenuCount() == 0 { return false }
        }
        return remainingOpenMenuCount() > 0
    }

    public func dismissMenuSafely(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil, pid: pid_t,
        allowEscapeFallback: Bool = true
    ) {
        let initialCount = findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).count
        let shouldEscape = Self.evaluateShouldSendEscapeAfterCancel(
            initialOpenMenuCount: initialCount,
            cancelOpenMenus: { cancelOpenMenus(appEl: appEl, window: window, anchor: anchor) },
            remainingOpenMenuCount: {
                findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).count
            },
            allowEscapeFallback: allowEscapeFallback)
        if shouldEscape { postEscapeToPid(pid) }
    }

    public func dismissMenuSafelyAsync(
        appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement? = nil, pid: pid_t,
        allowEscapeFallback: Bool = true
    ) async {
        let initialCount = findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).count
        let shouldEscape = await Self.evaluateShouldSendEscapeAfterCancelAsync(
            initialOpenMenuCount: initialCount,
            cancelOpenMenus: { cancelOpenMenus(appEl: appEl, window: window, anchor: anchor) },
            remainingOpenMenuCount: {
                findOpenPopupMenus(appEl: appEl, window: window, anchor: anchor).count
            },
            allowEscapeFallback: allowEscapeFallback)
        if shouldEscape { await postEscapeToPidAsync(pid) }
    }

    @discardableResult
    public func setFocused(_ element: AXUIElement) -> AXError {
        setAttribute(element, kAXFocusedAttribute, kCFBooleanTrue)
    }

    private func writeTextAttribute(
        _ attribute: String, label: String, text: String, on element: AXUIElement
    ) throws -> AXWriteDisposition {
        let err = setAttribute(element, attribute, text as CFString)
        if err == .success { return .ok }
        if err == .cannotComplete { return .deliveredUnverified(err) }
        throw DriverError.submissionFailed(
            "Failed to \(label) on Gemini input field (AXError \(err.rawValue)).")
    }

    public func setValue(_ text: String, on element: AXUIElement) throws -> AXWriteDisposition {
        try writeTextAttribute(kAXValueAttribute, label: "set AXValue", text: text, on: element)
    }

    @discardableResult
    public func collapseSelectionToEnd(on element: AXUIElement) -> Bool {
        let charCount =
            (copyAttr(element, kAXNumberOfCharactersAttribute) as NSNumber?).map {
                max(0, $0.intValue)
            }
            ?? (readShallowNode(element).value?.utf16.count ?? 0)
        var range = CFRange(location: charCount, length: 0)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return false }
        return setAttribute(element, kAXSelectedTextRangeAttribute, axRange) == .success
    }

    public func insertSelectedText(
        _ text: String, on element: AXUIElement
    ) throws -> AXWriteDisposition {
        try writeTextAttribute(
            kAXSelectedTextAttribute, label: "insert AXSelectedText", text: text, on: element)
    }
}
