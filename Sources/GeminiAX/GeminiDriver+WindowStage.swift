@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    internal func withAutomationCriticalSection<T>(_ body: () async throws -> T) async rethrows -> T {
        try await automationState.withAutomation(body)
    }

    public func withBatchFocusScope<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try await FocusGuard.withBatchScope(geminiApp: ax.runningApp()) { try await body() }
    }

    public func sessionExecutionCapability() async -> SessionExecutionCapability {
        if screenLockReader() {
            return SessionExecutionCapability(interactiveState: .screenLocked)
        }
        let dispState: () -> SessionInteractiveState = {
            SystemSessionProbe.resolveInteractiveState(
                isScreenLocked: false, displays: self.displayController.onlineDisplays())
        }
        var readiness: StageSessionReadiness
        if let stageController {
            readiness = await stageController.sessionReadiness()
            if readiness.interactiveState == .active && !readiness.isSystemSleepingOrDarkWake {
                let probed = dispState()
                if probed != .active { readiness.interactiveState = probed }
            }
        } else {
            readiness = StageSessionReadiness(interactiveState: dispState())
        }
        if readiness.interactiveState == .displayAsleepUnlocked && !readiness.isSystemSleepingOrDarkWake {
            if let override = isParkedOnVirtualStageOverride {
                let parked = await override()
                let held = await hasRecallHold()
                let modalBlocked = await hasOpenBlockingWindowModal()
                readiness.isStageParkedForHeadlessOrAsleepUI = parked && !held && !modalBlocked
            } else if readiness.isStageParkedForHeadlessOrAsleepUI,
                windowPositioner is LiveGeminiWindowPositioner
            {
                if let running = ax.isAXTrusted() ? ax.runningApp() : nil,
                    !FocusGuard.isAppHidden(running), !running.isHidden,
                    let win = await resolveAccessibleWindow(
                        pid: running.processIdentifier, allowUnminimize: false)
                {
                    if await hasNonDeleteOpenModal(
                        appEl: ax.appElement(for: running.processIdentifier), window: win)
                    {
                        readiness.isStageParkedForHeadlessOrAsleepUI = false
                    }
                } else {
                    readiness.isStageParkedForHeadlessOrAsleepUI = false
                }
            }
        }
        return SessionExecutionCapability(readiness: readiness)
    }

    public func sessionInteractiveState() async -> SessionInteractiveState {
        (await sessionExecutionCapability()).interactiveState
    }

    // MARK: - Slot Folder Affinity, Stage Directives & Foreground / Unread-Dot Primitives

    internal static func resolveUnambiguousAuthorizedPath(
        forAttachedChipName chipName: String?, authorizedFolders: [AuthorizedFolderEntry]
    ) -> String? {
        guard let trimmed = chipName?.nonEmptyTrimmed else { return nil }
        let matches = authorizedFolders.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        return matches.count == 1 ? BookmarkReader.normalizePath(matches[0].path) : nil
    }

    internal func recordAttachedFolderForTesting(_ folderPath: String?, pid: pid_t) async {
        await state.setLastAttachedFolder(folderPath, for: pid)
    }

    internal func cachedAttachedFolder(for pid: pid_t) async -> String? {
        await state.lastAttachedFolder(for: pid)
    }

    internal func resolveAttachedFolderHint(pid: pid_t?, passiveChipProbe: () async -> String?) async
        -> String?
    {
        guard let pid, pid > 0 else { return nil }
        if let cached = await state.lastAttachedFolder(for: pid) { return cached }
        guard let chipName = await passiveChipProbe(),
            let resolved = Self.resolveUnambiguousAuthorizedPath(
                forAttachedChipName: chipName, authorizedFolders: folderProvider())
        else { return nil }
        await state.setLastAttachedFolder(resolved, for: pid)
        return resolved
    }

    private func liveVisibleGeminiWindow() async -> AXUIElement? {
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running) else {
            return nil
        }
        return await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
    }

    private func hasForegroundTempChatOrDraft(in window: AXUIElement) -> Bool {
        isRightPaneShowingUserTemporaryChat(in: window) || hasUnsentUserComposerDraft(in: window)
    }

    public func currentAttachedFolderHint() async -> String? {
        let running = ax.runningApp()
        return await resolveAttachedFolderHint(pid: running?.processIdentifier) {
            guard let window = await liveVisibleGeminiWindow(),
                let snap = try? await snap(rightPane(in: window), maxDepth: 6)
            else { return nil }
            return GeminiSelectors.detectAttachedFolderName(in: snap)
        }
    }

    internal func resolveAccessibleWindow(pid: pid_t, allowUnminimize: Bool = true) async
        -> AXUIElement?
    {
        if let cachedWin = await state.cachedWindow(for: pid),
            ax.isWindowElementAlive(cachedWin.element)
        {
            if allowUnminimize || !ax.isWindowMinimized(cachedWin.element) {
                return cachedWin.element
            }
        }
        guard
            let found = try? await ax.findMainWindow(
                appEl: ax.appElement(for: pid), maxAttempts: 1, allowUnminimize: allowUnminimize)
        else {
            return nil
        }
        await state.setCachedWindow(AXElementHandle(found), pid: pid)
        return found
    }

    public func isGeminiWindowFrontmost() async -> Bool { windowPositioner.isGeminiFrontmost() }

    public func hasRecallHold() async -> Bool {
        (await stageController?.handle(.status))?.status?.recallHoldReason != nil
    }

    internal func hasNonDeleteOpenModal(appEl: AXUIElement, window: AXUIElement) async -> Bool {
        for modal in ax.findOpenModalContainers(appEl: appEl, window: window) {
            if !(await isLiveSidebarDeleteModal(modal)) { return true }
        }
        return false
    }

    public func hasOpenBlockingWindowModal() async -> Bool {
        guard ax.isAXTrusted(), let running = ax.runningApp(),
            let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
        else { return false }
        return await hasNonDeleteOpenModal(appEl: ax.appElement(for: running.processIdentifier), window: window)
    }

    public func isGeminiParkedOnVirtualStage() async -> Bool {
        if let override = isParkedOnVirtualStageOverride {
            return await override()
        }
        guard let snap = (await stageController?.handle(.status))?.status else { return false }
        return snap.activeMode == .virtualStage && snap.isGeminiParked
            && snap.windowState == .cloakedOnStage
    }

    public func isWindowUnparkedOnMainWithStageEnabled() async -> Bool {
        guard let snap = (await stageController?.handle(.status))?.status else { return false }
        return snap.activeMode == .virtualStage && !snap.isGeminiParked
            && snap.windowState != .cloakedOnStage
    }

    internal enum SidebarDraftDisposition: Sendable, Equatable {
        case clear
        case skipConversation(String)
        case yieldAllWithoutEscape
    }

    internal static func evaluateSidebarDraftDisposition(
        hasUnsentDraft: Bool, selectedConversationId: String?
    ) -> SidebarDraftDisposition {
        guard hasUnsentDraft else { return .clear }
        let selected = selectedConversationId?.trimmed ?? ""
        return selected.isEmpty ? .yieldAllWithoutEscape : .skipConversation(selected)
    }

    internal func currentSidebarDraftDisposition(
        in window: AXUIElement, fallbackSelectedConversationId: String? = nil
    ) -> SidebarDraftDisposition {
        guard hasUnsentUserComposerDraft(in: window) else { return .clear }
        let sel = readSelectedSidebarConversationId(in: window) ?? fallbackSelectedConversationId
        return Self.evaluateSidebarDraftDisposition(hasUnsentDraft: true, selectedConversationId: sel)
    }

    internal func shouldDeferGlobalSidebarCleanup(in window: AXUIElement) -> Bool {
        isRightPaneShowingUserTemporaryChat(in: window)
            || currentSidebarDraftDisposition(in: window) == .yieldAllWithoutEscape
    }

    internal var isSessionHardFrozen: Bool {
        screenLockReader() || (stageController?.isFrozenBySystemSleepOrScreenLock == true)
    }

    internal func shouldAbortSidebarCleanup(_ shouldAbort: (@Sendable () async -> Bool)?) async -> Bool {
        if Task.isCancelled || windowPositioner.isGeminiFrontmost() || isSessionHardFrozen { return true }
        return (await shouldAbort?()) == true
    }

    internal func recordSubmissionForTesting(
        conversationId: String, promptPrefix: String? = nil, promptTail: String? = nil,
        runNonce: String? = nil, folder: String? = nil, pid: pid_t? = nil,
        beforeSidebarIDs: Set<String> = []
    ) async {
        await state.recordSubmission(
            conversationId: conversationId, promptPrefix: promptPrefix, promptTail: promptTail,
            runNonce: runNonce, folder: folder, pid: pid, beforeSidebarIDs: beforeSidebarIDs)
    }

    internal func migrateConversationIdForTesting(from oldId: String, to newId: String) async {
        await state.migrateConversationId(from: oldId, to: newId)
    }

    internal func metaPromptPrefixForTesting(_ conversationId: String) async -> String? {
        await state.meta(for: conversationId)?.promptPrefix
    }

    internal func evaluateBackgroundSidebarCleanupAllowed(
        isUserTempChatOrDraft: () async -> Bool = { false }
    ) async -> Bool {
        guard !windowPositioner.isGeminiFrontmost(),
            (await sessionExecutionCapability()).allowsUIAutomation
        else { return false }
        guard (await stageController?.handle(.status))?.status?.recallHoldReason == nil else {
            return false
        }
        return !(await isUserTempChatOrDraft())
    }

    internal func hasUnsentUserComposerDraft(in window: AXUIElement) -> Bool {
        guard let composer = findComposerLiveElement(in: rightPane(in: window))
            ?? findComposerLiveElement(in: window)
        else { return false }
        return GeminiSelectors.hasUnsentComposerDraft(ax.readShallowNode(composer))
    }

    internal func canPerformBackgroundSidebarCleanupLocked(in window: AXUIElement) async -> Bool {
        await evaluateBackgroundSidebarCleanupAllowed {
            self.shouldDeferGlobalSidebarCleanup(in: window)
        }
    }

    internal func evaluateForegroundUserActivity(hidIdleSeconds: Double, probeDraft: () async -> Bool)
        async -> Bool
    {
        guard windowPositioner.isGeminiFrontmost() else { return false }
        return
            (hidIdleSeconds.isFinite && hidIdleSeconds >= 0.0
            && hidIdleSeconds < Self.foregroundActiveHIDIdleThresholdSeconds) ? true : await probeDraft()
    }

    public func isUserActivelyUsingGeminiForeground() async -> Bool {
        await evaluateForegroundUserActivity(hidIdleSeconds: Self.liveHIDIdleSeconds()) {
            guard windowPositioner is LiveGeminiWindowPositioner,
                let window = await liveVisibleGeminiWindow()
            else { return false }
            return hasForegroundTempChatOrDraft(in: window)
        }
    }

    internal struct GenerationProbeContext: Sendable {
        var conversationId: String
        var axTrusted: Bool
        var appRunning: Bool
        var windowAccessible: Bool
        var hasBlockingModal: Bool
        var windowHydrated: Bool
        var alreadySelectedInMainPane: Bool
        var deferredForegroundOrDraft: Bool
    }

    internal static func hasInlineApprovalPending(in trailingNodes: [AXNode]) -> Bool {
        guard !trailingNodes.isEmpty else { return false }
        let wrapped = AXNode(role: "AXGroup", children: trailingNodes)
        let rows = GeminiSelectors.collectMessageRows(from: wrapped)
        let target =
            rows.isEmpty
            ? trailingNodes
            : GeminiSelectors.sliceTrailingAssistantRows(from: rows).filter {
                !GeminiSelectors.isDisclaimerOrEmptyRow($0)
            }
        guard !target.isEmpty else { return false }
        let hasCopy = !rows.isEmpty && GeminiSelectors.hasResponseCopyButton(in: target)
        return GeminiSelectors.findApprovalInfo(in: target, requireCompactConsentContext: hasCopy) != nil
    }

    internal static func classifyHydratedPaneProbe(
        paneHydrated: () -> Bool, hasStopButton: () -> Bool, trailingRows: () -> [AXNode] = { [] }
    ) -> ConversationGenerationProbe {
        if hasStopButton() { return .generating }
        guard paneHydrated() else { return .indeterminate(reason: "pane_unhydrated") }
        return hasInlineApprovalPending(in: trailingRows())
            ? .indeterminate(reason: "inline_approval_pending") : .notGenerating
    }

    internal static func evaluatePreSelectionGenerationProbe(
        _ ctx: GenerationProbeContext, paneHydrated: () -> Bool, hasStopButton: () -> Bool,
        trailingRows: () -> [AXNode] = { [] }
    ) -> ConversationGenerationProbe? {
        let cleanId = ctx.conversationId.trimmed
        if cleanId.isEmpty { return .indeterminate(reason: "empty_conversation_id") }
        if cleanId.hasPrefix("pending-") { return .indeterminate(reason: "pending_conversation_id") }
        guard ctx.axTrusted else { return .indeterminate(reason: "ax_untrusted") }
        guard ctx.appRunning else { return .notGenerating }
        guard ctx.windowAccessible else { return .indeterminate(reason: "window_unavailable") }
        if ctx.hasBlockingModal { return .indeterminate(reason: "modal_blocking_window") }
        guard ctx.windowHydrated else { return .indeterminate(reason: "window_unhydrated") }
        if ctx.alreadySelectedInMainPane {
            return classifyHydratedPaneProbe(
                paneHydrated: paneHydrated, hasStopButton: hasStopButton, trailingRows: trailingRows)
        }
        if ctx.deferredForegroundOrDraft { return .deferredForeground }
        return nil
    }

    public func isConversationGenerating(_ conversationId: String) async -> Bool {
        await probeConversationGeneration(conversationId) == .generating
    }

    public func releaseRecallHold(reason: String?) async {
        _ = await stageController?.handle(.releaseHold(reason: reason))
    }

    public func parkWindowOnStageIfEnabled() async {
        guard (await sessionExecutionCapability()).allowsDisplayTopologyMutation else { return }
        if await isUserActivelyUsingGeminiForeground() { return }
        if stagePrefsStore?.loadSavedPrefs()?.backend == StageBackendPreference.none { return }
        guard let snap = (await stageController?.handle(.status))?.status, snap.daemonRunning,
            snap.recallHoldReason == nil, !snap.isGeminiParked,
            snap.stagePrefs?.backend != StageBackendPreference.none
        else { return }
        let stageEligible =
            (snap.activeMode == .virtualStage)
            || (snap.virtualDisplayAvailable
                && snap.degradedReason != StageFallbackReason.manualStageOff.rawValue)
        if stageEligible { _ = await stageController?.handle(.park(respectRecallHold: true)) }
    }

    public func recallWindowToMainDisplay(reason: String) async {
        let cap = await sessionExecutionCapability()
        if reason == "needs_approval" && !cap.allowsDisplayTopologyMutation {
            guard let stageController else { return }
            _ = await stageController.handle(.recall(reason: reason))
            return
        }
        guard cap.allowsDisplayTopologyMutation else { return }
        if reason == "needs_approval" || reason == "setup", let running = ax.runningApp(),
            running.isHidden
        {
            _ = running.unhide()
        }
        if (await stageController?.handle(.recall(reason: reason)))?.ok == true { return }
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0,
            winFrame.height > 0,
            let mainDisplay = displayController.onlineDisplays().first(where: \.isMain)
                ?? displayController.onlineDisplays().first,
            !StageTopologyPlanner.isWindowFullyContained(winFrame, within: mainDisplay.frame, inset: 0.0)
        else { return }
        _ = windowPositioner.setGeminiWindowOrigin(
            StageTopologyPlanner.computeRecallWindowOrigin(
                mainFrame: mainDisplay.frame, windowSize: winFrame.size))
    }

    public func rescueWindowIfOffscreen() async {
        guard (await sessionExecutionCapability()).allowsDisplayTopologyMutation,
            let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.isValidPositive
        else { return }
        let onlineFrames = displayController.onlineDisplays().map(\.frame).filter(\.isValidPositive)
        if !onlineFrames.isEmpty
            && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: onlineFrames)
        {
            await recallWindowToMainDisplay(reason: "offscreen_rescue")
        }
    }

    internal func ensureTaskFolder(
        _ folder: String?, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws -> String? {
        let trimmedFolder = folder?.trimmed
        var authorizedFolders = folderProvider()
        let targetEntry: AuthorizedFolderEntry?
        if let trimmedFolder, !trimmedFolder.isEmpty {
            do {
                targetEntry = try BookmarkReader.validateAuthorizedFolder(
                    trimmedFolder, authorizedFolders: authorizedFolders)
            } catch DriverError.unauthorizedFolder {
                BookmarkReader.invalidateLiveCache()
                authorizedFolders = folderProvider()
                targetEntry = try BookmarkReader.validateAuthorizedFolder(
                    trimmedFolder, authorizedFolders: authorizedFolders)
            }
        } else {
            targetEntry = nil
        }
        let rightPane = rightPane(in: window)
        let currentAttached = GeminiSelectors.detectAttachedFolderName(
            in: try await snap(rightPane, maxDepth: 6))
        if let targetEntry,
            GeminiSelectors.canFastSkipAttachedFolder(
                currentAttachedName: currentAttached, targetFolder: targetEntry,
                authorizedFolders: authorizedFolders)
        {
            await state.setLastAttachedFolder(targetEntry.path, for: pid)
            return targetEntry.path
        }
        if currentAttached != nil {
            await state.setLastAttachedFolder(nil, for: pid)
            if let removeBtn = findFirst(in: rightPane, maxDepth: 6, matching: {
                $0.role == "AXButton" && ["remove", "移除"].contains(($0.primaryLabel ?? "").lowercased())
            }) {
                _ = ax.press(removeBtn)
                _ = await TurnObserver.waitForChange(pid: pid, element: rightPane, timeout: 0.3)
            }
        }
        guard let targetEntry else { return nil }
        let findFolderBtn: () -> AXUIElement? = {
            self.findFirst(in: self.rightPane(in: window), maxDepth: 6) {
                $0.role == "AXButton"
                    && ["folder", "folders", "文件夹"].contains(($0.primaryLabel ?? "").lowercased())
            }
        }
        guard let activeFolderBtn = findFolderBtn() else {
            throw DriverError.unavailable("Gemini task-mode folder attach button not found.")
        }
        let normalizedTarget = BookmarkReader.normalizePath(targetEntry.path)
        let isFolderChipMounted: () async -> Bool = {
            guard let paneSnap = try? await self.snap(self.rightPane(in: window), maxDepth: 6),
                let attachedChip = GeminiSelectors.detectAttachedFolderName(in: paneSnap)
            else { return false }
            return GeminiSelectors.canFastSkipAttachedFolder(
                currentAttachedName: attachedChip, targetFolder: targetEntry,
                authorizedFolders: authorizedFolders)
        }
        do {
            try await openMenuAndPressMatchedItem(
                initialButton: activeFolderBtn,
                refreshButton: findFolderBtn,
                requirePathValue: true,
                itemMatches: {
                    GeminiSelectors.matchFolderMenuItem($0, normalizedTargetPath: normalizedTarget)
                },
                notFoundError: DriverError.unauthorizedFolder(
                    "Folder '\(targetEntry.path)' was not found in Gemini.app's Folder attach menu."),
                pressFailedMessage: {
                    "Failed to select folder '\(targetEntry.path)' in Gemini.app menu (AXError \($0.rawValue))."
                },
                settleNanoseconds: 15_000_000,
                verifyEffect: isFolderChipMounted,
                in: window, appEl: appEl, pid: pid)
        } catch let err as DriverError {
            if case .unauthorizedFolder = err { BookmarkReader.invalidateLiveCache() }
            throw err
        }
        let chipAppeared = try await Self.awaitCondition(timeout: 1.8, pollNanoseconds: 75_000_000) {
            () -> Bool? in
            await isFolderChipMounted() ? true : nil
        }
        guard chipAppeared == true else {
            throw DriverError.submissionFailed(
                "Selected folder '\(targetEntry.path)' in menu but attached folder chip did not appear.")
        }
        await state.setLastAttachedFolder(targetEntry.path, for: pid)
        return targetEntry.path
    }
    @discardableResult
    internal func clampWindowForPopupMenuIfNeeded(
        force: Bool = false, settleNanoseconds: UInt64 = 40_000_000
    ) async -> Bool {
        guard (await sessionExecutionCapability()).allowsDisplayTopologyMutation,
            let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.isValidPositive
        else { return false }
        let displays = displayController.onlineDisplays().filter(\.frame.isValidPositive)
        guard !displays.isEmpty else { return false }
        var lockedStage: DisplayInfo?
        if let stageController {
            let snap = await stageController.statusSnapshot(daemonRunning: true)
            if snap.activeMode == .virtualStage,
                snap.isGeminiParked || snap.windowState == .cloakedOnStage,
                snap.recallHoldReason == nil, !windowPositioner.isGeminiFrontmost(),
                let sDisp = snap.stageDisplay
            {
                lockedStage = displays.first { $0.id == sDisp.id }
            }
        }
        let visibleMain = windowPositioner.visibleMainDisplayFrame()
        func effectiveBoundsAndInset(for disp: DisplayInfo) -> (bounds: StageRect, inset: Double) {
            let bounds =
                (disp.isMain
                    ? visibleMain.flatMap { ($0.isValidPositive && disp.frame.intersects($0)) ? $0 : nil } : nil)
                ?? disp.frame
            let pad = StageTopologyPlanner.safeWindowInset * 2.0
            let fits =
                bounds.width >= StageWindowPrefsStore.minimumValidWidth + pad
                && bounds.height >= StageWindowPrefsStore.minimumValidHeight + pad
            return (bounds, fits ? StageTopologyPlanner.safeWindowInset : 0.0)
        }
        let isContained =
            !StageTopologyPlanner.isWindowOffscreen(
                windowFrame: winFrame, onlineDisplayFrames: displays.map(\.frame))
            && (lockedStage.map {
                StageTopologyPlanner.isWindowFullyContained(
                    winFrame, within: $0.frame, inset: StageTopologyPlanner.safeWindowInset)
            }
                ?? displays.contains {
                    let spec = effectiveBoundsAndInset(for: $0)
                    return StageTopologyPlanner.isWindowFullyContained(
                        winFrame, within: spec.bounds, inset: spec.inset)
                })
        guard force || !isContained else { return false }

        func overlapArea(_ rect: StageRect) -> Double {
            max(0.0, min(winFrame.maxX, rect.maxX) - max(winFrame.minX, rect.minX))
                * max(0.0, min(winFrame.maxY, rect.maxY) - max(winFrame.minY, rect.minY))
        }
        let targetDisplay =
            lockedStage ?? displays.first(where: { $0.frame.contains(winFrame.center) })
            ?? displays.max(by: { overlapArea($0.frame) < overlapArea($1.frame) }).flatMap({
                $0.frame.intersects(winFrame) ? $0 : nil
            })
            ?? displays.first(where: \.isMain) ?? displays[0]
        let (clampBounds, inset) = effectiveBoundsAndInset(for: targetDisplay)
        let stageTopClearance = StageTopologyPlanner.initialTopClearance(
            isMainDisplay: targetDisplay.isMain, bounds: clampBounds, inset: inset)
        func runClampPass(
            currentSize: StageSize, preferredOrigin: StagePoint, topReserve: Double,
            useEffectiveSize: Bool
        ) async -> (contained: Bool, originUsed: StagePoint, liveFrame: StageRect?) {
            let maxSafe = StageTopologyPlanner.maxSafeWindowSize(
                within: clampBounds, inset: inset, topClearance: topReserve)
            let passFit = StageSize(
                width: min(currentSize.width, maxSafe.width),
                height: min(currentSize.height, maxSafe.height))
            var sizeForOrigin = passFit
            if currentSize.width > maxSafe.width + 0.5 || currentSize.height > maxSafe.height + 0.5 {
                let resized = windowPositioner.setGeminiWindowSize(passFit)
                if useEffectiveSize && !resized { sizeForOrigin = currentSize }
            } else if useEffectiveSize {
                sizeForOrigin = currentSize
            }
            let targetOrigin = StageTopologyPlanner.clampOriginWithTopClearance(
                sizeForOrigin, within: clampBounds, preferredOrigin: preferredOrigin,
                inset: inset, topClearance: topReserve,
                applyTopClearance: useEffectiveSize && !targetDisplay.isMain)
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if settleNanoseconds > 0 { try? await Task.sleep(nanoseconds: settleNanoseconds) }
            let after = windowPositioner.readGeminiWindowFrame()
            return (
                after.map {
                    StageTopologyPlanner.isWindowFullyContained($0, within: clampBounds, inset: inset)
                } ?? false, targetOrigin, after
            )
        }
        let first = await runClampPass(
            currentSize: winFrame.size, preferredOrigin: winFrame.origin, topReserve: stageTopClearance,
            useEffectiveSize: false)
        if first.contained { return true }
        guard let afterFirst = first.liveFrame else { return false }
        let refinedTop = StageTopologyPlanner.refinedObservedTopClearance(
            afterFrame: afterFirst, bounds: clampBounds,
            currentTopClearance: stageTopClearance, inset: inset)
        let second = await runClampPass(
            currentSize: afterFirst.size, preferredOrigin: first.originUsed,
            topReserve: refinedTop, useEffectiveSize: true)
        return second.contained
    }

    internal func driveFolderPopupSelection<Button, Item>(
        initialButton: Button,
        maxAttempts: Int? = nil,
        pollIntervalsNanoseconds: [UInt64] = folderMenuPollIntervalsNanoseconds,
        preOpenSettleNanoseconds: UInt64 = 40_000_000,
        retrySettleNanoseconds: UInt64 = 60_000_000,
        mouseClickBackoffNanoseconds: UInt64 = 160_000_000,
        recentMouseClickAgeSeconds: () -> Double = { GeminiDriver.recentGlobalMouseClickSeconds() },
        refreshButton: () -> Button?,
        openMenu: (Button) -> AXAsyncPressToken,
        pollMenu: (Button) -> (menuCount: Int, matchedItem: Item?),
        cleanupFailedAttempt: (Button, AXAsyncPressToken) -> Void
    ) async throws -> (matchedItem: Item?, finalButton: Button, finalToken: AXAsyncPressToken?) {
        let result: (matchedItem: Item?, finalButton: Button, finalToken: AXAsyncPressToken?)? =
            try await Self.drivePopupMenuLoop(
                initialButton: initialButton,
            initialMaxAttempts: maxAttempts ?? 2,
            expandToThreeOnFlashKill: maxAttempts == nil,
            pollIntervalsNanoseconds: pollIntervalsNanoseconds,
            mouseClickBackoffNanoseconds: mouseClickBackoffNanoseconds,
            recentMouseClickAgeSeconds: recentMouseClickAgeSeconds,
            clampBeforeAttempt: { force in
                await self.clampWindowForPopupMenuIfNeeded(
                    force: force,
                    settleNanoseconds: force ? retrySettleNanoseconds : preOpenSettleNanoseconds)
            },
            refreshButton: refreshButton,
            openMenu: openMenu,
            pollMenu: pollMenu,
            cleanupAttempt: cleanupFailedAttempt
        ) { attempt, attemptLimit, button, token, _, lastMenuCount, matchedItem in
            if let matchedItem { return .finish((matchedItem, button, token)) }
            if lastMenuCount == 0 && attempt + 1 < attemptLimit { return .retryOrFail }
            return .finish((nil, button, token))
        }
        return result ?? (nil, initialButton, nil)
    }
}
