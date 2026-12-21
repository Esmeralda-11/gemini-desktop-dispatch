@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

extension VirtualStageManager {
    public func parkGeminiWindow(respectRecallHold: Bool = false) async -> StageOutcome {
        await withStageTransaction {
            await parkGeminiWindowLocked(respectRecallHold: respectRecallHold)
        }
    }

    internal func parkGeminiWindowLocked(respectRecallHold: Bool) async -> StageOutcome {
        let prefs = reloadStagePrefsIfStored()
        let initialDisplays = displayController.onlineDisplays()
        let sessionState = sessionInteractiveState(for: initialDisplays)
        guard sessionState == .active else {
            return outcome(
                "Deferred window park while session is '\(sessionState.rawValue)'.")
        }
        let initialIsHeadless = viewerDisplays(in: initialDisplays).isEmpty
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame, !initialIsHeadless {
            _ = recordMainScreenWindowFrameIfValid(initialFrame)
        }
        if prefs.backend == .none {
            return outcome(
                ok: respectRecallHold,
                respectRecallHold
                    ? "Skipped automatic park because virtual stage is persistently disabled (backend=none)."
                    : "Virtual stage is persistently disabled (backend=none), "
                        + "run `gdd stage on` to re-enable.",
                code: respectRecallHold ? nil : "STAGE_DISABLED_BY_PREFS",
                state: .backgroundMain)
        }
        if respectRecallHold {
            if degradedReason == "manual_stage_off" {
                return outcome(
                    "Skipped automatic park because virtual stage was manually stopped (stage-off).",
                    state: .backgroundMain)
            }
            if let hold = recallHoldReason {
                return outcome(
                    "Skipped automatic park while primary-display recall hold is active (\(hold)).",
                    state: .pinnedForHuman)
            }
            if !initialIsHeadless && windowPositioner.isGeminiFrontmost() {
                return outcome(
                    "Skipped automatic park because Gemini.app is currently frontmost.",
                    state: Self.isParked(initialFrame, on: effectiveStageDisplay(in: initialDisplays))
                        ? .cloakedOnStage : .foregroundMain)
            }
        }
        recallHoldReason = nil
        let ensureResp = await ensureStageLocked(requestedWindowSize: initialFrame?.size)
        guard ensureResp.ok else { return ensureResp }
        guard let winFrame = windowPositioner.readGeminiWindowFrame() ?? initialFrame else {
            return outcome(
                ok: false,
                "Gemini.app has no accessible main window to park.",
                code: "GEMINI_WINDOW_UNAVAILABLE")
        }
        let liveDisplays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: liveDisplays)
        let liveViewers = viewerDisplays(in: liveDisplays)
        guard let stageDisplay = effectiveStageDisplay(in: liveDisplays) else {
            let fallbackMainID =
                liveViewers.first?.id ?? mainDisplay(in: liveDisplays)?.id ?? expectedMainDisplayID
            return setStage(
                mainID: fallbackMainID,
                lease: .none,
                degraded: .stageBecameMainDisplay,
                msg: "Virtual stage display collided with main display, degraded to keep_behind.")
        }
        if leaseMode == .headlessCanvas { noteHeadlessCanvasActivity() }
        if Self.isParked(winFrame, on: stageDisplay) {
            return outcome(
                "Gemini.app window is already parked on virtual stage.", state: .cloakedOnStage)
        }
        let parked = await relocateWindow(initialFrame: winFrame, stageFrame: stageDisplay.frame)
        degradedReason = parked ? nil : StageFallbackReason.windowParkVerificationFailed.rawValue
        return outcome(
            ok: parked,
            parked
                ? "Parked and verified Gemini.app window on virtual stage."
                : "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            code: degradedReason,
            state: parked ? .cloakedOnStage : .degradedKeepBehind)
    }

    public func recallGeminiWindow(reason: String? = nil) async -> StageOutcome {
        await withStageTransaction {
            await bringWindowToMainLocked(summonSource: nil, reason: reason)
        }
    }

    public func summonToMainDisplay(source: String = "summon") async -> StageOutcome {
        await withStageTransaction {
            await bringWindowToMainLocked(summonSource: source, reason: nil)
        }
    }

    @discardableResult
    public func summonToMainDisplayPreservingRecallHold(source: String) async -> StageOutcome {
        await withStageTransaction {
            await summonToMainDisplayPreservingRecallHoldLocked(source: source)
        }
    }

    private func summonToMainDisplayPreservingRecallHoldLocked(source: String) async -> StageOutcome {
        if let existingHold = recallHoldReason {
            return await bringWindowToMainLocked(summonSource: nil, reason: existingHold)
        }
        return await bringWindowToMainLocked(summonSource: source, reason: nil)
    }

    @discardableResult
    public func summonIfFrontmostAndParkedWhileIdle(
        source: String = "foreground_parked_fallback"
    ) async -> StageOutcome? {
        await withStageTransaction {
            await summonIfFrontmostAndParkedWhileIdleLocked(source: source)
        }
    }

    private func summonIfFrontmostAndParkedWhileIdleLocked(source: String) async -> StageOutcome? {
        guard activeMode == .virtualStage,
            leaseMode == .isolatedStage,
            !isWindowTransactionInFlight,
            automationState.probeState() == .idle,
            windowPositioner.isGeminiFrontmost()
        else {
            return nil
        }
        let displays = displayController.onlineDisplays()
        guard sessionInteractiveState(for: displays) == .active,
            !viewerDisplays(in: displays).isEmpty,
            let stageDisp = isolatedStage(in: displays),
            let winFrame = windowPositioner.readGeminiWindowFrame(),
            Self.isParked(winFrame, on: stageDisp) || stageDisp.frame.contains(winFrame.center)
        else {
            return nil
        }
        return await summonToMainDisplayPreservingRecallHoldLocked(source: source)
    }

    public func releaseRecallHold(reason: String? = nil) -> StageOutcome {
        if let f = reason?.trimmingCharacters(in: .whitespacesAndNewlines),
            !f.isEmpty,
            let h = recallHoldReason,
            h != f
        {
            return outcome("Recall hold '\(h)' did not match '\(f)', hold retained.")
        }
        recallHoldReason = nil
        return outcome(
            "Released primary-display recall hold.",
            state: statusSnapshot(daemonRunning: daemonPID != nil).isGeminiParked
                ? .cloakedOnStage : resolvedUnparkedState())
    }

    /// Edge-triggered wake / unlock self-healing:
    /// 1. Clears eligible sleep/lock latches and arms a 15s window for late DP HPD arrival.
    /// 2. Stays strictly frozen if the session is still locked or all human displays remain asleep.
    /// 3. Reconciles topology, rebuilds any missing virtual stage when enabled, and auto-reparks
    ///    ONLY when `recallHoldReason == nil && !windowPositioner.isGeminiFrontmost()`.
    @discardableResult
    public func healStageAfterWakeOrUnlock(reason: String) async -> StageOutcome {
        await withStageTransaction {
            var displays = displayController.onlineDisplays()
            if Self.isExplicitWakeOrUnlockReason(reason) {
                armPendingWakeHealWindow()
                clearWakeOrUnlockLatchesIfEligible(reason: reason, displays: displays)
            }
            let sessionState = sessionInteractiveState(for: displays)
            guard sessionState == .active else {
                return outcome(
                    "Deferred wake/unlock stage self-heal while session is '\(sessionState.rawValue)' (\(reason))."
                )
            }
            let reconciled = await reconcileTopologyAfterSystemEventLocked(reason: reason)
            let prefs = reloadStagePrefsIfStored()
            if prefs.backend == .none || degradedReason == "manual_stage_off" {
                clearPendingWakeHealWindow()
                return reconciled
            }
            displays = displayController.onlineDisplays()
            let viewers = viewerDisplays(in: displays)
            if viewers.isEmpty {
                guard isLiveRenderDemandActive() else { return reconciled }
                _ = await ensureStageLocked(
                    requestedWindowSize: windowPositioner.readGeminiWindowFrame()?.size)
                if recallHoldReason == nil,
                    !windowPositioner.isGeminiFrontmost(),
                    windowPositioner.readGeminiWindowFrame() != nil
                {
                    return await parkGeminiWindowLocked(respectRecallHold: true)
                }
                return outcome("Restored on-demand headless canvas after '\(reason)'.")
            }
            clearPendingWakeHealWindow()
            guard displayController.isVirtualDisplayAvailable else { return reconciled }
            if isolatedStage(in: displays) == nil {
                let rebuilt = await ensureStageLocked(
                    requestedWindowSize: windowPositioner.readGeminiWindowFrame()?.size)
                if !rebuilt.ok { return rebuilt }
            }
            if recallHoldReason == nil,
                !windowPositioner.isGeminiFrontmost(),
                windowPositioner.readGeminiWindowFrame() != nil
            {
                return await parkGeminiWindowLocked(respectRecallHold: true)
            }
            return outcome("Completed wake/unlock stage self-heal (\(reason)).")
        }
    }

    @discardableResult
    public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageOutcome {
        await withStageTransaction {
            await reconcileTopologyAfterSystemEventLocked(reason: reason)
        }
    }

    @discardableResult
    internal func reconcileTopologyAfterSystemEventLocked(reason: String) async -> StageOutcome {
        let entryFreezeGeneration = currentTopologyReconfigurationFreezeGeneration
        defer {
            if entryFreezeGeneration != 0 {
                endTopologyReconfigurationFreeze(generation: entryFreezeGeneration)
            }
        }

        var displays = displayController.onlineDisplays()
        clearWakeOrUnlockLatchesIfEligible(reason: reason, displays: displays)
        let sessionState = sessionInteractiveState(for: displays)
        guard sessionState == .active else {
            refreshCursorFenceGeometry()
            return outcome(
                "Skipped stage topology reconcile while session is '\(sessionState.rawValue)' (\(reason))."
            )
        }

        var actions: [String] = []
        var viewers = viewerDisplays(in: displays)

        if activeStageDisplayID != nil, activeStage(in: displays) == nil {
            await teardownOwned(mainID: viewers.first?.id)
            actions.append("invalidated_offline_stage")
            displays = displayController.onlineDisplays()
            viewers = viewerDisplays(in: displays)
        }

        if viewers.isEmpty {
            if let owned = ownedStageAllocation,
                displays.contains(where: { $0.id == owned.displayID })
            {
                if isLiveRenderDemandActive() {
                    noteHeadlessCanvasActivity()
                    let preWin = windowPositioner.readGeminiWindowFrame()
                    let res = await provisionHeadlessCanvasLocked(
                        in: displays,
                        relocateFrom: preWin,
                        requireExistingOwned: true)
                    if let tag = res.actionTag { actions.append(tag) }
                } else if !(leaseMode == .isolatedStage && hasPendingWakeHealWindow) {
                    await teardownOwned(mainID: nil, settle: true)
                    actions.append("destroyed_stage_on_headless_idle")
                }
            }
            refreshCursorFenceGeometry()
            let joined = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
            return outcome("Reconciled stage topology after '\(reason)' (\(joined)).")
        }

        if let stageDisp = activeStage(in: displays),
            let owned = ownedStageAllocation,
            owned.displayID == stageDisp.id
        {
            let targetWinSize =
                windowPositioner.readGeminiWindowFrame()?.size
                ?? StageDisplayConstants.defaultWindowSize
            let migrated = await provisionOrMigrateIsolatedStageLocked(
                displays: displays,
                viewers: viewers,
                targetSize: targetWinSize,
                exactSizeMatch: true,
                requireOnStageForRepark: false
            )
            if let tag = migrated.actionTag { actions.append(tag) }
            displays = displayController.onlineDisplays()
            viewers = viewerDisplays(in: displays)
        } else if degradedReason != nil && degradedReason != "manual_stage_off" && !viewers.isEmpty {
            degradedReason = nil
            if windowState == .degradedKeepBehind {
                windowState = resolvedUnparkedState()
            }
        }

        let onlineFrames = displays.filter {
            let role = $0.reclassified(ownedStageIDs: ownedDisplayIDSet()).role
            return role.isHumanViewer
                || ($0.id == activeStageDisplayID && effectiveStageDisplay(in: displays) != nil)
        }.map(\.frame).filter(\.isValidPositive)

        if let w = windowPositioner.readGeminiWindowFrame(),
            !onlineFrames.isEmpty,
            StageTopologyPlanner.isWindowOffscreen(windowFrame: w, onlineDisplayFrames: onlineFrames),
            let ok = await rescueToMainIfPossible(w, from: viewers, excludingOwned: true)
        {
            actions.append(ok ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
        }
        refreshCursorFenceGeometry()
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        let summary = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
        return outcome("Reconciled stage topology after '\(reason)' (\(summary)).")
    }

    internal func resolvedUnparkedState() -> StageWindowState {
        if recallHoldReason != nil { return .pinnedForHuman }
        if windowPositioner.isGeminiFrontmost() { return .foregroundMain }
        return (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
    }

    internal func bringWindowToMainLocked(summonSource: String?, reason: String?) async
        -> StageOutcome
    {
        let isSummon = (summonSource != nil)
        let displays = displayController.onlineDisplays()
        let viewers = viewerDisplays(in: displays)
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)

        if viewers.isEmpty {
            if !isSummon {
                recallHoldReason = (trimmed?.isEmpty == false) ? trimmed : "manual"
            }
            if let canvas = effectiveStageDisplay(in: displays),
                let curFrame = windowPositioner.readGeminiWindowFrame()
            {
                if !StageTopologyPlanner.isWindowFullyContained(
                    curFrame, within: canvas.frame, inset: 0.0)
                {
                    _ = await relocateWindow(
                        initialFrame: curFrame, stageFrame: canvas.frame, revealFirst: false)
                }
                return outcome(
                    "Headless environment active, kept Gemini.app window on headless canvas without raising.",
                    state: isSummon ? .backgroundMain : .pinnedForHuman)
            }
            return outcome(
                ok: false,
                "No online human viewer display available in headless environment.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }

        if isSummon { automationState.recordHumanSummon() }
        let tag = summonSource ?? reason ?? "manual"
        let endState: StageWindowState = isSummon ? .foregroundMain : .pinnedForHuman
        recallHoldReason = isSummon ? nil : ((trimmed?.isEmpty == false) ? trimmed : "manual")
        var currentFrame = windowPositioner.readGeminiWindowFrame()
        if !isSummon, currentFrame == nil {
            return outcome("No open Gemini.app window requires recall.", state: .pinnedForHuman)
        }
        guard
            let targetMain = selectRecallTargetDisplay(
                from: displays, excludingOwnedForTeardown: true)
        else {
            return outcome(
                ok: false,
                "No online primary display available.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        if isSummon, currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }
        guard let winFrame = currentFrame else {
            return outcome(
                "Summoned Gemini.app (\(tag)), no open window frame reported yet.",
                state: .foregroundMain)
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)
        if StageTopologyPlanner.isWindowFullyContained(
            winFrame, within: targetMain.frame, inset: 0.0)
        {
            if isSummon { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            return outcome(
                isSummon
                    ? "Gemini.app window is already on primary display (\(tag))."
                    : "Recalled and verified Gemini.app window on primary display.",
                state: endState)
        }
        guard
            await relocateWindow(
                initialFrame: winFrame,
                targetMain: targetMain,
                revealFirst: isSummon,
                persistIfUnset: isSummon)
        else {
            return outcome(
                ok: false,
                "Failed to verify Gemini.app window move onto primary display (\(tag)).",
                code: isSummon
                    ? "WINDOW_SUMMON_VERIFICATION_FAILED" : "WINDOW_RECALL_VERIFICATION_FAILED")
        }
        return outcome(
            isSummon
                ? "Summoned Gemini.app window to primary display (\(tag))."
                : "Recalled and verified Gemini.app window on primary display.",
            state: endState)
    }

    internal func relocateWindow(
        initialFrame: StageRect,
        stageFrame: StageRect? = nil,
        targetMain: DisplayInfo? = nil,
        revealFirst: Bool = false,
        syncUnparked: Bool = false,
        persistIfUnset: Bool = false
    ) async -> Bool {
        guard let bounds = targetMain?.frame ?? stageFrame else { return false }
        let inset = (targetMain == nil) ? StageTopologyPlanner.safeWindowInset : 0.0
        let desired: StageRect? = targetMain.map { main in
            let vis =
                windowPositioner.visibleMainDisplayFrame().flatMap {
                    ($0.width > 0 && $0.height > 0 && $0.intersects(main.frame)) ? $0 : nil
                } ?? fallbackVisibleMainFrame(main.frame)
            let sz = StageSize(
                width: min(initialFrame.width, vis.width),
                height: min(initialFrame.height, vis.height))
            return StageTopologyPlanner.clampFrame(
                lastMainScreenFrame
                    ?? (main.frame.contains(initialFrame.center)
                        ? initialFrame
                        : StageRect(
                            origin: StageTopologyPlanner.computeRecallWindowOrigin(
                                mainFrame: main.frame, windowSize: sz),
                            size: sz)),
                toVisibleMain: vis)
        }
        if let desired {
            if let savedMain = lastMainScreenFrame,
                !Self.approximatelyEqual(desired, savedMain, tolerance: 2.0)
            {
                transientClampedMainFrame = desired
            } else {
                transientClampedMainFrame = nil
            }
        }
        let resizeMain =
            desired.map {
                abs($0.width - initialFrame.width) > 0.5
                    || abs($0.height - initialFrame.height) > 0.5
            } ?? false
        var topClearance = (desired == nil && bounds.height > 440.0) ? max(inset, 38.0) : inset
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = uptimeNanosecondsProvider()
        }
        var verified = false
        var curSize = initialFrame.size
        if let d = desired,
            abs(d.x - initialFrame.x) <= 1.0,
            abs(d.y - initialFrame.y) <= 1.0,
            StageTopologyPlanner.isWindowFullyContained(initialFrame, within: bounds, inset: 0.0)
        {
            if resizeMain { _ = windowPositioner.setGeminiWindowSize(d.size) }
            if revealFirst { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            verified = true
        }
        for attempt in 0..<maxWindowMoveAttempts where !verified {
            let maxSafe = StageSize(
                width: max(StageWindowPrefsStore.minimumValidWidth, bounds.width - inset * 2.0),
                height: max(
                    StageWindowPrefsStore.minimumValidHeight,
                    bounds.height - topClearance - inset))
            if let d = desired, resizeMain {
                _ = windowPositioner.setGeminiWindowSize(d.size)
            } else if desired == nil,
                curSize.width > maxSafe.width || curSize.height > maxSafe.height,
                windowPositioner.setGeminiWindowSize(
                    StageSize(
                        width: min(curSize.width, maxSafe.width),
                        height: min(curSize.height, maxSafe.height)))
            {
                curSize = StageSize(
                    width: min(curSize.width, maxSafe.width),
                    height: min(curSize.height, maxSafe.height))
            }
            let targetOrigin: StagePoint
            if let d = desired {
                targetOrigin = d.origin
            } else {
                var parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(
                    stageFrame: bounds, windowSize: curSize)
                let minStageY = bounds.minY + topClearance
                let maxStageY = max(bounds.minY + inset, bounds.maxY - inset - curSize.height)
                if parkOrigin.y < minStageY {
                    parkOrigin.y = min(minStageY, maxStageY)
                }
                targetOrigin = parkOrigin
            }
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if revealFirst && attempt == 0 {
                _ = windowPositioner.revealAndRaiseGeminiWindow()
            }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame() {
                curSize = actual.size
                verified = StageTopologyPlanner.isWindowFullyContained(
                    actual, within: bounds, inset: inset)
                if !verified, desired == nil {
                    let onStageHorizontally =
                        actual.midX >= bounds.minX && actual.midX <= bounds.maxX
                    let observedTop = actual.minY - bounds.minY
                    if onStageHorizontally,
                        observedTop > topClearance,
                        observedTop <= 96.0,
                        observedTop < bounds.height - StageWindowPrefsStore.minimumValidHeight - inset
                    {
                        topClearance = ceil(observedTop)
                    }
                }
            }
        }
        if verified, syncUnparked {
            windowState = resolvedUnparkedState()
        }
        if verified,
            persistIfUnset,
            let desired,
            lastMainScreenFrame == nil,
            StageWindowPrefsStore.isValidMainScreenFrame(desired)
        {
            saveMainFrame(desired)
        }
        return verified
    }

    internal func rescueToMainIfPossible(
        _ win: StageRect?,
        from displays: [DisplayInfo],
        excludingOwned: Bool
    ) async -> Bool? {
        guard let win,
            let targetMain = selectRecallTargetDisplay(
                from: displays, excludingOwnedForTeardown: excludingOwned)
        else {
            return nil
        }
        return await relocateWindow(initialFrame: win, targetMain: targetMain, syncUnparked: true)
    }

    internal func selectRecallTargetDisplay(
        from displays: [DisplayInfo],
        excludingOwnedForTeardown: Bool
    ) -> DisplayInfo? {
        let excluded: Set<UInt32> = excludingOwnedForTeardown ? ownedDisplayIDSet() : []
        let viewers = StageTopologyPlanner.extractViewerDisplays(
            from: displays, excludingIDs: excluded)
        if let expectedMain = expectedMainDisplayID,
            !excluded.contains(expectedMain),
            let hit = viewers.first(where: { $0.id == expectedMain })
        {
            return hit
        }
        return viewers.first(where: \.isMain) ?? viewers.first
    }

    internal func sleepIfNeeded(_ nanoseconds: UInt64) async {
        if nanoseconds > 0 { try? await Task.sleep(nanoseconds: nanoseconds) }
    }

    internal static func approximatelyEqual(
        _ a: StageRect,
        _ b: StageRect,
        tolerance: Double
    ) -> Bool {
        abs(a.x - b.x) <= tolerance
            && abs(a.y - b.y) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}
