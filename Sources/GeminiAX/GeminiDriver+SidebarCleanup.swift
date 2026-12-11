@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    internal func findSidebarConversationButton(
        _ convId: String, in window: AXUIElement, rowLimit: Int = GeminiDriver.sidebarOutlineRowLimit
    ) -> AXUIElement? {
        let ident = "sidebar.conversation.\(convId)"
        let limit = max(Self.sidebarOutlineRowLimit, rowLimit)
        if let outline = findSidebarOutlineElement(in: window) {
            return ax.findFirstElement(
                in: outline, maxDepth: 5, outlineRowLimit: limit, skipMessageListRows: true,
                matching: { $0.role == "AXButton" && $0.identifier == ident })
        }
        return ax.findFirstElement(
            in: window, maxDepth: 8, outlineRowLimit: limit, skipMessageListRows: true,
            matching: { $0.role == "AXButton" && $0.identifier == ident })
    }

    internal func withBackgroundSidebarWindow<T>(op: String, _ action: (AXUIElement, pid_t) async -> T?) async -> T? {
        guard !Task.isCancelled, ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            !windowPositioner.isGeminiFrontmost()
        else { return nil }
        let startGen = automationState.currentBackgroundPreemptGeneration()
        return await withAutomationCriticalSection(op: op, isBackgroundMaintenance: true) {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer {
                let userActivated =
                    Task.isCancelled
                    || automationState.currentBackgroundPreemptGeneration() != startGen
                    || (windowPositioner.isGeminiFrontmost()
                        && (Self.liveHIDIdleSecondsOrNil() ?? 0.0) < 3.0)
                if !userActivated {
                    FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
                }
            }
            let pid = running.processIdentifier
            guard !Task.isCancelled,
                let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false),
                await canPerformBackgroundSidebarCleanupLocked(in: window)
            else { return nil }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window)
            return await action(window, pid)
        }
    }

    public func readSidebarConversationDescription(_ conversationId: String) async -> String? {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
        else { return nil }
        if let btn = findSidebarConversationButton(clean, in: window) { return ax.readShallowNode(btn).primaryLabel }
        guard !hasSidebarOutline(in: window) else { return nil }
        return await withBackgroundSidebarWindow(op: "read_sidebar_desc_expand") { liveWin, _ in
            findSidebarConversationButton(clean, in: liveWin).flatMap { ax.readShallowNode($0).primaryLabel }
        }
    }

    public func listUnreadSidebarConversationIds() async -> [String] {
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            !windowPositioner.isGeminiFrontmost()
        else { return [] }
        return await withAutomationCriticalSection(op: "list_unread_sidebar") {
            let pid = running.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false),
                await canPerformBackgroundSidebarCleanupLocked(in: window)
            else { return [] }
            return readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
                .filter(\.ready)
                .map(\.id)
        }
    }

    /// Zero-switch sidebar scan returning ready conversation IDs and the currently selected ID.
    public func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running) else {
            return SidebarReadySnapshot()
        }
        return await withAutomationCriticalSection(op: "read_sidebar_ready_snapshot") {
            let pid = running.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false) else {
                return SidebarReadySnapshot()
            }
            let convs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            return SidebarReadySnapshot(
                readyIds: Set(convs.filter { $0.ready || $0.needsAttention }.map(\.id)),
                selectedId: convs.first(where: \.selected)?.id)
        }
    }

    /// Zero-switch sidebar scan returning conversation IDs whose unread/ready marker is set.
    public func listReadySidebarConversationIds() async -> Set<String> {
        await readSidebarReadySnapshot().readyIds
    }

    internal static let markAsReadMenuTitles: Set<String> = ["mark as read", "标记为已读", "標記為已讀"]
    internal static let deleteConversationMenuTitles: Set<String> = [
        "delete", "delete chat", "delete conversation", "删除", "删除对话", "刪除", "刪除對話",
    ]

    internal func withSidebarContextMenuAction(
        convId: String,
        op: String,
        menuTitles: Set<String>,
        shouldAbort: (@Sendable () async -> Bool)? = nil,
        afterPress: (_ appEl: AXUIElement, _ window: AXUIElement, _ btn: AXUIElement, _ pid: pid_t) async -> Bool
    ) async -> Bool {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-") else { return false }
        if await shouldAbortSidebarCleanup(shouldAbort) { return false }
        return await withBackgroundSidebarWindow(op: op) { window, pid in
            if await shouldAbortSidebarCleanup(shouldAbort) { return false }
            let appEl = ax.appElement(for: pid)
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            guard !(await shouldAbortSidebarCleanup(shouldAbort)),
                let btn = findSidebarConversationButton(clean, in: window)
            else { return false }
            let menuToken = ax.showMenuAsync(btn, timeout: 1.0)
            let menuItem = try? await Self.awaitCondition(
                timeout: 0.85, pollNanoseconds: 35_000_000, evaluateFirst: false
            ) { () -> AXUIElement? in
                if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                return ax.findPopupMenuItems(
                    in: ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn), requirePathValue: false
                ).first {
                    menuTitles.contains(
                        GeminiSelectors.stripShortcutSuffix($0.node.primaryLabel ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased())
                }?.element
            }
            if await shouldAbortSidebarCleanup(shouldAbort) {
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return false
            }
            if let menuItem { ax.setMessagingTimeout(menuItem, seconds: 1.0) }
            guard let menuItem, Self.isPressAccepted(ax.press(menuItem)) else {
                if !menuToken.isFinished, !(await shouldAbortSidebarCleanup(shouldAbort)) {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return false
            }
            return await afterPress(appEl, window, btn, pid)
        } ?? false
    }

    public func markSidebarConversationAsRead(_ conversationId: String) async -> Bool {
        await markSidebarConversationAsRead(conversationId, shouldAbort: nil)
    }

    public func markSidebarConversationAsRead(
        _ conversationId: String, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        await withSidebarContextMenuAction(
            convId: conversationId, op: "mark_sidebar_read", menuTitles: Self.markAsReadMenuTitles,
            shouldAbort: shouldAbort
        ) { appEl, window, btn, pid in
            _ = try? await Self.awaitCondition(
                timeout: 0.25, pollNanoseconds: 35_000_000, evaluateFirst: false
            ) { () -> Bool? in
                ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn).isEmpty ? true : nil
            }
            if !ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn).isEmpty {
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: false, allowEscapeFallback: !windowPositioner.isGeminiFrontmost())
            }
            return true
        }
    }

    internal func findSidebarOutlineElement(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole })
    }

    public func deleteManagedConversation(_ conversationId: String) async -> Bool {
        await deleteManagedConversationDetailed(conversationId, shouldAbort: nil) == .deleted
    }

    public func deleteManagedConversationDetailed(_ conversationId: String) async -> SidebarDeletionOutcome {
        await deleteManagedConversationDetailed(conversationId, shouldAbort: nil)
    }

    public func deleteManagedConversationDetailed(
        _ conversationId: String, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarDeletionOutcome {
        await deleteManagedConversationDetailed(
            conversationId, rowLimit: Self.sidebarOutlineRowLimit, shouldAbort: shouldAbort)
    }

    public func deleteManagedConversationDetailed(
        _ conversationId: String, rowLimit: Int?, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarDeletionOutcome {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SidebarGCPlanner.isManagedSidebarConversationId(clean) else { return .yieldedOrFailed }
        if await shouldAbortSidebarCleanup(shouldAbort) { return .yieldedOrFailed }
        let effectiveRowLimit = max(Self.sidebarOutlineRowLimit, min(rowLimit ?? Self.sidebarOutlineRowLimit, 300))
        return await withBackgroundSidebarWindow(op: "delete_managed_conv") { window, pid -> SidebarDeletionOutcome in
            if await shouldAbortSidebarCleanup(shouldAbort) { return .yieldedOrFailed }
            let appEl = ax.appElement(for: pid)
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            if await shouldAbortSidebarCleanup(shouldAbort) { return .yieldedOrFailed }
            guard let btn = findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) else {
                guard let outline = findSidebarOutlineElement(in: window) else { return .yieldedOrFailed }
                let totalRows = ax.copyElementArrayAttribute(outline, attribute: kAXRowsAttribute).count
                return totalRows <= effectiveRowLimit ? .absentFromFullSidebar : .notVisibleInSidebar
            }
            let menuToken = ax.showMenuAsync(btn, timeout: 1.0)
            let menuItem = try? await Self.awaitCondition(
                timeout: 0.85, pollNanoseconds: 35_000_000, evaluateFirst: false
            ) { () -> AXUIElement? in
                if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                return ax.findPopupMenuItems(
                    in: ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn), requirePathValue: false
                ).first {
                    Self.deleteConversationMenuTitles.contains(
                        GeminiSelectors.stripShortcutSuffix($0.node.primaryLabel ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased())
                }?.element
            }
            if await shouldAbortSidebarCleanup(shouldAbort) {
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return .yieldedOrFailed
            }
            if let menuItem { ax.setMessagingTimeout(menuItem, seconds: 1.0) }
            guard let menuItem, Self.isPressAccepted(ax.press(menuItem)) else {
                if !menuToken.isFinished, !(await shouldAbortSidebarCleanup(shouldAbort)) {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return .yieldedOrFailed
            }
            let confirmLabels: Set<String> = [
                "delete", "delete chat", "confirm", "删除", "删除对话", "确认删除",
            ]
            let outcome = try? await Self.awaitCondition(
                timeout: 2.8, pollNanoseconds: 60_000_000, evaluateFirst: false
            ) { () -> Bool? in
                if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                let modals = ax.findOpenModalContainers(appEl: appEl, window: window)
                for modal in modals {
                    if let confirmBtn = ax.findFirstElement(
                        in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                        matching: {
                            $0.role == "AXButton" && $0.enabled != false
                                && confirmLabels.contains(
                                    GeminiSelectors.stripShortcutSuffix($0.primaryLabel ?? "")
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                        .lowercased())
                        })
                    {
                        if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                        ax.setMessagingTimeout(confirmBtn, seconds: 1.0)
                        if Self.isPressAccepted(ax.press(confirmBtn)) { return true }
                    }
                }
                if modals.isEmpty && findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) == nil
                {
                    return true
                }
                return nil
            }
            if outcome == true {
                _ = try? await Self.awaitCondition(
                    timeout: 2.5, pollNanoseconds: 80_000_000, evaluateFirst: true
                ) { () -> Bool? in
                    if Task.isCancelled || windowPositioner.isGeminiFrontmost() { throw CancellationError() }
                    let modalsGone = ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty
                    let rowGone = findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) == nil
                    return (modalsGone && rowGone) ? true : nil
                }
                if ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty,
                    findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) == nil
                {
                    return .deleted
                }
            }
            for modal in ax.findOpenModalContainers(appEl: appEl, window: window) {
                ax.setMessagingTimeout(modal, seconds: 0.8)
                if ax.cancel(modal) != .success,
                    let cancelBtn = ax.findFirstElement(
                        in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                        matching: {
                            $0.role == "AXButton"
                                && ["cancel", "取消"].contains(
                                    ($0.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                )
                        })
                {
                    _ = ax.press(cancelBtn)
                }
            }
            let allowEsc = !windowPositioner.isGeminiFrontmost()
            ax.dismissMenuSafely(
                appEl: appEl, window: window, anchor: btn, pid: pid,
                alwaysSendEscapeFallback: allowEsc, allowEscapeFallback: allowEsc)
            return .yieldedOrFailed
        } ?? .yieldedOrFailed
    }

    // MARK: - Sidebar Selection & Live Element Finders

    internal func hasSidebarOutline(in window: AXUIElement) -> Bool {
        ax.findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole }) != nil
    }
    @discardableResult
    internal func ensureSidebarExpandedIfNeeded(in window: AXUIElement) async throws -> Bool {
        if hasSidebarOutline(in: window) { return true }
        guard
            let toggle = ax.findFirstElement(
                in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true,
                matching: {
                    $0.role == "AXButton"
                        && ($0.identifier == "sidebar_toggle"
                            || ["toggle sidebar", "open/close sidebar", "打开/关闭边栏"].contains(
                                GeminiSelectors.stripShortcutSuffix($0.primaryLabel ?? "").lowercased()))
                })
        else { return false }
        _ = ax.press(toggle)
        _ = try await Self.awaitCondition(timeout: 0.72, pollNanoseconds: 60_000_000, evaluateFirst: false) {
            () -> Bool? in hasSidebarOutline(in: window) ? true : nil
        }
        return hasSidebarOutline(in: window)
    }

    internal func readSidebarConversations(in window: AXUIElement, rowLimit: Int = newChatSidebarRowLimit)
        -> [SidebarConversation]
    {
        guard
            let outline = ax.findFirstElement(
                in: window, maxDepth: 6, outlineRowLimit: rowLimit, skipMessageListRows: true,
                matching: { $0.role == kAXOutlineRole }),
            let outlineSnap = buildSyncOutlineSnapshot(outline, rowLimit: rowLimit)
        else { return [] }
        return GeminiSelectors.extractSidebarConversations(from: outlineSnap)
    }

    internal static func mergeSidebarRowSelection(
        inOutlineSelectedRows: Bool, rowSelected: Bool?, cellSelectedStates: [Bool?], buttonSelected: Bool?
    ) -> Bool {
        inOutlineSelectedRows || (rowSelected == true) || cellSelectedStates.contains(where: { $0 == true })
            || (buttonSelected == true)
    }

    internal func buildSyncOutlineSnapshot(_ outline: AXUIElement, rowLimit: Int) -> AXNode? {
        let outlineSelectedRows = ax.copyElementArrayAttribute(outline, attribute: kAXSelectedRowsAttribute)
        let rows = ax.findAllElements(in: outline, maxDepth: 2, outlineRowLimit: rowLimit, skipMessageListRows: false) {
            $0.role == "AXRow"
        }
        if !rows.isEmpty {
            var rowNodes: [AXNode] = []
            for rowEl in rows.prefix(rowLimit) {
                let rowShallow = ax.readShallowNode(rowEl)
                let inOutlineSelected = outlineSelectedRows.contains { CFEqual($0, rowEl) }
                let cellSelectedStates = ax.findAllElements(
                    in: rowEl, maxDepth: 2, outlineRowLimit: 4, skipMessageListRows: true,
                    matching: { $0.role == "AXCell" }
                ).map { ax.readShallowNode($0).selected }
                if let btnEl = ax.findFirstElement(
                    in: rowEl, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true,
                    matching: { $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false) })
                {
                    var btnShallow = ax.readShallowNode(btnEl)
                    let combinedSelected = Self.mergeSidebarRowSelection(
                        inOutlineSelectedRows: inOutlineSelected, rowSelected: rowShallow.selected,
                        cellSelectedStates: cellSelectedStates, buttonSelected: btnShallow.selected)
                    if combinedSelected && btnShallow.selected != true { btnShallow.selected = true }
                    rowNodes.append(AXNode(role: "AXRow", selected: combinedSelected, children: [btnShallow]))
                }
            }
            if !rowNodes.isEmpty { return AXNode(role: kAXOutlineRole, children: rowNodes) }
        }
        let buttons = ax.findAllElements(in: outline, maxDepth: 5, outlineRowLimit: rowLimit, skipMessageListRows: true)
        {
            $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false)
        }
        return buttons.isEmpty
            ? nil
            : AXNode(
                role: kAXOutlineRole,
                children: buttons.map { btnEl in
                    let shallow = ax.readShallowNode(btnEl)
                    return AXNode(role: "AXRow", selected: shallow.selected, children: [shallow])
                })
    }

    internal static func verifyAndSelectSidebarConversation(
        convID: String, maxVerifyPolls: Int = 6, pollIntervalNanoseconds: UInt64 = 75_000_000,
        readConversations: @Sendable () async -> [SidebarConversation],
        isRightPanePersistent: @Sendable () async -> Bool = { true },
        expandSidebar: @Sendable () async throws -> Void,
        pressTargetButton: @Sendable () async -> Bool
    ) async throws {
        guard !convID.isEmpty, !convID.hasPrefix("pending-") else {
            throw DriverError.transientWindowLost(
                "Cannot verify sidebar selection for unconfirmed conversation ID '\(convID)'.")
        }

        func isTargetSelected(_ conversations: [SidebarConversation]) async -> Bool {
            guard conversations.contains(where: { $0.id == convID && $0.selected }) else { return false }
            return await isRightPanePersistent()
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
        for idx in 0..<polls {
            try Task.checkCancellation()
            if pollIntervalNanoseconds > 0 { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) }
            conversations = await readConversations()
            if await isTargetSelected(conversations) { return }
            if idx == polls / 2 { _ = await pressTargetButton() }
        }
        throw DriverError.transientWindowLost(
            "Target conversation '\(convID)' could not be confirmed selected in Gemini.app sidebar (refusing cross-conversation DOM read)."
        )
    }

    internal func isRightPaneShowingUserTemporaryChat(in window: AXUIElement) -> Bool {
        if findActiveExitTempChatButton(in: window) != nil { return true }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        return ax.findFirstElement(
            in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
            skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isTemporaryChatNode($0) }) != nil
    }

    internal func ensureConversationSelected(_ convID: String, in window: AXUIElement, pid: pid_t) async throws {
        try await Self.verifyAndSelectSidebarConversation(
            convID: convID,
            readConversations: {
                self.readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            },
            isRightPanePersistent: { !self.isRightPaneShowingUserTemporaryChat(in: window) },
            expandSidebar: { _ = try await self.ensureSidebarExpandedIfNeeded(in: window) },
            pressTargetButton: {
                guard let btn = self.findSidebarConversationButton(convID, in: window) else { return false }
                let err = self.ax.press(btn)
                if err == .success || err == .attributeUnsupported || err == .cannotComplete {
                    _ = await TurnObserver.waitForChange(pid: pid, element: window, timeout: 0.20)
                }
                return true
            }
        )
    }

    internal func buttonLabel(_ element: AXUIElement) -> String { ax.readShallowNode(element).primaryLabel ?? "" }

    internal func findNewChatLiveButton(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isPrimaryNewChatNode($0) })
            ?? ax.findFirstElement(
                in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
                matching: { GeminiSelectors.isFallbackNewChatHelpNode($0) })
    }

    internal func findActiveExitTempChatButton(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isActiveExitTempChatButton($0) })
    }

    internal func findModeLiveButton(_ mode: GeminiMode, in window: AXUIElement) -> AXUIElement? {
        if let rightPane = ax.findRightPaneElement(in: window),
            let inPane = ax.findFirstElement(
                in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isModeButton($0, mode: mode) })
        {
            return inPane
        }
        return ax.findFirstElement(
            in: window, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isModeButton($0, mode: mode) })
    }

    internal func findModelSelectorLiveButton(in splitGroup: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.identifier == "tab_stop_model_selector" })
            ?? ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) {
                ($0.role == "AXButton" || $0.role == "AXMenuButton")
                    && GeminiSelectors.modelKeywords.contains(where: ($0.primaryLabel ?? "").lowercased().contains)
            }
    }

    internal func findComposerToolbarLiveButton(
        in rightPane: AXUIElement, matching predicate: (AXNode) -> Bool
    ) -> AXUIElement? {
        if let composer = findComposerLiveElement(in: rightPane) {
            var current: AXUIElement? = ax.parentElement(of: composer)
            for _ in 0..<4 {
                guard let container = current, !CFEqual(container, rightPane) else { break }
                if let hit = ax.findFirstElement(
                    in: container, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true, matching: predicate)
                {
                    return hit
                }
                current = ax.parentElement(of: container)
            }
        }
        return ax.findFirstElement(
            in: rightPane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, matching: predicate)
    }

    internal func findComposerLiveElement(in root: AXUIElement) -> AXUIElement? {
        let candidates = ax.findAllElements(in: root, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXTextArea" || $0.role == "AXTextField"
        }
        return candidates.first(where: { el in
            let n = ax.readShallowNode(el)
            let label = (n.description ?? n.title ?? n.value ?? "").lowercased()
            return GeminiSelectors.composerPreferredNames.contains { label.contains($0) }
        }) ?? candidates.first
    }

    internal func findSendLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.identifier == "send_button"
                || ($0.role == "AXButton"
                    && ["send", "submit", "提交", "发送"].contains(
                        GeminiSelectors.normalizeControlLabel($0.primaryLabel ?? "")))
        }
    }
}
