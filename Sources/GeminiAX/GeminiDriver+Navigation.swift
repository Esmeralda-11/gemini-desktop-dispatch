@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    // MARK: - Sidebar Selection & Live Element Finders

    internal func hasSidebarOutline(in window: AXUIElement) -> Bool {
        findSidebarOutlineElement(in: window, rowLimit: 1) != nil
    }

    @discardableResult
    internal func ensureSidebarExpandedIfNeeded(in window: AXUIElement) async throws -> Bool {
        if hasSidebarOutline(in: window) { return true }
        guard let toggle = findFirst(in: window, maxDepth: 7, matching: {
                $0.role == "AXButton"
                    && ($0.identifier == "sidebar_toggle"
                        || ["toggle sidebar", "open/close sidebar", "打开/关闭边栏"].contains(
                            Self.normalizedLabel($0)))
            })
        else { return false }
        _ = ax.press(toggle)
        _ = try await Self.awaitCondition(timeout: 0.72, pollNanoseconds: 60_000_000, evaluateFirst: false) {
            hasSidebarOutline(in: window) ? true : nil
        }
        return hasSidebarOutline(in: window)
    }

    internal func readSidebarConversations(
        in window: AXUIElement, rowLimit: Int = newChatSidebarRowLimit
    ) -> [SidebarConversation] {
        guard let outline = findSidebarOutlineElement(in: window, rowLimit: rowLimit),
            let outlineSnap = buildSyncOutlineSnapshot(outline, rowLimit: rowLimit)
        else { return [] }
        return GeminiSelectors.extractSidebarConversations(from: outlineSnap)
    }

    internal static func mergeSidebarRowSelection(
        inOutlineSelectedRows: Bool, rowSelected: Bool?, cellSelectedStates: [Bool?], buttonSelected: Bool?
    ) -> Bool {
        inOutlineSelectedRows || (rowSelected == true)
            || cellSelectedStates.contains(where: { $0 == true }) || (buttonSelected == true)
    }

    internal func buildSyncOutlineSnapshot(_ outline: AXUIElement, rowLimit: Int) -> AXNode? {
        func makeRow(_ shallow: AXNode, selected: Bool) -> AXNode {
            var btn = shallow
            if selected && btn.selected != true { btn.selected = true }
            return AXNode(role: "AXRow", selected: selected, children: [btn])
        }
        var selectedIds: Set<String> = []
        var selectedFallbacks: [String: AXNode] = [:]
        for selRow in ax.copyElementArrayAttribute(outline, attribute: kAXSelectedRowsAttribute) {
            guard let matched = extractSidebarRowConversationButton(selRow) else { continue }
            selectedIds.insert(matched.id)
            selectedFallbacks[matched.id] = makeRow(matched.shallow, selected: true)
        }
        let limit = max(1, rowLimit)
        let rawRows = ax.copyElementArrayAttribute(outline, attribute: kAXRowsAttribute)
        let rows = !rawRows.isEmpty ? Array(rawRows.prefix(limit)) : ax.findAllElements(
            in: outline, maxDepth: 2, outlineRowLimit: limit, skipMessageListRows: false
        ) { $0.role == "AXRow" }
        var seenIds: Set<String> = []
        var builtRows: [AXNode] = rows.prefix(limit).compactMap { rowEl in
            guard let matched = extractSidebarRowConversationButton(rowEl), seenIds.insert(matched.id).inserted
            else { return nil }
            let selected = isSidebarRowSelected(
                rowEl, inOutlineSelectedRows: selectedIds.contains(matched.id),
                buttonSelected: matched.shallow.selected)
            return makeRow(matched.shallow, selected: selected)
        }
        if builtRows.isEmpty {
            builtRows = scanFallbackConversationButtons(in: outline, rowLimit: limit, seen: &seenIds).map {
                makeRow($0.shallow, selected: selectedIds.contains($0.id) || ($0.shallow.selected == true))
            }
        }
        for selId in selectedIds where seenIds.insert(selId).inserted {
            if let extra = selectedFallbacks[selId] { builtRows.append(extra) }
        }
        return builtRows.isEmpty ? nil : AXNode(role: kAXOutlineRole, children: builtRows)
    }

    internal static func verifyAndSelectSidebarConversation(
        convID: String, maxVerifyPolls: Int = 6, pollIntervalNanoseconds: UInt64 = 75_000_000,
        readConversations: @Sendable () async -> [SidebarConversation],
        isRightPanePersistent: @Sendable () async -> Bool = { true },
        verifyZeroSelectionRightPaneFingerprint: @Sendable () async -> Bool = { false },
        expandSidebar: @Sendable () async throws -> Void,
        pressTargetButton: @Sendable () async -> Bool
    ) async throws {
        guard !convID.isEmpty, !convID.hasPrefix("pending-") else {
            throw DriverError.transientWindowLost(
                "Cannot verify sidebar selection for unconfirmed conversation ID '\(convID)'.")
        }
        func isTargetSelected(_ conversations: [SidebarConversation]) async -> Bool {
            conversations.contains(where: { $0.id == convID && $0.selected })
                ? await isRightPanePersistent() : false
        }
        var conversations = await readConversations()
        if conversations.isEmpty {
            try await expandSidebar()
            conversations = await readConversations()
        }
        if await isTargetSelected(conversations) { return }
        var pressed = await pressTargetButton()
        if !pressed {
            try await expandSidebar()
            pressed = await pressTargetButton()
        }
        guard pressed else {
            throw DriverError.conversationNotFound("Conversation '\(convID)' not found in Gemini.app sidebar.")
        }
        let polls = max(1, maxVerifyPolls)
        var latestConversations = conversations
        for idx in 0..<polls {
            try Task.checkCancellation()
            if pollIntervalNanoseconds > 0 { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) }
            latestConversations = await readConversations()
            if await isTargetSelected(latestConversations) { return }
            if idx == polls / 2 { _ = await pressTargetButton() }
        }
        if !latestConversations.isEmpty,
            latestConversations.contains(where: { $0.id == convID }),
            latestConversations.allSatisfy({ !$0.selected }),
            await isRightPanePersistent(), await verifyZeroSelectionRightPaneFingerprint()
        {
            return
        }
        throw DriverError.transientWindowLost(
            "Target conversation '\(convID)' could not be confirmed selected in Gemini.app sidebar "
                + "(refusing cross-conversation DOM read).")
    }

    internal func isRightPaneShowingUserTemporaryChat(
        in window: AXUIElement, selectedSidebarConversationId: String? = nil
    ) -> Bool {
        if findActiveExitTempChatButton(in: window) != nil { return true }
        let selectedId = selectedSidebarConversationId
            ?? readSelectedSidebarConversationId(in: window, visibleOnly: true)
        if let sel = selectedId?.trimmed, sel.hasPrefix("c_") { return false }
        let rightPane = rightPane(in: window)
        let skipMsgRoles = Self.nonControlRoles.union(["AXRow", "AXTable"])
        if findFirst(
            in: rightPane, maxDepth: 10, skipRoles: skipMsgRoles,
            matching: GeminiSelectors.isTemporaryChatComposerNode) != nil
        {
            return true
        }
        guard !hasActiveMessageRows(in: rightPane, window: window) else { return false }
        return findFirst(
            in: rightPane, maxDepth: 10, skipRoles: skipMsgRoles,
            matching: GeminiSelectors.isTemporaryChatBannerNode) != nil
    }

    private func matchesLiveRightPaneFingerprint(for convID: String, in window: AXUIElement) async -> Bool {
        guard let meta = await state.meta(for: convID) else { return false }
        let cleanNonce = StatusBeacon.normalizeNonce(meta.runNonce)
        let cleanPrefix = (meta.promptPrefix ?? "").trimmed
        guard !cleanNonce.isEmpty || cleanPrefix.count >= 24 else { return false }
        let rightPane = rightPane(in: window)
        let outerSnap = (try? await snap(rightPane, maxDepth: 8))
            ?? ax.readShallowNode(rightPane)
        let trailingSnap = try? await snapshotLatestMessageWindow(
            in: messageRootElement(in: rightPane), window: window, trailingCount: 8, maxDepth: 16)
        let combined = trailingSnap.map {
            AXNode(role: outerSnap.role, children: (outerSnap.children ?? []) + [$0])
        } ?? outerSnap
        return GeminiSelectors.matchesRightPaneConversationFingerprint(
            in: combined, runNonce: meta.runNonce, promptPrefix: meta.promptPrefix, promptTail: meta.promptTail)
    }

    internal func ensureConversationSelected(_ convID: String, in window: AXUIElement, pid: pid_t) async throws {
        try await Self.verifyAndSelectSidebarConversation(
            convID: convID,
            readConversations: { self.readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit) },
            isRightPanePersistent: { !self.isRightPaneShowingUserTemporaryChat(in: window) },
            verifyZeroSelectionRightPaneFingerprint: {
                await self.matchesLiveRightPaneFingerprint(for: convID, in: window)
            },
            expandSidebar: { _ = try await self.ensureSidebarExpandedIfNeeded(in: window) },
            pressTargetButton: {
                func scrollAndPress(_ el: AXUIElement) -> AXError {
                    self.ax.setMessagingTimeout(el, seconds: 1.0)
                    _ = self.ax.scrollToVisible(el)
                    return self.ax.press(el)
                }
                var btn = self.findSidebarConversationButton(convID, in: window)
                if btn == nil, self.resetSidebarScrollIfDisplaced(in: window, threshold: 0.02) {
                    await sleepMs(40)
                    btn = self.findSidebarConversationButton(convID, in: window)
                }
                guard let targetBtn = btn else { return false }
                var err = scrollAndPress(targetBtn)
                if err == .invalidUIElement,
                    let refreshedBtn = self.findSidebarConversationButton(convID, in: window)
                { err = scrollAndPress(refreshedBtn) }
                guard AXClient.isActionPotentiallyDelivered(err) else { return false }
                _ = await TurnObserver.waitForChange(pid: pid, element: window, timeout: 0.20)
                return true
            })
    }

    internal func buttonLabel(_ element: AXUIElement) -> String {
        ax.readShallowNode(element).primaryLabel ?? ""
    }

    internal func findNewChatLiveButton(in window: AXUIElement) -> AXUIElement? {
        Self.firstResolvedCandidate(
            in: [GeminiSelectors.isPrimaryNewChatNode, GeminiSelectors.isFallbackNewChatHelpNode]
        ) { pred in
            findFirst(in: window, maxDepth: 8, skipRoles: Self.nonControlRoles, matching: pred)
        }
    }

    internal func findActiveExitTempChatButton(in window: AXUIElement) -> AXUIElement? {
        findFirst(in: window, maxDepth: 7, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isActiveExitTempChatButton($0) })
    }

    internal func findModeLiveButton(_ mode: GeminiMode, in window: AXUIElement) -> AXUIElement? {
        Self.firstResolvedCandidate(in: [ax.findRightPaneElement(in: window), window].compactMap { $0 }) { root in
            findFirst(in: root, maxDepth: 10, skipRoles: Self.nonControlRoles,
                matching: { GeminiSelectors.isModeButton($0, mode: mode) })
        }
    }

    internal func findModelSelectorLiveButton(in splitGroup: AXUIElement) -> AXUIElement? {
        findFirst(in: splitGroup, maxDepth: 5, matching: { $0.identifier == "tab_stop_model_selector" })
            ?? findFirst(in: splitGroup, maxDepth: 5) {
                ($0.role == "AXButton" || $0.role == "AXMenuButton")
                    && GeminiSelectors.modelKeywords.contains(where: ($0.primaryLabel ?? "").lowercased().contains)
            }
    }

    internal static let composerToolbarSkipRoles: Set<String> = nonControlRoles.union(["AXRow", "AXTable"])
    internal static let composerSearchMaxDepth = 14

    private static let sendButtonNormalizedLabels: Set<String> = [
        "send", "submit", "send message", "send prompt",
        "提交", "发送", "发送消息",
    ]

    private static let micButtonNormalizedLabels: Set<String> = [
        "microphone", "use microphone", "voice input", "dictate",
        "麦克风", "使用麦克风", "语音输入",
    ]

    private static func nodeContainsObjectReplacement(_ node: AXNode) -> Bool {
        [node.title, node.description, node.value, node.help].compactMap { $0 }
            .contains { $0.contains("\u{FFFC}") }
    }

    private static func normalizedToolbarButtonCandidates(_ node: AXNode) -> [String] {
        let rawCandidates = node.textCandidates + [node.help].compactMap { $0?.trimmed }.filter { !$0.isEmpty }
        return rawCandidates.map(GeminiSelectors.normalizeControlLabel)
    }

    private static func hasDisqualifiedToolbarButtonIdentifier(
        _ ident: String, extraDisqualifiedPrefixes: [String]
    ) -> Bool {
        ident.hasPrefix("sidebar.")
            || ident.hasPrefix("copy-button")
            || ident.hasPrefix("code-widget")
            || ident.hasPrefix("tab_stop_model_selector")
            || ident.hasPrefix("chat-input-mode")
            || extraDisqualifiedPrefixes.contains(where: { ident.hasPrefix($0) })
    }

    internal static func isComposerInputCandidateNode(_ node: AXNode) -> Bool {
        guard node.role == "AXTextArea" || node.role == "AXTextField" else { return false }
        return !(node.identifier?.hasPrefix("code-widget") ?? false)
    }

    internal static func isPreferredComposerInputNode(_ node: AXNode) -> Bool {
        guard isComposerInputCandidateNode(node) else { return false }
        if GeminiSelectors.isImageGenComposerInput(node) { return true }
        let labels = [node.description, node.title, node.help, node.value].compactMap { $0?.lowercased() }
        return labels.contains { text in
            GeminiSelectors.composerPreferredNames.contains { text.contains($0) }
        }
    }

    internal static func selectPreferredComposerCandidate<Element>(
        _ candidates: [(element: Element, node: AXNode)]
    ) -> Element? {
        let eligible = candidates.filter { isComposerInputCandidateNode($0.node) }
        if let preferred = eligible.first(where: { isPreferredComposerInputNode($0.node) }) {
            return preferred.element
        }
        if let lastTextArea = eligible.last(where: { $0.node.role == "AXTextArea" }) {
            return lastTextArea.element
        }
        return eligible.last?.element
    }

    internal static func isSendButtonNode(_ node: AXNode) -> Bool {
        if let ident = node.identifier {
            if hasDisqualifiedToolbarButtonIdentifier(
                ident, extraDisqualifiedPrefixes: ["stop_button", "mic_button"])
            {
                return false
            }
            if ident == "send_button" || ident.hasPrefix("send_button-") {
                return true
            }
        }
        guard node.role == "AXButton",
            !nodeContainsObjectReplacement(node),
            !GeminiSelectors.isCodeWidgetButton(node)
        else { return false }
        return normalizedToolbarButtonCandidates(node).contains { sendButtonNormalizedLabels.contains($0) }
    }

    internal static func isMicButtonNode(_ node: AXNode) -> Bool {
        if let ident = node.identifier {
            if hasDisqualifiedToolbarButtonIdentifier(
                ident, extraDisqualifiedPrefixes: ["stop_button", "send_button"])
            {
                return false
            }
            if ident == "mic_button" || ident.hasPrefix("mic_button-") {
                return true
            }
        }
        guard node.role == "AXButton",
            !nodeContainsObjectReplacement(node),
            !GeminiSelectors.isCodeWidgetButton(node)
        else { return false }
        return normalizedToolbarButtonCandidates(node).contains { micButtonNormalizedLabels.contains($0) }
    }

    internal static func isStopButtonNode(_ node: AXNode) -> Bool {
        if let ident = node.identifier {
            if hasDisqualifiedToolbarButtonIdentifier(
                ident, extraDisqualifiedPrefixes: ["send_button", "mic_button"])
            {
                return false
            }
            if ident == "stop_button" || ident.hasPrefix("stop_button-") {
                return node.enabled != false
            }
        }
        guard !nodeContainsObjectReplacement(node), !GeminiSelectors.isCodeWidgetButton(node) else {
            return false
        }
        return GeminiSelectors.isStopGeneratingButton(node)
    }

    internal static func resolveComposerToolbarControl<Container, Output>(
        in rightPane: Container,
        maxParentHops: Int = 4,
        containerMaxDepth: Int = 5,
        fallbackMaxDepth: Int = 8,
        locateComposer: (Container) -> Container?,
        parentOf: (Container) -> Container?,
        isSameContainer: (Container, Container) -> Bool,
        searchInContainer: (Container, Int) -> Output?
    ) -> Output? {
        if let composer = locateComposer(rightPane) {
            var current = parentOf(composer)
            for _ in 0..<max(0, maxParentHops) {
                guard let container = current, !isSameContainer(container, rightPane) else { break }
                if let hit = searchInContainer(container, containerMaxDepth) {
                    return hit
                }
                current = parentOf(container)
            }
        }
        return searchInContainer(rightPane, fallbackMaxDepth)
    }

    private final class IndexedAXNodeBox {
        let node: AXNode
        weak var parent: IndexedAXNodeBox?
        var children: [IndexedAXNodeBox] = []

        init(node: AXNode, parent: IndexedAXNodeBox? = nil) {
            self.node = node
            self.parent = parent
            self.children = (node.children ?? []).map { IndexedAXNodeBox(node: $0, parent: self) }
        }
    }

    private static func findAllIndexedNodes(
        in root: IndexedAXNodeBox,
        maxDepth: Int,
        skipRoles: Set<String>,
        matching predicate: (AXNode) -> Bool
    ) -> [IndexedAXNodeBox] {
        var matches: [IndexedAXNodeBox] = []
        func walk(_ box: IndexedAXNodeBox, depth: Int) {
            guard !skipRoles.contains(box.node.role) else { return }
            if predicate(box.node) { matches.append(box) }
            guard depth < maxDepth else { return }
            for child in box.children {
                walk(child, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return matches
    }

    private static func findFirstIndexedNode(
        in root: IndexedAXNodeBox,
        maxDepth: Int,
        skipRoles: Set<String>,
        matching predicate: (AXNode) -> Bool
    ) -> IndexedAXNodeBox? {
        func walk(_ box: IndexedAXNodeBox, depth: Int) -> IndexedAXNodeBox? {
            guard !skipRoles.contains(box.node.role) else { return nil }
            if predicate(box.node) { return box }
            guard depth < maxDepth else { return nil }
            for child in box.children {
                if let hit = walk(child, depth: depth + 1) { return hit }
            }
            return nil
        }
        return walk(root, depth: 0)
    }

    internal static func findComposerToolbarButtonNode(
        in rightPane: AXNode,
        maxParentHops: Int = 4,
        containerMaxDepth: Int = 5,
        fallbackMaxDepth: Int = 8,
        matching predicate: (AXNode) -> Bool
    ) -> AXNode? {
        let rootBox = IndexedAXNodeBox(node: rightPane)
        return resolveComposerToolbarControl(
            in: rootBox,
            maxParentHops: maxParentHops,
            containerMaxDepth: containerMaxDepth,
            fallbackMaxDepth: fallbackMaxDepth,
            locateComposer: { paneBox in
                let candidates = findAllIndexedNodes(
                    in: paneBox, maxDepth: composerSearchMaxDepth, skipRoles: composerToolbarSkipRoles,
                    matching: isComposerInputCandidateNode
                ).map { (element: $0, node: $0.node) }
                return selectPreferredComposerCandidate(candidates)
            },
            parentOf: { $0.parent },
            isSameContainer: { $0 === $1 },
            searchInContainer: { containerBox, maxDepth in
                findFirstIndexedNode(
                    in: containerBox, maxDepth: maxDepth, skipRoles: composerToolbarSkipRoles,
                    matching: predicate
                )?.node
            }
        )
    }

    internal static func findSendButtonNode(in rightPane: AXNode) -> AXNode? {
        findComposerToolbarButtonNode(in: rightPane, matching: isSendButtonNode)
    }

    internal func findComposerToolbarLiveButton(
        in rightPane: AXUIElement, matching predicate: (AXNode) -> Bool
    ) -> AXUIElement? {
        Self.resolveComposerToolbarControl(
            in: rightPane,
            locateComposer: { self.findComposerLiveElement(in: $0) },
            parentOf: { self.ax.parentElement(of: $0) },
            isSameContainer: { CFEqual($0, $1) },
            searchInContainer: { container, maxDepth in
                self.findFirst(
                    in: container, maxDepth: maxDepth, skipRoles: Self.composerToolbarSkipRoles,
                    matching: predicate)
            }
        )
    }

    internal func findComposerLiveElement(in root: AXUIElement) -> AXUIElement? {
        let elements = findAll(
            in: root, maxDepth: Self.composerSearchMaxDepth, skipRoles: Self.composerToolbarSkipRoles,
            matching: Self.isComposerInputCandidateNode
        )
        guard !elements.isEmpty else { return nil }
        let candidates = elements.map { (element: $0, node: ax.readShallowNode($0)) }
        return Self.selectPreferredComposerCandidate(candidates)
    }

    internal func findSendLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        findComposerToolbarLiveButton(in: rightPane, matching: Self.isSendButtonNode)
    }

    internal func findMicLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        findComposerToolbarLiveButton(in: rightPane, matching: Self.isMicButtonNode)
    }

    internal func findComposerStopLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        findComposerToolbarLiveButton(in: rightPane, matching: Self.isStopButtonNode)
            ?? findStopGeneratingButton(in: rightPane)
    }
}
