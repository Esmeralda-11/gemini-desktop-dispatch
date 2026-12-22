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

        init(
            visibleIds: [String], totalRowCount: Int, scrollValue: Double?,
            hasVerticalScrollBar: Bool, draftDisposition: SidebarDraftDisposition,
            usedNativeVisibleRows: Bool = true, visibleRowCount: Int? = nil
        ) {
            self.visibleIds = visibleIds
            self.totalRowCount = totalRowCount
            self.scrollValue = scrollValue
            self.hasVerticalScrollBar = hasVerticalScrollBar
            self.draftDisposition = draftDisposition
            self.usedNativeVisibleRows = usedNativeVisibleRows
            self.visibleRowCount = max(visibleIds.count, visibleRowCount ?? visibleIds.count)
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

    private func extractSidebarRowConversationButton(
        _ rowEl: AXUIElement
    ) -> (id: String, element: AXUIElement, shallow: AXNode)? {
        guard let btnEl = ax.findFirstElement(
            in: rowEl, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
            matching: Self.isSidebarConversationButtonNode)
        else { return nil }
        let shallow = ax.readShallowNode(btnEl)
        guard let cid = Self.extractSidebarConversationId(from: shallow.identifier) else { return nil }
        return (cid, btnEl, shallow)
    }

    private func isSidebarRowSelected(
        _ rowEl: AXUIElement, inOutlineSelectedRows: Bool, buttonSelected: Bool?
    ) -> Bool {
        let cellStates = ax.findAllElements(
            in: rowEl, maxDepth: 2, outlineRowLimit: 4, skipMessageListRows: true,
            matching: { $0.role == "AXCell" }
        ).map { ax.readShallowNode($0).selected }
        return Self.mergeSidebarRowSelection(
            inOutlineSelectedRows: inOutlineSelectedRows, rowSelected: ax.readShallowNode(rowEl).selected,
            cellSelectedStates: cellStates, buttonSelected: buttonSelected)
    }

    internal func findSidebarOutlineElement(
        in window: AXUIElement, rowLimit: Int = GeminiDriver.sidebarOutlineRowLimit
    ) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: rowLimit, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole })
    }

    internal func visibleSidebarConversationButtonsWithMode(
        in outline: AXUIElement
    ) -> (buttons: [(id: String, button: AXUIElement)], usedNativeVisibleRows: Bool, visibleRowCount: Int) {
        let rowSnap = ax.visibleRowSnapshot(of: outline, fallbackRowLimit: Self.sidebarOutlineRowLimit)
        var seen: Set<String> = []
        let buttons: [(id: String, button: AXUIElement)]
        if rowSnap.rows.isEmpty {
            buttons = ax.findAllElements(
                in: outline, maxDepth: 5, outlineRowLimit: Self.sidebarOutlineRowLimit,
                skipMessageListRows: true, matching: Self.isSidebarConversationButtonNode
            ).compactMap { btnEl in
                guard let cid = Self.extractSidebarConversationId(from: ax.readShallowNode(btnEl).identifier),
                    seen.insert(cid).inserted
                else { return nil }
                return (cid, btnEl)
            }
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

    internal func visibleSidebarConversationButtons(in outline: AXUIElement) -> [(
        id: String, button: AXUIElement
    )] {
        visibleSidebarConversationButtonsWithMode(in: outline).buttons
    }

    internal func findSidebarConversationButton(
        _ convId: String, in window: AXUIElement, rowLimit: Int = GeminiDriver.sidebarOutlineRowLimit
    ) -> AXUIElement? {
        let ident = "sidebar.conversation.\(convId)"
        let limit = max(Self.sidebarOutlineRowLimit, rowLimit)
        if let outline = findSidebarOutlineElement(in: window) {
            return visibleSidebarConversationButtons(in: outline).first(where: { $0.id == convId })?.button
                ?? ax.findFirstElement(
                    in: outline, maxDepth: 5, outlineRowLimit: limit, skipMessageListRows: true,
                    matching: { $0.role == "AXButton" && $0.identifier == ident })
        }
        return ax.findFirstElement(
            in: window, maxDepth: 8, outlineRowLimit: limit, skipMessageListRows: true,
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
        return await withAutomationCriticalSection {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            guard !Task.isCancelled,
                let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false),
                await canPerformBackgroundSidebarCleanupLocked(in: window)
            else { return nil }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window)
            return await action(window, running.processIdentifier)
        }
    }

    private func scanLiveSidebarConversations() async -> [SidebarConversation] {
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running) else { return [] }
        return await withAutomationCriticalSection {
            guard let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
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

    private func pressSidebarContextMenuItem(
        on btn: AXUIElement, menuTitles: Set<String>, forbidEscape: Bool, appEl: AXUIElement,
        window: AXUIElement, pid: pid_t, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        let menuToken = ax.showMenuAsync(btn, timeout: 1.0)
        func dismissMenu() async {
            let allowEsc = !forbidEscape && !windowPositioner.isGeminiFrontmost()
            await ax.dismissMenuSafelyAsync(
                appEl: appEl, window: window, anchor: btn, pid: pid, allowEscapeFallback: allowEsc)
        }
        let menuItem = try? await Self.awaitCondition(
            timeout: 0.85, pollNanoseconds: 35_000_000, evaluateFirst: false
        ) { () -> AXUIElement? in
            if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
            if menuToken.didOverflow { throw CancellationError() }
            if let err = menuToken.resultError, !AXClient.isActionPotentiallyDelivered(err) {
                throw CancellationError()
            }
            return ax.findPopupMenuItems(
                in: ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn),
                requirePathValue: false
            ).first {
                menuTitles.contains(
                    GeminiSelectors.stripShortcutSuffix($0.node.primaryLabel ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }?.element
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
                try? await Task.sleep(nanoseconds: 120_000_000)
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
        ax.findFirstElement(in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXButton" && $0.enabled != false
                && labels.contains(
                    GeminiSelectors.stripShortcutSuffix($0.primaryLabel ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    internal func isLiveSidebarDeleteModal(_ modal: AXUIElement) async -> Bool {
        if let snap = try? await ax.snapshotTree(
            modal, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        {
            return GeminiSelectors.isSidebarDeleteConfirmationModal(snap)
        }
        return findModalButton(Self.deleteConfirmButtonLabels, in: modal) != nil
            && findModalButton(Self.deleteCancelButtonLabels, in: modal) != nil
    }

    /// Testable delete-modal cancel helper: when `cancelButton` returns non-`.success` potentially
    /// delivered (`-25200` etc.), polls up to `150ms` to confirm modal disappearance before falling
    /// back to `ax.cancel(modal)`.
    internal static func dismissSingleDeleteModalWithFallback(
        confirmTimeoutSeconds: TimeInterval = 0.15, pollNanoseconds: UInt64 = 35_000_000,
        pressCancelButton: () -> AXError?, isModalGone: () -> Bool, fallbackCancelModal: () -> AXError
    ) async -> Bool {
        if let err = pressCancelButton(), AXClient.isActionPotentiallyDelivered(err) {
            if err == .success { return true }
            let vanished = (try? await awaitCondition(
                timeout: confirmTimeoutSeconds, pollNanoseconds: pollNanoseconds, evaluateFirst: true
            ) { isModalGone() ? true : nil }) == true
            if vanished { return true }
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
        guard !sidebarDeleteTracker.isActive, ax.isAXTrusted(), ax.runningApp() != nil else { return 0 }
        return await withAutomationCriticalSection {
            guard !sidebarDeleteTracker.isActive, let liveRunning = ax.runningApp() else { return 0 }
            let focusSnap = FocusGuard.capture(geminiApp: liveRunning)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            let pid = liveRunning.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false),
                !sidebarDeleteTracker.isActive
            else { return 0 }
            return await dismissSidebarDeleteModalsInWindow(appEl: ax.appElement(for: pid), window: window)
        }
    }

    private func deleteVisibleSidebarConversationRow(
        _ convId: String, forbidEscape: Bool, in window: AXUIElement, appEl: AXUIElement, pid: pid_t,
        shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        sidebarDeleteTracker.begin()
        defer { sidebarDeleteTracker.end() }
        guard let outline = findSidebarOutlineElement(in: window),
            let btn = visibleSidebarConversationButtons(in: outline).first(where: { $0.id == convId })?.button,
            await pressSidebarContextMenuItem(
                on: btn, menuTitles: Self.deleteConversationMenuTitles, forbidEscape: forbidEscape,
                appEl: appEl, window: window, pid: pid, shouldAbort: shouldAbort)
        else { return false }

        func inspectModalAndRow() -> (
            outlineFound: Bool, modals: [AXUIElement], confirmBtn: AXUIElement?, rowVisible: Bool
        ) {
            let modals = ax.findOpenModalContainers(appEl: appEl, window: window)
            let confirm = Self.firstResolvedCandidate(in: modals) { modal in
                findModalButton(Self.deleteConfirmButtonLabels, in: modal)
            }
            guard let outline = findSidebarOutlineElement(in: window) else {
                return (false, modals, confirm, true)
            }
            let rowVis = visibleSidebarConversationButtons(in: outline).contains { $0.id == convId }
            return (true, modals, confirm, rowVis)
        }

        func settleConfirmedDelete() async -> Bool {
            try? await Task.sleep(nanoseconds: 120_000_000)
            return true
        }
        func isHardAbort() -> Bool { Task.isCancelled || windowPositioner.isGeminiFrontmost() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        for attempt in 0..<2 {
            if isHardAbort() { break }
            let ready = try? await Self.awaitCondition(
                timeout: attempt == 0 ? 1.4 : 0.35, pollNanoseconds: 60_000_000, evaluateFirst: true
            ) { () -> Bool? in
                if isHardAbort() { throw CancellationError() }
                let st = inspectModalAndRow()
                if st.confirmBtn != nil { return true }
                return (st.outlineFound && st.modals.isEmpty && !st.rowVisible) ? false : nil
            }
            if ready == false { return await settleConfirmedDelete() }
            guard ready == true, !isHardAbort(), let confirmBtn = inspectModalAndRow().confirmBtn else { break }
            ax.setMessagingTimeout(confirmBtn, seconds: 1.0)
            let pressErr = ax.press(confirmBtn)
            guard AXClient.isActionPotentiallyDelivered(pressErr) else { break }
            let waitTimeout: TimeInterval = (attempt == 0 && pressErr != .success) ? 0.45 : 1.4
            let gone = try? await Self.awaitCondition(
                timeout: waitTimeout, pollNanoseconds: 60_000_000, evaluateFirst: false
            ) { () -> Bool? in
                if Task.isCancelled { throw CancellationError() }
                let st = inspectModalAndRow()
                return (st.outlineFound && st.modals.isEmpty && !st.rowVisible) ? true : nil
            }
            if gone == true { return await settleConfirmedDelete() }
            if inspectModalAndRow().modals.isEmpty { break }
        }
        let end = inspectModalAndRow()
        if end.outlineFound && end.modals.isEmpty && !end.rowVisible { return await settleConfirmedDelete() }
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
        let allowEsc = !forbidEscape && !windowPositioner.isGeminiFrontmost()
        await ax.dismissMenuSafelyAsync(
            appEl: appEl, window: window, anchor: btn, pid: pid, allowEscapeFallback: allowEsc)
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
        for clean in targetIds.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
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
        var settled = Set<String>(invalidIds)
        var aborted = false
        var hitDeleteLimit = false
        var startedAtTop = true
        var sawPageJumpGap = false
        var confirmedBottom = false
        var stagnantSteps = 0
        var scrollPages = 0
        var cachedPage: SidebarPageSnapshot?
        func abortIfNeeded() async -> Bool {
            guard Task.isCancelled ? true : ((await shouldAbort?()) == true) else { return false }
            aborted = true
            return true
        }
        func isUnresolved(_ cid: String) -> Bool { orderedTargets.contains(cid) && !settled.contains(cid) }
        func yield(_ cid: String) {
            settled.insert(cid)
            yielded.append(cid)
        }
        func isAtBottomOrSingleScreen(_ snap: SidebarPageSnapshot) -> Bool {
            if !snap.hasVerticalScrollBar || (snap.scrollValue ?? 0) >= 0.99 { return true }
            let visRows = max(snap.visibleIds.count, snap.visibleRowCount)
            return snap.totalRowCount > 0 && visRows >= snap.totalRowCount && (snap.scrollValue ?? 0) <= 0.01
        }

        if allowScroll {
            if await abortIfNeeded() { return SidebarSweepOutcome(failedOrYieldedIds: invalidIds + orderedTargets) }
            let initial = await inspectPage()
            if initial.draftDisposition == .yieldAllWithoutEscape {
                return SidebarSweepOutcome(failedOrYieldedIds: invalidIds + orderedTargets)
            }
            if initial.hasVerticalScrollBar, (initial.scrollValue ?? 0) > 0.01 {
                if scrollTo(0.0) {
                    didScroll = true
                    if scrollSettleNanoseconds > 0 { try? await Task.sleep(nanoseconds: scrollSettleNanoseconds) }
                    let topCheck = await inspectPage()
                    startedAtTop = !topCheck.hasVerticalScrollBar || (topCheck.scrollValue ?? 1.0) <= 0.02
                    cachedPage = topCheck
                } else {
                    startedAtTop = false
                    cachedPage = initial
                }
            } else {
                cachedPage = initial
            }
        }

        sweepLoop: while orderedTargets.contains(where: { !settled.contains($0) }) {
            if await abortIfNeeded() { break }
            let page: SidebarPageSnapshot
            if let reused = cachedPage {
                page = reused
                cachedPage = nil
            } else {
                page = await inspectPage()
            }
            if page.draftDisposition == .yieldAllWithoutEscape {
                aborted = true
                break
            }
            let visibleHits = page.visibleIds.filter(isUnresolved)
            if !visibleHits.isEmpty {
                var deletedAny = false
                for cid in visibleHits {
                    if let limit = deleteLimit, deleted.count >= limit {
                        hitDeleteLimit = true
                        break sweepLoop
                    }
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
                        deletedAny = true
                        if let limit = deleteLimit, deleted.count >= limit {
                            hitDeleteLimit = true
                            break sweepLoop
                        }
                    } else {
                        yield(cid)
                        if await abortIfNeeded() { break sweepLoop }
                    }
                }
                if deletedAny { continue sweepLoop }
            }
            if !orderedTargets.contains(where: { !settled.contains($0) }) || !allowScroll { break }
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
                confirmedBottom = startedAtTop && nativeOrSingleScreen && !sawPageJumpGap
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
            if scrollSettleNanoseconds > 0 { try? await Task.sleep(nanoseconds: scrollSettleNanoseconds) }
            var after = await inspectPage()
            if !page.visibleIds.isEmpty && !after.visibleIds.isEmpty
                && Set(page.visibleIds).isDisjoint(with: Set(after.visibleIds))
            {
                let halfVal = curVal + (targetVal - curVal) * 0.5
                if halfVal > curVal + 0.002, scrollTo(halfVal) {
                    if scrollSettleNanoseconds > 0 { try? await Task.sleep(nanoseconds: scrollSettleNanoseconds) }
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
                draftDisposition: draft, usedNativeVisibleRows: false, visibleRowCount: 0)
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
        if await shouldAbortSidebarCleanup(shouldAbort) {
            return SidebarSweepOutcome(failedOrYieldedIds: targetIds)
        }
        return await withBackgroundSidebarWindow { window, pid -> SidebarSweepOutcome? in
            if await shouldAbortSidebarCleanup(shouldAbort) {
                return SidebarSweepOutcome(failedOrYieldedIds: targetIds)
            }
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            guard let initialOutline = findSidebarOutlineElement(in: window) else {
                return SidebarSweepOutcome(failedOrYieldedIds: targetIds)
            }
            var cachedOutline: AXUIElement? = initialOutline
            var cachedBar: AXUIElement? = ax.findVerticalScrollBar(for: initialOutline)
            var knownSelectedId = readSelectedSidebarConversationId(in: window)
            var probedTopSelection = (cachedBar.flatMap { ax.readScrollBarValue($0) } ?? 0) <= 0.02
            let appEl = ax.appElement(for: pid)
            return await Self.executeSidebarSweep(
                targetIds: targetIds, allowScroll: allowScroll, maxDeletes: maxDeletes,
                inspectPage: {
                    var snap = self.snapshotSidebarPage(
                        in: window, outline: cachedOutline, scrollBar: cachedBar, checkDraft: false)
                    if snap.totalRowCount == 0 || (snap.hasVerticalScrollBar && snap.scrollValue == nil) {
                        cachedOutline = self.findSidebarOutlineElement(in: window)
                        cachedBar = cachedOutline.flatMap { self.ax.findVerticalScrollBar(for: $0) }
                        snap = self.snapshotSidebarPage(
                            in: window, outline: cachedOutline, scrollBar: cachedBar, checkDraft: false)
                    }
                    if !probedTopSelection, (snap.scrollValue ?? 1.0) <= 0.02 {
                        probedTopSelection = true
                        if knownSelectedId == nil {
                            knownSelectedId = self.readSelectedSidebarConversationId(in: window, visibleOnly: true)
                        }
                    }
                    return snap
                },
                scrollTo: { nextValue in
                    if let bar = cachedBar, self.ax.setScrollBarValue(nextValue, on: bar) { return true }
                    cachedOutline = self.findSidebarOutlineElement(in: window)
                    cachedBar = cachedOutline.flatMap { self.ax.findVerticalScrollBar(for: $0) }
                    return cachedBar.map { self.ax.setScrollBarValue(nextValue, on: $0) } ?? false
                },
                resetScrollToTop: { _ = self.resetSidebarScrollIfDisplaced(in: window, threshold: 0.0) },
                checkLiveDraft: {
                    guard self.hasUnsentUserComposerDraft(in: window) else { return .clear }
                    if let liveSel = self.readSelectedSidebarConversationId(in: window, visibleOnly: true) {
                        knownSelectedId = liveSel
                        return Self.evaluateSidebarDraftDisposition(
                            hasUnsentDraft: true, selectedConversationId: liveSel)
                    }
                    if let known = knownSelectedId {
                        return Self.evaluateSidebarDraftDisposition(
                            hasUnsentDraft: true, selectedConversationId: known)
                    }
                    return self.currentSidebarDraftDisposition(in: window)
                },
                canDelete: canDelete, shouldAbort: { await self.shouldAbortSidebarCleanup(shouldAbort) },
                deleteVisibleRow: { convId, forbidEscape in
                    let rowFocus = FocusGuard.capture(geminiApp: self.ax.runningApp())
                    defer {
                        FocusGuard.restoreIfStolen(rowFocus, geminiApp: self.ax.runningApp(), rehideIfWasHidden: false)
                    }
                    return await self.deleteVisibleSidebarConversationRow(
                        convId, forbidEscape: forbidEscape, in: window, appEl: appEl, pid: pid,
                        shouldAbort: shouldAbort)
                })
        } ?? SidebarSweepOutcome(failedOrYieldedIds: targetIds)
    }

    // MARK: - Sidebar Selection & Live Element Finders

    internal func hasSidebarOutline(in window: AXUIElement) -> Bool {
        findSidebarOutlineElement(in: window, rowLimit: 1) != nil
    }

    @discardableResult
    internal func ensureSidebarExpandedIfNeeded(in window: AXUIElement) async throws -> Bool {
        if hasSidebarOutline(in: window) { return true }
        guard let toggle = ax.findFirstElement(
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
        var selectedIds: Set<String> = []
        var selectedFallbackNodes: [String: AXNode] = [:]
        for selRow in ax.copyElementArrayAttribute(outline, attribute: kAXSelectedRowsAttribute) {
            guard let matched = extractSidebarRowConversationButton(selRow) else { continue }
            var shallow = matched.shallow
            selectedIds.insert(matched.id)
            if shallow.selected != true { shallow.selected = true }
            selectedFallbackNodes[matched.id] = AXNode(role: "AXRow", selected: true, children: [shallow])
        }
        func appendSelectedFallbacks(into nodes: inout [AXNode], seen: inout Set<String>) {
            for selId in selectedIds where seen.insert(selId).inserted {
                if let extra = selectedFallbackNodes[selId] { nodes.append(extra) }
            }
        }
        let effectiveLimit = max(1, rowLimit)
        let rawRows = ax.copyElementArrayAttribute(outline, attribute: kAXRowsAttribute)
        let rows = !rawRows.isEmpty ? Array(rawRows.prefix(effectiveLimit)) : ax.findAllElements(
            in: outline, maxDepth: 2, outlineRowLimit: effectiveLimit, skipMessageListRows: false
        ) { $0.role == "AXRow" }
        var seenIds: Set<String> = []
        var builtRows: [AXNode] = rows.prefix(effectiveLimit).compactMap { rowEl in
            guard let matched = extractSidebarRowConversationButton(rowEl),
                seenIds.insert(matched.id).inserted
            else { return nil }
            var shallow = matched.shallow
            let selected = isSidebarRowSelected(
                rowEl, inOutlineSelectedRows: selectedIds.contains(matched.id), buttonSelected: shallow.selected)
            if selected && shallow.selected != true { shallow.selected = true }
            return AXNode(role: "AXRow", selected: selected, children: [shallow])
        }
        if builtRows.isEmpty {
            let buttons = ax.findAllElements(
                in: outline, maxDepth: 5, outlineRowLimit: effectiveLimit, skipMessageListRows: true,
                matching: Self.isSidebarConversationButtonNode)
            builtRows = buttons.compactMap { btnEl in
                var s = ax.readShallowNode(btnEl)
                guard let cid = Self.extractSidebarConversationId(from: s.identifier),
                    seenIds.insert(cid).inserted
                else { return nil }
                if selectedIds.contains(cid) && s.selected != true { s.selected = true }
                return AXNode(role: "AXRow", selected: s.selected, children: [s])
            }
        }
        appendSelectedFallbacks(into: &builtRows, seen: &seenIds)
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
        if let sel = selectedId?.trimmingCharacters(in: .whitespacesAndNewlines), sel.hasPrefix("c_") {
            return false
        }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let skipMsgRoles = Self.nonControlRoles.union(["AXRow", "AXTable"])
        if ax.findFirstElement(
            in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
            skipRoles: skipMsgRoles, matching: GeminiSelectors.isTemporaryChatComposerNode) != nil
        { return true }
        guard !hasActiveMessageRows(in: rightPane, window: window) else { return false }
        return ax.findFirstElement(
            in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
            skipRoles: skipMsgRoles, matching: GeminiSelectors.isTemporaryChatBannerNode) != nil
    }

    private func matchesLiveRightPaneFingerprint(for convID: String, in window: AXUIElement) async -> Bool {
        guard let meta = await state.meta(for: convID) else { return false }
        let cleanNonce = StatusBeacon.normalizeNonce(meta.runNonce)
        let cleanPrefix = (meta.promptPrefix ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNonce.isEmpty || cleanPrefix.count >= 24 else { return false }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let outerSnap = (try? await ax.snapshotTree(
            rightPane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1))
            ?? ax.readShallowNode(rightPane)
        let trailingSnap = try? await snapshotLatestMessageWindow(
            in: messageRootElement(in: rightPane), window: window, trailingCount: 8, maxDepth: 16)
        let combined = trailingSnap.map {
            AXNode(role: outerSnap.role, children: (outerSnap.children ?? []) + [$0])
        } ?? outerSnap
        return GeminiSelectors.matchesRightPaneConversationFingerprint(
            in: combined, runNonce: meta.runNonce, promptPrefix: meta.promptPrefix, promptTail: meta.promptTail)
    }

    /// Back-compat alias forwarding to unified `AXClient.isActionPotentiallyDelivered`.
    internal static func isSidebarConversationPressProceedable(_ err: AXError) -> Bool {
        AXClient.isActionPotentiallyDelivered(err)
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
                var btn = self.findSidebarConversationButton(convID, in: window)
                if btn == nil, self.resetSidebarScrollIfDisplaced(in: window, threshold: 0.02) {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    btn = self.findSidebarConversationButton(convID, in: window)
                }
                guard let targetBtn = btn else { return false }
                self.ax.setMessagingTimeout(targetBtn, seconds: 1.0)
                _ = self.ax.scrollToVisible(targetBtn)
                var err = self.ax.press(targetBtn)
                if err == .invalidUIElement,
                    let refreshedBtn = self.findSidebarConversationButton(convID, in: window)
                {
                    self.ax.setMessagingTimeout(refreshedBtn, seconds: 1.0)
                    _ = self.ax.scrollToVisible(refreshedBtn)
                    err = self.ax.press(refreshedBtn)
                }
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
            ax.findFirstElement(
                in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: Self.nonControlRoles, matching: pred)
        }
    }

    internal func findActiveExitTempChatButton(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true,
            skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isActiveExitTempChatButton($0) })
    }

    internal func findModeLiveButton(_ mode: GeminiMode, in window: AXUIElement) -> AXUIElement? {
        Self.firstResolvedCandidate(in: [ax.findRightPaneElement(in: window), window].compactMap { $0 }) { root in
            ax.findFirstElement(
                in: root, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isModeButton($0, mode: mode) })
        }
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
                    in: container, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
                    matching: predicate)
                { return hit }
                current = ax.parentElement(of: container)
            }
        }
        return ax.findFirstElement(
            in: rightPane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, matching: predicate)
    }

    internal func findComposerLiveElement(in root: AXUIElement) -> AXUIElement? {
        let candidates = ax.findAllElements(
            in: root, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true
        ) { $0.role == "AXTextArea" || $0.role == "AXTextField" }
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
