@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    private static let sidebarConversationPrefix = "sidebar.conversation."

    internal static func firstResolvedCandidate<Source, Output>(
        in candidates: [Source], resolve: (Source) -> Output?
    ) -> Output? {
        for candidate in candidates { if let hit = resolve(candidate) { return hit } }
        return nil
    }

    internal struct SidebarPageSnapshot: Sendable, Equatable {
        let visibleIds: [String]
        let totalRowCount: Int
        let visibleRowCount: Int
        let scrollValue: Double?
        let hasVerticalScrollBar: Bool
        let usedNativeVisibleRows: Bool
        let draftDisposition: SidebarDraftDisposition
        let outlineFound: Bool

        init(
            visibleIds: [String], totalRowCount: Int, scrollValue: Double?,
            hasVerticalScrollBar: Bool, draftDisposition: SidebarDraftDisposition,
            usedNativeVisibleRows: Bool = true, visibleRowCount: Int? = nil,
            outlineFound: Bool = true
        ) {
            self.visibleIds = visibleIds
            self.totalRowCount = totalRowCount
            self.scrollValue = scrollValue
            self.hasVerticalScrollBar = hasVerticalScrollBar
            self.draftDisposition = draftDisposition
            self.usedNativeVisibleRows = usedNativeVisibleRows
            self.visibleRowCount = max(visibleIds.count, visibleRowCount ?? visibleIds.count)
            self.outlineFound = outlineFound
        }
    }

    private static func isSidebarConversationButtonNode(_ node: AXNode) -> Bool {
        node.role == "AXButton" && (node.identifier?.hasPrefix(sidebarConversationPrefix) ?? false)
    }

    private static func extractSidebarConversationId(from identifier: String?) -> String? {
        guard let ident = identifier, ident.hasPrefix(sidebarConversationPrefix) else { return nil }
        let cid = String(ident.dropFirst(sidebarConversationPrefix.count))
        return cid.isEmpty ? nil : cid
    }

    internal func extractSidebarRowConversationButton(
        _ rowEl: AXUIElement
    ) -> (id: String, element: AXUIElement, shallow: AXNode)? {
        var matched: (id: String, element: AXUIElement, shallow: AXNode)?
        ax.walkElements(
            rowEl, depth: 0, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true
        ) { el, node in
            guard Self.isSidebarConversationButtonNode(node),
                let cid = Self.extractSidebarConversationId(from: node.identifier)
            else { return true }
            matched = (cid, el, node)
            return false
        }
        return matched
    }

    internal func isSidebarRowSelected(
        _ rowEl: AXUIElement, inOutlineSelectedRows: Bool, buttonSelected: Bool?
    ) -> Bool {
        var rowSelected: Bool?
        var cellStates: [Bool?] = []
        ax.walkElements(
            rowEl, depth: 0, maxDepth: 2, outlineRowLimit: 4, skipMessageListRows: true
        ) { el, node in
            if CFEqual(el, rowEl) { rowSelected = node.selected }
            else if node.role == "AXCell" { cellStates.append(node.selected) }
            return true
        }
        return Self.mergeSidebarRowSelection(
            inOutlineSelectedRows: inOutlineSelectedRows, rowSelected: rowSelected,
            cellSelectedStates: cellStates, buttonSelected: buttonSelected)
    }

    internal func findSidebarOutlineElement(
        in window: AXUIElement, rowLimit: Int = GeminiDriver.sidebarOutlineRowLimit
    ) -> AXUIElement? {
        findFirst(in: window, maxDepth: 6, rows: rowLimit, matching: { $0.role == kAXOutlineRole })
    }

    internal static func normalizedLabel(_ node: AXNode) -> String {
        GeminiSelectors.cleanLowerLabel(node.primaryLabel ?? "")
    }

    internal func scanFallbackConversationButtons(
        in outline: AXUIElement, rowLimit: Int, seen: inout Set<String>
    ) -> [(id: String, element: AXUIElement, shallow: AXNode)] {
        var out: [(id: String, element: AXUIElement, shallow: AXNode)] = []
        ax.walkElements(
            outline, depth: 0, maxDepth: 5, outlineRowLimit: rowLimit, skipMessageListRows: true
        ) { el, node in
            guard Self.isSidebarConversationButtonNode(node),
                let cid = Self.extractSidebarConversationId(from: node.identifier),
                seen.insert(cid).inserted
            else { return true }
            out.append((cid, el, node))
            return true
        }
        return out
    }

    internal func visibleSidebarConversationButtonsWithMode(
        in outline: AXUIElement
    ) -> (buttons: [(id: String, button: AXUIElement)], usedNativeVisibleRows: Bool, visibleRowCount: Int) {
        let rowSnap = ax.visibleRowSnapshot(of: outline, fallbackRowLimit: Self.sidebarOutlineRowLimit)
        var seen: Set<String> = []
        let buttons: [(id: String, button: AXUIElement)]
        if rowSnap.rows.isEmpty {
            buttons = scanFallbackConversationButtons(
                in: outline, rowLimit: Self.sidebarOutlineRowLimit, seen: &seen
            ).map { ($0.id, $0.element) }
        } else {
            buttons = rowSnap.rows.compactMap { rowEl in
                guard let matched = extractSidebarRowConversationButton(rowEl),
                    seen.insert(matched.id).inserted
                else { return nil }
                return (matched.id, matched.element)
            }
        }
        return (buttons, rowSnap.isNativeVisible, max(buttons.count, rowSnap.rows.count))
    }

    internal func visibleSidebarConversationButtons(
        in outline: AXUIElement
    ) -> [(id: String, button: AXUIElement)] {
        visibleSidebarConversationButtonsWithMode(in: outline).buttons
    }

    internal func findSidebarConversationButton(
        _ convId: String, in window: AXUIElement, rowLimit: Int = GeminiDriver.sidebarOutlineRowLimit
    ) -> AXUIElement? {
        let ident = "sidebar.conversation.\(convId)"
        let limit = max(Self.sidebarOutlineRowLimit, rowLimit)
        if let outline = findSidebarOutlineElement(in: window) {
            return visibleSidebarConversationButtons(in: outline).first(where: { $0.id == convId })?.button
                ?? findFirst(in: outline, maxDepth: 5, rows: limit,
                    matching: { $0.role == "AXButton" && $0.identifier == ident })
        }
        return findFirst(in: window, maxDepth: 8, rows: limit,
            matching: { $0.role == "AXButton" && $0.identifier == ident })
    }

    @discardableResult
    internal func resetSidebarScrollIfDisplaced(in window: AXUIElement, threshold: Double = 0.0) -> Bool {
        guard let outline = findSidebarOutlineElement(in: window),
            let bar = ax.findVerticalScrollBar(for: outline)
        else { return false }
        if threshold > 0, let val = ax.readScrollBarValue(bar), val <= threshold { return false }
        for _ in 0..<2 {
            let wrote = ax.setScrollBarValue(0.0, on: bar)
            if let after = ax.readScrollBarValue(bar), after <= 0.02 { return true }
            if wrote { return true }
        }
        return false
    }

    internal func withBackgroundSidebarWindow<T>(_ action: (AXUIElement, pid_t) async -> T?) async -> T? {
        guard !Task.isCancelled, ax.isAXTrusted(), let running = ax.runningApp(),
            !FocusGuard.isAppHidden(running), !windowPositioner.isGeminiFrontmost()
        else { return nil }
        return await withFocusedCriticalSection(geminiApp: running) {
            guard !Task.isCancelled,
                let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false),
                await canPerformBackgroundSidebarCleanupLocked(in: window)
            else { return nil }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window)
            return await action(window, running.processIdentifier)
        }
    }

    private func scanLiveSidebarConversations() async -> [SidebarConversation] {
        guard !isSessionHardFrozen, ax.isAXTrusted(), let running = ax.runningApp(),
            !FocusGuard.isAppHidden(running)
        else { return [] }
        return await withAutomationCriticalSection {
            guard (await sessionExecutionCapability()).allowsUIAutomation,
                let window = await resolveAccessibleWindow(
                    pid: running.processIdentifier, allowUnminimize: false)
            else { return [] }
            return readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
        }
    }

    /// Zero-switch sidebar scan returning ready conversation IDs and the currently selected ID.
    public func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        let convs = await scanLiveSidebarConversations()
        return SidebarReadySnapshot(
            readyIds: Set(convs.filter { $0.ready || $0.needsAttention }.map(\.id)),
            selectedId: convs.first(where: \.selected)?.id)
    }

    /// Zero-switch sidebar scan returning conversation IDs whose unread/ready marker is set.
    public func listReadySidebarConversationIds() async -> Set<String> {
        await readSidebarReadySnapshot().readyIds
    }

    internal static let deleteConversationMenuTitles: Set<String> = [
        "delete", "delete chat", "delete conversation", "删除", "删除对话", "刪除", "刪除對話",
    ]
    internal static let deleteConfirmButtonLabels: Set<String> = [
        "delete", "delete chat", "confirm", "删除", "删除对话", "确认删除", "刪除", "刪除對話", "確認刪除",
    ]
    internal static let deleteCancelButtonLabels: Set<String> = ["cancel", "取消"]

    private func dismissSidebarMenu(
        forbidEscape: Bool, appEl: AXUIElement, window: AXUIElement, anchor: AXUIElement, pid: pid_t
    ) async {
        await ax.dismissMenuSafelyAsync(
            appEl: appEl, window: window, anchor: anchor, pid: pid,
            allowEscapeFallback: !forbidEscape && !windowPositioner.isGeminiFrontmost())
    }

    private func pressSidebarContextMenuItem(
        on btn: AXUIElement, menuTitles: Set<String>, forbidEscape: Bool, appEl: AXUIElement,
        window: AXUIElement, pid: pid_t, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        let menuToken = ax.showMenuAsync(btn, timeout: 1.0)
        func dismissMenu() async {
            await dismissSidebarMenu(forbidEscape: forbidEscape, appEl: appEl, window: window, anchor: btn, pid: pid)
        }
        let menuItem = try? await Self.awaitCondition(
            timeout: 0.85, pollNanoseconds: 35_000_000, evaluateFirst: false
        ) { () -> AXUIElement? in
            if await shouldAbortSidebarCleanup(shouldAbort) || menuToken.didOverflow { throw CancellationError() }
            if let err = menuToken.resultError, !AXClient.isActionPotentiallyDelivered(err) {
                throw CancellationError()
            }
            return ax.findPopupMenuItems(
                in: ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn),
                requirePathValue: false
            ).first { menuTitles.contains(Self.normalizedLabel($0.node)) }?.element
        }
        if await shouldAbortSidebarCleanup(shouldAbort) {
            await dismissMenu()
            if !menuToken.isFinished {
                await Self.nonCancellableSleep(nanoseconds: 60_000_000)
                if !windowPositioner.isGeminiFrontmost() {
                    _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: btn)
                }
            }
            return false
        }
        guard let menuItem else {
            if !menuToken.isFinished && !menuToken.didOverflow, !(await shouldAbortSidebarCleanup(shouldAbort)) {
                await sleepMs(120)
            }
            await dismissMenu()
            return false
        }
        ax.setMessagingTimeout(menuItem, seconds: 1.0)
        let pressErr = ax.press(menuItem)
        guard AXClient.isActionPotentiallyDelivered(pressErr) else {
            await dismissMenu()
            return false
        }
        if pressErr != .success {
            let closed = (try? await Self.awaitCondition(
                timeout: 0.10, pollNanoseconds: 30_000_000, evaluateFirst: true
            ) {
                self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn).isEmpty ? true : nil
            }) == true
            if !closed {
                _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: btn)
                await dismissMenu()
                return false
            }
        }
        return true
    }

    /// Non-cancellable micro-sleep used solely for the `<= 250ms` late delete-confirmation modal
    /// capture window so a parent `Task.cancel()` never short-circuits cleanup and leaks an orphan sheet.
    internal static func nonCancellableSleep(nanoseconds: UInt64) async {
        guard nanoseconds > 0 else { return }
        await Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: nanoseconds)
        }.value
    }

    /// Testable late-modal sweep coordinator: polls over `captureWindowNanoseconds` (`250ms` default)
    /// and presses `"取消" / "Cancel"` on any late-mounting sidebar delete confirmation modal.
    @discardableResult
    internal static func sweepLateOrphanDeleteConfirmationModals(
        captureWindowNanoseconds: UInt64 = 250_000_000, pollStepNanoseconds: UInt64 = 50_000_000,
        sleepFn: @Sendable (UInt64) async -> Void = {
            await GeminiDriver.nonCancellableSleep(nanoseconds: $0)
        },
        dismissOpenDeleteModals: () async -> Int, hasAnyOpenDeleteModal: () async -> Bool
    ) async -> Int {
        var totalDismissed = await dismissOpenDeleteModals()
        let step = max(1, pollStepNanoseconds)
        var elapsed: UInt64 = 0
        while elapsed < captureWindowNanoseconds {
            let waitNs = min(step, captureWindowNanoseconds - elapsed)
            await sleepFn(waitNs)
            elapsed += waitNs
            let dismissedNow = await dismissOpenDeleteModals()
            totalDismissed += dismissedNow
            if dismissedNow > 0 {
                let stillOpen = await hasAnyOpenDeleteModal()
                if !stillOpen { break }
            }
        }
        return totalDismissed
    }

    private func findModalButton(_ labels: Set<String>, in modal: AXUIElement) -> AXUIElement? {
        findFirst(in: modal, maxDepth: 6) {
            $0.role == "AXButton" && $0.enabled != false && labels.contains(Self.normalizedLabel($0))
        }
    }

    internal func isLiveSidebarDeleteModal(_ modal: AXUIElement) async -> Bool {
        if let snap = try? await snap(modal, maxDepth: 8),
            GeminiSelectors.isSidebarDeleteConfirmationModal(snap)
        {
            return true
        }
        return findModalButton(Self.deleteConfirmButtonLabels, in: modal) != nil
            && findModalButton(Self.deleteCancelButtonLabels, in: modal) != nil
    }

    /// Testable delete-modal cancel helper: when `cancelButton` returns non-`.success` potentially
    /// delivered (`-25200` etc.), polls up to `150ms` using non-cancellable micro-sleeps so parent
    /// `Task.cancel()` never short-circuits modal verification into `ax.cancel(modal)`.
    internal static func dismissSingleDeleteModalWithFallback(
        confirmTimeoutSeconds: TimeInterval = 0.15, pollNanoseconds: UInt64 = 35_000_000,
        pressCancelButton: () -> AXError?, isModalGone: () -> Bool, fallbackCancelModal: () -> AXError
    ) async -> Bool {
        if let err = pressCancelButton(), AXClient.isActionPotentiallyDelivered(err) {
            if err == .success || isModalGone() { return true }
            let deadlineNs = UInt64(max(0, confirmTimeoutSeconds) * 1_000_000_000)
            let stepNs = max(1, pollNanoseconds)
            var elapsed: UInt64 = 0
            while elapsed < deadlineNs {
                let waitNs = min(stepNs, deadlineNs - elapsed)
                await nonCancellableSleep(nanoseconds: waitNs)
                elapsed += waitNs
                if isModalGone() { return true }
            }
        }
        return AXClient.isActionPotentiallyDelivered(fallbackCancelModal())
    }

    @discardableResult
    internal func dismissSidebarDeleteModalsInWindow(appEl: AXUIElement, window: AXUIElement) async -> Int {
        let modals = ax.findOpenModalContainers(appEl: appEl, window: window)
        guard !modals.isEmpty else { return 0 }
        var dismissed = 0
        for modal in modals {
            guard await isLiveSidebarDeleteModal(modal) else { continue }
            ax.setMessagingTimeout(modal, seconds: 0.8)
            let ok = await Self.dismissSingleDeleteModalWithFallback(
                pressCancelButton: {
                    guard let cancelBtn = self.findModalButton(Self.deleteCancelButtonLabels, in: modal) else {
                        return nil
                    }
                    self.ax.setMessagingTimeout(cancelBtn, seconds: 0.8)
                    return self.ax.press(cancelBtn)
                },
                isModalGone: {
                    self.ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty
                },
                fallbackCancelModal: { self.ax.cancel(modal) })
            if ok { dismissed += 1 }
        }
        if dismissed > 0 {
            _ = try? await Self.awaitCondition(
                timeout: 0.45, pollNanoseconds: 40_000_000, evaluateFirst: true
            ) { ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty ? true : nil }
        }
        return dismissed
    }

    /// Lightweight self-healing sweep for orphan "Delete conversation?" sheets left behind by an
    /// interrupted sidebar GC pass; no-ops whenever an active row deletion is currently in flight.
    @discardableResult
    public func dismissOrphanSidebarDeleteModals() async -> Int {
        guard !sidebarDeleteTracker.isActive, !windowPositioner.isGeminiFrontmost(),
            !isSessionHardFrozen, ax.isAXTrusted(), ax.runningApp() != nil
        else { return 0 }
        return await withAutomationCriticalSection {
            guard !sidebarDeleteTracker.isActive, !windowPositioner.isGeminiFrontmost(),
                let liveRunning = ax.runningApp(), !FocusGuard.isAppHidden(liveRunning),
                (await sessionExecutionCapability()).allowsUIAutomation
            else { return 0 }
            return await withCapturedFocus(geminiApp: liveRunning) {
                let pid = liveRunning.processIdentifier
                guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false),
                    !sidebarDeleteTracker.isActive
                else { return 0 }
                return await dismissSidebarDeleteModalsInWindow(appEl: ax.appElement(for: pid), window: window)
            }
        }
    }

    internal struct SidebarDeleteProbe: Sendable, Equatable {
        let outlineFound: Bool
        let hasOpenModals: Bool
        let rowVisible: Bool
        let visibleRowCount: Int
        let totalRowCount: Int

        /// Row only appears absent when the outline is readable, no modal is open, the row is not
        /// visible, and at least one hydrated visible row exists (or the outline truly has 0 rows).
        /// Using hydrated visible row count allows deleting the last chat while headers remain.
        var appearsGone: Bool {
            outlineFound && !hasOpenModals && !rowVisible && (visibleRowCount > 0 || totalRowCount == 0)
        }
    }

    internal static func confirmSidebarRowDeletionSettled(
        afterConfirmPress: Bool,
        beforeTotalRowCount: Int = 0,
        settleNanoseconds: UInt64 = 160_000_000,
        preConfirmSettleNanoseconds: UInt64 = 220_000_000,
        sleepFn: @Sendable (UInt64) async -> Void = { await GeminiDriver.nonCancellableSleep(nanoseconds: $0) },
        isAborted: () -> Bool = { false },
        inspectProbe: () -> SidebarDeleteProbe,
        existsAnywhereInOutline: () -> Bool
    ) async -> Bool {
        let initial = inspectProbe()
        guard initial.appearsGone else { return false }
        if !afterConfirmPress && beforeTotalRowCount > 0 && initial.totalRowCount >= beforeTotalRowCount {
            return false
        }
        guard !existsAnywhereInOutline() else { return false }
        let waitNs = afterConfirmPress ? settleNanoseconds : preConfirmSettleNanoseconds
        if waitNs > 0 { await sleepFn(waitNs) }
        guard !isAborted() else { return false }
        let post = inspectProbe()
        guard post.appearsGone else { return false }
        if !afterConfirmPress && beforeTotalRowCount > 0 && post.totalRowCount >= beforeTotalRowCount {
            return false
        }
        return !existsAnywhereInOutline()
    }

    private func deleteVisibleSidebarConversationRow(
        _ convId: String, forbidEscape: Bool, in window: AXUIElement, appEl: AXUIElement, pid: pid_t,
        shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        sidebarDeleteTracker.begin()
        defer { sidebarDeleteTracker.end() }
        guard let initialOutline = findSidebarOutlineElement(in: window),
            let btn = visibleSidebarConversationButtons(in: initialOutline).first(where: { $0.id == convId })?.button
        else { return false }
        let beforeTotalRows = ax.totalOutlineRowCount(of: initialOutline)
        guard await pressSidebarContextMenuItem(
            on: btn, menuTitles: Self.deleteConversationMenuTitles, forbidEscape: forbidEscape,
            appEl: appEl, window: window, pid: pid, shouldAbort: shouldAbort)
        else { return false }

        struct ModalRowSnapshot {
            let probe: SidebarDeleteProbe
            let modals: [AXUIElement]
            let confirmBtn: AXUIElement?
            let outline: AXUIElement?
        }
        func inspectModalAndRow() -> ModalRowSnapshot {
            let modals = ax.findOpenModalContainers(appEl: appEl, window: window)
            let confirm = Self.firstResolvedCandidate(in: modals) { modal in
                findModalButton(Self.deleteConfirmButtonLabels, in: modal)
            }
            guard let outline = findSidebarOutlineElement(in: window) else {
                let p = SidebarDeleteProbe(
                    outlineFound: false, hasOpenModals: !modals.isEmpty,
                    rowVisible: true, visibleRowCount: 0, totalRowCount: 0)
                return ModalRowSnapshot(probe: p, modals: modals, confirmBtn: confirm, outline: nil)
            }
            let vis = visibleSidebarConversationButtonsWithMode(in: outline)
            let total = ax.totalOutlineRowCount(of: outline)
            let p = SidebarDeleteProbe(
                outlineFound: true, hasOpenModals: !modals.isEmpty,
                rowVisible: vis.buttons.contains { $0.id == convId },
                visibleRowCount: vis.visibleRowCount, totalRowCount: total)
            return ModalRowSnapshot(probe: p, modals: modals, confirmBtn: confirm, outline: outline)
        }
        func rowExistsInOutline(from snap: ModalRowSnapshot) -> Bool {
            guard let outline = snap.outline, !snap.probe.rowVisible else { return true }
            if snap.probe.visibleRowCount == 0 && snap.probe.totalRowCount > 0 { return true }
            // Fail closed above 600 rows so deep sidebars retry instead of falsely marking deleted.
            if snap.probe.totalRowCount > 600 { return true }
            let scanLimit = max(Self.sidebarOutlineRowLimit, snap.probe.totalRowCount)
            let ident = "sidebar.conversation.\(convId)"
            return findFirst(in: outline, maxDepth: 5, rows: scanLimit) {
                $0.role == "AXButton" && $0.identifier == ident
            } != nil
        }

        func settleConfirmedDelete(afterConfirmPress: Bool) async -> Bool {
            var lastSnap: ModalRowSnapshot?
            return await Self.confirmSidebarRowDeletionSettled(
                afterConfirmPress: afterConfirmPress,
                beforeTotalRowCount: beforeTotalRows,
                sleepFn: { ns in
                    if afterConfirmPress {
                        await Self.nonCancellableSleep(nanoseconds: ns)
                    } else {
                        try? await Task.sleep(nanoseconds: ns)
                    }
                },
                isAborted: {
                    if self.isSessionHardFrozen { return true }
                    if !afterConfirmPress {
                        return Task.isCancelled || self.windowPositioner.isGeminiFrontmost()
                    }
                    return false
                },
                inspectProbe: {
                    let s = inspectModalAndRow()
                    lastSnap = s
                    return s.probe
                },
                existsAnywhereInOutline: {
                    let s = lastSnap ?? inspectModalAndRow()
                    return rowExistsInOutline(from: s)
                })
        }
        func isHardAbort() -> Bool {
            Task.isCancelled || windowPositioner.isGeminiFrontmost() || isSessionHardFrozen
        }
        await sleepMs(100)
        var didPressConfirm = false
        for attempt in 0..<2 {
            if isHardAbort() { break }
            let ready = try? await Self.awaitCondition(
                timeout: attempt == 0 ? 1.4 : 0.35, pollNanoseconds: 60_000_000, evaluateFirst: true
            ) { () -> Bool? in
                if isHardAbort() { throw CancellationError() }
                let st = inspectModalAndRow()
                if st.confirmBtn != nil { return true }
                // Lightweight check only inside 60ms poll (no 600-row full-outline scan storm).
                let rowCountDropped = beforeTotalRows == 0 || st.probe.totalRowCount < beforeTotalRows
                return (st.probe.appearsGone && rowCountDropped) ? false : nil
            }
            if ready == false {
                if await settleConfirmedDelete(afterConfirmPress: false) { return true }
                continue
            }
            guard ready == true, !isHardAbort(), let confirmBtn = inspectModalAndRow().confirmBtn else { break }
            ax.setMessagingTimeout(confirmBtn, seconds: 1.0)
            let pressErr = ax.press(confirmBtn)
            guard AXClient.isActionPotentiallyDelivered(pressErr) else { break }
            didPressConfirm = true
            let waitTimeout: TimeInterval = (attempt == 0 && pressErr != .success) ? 0.45 : 1.4
            let gone = try? await Self.awaitCondition(
                timeout: waitTimeout, pollNanoseconds: 60_000_000, evaluateFirst: false
            ) { () -> Bool? in
                if Task.isCancelled || self.isSessionHardFrozen { throw CancellationError() }
                let st = inspectModalAndRow()
                if st.probe.appearsGone { return true }
                if self.windowPositioner.isGeminiFrontmost() { throw CancellationError() }
                return nil
            }
            if gone == true, await settleConfirmedDelete(afterConfirmPress: true) { return true }
            if inspectModalAndRow().modals.isEmpty { break }
        }
        if didPressConfirm, await settleConfirmedDelete(afterConfirmPress: true) { return true }
        // Catch both already-mounted AND late-sliding (`80-250ms` AXSheet animation) delete confirmation
        // modals on abort/timeout/foreground switch and click "取消 / Cancel" cleanly.
        _ = await Self.sweepLateOrphanDeleteConfirmationModals(
            captureWindowNanoseconds: 250_000_000, pollStepNanoseconds: 50_000_000,
            dismissOpenDeleteModals: { await self.dismissSidebarDeleteModalsInWindow(appEl: appEl, window: window) },
            hasAnyOpenDeleteModal: {
                for m in self.ax.findOpenModalContainers(appEl: appEl, window: window)
                where await self.isLiveSidebarDeleteModal(m) { return true }
                return false
            })
        await dismissSidebarMenu(forbidEscape: forbidEscape, appEl: appEl, window: window, anchor: btn, pid: pid)
        return false
    }

    internal static func executeSidebarSweep(
        targetIds: [String], allowScroll: Bool, maxDeletes: Int?,
        scrollSettleNanoseconds: UInt64 = 60_000_000, bottomConfirmDelayNanoseconds: UInt64 = 120_000_000,
        inspectPage: () async -> SidebarPageSnapshot, scrollTo: (Double) -> Bool,
        resetScrollToTop: () -> Void, checkLiveDraft: (() -> SidebarDraftDisposition)? = nil,
        canDelete: (@Sendable (String) async -> Bool)?, shouldAbort: (@Sendable () async -> Bool)?,
        deleteVisibleRow: (_ convId: String, _ forbidEscape: Bool) async -> Bool
    ) async -> SidebarSweepOutcome {
        var orderedTargets: [String] = []
        var invalidIds: [String] = []
        var seenInput: Set<String> = []
        for clean in targetIds.map({ $0.trimmed })
        where !clean.isEmpty && seenInput.insert(clean).inserted {
            if SidebarGCPlanner.isManagedSidebarConversationId(clean) {
                orderedTargets.append(clean)
            } else {
                invalidIds.append(clean)
            }
        }
        let deleteLimit = maxDeletes.map { max(0, $0) }
        guard !orderedTargets.isEmpty, deleteLimit != 0 else {
            return SidebarSweepOutcome(failedOrYieldedIds: invalidIds + (deleteLimit == 0 ? orderedTargets : []))
        }
        var didScroll = false
        defer { if didScroll { resetScrollToTop() } }
        var deleted: [String] = []
        var alreadyMissing: [String] = []
        var notVisible: [String] = []
        var yielded = invalidIds
        var settled = Set(invalidIds)
        var aborted = false
        var hitDeleteLimit = false
        var startedAtTop = true
        var sawPageJumpGap = false
        var confirmedBottom = false
        var stagnantSteps = 0
        var scrollPages = 0
        var cachedPage: SidebarPageSnapshot?
        func abortIfNeeded() async -> Bool {
            var shouldStop = Task.isCancelled
            if !shouldStop, let check = shouldAbort { shouldStop = await check() }
            if shouldStop { aborted = true }
            return shouldStop
        }
        func waitScrollSettle() async {
            if scrollSettleNanoseconds > 0 { try? await Task.sleep(nanoseconds: scrollSettleNanoseconds) }
        }
        func hasUnsettled() -> Bool { orderedTargets.contains { !settled.contains($0) } }
        func isUnresolved(_ cid: String) -> Bool { orderedTargets.contains(cid) && !settled.contains(cid) }
        func yield(_ cid: String) {
            settled.insert(cid)
            yielded.append(cid)
        }
        func isAtBottomOrSingleScreen(_ snap: SidebarPageSnapshot) -> Bool {
            guard snap.outlineFound else { return false }
            let visRows = max(snap.visibleIds.count, snap.visibleRowCount)
            if !snap.hasVerticalScrollBar {
                return snap.totalRowCount == 0 || visRows >= snap.totalRowCount
            }
            if (snap.scrollValue ?? 0) >= 0.99 { return true }
            return snap.totalRowCount > 0 && visRows >= snap.totalRowCount && (snap.scrollValue ?? 0) <= 0.01
        }
        func hitLimit() -> Bool {
            guard let limit = deleteLimit, deleted.count >= limit else { return false }
            hitDeleteLimit = true
            return true
        }
        func nextPage() async -> SidebarPageSnapshot {
            if let reused = cachedPage {
                cachedPage = nil
                return reused
            }
            return await inspectPage()
        }

        if allowScroll {
            if await abortIfNeeded() { return SidebarSweepOutcome(failedOrYieldedIds: invalidIds + orderedTargets) }
            let initial = await inspectPage()
            if initial.draftDisposition == .yieldAllWithoutEscape {
                return SidebarSweepOutcome(failedOrYieldedIds: invalidIds + orderedTargets)
            }
            if initial.hasVerticalScrollBar, (initial.scrollValue ?? 0) > 0.01, scrollTo(0.0) {
                didScroll = true
                await waitScrollSettle()
                let topCheck = await inspectPage()
                startedAtTop = !topCheck.hasVerticalScrollBar || (topCheck.scrollValue ?? 1.0) <= 0.02
                cachedPage = topCheck
            } else {
                startedAtTop = !initial.hasVerticalScrollBar || (initial.scrollValue ?? 0) <= 0.01
                cachedPage = initial
            }
        }

        var postDeleteSurvivingRef: Set<String>?
        sweepLoop: while hasUnsettled() {
            if await abortIfNeeded() { break }
            let page = await nextPage()
            if let prevSurviving = postDeleteSurvivingRef {
                if page.visibleIds.isEmpty && page.totalRowCount > 0 {
                    sawPageJumpGap = true
                } else if !prevSurviving.isEmpty && !page.visibleIds.isEmpty
                    && prevSurviving.isDisjoint(with: Set(page.visibleIds))
                {
                    sawPageJumpGap = true
                }
                postDeleteSurvivingRef = nil
            }
            if page.draftDisposition == .yieldAllWithoutEscape {
                aborted = true
                break
            }
            let visibleHits = page.visibleIds.filter(isUnresolved)
            if !visibleHits.isEmpty {
                var deletedThisPage: Set<String> = []
                for cid in visibleHits {
                    if hitLimit() { break sweepLoop }
                    if await abortIfNeeded() { break sweepLoop }
                    let liveDraft = checkLiveDraft?() ?? page.draftDisposition
                    if liveDraft == .yieldAllWithoutEscape {
                        aborted = true
                        break sweepLoop
                    }
                    let draftProtectedId: String? =
                        if case .skipConversation(let sid) = liveDraft { sid } else { nil }
                    var allowed = (cid != draftProtectedId)
                    if allowed, let canDelete { allowed = await canDelete(cid) }
                    guard allowed else {
                        yield(cid)
                        continue
                    }
                    if await deleteVisibleRow(cid, liveDraft != .clear) {
                        settled.insert(cid)
                        deleted.append(cid)
                        deletedThisPage.insert(cid)
                        if hitLimit() { break sweepLoop }
                    } else {
                        yield(cid)
                        if await abortIfNeeded() { break sweepLoop }
                    }
                }
                if !deletedThisPage.isEmpty {
                    let surviving = Set(page.visibleIds).subtracting(deletedThisPage)
                    if !surviving.isEmpty {
                        postDeleteSurvivingRef = surviving
                    } else if didScroll || (page.scrollValue ?? 0) > 0.02
                        || page.totalRowCount > deletedThisPage.count
                    {
                        sawPageJumpGap = true
                    }
                    continue sweepLoop
                }
            }
            if !hasUnsettled() || !allowScroll { break }
            if isAtBottomOrSingleScreen(page) {
                if bottomConfirmDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: bottomConfirmDelayNanoseconds)
                }
                if await abortIfNeeded() { break }
                let confirm = await inspectPage()
                if confirm.visibleIds.contains(where: isUnresolved) {
                    cachedPage = confirm
                    continue sweepLoop
                }
                let nativeOrSingleScreen = confirm.usedNativeVisibleRows || !didScroll
                let nonBlankConfirm = confirm.totalRowCount == 0 || !confirm.visibleIds.isEmpty
                confirmedBottom = startedAtTop && confirm.outlineFound && nonBlankConfirm
                    && nativeOrSingleScreen && !sawPageJumpGap
                    && isAtBottomOrSingleScreen(confirm) && confirm.totalRowCount == page.totalRowCount
                    && confirm.visibleIds.last == page.visibleIds.last
                break
            }
            guard scrollPages < 250, let curVal = page.scrollValue else { break }
            let visCount = max(1, max(page.visibleIds.count, page.visibleRowCount))
            let rawStep = Double(max(1, visCount - 2)) / Double(max(1, page.totalRowCount - visCount))
            let targetVal = min(1.0, curVal + max(0.01, min(0.28, rawStep)))
            guard scrollTo(targetVal) else { break }
            didScroll = true
            scrollPages += 1
            await waitScrollSettle()
            var after = await inspectPage()
            if !page.visibleIds.isEmpty && !after.visibleIds.isEmpty
                && Set(page.visibleIds).isDisjoint(with: Set(after.visibleIds))
            {
                let halfVal = curVal + (targetVal - curVal) * 0.5
                if halfVal > curVal + 0.002, scrollTo(halfVal) {
                    await waitScrollSettle()
                    after = await inspectPage()
                }
                if !after.visibleIds.isEmpty && Set(page.visibleIds).isDisjoint(with: Set(after.visibleIds)) {
                    sawPageJumpGap = true
                }
            }
            stagnantSteps = (after.visibleIds == page.visibleIds) ? (stagnantSteps + 1) : 0
            if stagnantSteps >= 2 { break }
            cachedPage = after
        }

        for cid in orderedTargets where !settled.contains(cid) {
            if aborted {
                yielded.append(cid)
            } else if allowScroll && !hitDeleteLimit && startedAtTop && confirmedBottom && !sawPageJumpGap {
                alreadyMissing.append(cid)
            } else {
                notVisible.append(cid)
            }
        }
        return SidebarSweepOutcome(
            deletedIds: deleted, alreadyMissingIds: alreadyMissing,
            notVisibleInSidebarIds: notVisible, failedOrYieldedIds: yielded)
    }

    private func snapshotSidebarPage(
        in window: AXUIElement, outline: AXUIElement?, scrollBar: AXUIElement?, checkDraft: Bool = false
    ) -> SidebarPageSnapshot {
        let draft = checkDraft ? currentSidebarDraftDisposition(in: window) : .clear
        guard let resolvedOutline = outline ?? findSidebarOutlineElement(in: window) else {
            return SidebarPageSnapshot(
                visibleIds: [], totalRowCount: 0, scrollValue: nil, hasVerticalScrollBar: false,
                draftDisposition: draft, usedNativeVisibleRows: false, visibleRowCount: 0,
                outlineFound: false)
        }
        let bar = scrollBar ?? ax.findVerticalScrollBar(for: resolvedOutline)
        let visible = visibleSidebarConversationButtonsWithMode(in: resolvedOutline)
        return SidebarPageSnapshot(
            visibleIds: visible.buttons.map(\.id), totalRowCount: ax.totalOutlineRowCount(of: resolvedOutline),
            scrollValue: bar.flatMap { ax.readScrollBarValue($0) }, hasVerticalScrollBar: bar != nil,
            draftDisposition: draft, usedNativeVisibleRows: visible.usedNativeVisibleRows,
            visibleRowCount: visible.visibleRowCount)
    }

    internal func readSelectedSidebarConversationId(in window: AXUIElement, visibleOnly: Bool = false) -> String? {
        guard let outline = findSidebarOutlineElement(in: window) else { return nil }
        for rowEl in ax.copyElementArrayAttribute(outline, attribute: kAXSelectedRowsAttribute) {
            if let cid = extractSidebarRowConversationButton(rowEl)?.id { return cid }
        }
        for rowEl in ax.visibleRowElements(of: outline, fallbackRowLimit: Self.sidebarOutlineRowLimit) {
            guard let btn = extractSidebarRowConversationButton(rowEl) else { continue }
            if isSidebarRowSelected(rowEl, inOutlineSelectedRows: false, buttonSelected: btn.shallow.selected) {
                return btn.id
            }
        }
        guard !visibleOnly else { return nil }
        return readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit).first(where: \.selected)?.id
    }

    public func sweepManagedConversationsInSidebar(
        targetIds: [String], allowScroll: Bool, maxDeletes: Int?,
        canDelete: (@Sendable (String) async -> Bool)?, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarSweepOutcome {
        guard !targetIds.isEmpty else { return SidebarSweepOutcome() }
        let yieldedAll = SidebarSweepOutcome(failedOrYieldedIds: targetIds)
        if await shouldAbortSidebarCleanup(shouldAbort) { return yieldedAll }
        return await withBackgroundSidebarWindow { window, pid -> SidebarSweepOutcome? in
            guard !(await shouldAbortSidebarCleanup(shouldAbort)) else { return yieldedAll }
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            guard let initialOutline = findSidebarOutlineElement(in: window) else { return yieldedAll }
            var cachedOutline: AXUIElement? = initialOutline
            var cachedBar: AXUIElement? = ax.findVerticalScrollBar(for: initialOutline)
            var knownSelectedId = readSelectedSidebarConversationId(in: window)
            var probedTopSelection = (cachedBar.flatMap { ax.readScrollBarValue($0) } ?? 0) <= 0.02
            let appEl = ax.appElement(for: pid)
            func refreshOutlineAndBar() {
                cachedOutline = self.findSidebarOutlineElement(in: window)
                cachedBar = cachedOutline.flatMap { self.ax.findVerticalScrollBar(for: $0) }
            }
            return await Self.executeSidebarSweep(
                targetIds: targetIds, allowScroll: allowScroll, maxDeletes: maxDeletes,
                inspectPage: {
                    var snap = self.snapshotSidebarPage(
                        in: window, outline: cachedOutline, scrollBar: cachedBar, checkDraft: false)
                    if snap.totalRowCount == 0 || (snap.hasVerticalScrollBar && snap.scrollValue == nil) {
                        refreshOutlineAndBar()
                        snap = self.snapshotSidebarPage(
                            in: window, outline: cachedOutline, scrollBar: cachedBar, checkDraft: false)
                    }
                    if !probedTopSelection, (snap.scrollValue ?? 1.0) <= 0.02 {
                        probedTopSelection = true
                        knownSelectedId =
                            knownSelectedId ?? self.readSelectedSidebarConversationId(in: window, visibleOnly: true)
                    }
                    return snap
                },
                scrollTo: { nextValue in
                    if let bar = cachedBar, self.ax.setScrollBarValue(nextValue, on: bar) { return true }
                    refreshOutlineAndBar()
                    return cachedBar.map { self.ax.setScrollBarValue(nextValue, on: $0) } ?? false
                },
                resetScrollToTop: { _ = self.resetSidebarScrollIfDisplaced(in: window, threshold: 0.0) },
                checkLiveDraft: {
                    guard self.hasUnsentUserComposerDraft(in: window) else { return .clear }
                    if let sel = self.readSelectedSidebarConversationId(in: window, visibleOnly: true)
                        ?? knownSelectedId
                    {
                        knownSelectedId = sel
                        return Self.evaluateSidebarDraftDisposition(
                            hasUnsentDraft: true, selectedConversationId: sel)
                    }
                    return self.currentSidebarDraftDisposition(in: window)
                },
                canDelete: canDelete, shouldAbort: { await self.shouldAbortSidebarCleanup(shouldAbort) },
                deleteVisibleRow: { convId, forbidEscape in
                    await self.withCapturedFocus(geminiApp: self.ax.runningApp()) {
                        await self.deleteVisibleSidebarConversationRow(
                            convId, forbidEscape: forbidEscape, in: window, appEl: appEl, pid: pid,
                            shouldAbort: shouldAbort)
                    }
                })
        } ?? yieldedAll
    }

}
