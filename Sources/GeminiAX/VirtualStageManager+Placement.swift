@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

internal struct WakeTransitionResult: Sendable, Equatable {
    var unfrozen: Bool
    var shouldNotifyWakeCallback: Bool
    var needsUnlockRetry: Bool
}

internal struct StageSessionMachine: Sendable {
    var latches: SessionLatchMask = []
    var sleepEpoch: UInt64 = 0
    var hadPhysicalViewerBeforeDisplaySleep = false
    var hadPhysicalViewerBeforeSleep = false
    var wakeHealWindow: WakeHealWindow?
    var notifiedWakeTier: (epoch: UInt64, tier: UInt8)?

    var isPowerFrozen: Bool { !latches.isDisjoint(with: [.systemSleep, .screenLocked]) }
    var isWallPaused: Bool { !latches.isEmpty }

    mutating func activeWakeHealWindow(nowNs: UInt64) -> WakeHealWindow? {
        guard let window = wakeHealWindow else { return nil }
        if nowNs >= window.deadlineNs {
            wakeHealWindow = nil
            return nil
        }
        return window
    }

    mutating func armWakeHealWindow(
        reason: String?, nowNs: UInt64, durationNs: UInt64, includeExplicitWake: Bool = true
    ) {
        var intents = activeWakeHealWindow(nowNs: nowNs)?.intents ?? []
        if let reason {
            if includeExplicitWake && VirtualStageManager.explicitWakeReasons.contains(reason) {
                intents.insert(.explicitWake)
            }
            if VirtualStageManager.explicitUnlockReasons.contains(reason) {
                intents.insert(.explicitUnlock)
            }
        }
        wakeHealWindow = WakeHealWindow(deadlineNs: nowNs &+ durationNs, intents: intents)
    }

    mutating func applyLatch(
        _ latch: SessionLatchMask, latched: Bool, hasViewers: Bool,
        leaseMode: OwnedStageLeaseMode, expectedMainDisplayID: UInt32?
    ) -> (powerFreezeChanged: Bool?, cancelSettle: Bool) {
        let wasFrozen = isPowerFrozen
        if latched {
            if latch == .systemSleep {
                hadPhysicalViewerBeforeSleep = hasViewers || hadPhysicalViewerBeforeDisplaySleep
            } else if latch == .displaySleep,
                hasViewers || leaseMode == .isolatedStage || expectedMainDisplayID != nil
            {
                hadPhysicalViewerBeforeDisplaySleep = true
            }
            latches.insert(latch)
            sleepEpoch &+= 1
            wakeHealWindow = nil
            notifiedWakeTier = nil
            let nowFrozen = isPowerFrozen
            return (wasFrozen != nowFrozen ? nowFrozen : nil, true)
        }
        latches.remove(latch)
        if latch == .systemSleep { hadPhysicalViewerBeforeSleep = false }
        if latch == .displaySleep { hadPhysicalViewerBeforeDisplaySleep = false }
        let nowFrozen = isPowerFrozen
        return (wasFrozen != nowFrozen ? nowFrozen : nil, false)
    }

    mutating func clearSleepLatches(
        includeDisplaySleep: Bool, includeScreenLock: Bool = false
    ) -> Bool? {
        let wasFrozen = isPowerFrozen
        latches.remove(includeDisplaySleep ? [.systemSleep, .displaySleep] : .systemSleep)
        if includeScreenLock { latches.remove(.screenLocked) }
        hadPhysicalViewerBeforeSleep = false
        if includeDisplaySleep { hadPhysicalViewerBeforeDisplaySleep = false }
        let nowFrozen = isPowerFrozen
        return wasFrozen != nowFrozen ? nowFrozen : nil
    }

    mutating func evaluateWakeTierNotification(
        isActiveWakeContext: Bool, displays: [DisplayInfo], ownedIDs: Set<UInt32>, liveLocked: Bool
    ) -> Bool {
        guard isActiveWakeContext, !liveLocked, !latches.contains(.systemSleep),
            !latches.contains(.screenLocked)
        else { return false }
        let interactive = SystemSessionProbe.resolveInteractiveState(
            isScreenLocked: liveLocked,
            screenLockLatched: latches.contains(.screenLocked),
            displaySleepLatched: latches.contains(.displaySleep),
            sleepPaused: latches.contains(.systemSleep),
            displays: displays,
            ownedStageIDs: ownedIDs)
        let targetTier: UInt8
        switch interactive {
        case .screenLocked: return false
        case .displayAsleepUnlocked: targetTier = 1
        case .active: targetTier = 2
        }
        if let prev = notifiedWakeTier, prev.epoch == sleepEpoch, prev.tier >= targetTier {
            return false
        }
        notifiedWakeTier = (epoch: sleepEpoch, tier: targetTier)
        return true
    }
}

extension VirtualStageManager {
    public func sessionInteractiveState() async -> SessionInteractiveState {
        sessionInteractiveState(for: displayController.onlineDisplays())
    }

    public func sessionReadiness() async -> StageSessionReadiness {
        let displays = displayController.onlineDisplays()
        let state = sessionInteractiveState(for: displays)
        let (isSysSleep, inFlight, committed) = syncBridge.withLock {
            ($0.session.latches.contains(.systemSleep), $0.isStageTransactionInFlight, $0.committedProjection)
        }
        let parked: Bool
        if inFlight, let committed {
            parked =
                !isSysSleep
                && committed.snapshot.recallHoldReason == nil
                && committed.snapshot.stageDisplay != nil
                && committed.snapshot.isGeminiParked
        } else {
            let stageDisp = effectiveStageDisplay(in: displays)
            let winFrame = windowPositioner.readGeminiWindowFrame()
            parked =
                !isSysSleep
                && recallHoldReason == nil
                && stageDisp != nil
                && Self.isParked(winFrame, on: stageDisp)
        }
        return StageSessionReadiness(
            interactiveState: state,
            isSystemSleepingOrDarkWake: isSysSleep,
            isStageParkedForHeadlessOrAsleepUI: parked
        )
    }

    internal nonisolated func resolveSessionInteractiveState(
        displays: [DisplayInfo], ownedIDs: Set<UInt32>
    ) -> SessionInteractiveState {
        let latches = syncBridge.withLock { $0.session.latches }
        return SystemSessionProbe.resolveInteractiveState(
            isScreenLocked: screenLockReader(),
            screenLockLatched: latches.contains(.screenLocked),
            displaySleepLatched: latches.contains(.displaySleep),
            sleepPaused: latches.contains(.systemSleep),
            displays: displays,
            ownedStageIDs: ownedIDs)
    }

    internal func sessionInteractiveState(for displays: [DisplayInfo]) -> SessionInteractiveState {
        resolveSessionInteractiveState(displays: displays, ownedIDs: ownedDisplayIDSet())
    }

    internal func allowsDisplayTopologyMutation(for displays: [DisplayInfo]) -> Bool {
        let isSysSleep = syncBridge.withLock { $0.session.latches.contains(.systemSleep) }
        return !isSysSleep && sessionInteractiveState(for: displays) == .active
    }

    public func parkGeminiWindow(respectRecallHold: Bool = false) async -> StageOutcome {
        await withStageTransaction { await parkGeminiWindowLocked(respectRecallHold: respectRecallHold) }
    }

    internal func parkGeminiWindowLocked(respectRecallHold: Bool) async -> StageOutcome {
        let prefs = reloadStagePrefsIfStored()
        let initialDisplays = displayController.onlineDisplays()
        guard allowsDisplayTopologyMutation(for: initialDisplays) else {
            let sessionState = sessionInteractiveState(for: initialDisplays)
            return outcome("Deferred window park while session is '\(sessionState.rawValue)'.")
        }
        let initialIsHeadless = viewerDisplays(in: initialDisplays).isEmpty
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame, !initialIsHeadless { _ = recordMainScreenWindowFrameIfValid(initialFrame) }
        if prefs.backend == .none {
            return outcome(
                ok: respectRecallHold,
                respectRecallHold
                    ? "Skipped automatic park because virtual stage is persistently disabled (backend=none)."
                    : "Virtual stage is persistently disabled (backend=none), run `gdd stage on` to re-enable.",
                code: respectRecallHold ? nil : "STAGE_DISABLED_BY_PREFS", state: .backgroundMain)
        }
        if respectRecallHold {
            if degradedReason == StageFallbackReason.manualStageOff.rawValue {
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
                ok: false, "Gemini.app has no accessible main window to park.",
                code: "GEMINI_WINDOW_UNAVAILABLE")
        }
        let liveDisplays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: liveDisplays)
        let liveViewers = viewerDisplays(in: liveDisplays)
        guard let stageDisplay = effectiveStageDisplay(in: liveDisplays) else {
            let fallbackMainID = liveViewers.first?.id ?? mainDisplay(in: liveDisplays)?.id ?? expectedMainDisplayID
            return setStage(
                mainID: fallbackMainID, lease: .none, degraded: .stageBecameMainDisplay,
                msg: "Virtual stage display collided with main display, degraded to keep_behind.")
        }
        if leaseMode == .headlessCanvas { noteHeadlessCanvasActivity() }
        if Self.isParked(winFrame, on: stageDisplay) {
            return outcome("Gemini.app window is already parked on virtual stage.", state: .cloakedOnStage)
        }
        let parked = await relocateWindow(initialFrame: winFrame, stageFrame: stageDisplay.frame)
        degradedReason = parked ? nil : StageFallbackReason.windowParkVerificationFailed.rawValue
        return outcome(
            ok: parked,
            parked
                ? "Parked and verified Gemini.app window on virtual stage."
                : "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            code: degradedReason, state: parked ? .cloakedOnStage : .degradedKeepBehind)
    }

    public func recallGeminiWindow(reason: String? = nil) async -> StageOutcome {
        await withStageTransaction { await bringWindowToMainLocked(summonSource: nil, reason: reason) }
    }

    public func summonToMainDisplay(source: String = "summon") async -> StageOutcome {
        await withStageTransaction { await bringWindowToMainLocked(summonSource: source, reason: nil) }
    }

    @discardableResult
    public func summonToMainDisplayPreservingRecallHold(source: String) async -> StageOutcome {
        await withStageTransaction { await summonToMainDisplayPreservingRecallHoldLocked(source: source) }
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
        await withStageTransaction { await summonIfFrontmostAndParkedWhileIdleLocked(source: source) }
    }

    private func summonIfFrontmostAndParkedWhileIdleLocked(source: String) async -> StageOutcome? {
        guard activeMode == .virtualStage, leaseMode == .isolatedStage, !isWindowTransactionInFlight,
            automationState.probeState() == .idle, windowPositioner.isGeminiFrontmost()
        else { return nil }
        let displays = displayController.onlineDisplays()
        guard allowsDisplayTopologyMutation(for: displays), !viewerDisplays(in: displays).isEmpty,
            let stageDisp = isolatedStage(in: displays), let winFrame = windowPositioner.readGeminiWindowFrame(),
            Self.isParked(winFrame, on: stageDisp) || stageDisp.frame.contains(winFrame.center)
        else { return nil }
        return await summonToMainDisplayPreservingRecallHoldLocked(source: source)
    }

    public func releaseRecallHold(reason: String? = nil) async -> StageOutcome {
        await withStageTransaction { releaseRecallHoldLocked(reason: reason) }
    }

    internal func releaseRecallHoldLocked(reason: String? = nil) -> StageOutcome {
        let trimmed = reason?.trimmed
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        if normalized == nil || normalized == "needs_approval" {
            pendingApprovalRecallOnWake = false
        }
        if let expected = normalized, let held = recallHoldReason, held != expected {
            return outcome("Recall hold '\(held)' did not match '\(expected)', hold retained.")
        }
        recallHoldReason = nil
        return outcome(
            "Released primary-display recall hold.",
            state: statusSnapshotLocked(daemonRunning: daemonPID != nil).isGeminiParked
                ? .cloakedOnStage : resolvedUnparkedState())
    }

    @discardableResult
    public func healStageAfterWakeOrUnlock(reason: String) async -> StageOutcome {
        await withStageTransaction {
            await reconcileTopologyAfterSystemEventLocked(reason: reason, allowWakeHealRebuild: true)
        }
    }

    @discardableResult
    public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageOutcome {
        await withStageTransaction {
            await reconcileTopologyAfterSystemEventLocked(reason: reason, allowWakeHealRebuild: false)
        }
    }

    private func isStageAutoHealDisabled() -> Bool {
        reloadStagePrefsIfStored().backend == .none
            || degradedReason == StageFallbackReason.manualStageOff.rawValue
            || !displayController.isVirtualDisplayAvailable
    }

    private func autoParkIfEligibleOnWake() async -> StageOutcome? {
        guard recallHoldReason == nil, !windowPositioner.isGeminiFrontmost(),
            windowPositioner.readGeminiWindowFrame() != nil
        else { return nil }
        return await parkGeminiWindowLocked(respectRecallHold: true)
    }

    /// Unified topology reconciliation and wake/unlock self-heal convergence entry.
    @discardableResult
    internal func reconcileTopologyAfterSystemEventLocked(
        reason: String, allowWakeHealRebuild: Bool = false
    ) async -> StageOutcome {
        let entryFreezeGeneration = currentTopologyReconfigurationFreezeGeneration
        defer {
            if entryFreezeGeneration != 0 {
                endTopologyReconfigurationFreeze(generation: entryFreezeGeneration)
            }
        }
        let isWakeHealPass = allowWakeHealRebuild || hasPendingWakeHealWindow
            || pendingExplicitWakeIntent || pendingExplicitUnlockIntent
        var ctx = viewerContext(ownedIDsOverride: ownedDisplayIDSet())
        clearWakeOrUnlockLatchesIfEligible(
            reason: reason, displays: ctx.displays, armWindowIfExplicit: allowWakeHealRebuild)
        guard allowsDisplayTopologyMutation(for: ctx.displays) else {
            let sessionState = sessionInteractiveState(for: ctx.displays)
            refreshCursorFenceGeometry()
            let verb = isWakeHealPass ? "Deferred wake/unlock stage self-heal" : "Skipped stage topology reconcile"
            return outcome("\(verb) while session is '\(sessionState.rawValue)' (\(reason)).")
        }

        var actions: [String] = []
        if activeStageDisplayID != nil, activeStage(in: ctx.displays) == nil {
            await teardownOwned(mainID: ctx.viewers.first?.id)
            actions.append("invalidated_offline_stage")
            ctx = viewerContext(ownedIDsOverride: ownedDisplayIDSet())
        }

        if ctx.isHeadless {
            if let owned = ownedStageAllocation, ctx.displays.contains(where: { $0.id == owned.displayID }) {
                if isLiveRenderDemandActive() {
                    noteHeadlessCanvasActivity()
                    let res = await provisionHeadlessCanvasLocked(
                        in: ctx.displays, relocateFrom: windowPositioner.readGeminiWindowFrame(),
                        requireExistingOwned: true)
                    if let tag = res.actionTag { actions.append(tag) }
                } else if !(leaseMode == .isolatedStage && hasPendingWakeHealWindow) {
                    await teardownOwned(mainID: nil, settle: true)
                    actions.append("destroyed_stage_on_headless_idle")
                }
            }
            if isWakeHealPass {
                if isStageAutoHealDisabled() {
                    clearPendingWakeHealWindow()
                } else if isLiveRenderDemandActive() {
                    let built = await ensureStageLocked(
                        requestedWindowSize: windowPositioner.readGeminiWindowFrame()?.size)
                    if built.ok { clearPendingWakeHealWindow() }
                    if let parked = await autoParkIfEligibleOnWake() { return parked }
                    refreshCursorFenceGeometry()
                    return outcome("Restored on-demand headless canvas after '\(reason)'.")
                }
            }
            refreshCursorFenceGeometry()
            let joined = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
            return outcome("Reconciled stage topology after '\(reason)' (\(joined)).")
        }

        if let stageDisp = activeStage(in: ctx.displays), let owned = ownedStageAllocation,
            owned.displayID == stageDisp.id
        {
            let targetWinSize =
                windowPositioner.readGeminiWindowFrame()?.size ?? StageDisplayConstants.defaultWindowSize
            let migrated = await provisionOrMigrateIsolatedStageLocked(
                displays: ctx.displays, viewers: ctx.viewers, targetSize: targetWinSize,
                exactSizeMatch: true, requireOnStageForRepark: false)
            if let tag = migrated.actionTag { actions.append(tag) }
            ctx = viewerContext(ownedIDsOverride: ownedDisplayIDSet())
        } else if degradedReason != nil && degradedReason != StageFallbackReason.manualStageOff.rawValue {
            degradedReason = nil
            if windowState == .degradedKeepBehind { windowState = resolvedUnparkedState() }
        }

        let hasEffectiveStage = effectiveStageDisplay(in: ctx.displays) != nil
        let onlineFrames = ctx.displays.filter {
            $0.reclassified(ownedStageIDs: ctx.ownedIDs).role.isHumanViewer
                || ($0.id == activeStageDisplayID && hasEffectiveStage)
        }.map(\.frame).filter(\.isValidPositive)

        if let w = windowPositioner.readGeminiWindowFrame(), !onlineFrames.isEmpty,
            StageTopologyPlanner.isWindowOffscreen(windowFrame: w, onlineDisplayFrames: onlineFrames),
            let ok = await rescueToMainIfPossible(w, from: ctx.viewers, excludingOwned: true)
        {
            actions.append(ok ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
        }

        if isWakeHealPass {
            if isStageAutoHealDisabled() {
                clearPendingWakeHealWindow()
                if resolveDeferredApprovalRecallOnActiveWake() {
                    return await bringWindowToMainLocked(summonSource: nil, reason: "needs_approval")
                }
            } else {
                if isolatedStage(in: displayController.onlineDisplays()) == nil {
                    let rebuilt = await ensureStageLocked(
                        requestedWindowSize: windowPositioner.readGeminiWindowFrame()?.size)
                    guard rebuilt.ok else {
                        if !viewerDisplays(in: displayController.onlineDisplays()).isEmpty,
                            resolveDeferredApprovalRecallOnActiveWake()
                        {
                            return await bringWindowToMainLocked(summonSource: nil, reason: "needs_approval")
                        }
                        return rebuilt
                    }
                }
                clearPendingWakeHealWindow()
                if resolveDeferredApprovalRecallOnActiveWake() {
                    return await bringWindowToMainLocked(summonSource: nil, reason: "needs_approval")
                }
                if let parked = await autoParkIfEligibleOnWake() { return parked }
                if allowWakeHealRebuild {
                    refreshCursorFenceGeometry()
                    maybeHotUpgradeCursorWallIfTrusted(displays: displayController.onlineDisplays())
                    return outcome("Completed wake/unlock stage self-heal (\(reason)).")
                }
            }
        } else if resolveDeferredApprovalRecallOnActiveWake() {
            return await bringWindowToMainLocked(summonSource: nil, reason: "needs_approval")
        }

        refreshCursorFenceGeometry()
        maybeHotUpgradeCursorWallIfTrusted(displays: ctx.displays)
        let summary = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
        return outcome("Reconciled stage topology after '\(reason)' (\(summary)).")
    }

    private func resolveDeferredApprovalRecallOnActiveWake() -> Bool {
        guard pendingApprovalRecallOnWake else { return false }
        pendingApprovalRecallOnWake = false
        let provider = syncBridge.withLock { $0.hasPendingApprovalProvider }
        return provider?() ?? false
    }

    internal func resolvedUnparkedState() -> StageWindowState {
        if recallHoldReason != nil { return .pinnedForHuman }
        if windowPositioner.isGeminiFrontmost() { return .foregroundMain }
        return (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
    }

    internal func bringWindowToMainLocked(summonSource: String?, reason: String?) async -> StageOutcome {
        let isSummon = (summonSource != nil)
        let displays = displayController.onlineDisplays()
        let trimmed = reason?.trimmed

        if !isSummon, trimmed == "needs_approval", !allowsDisplayTopologyMutation(for: displays) {
            pendingApprovalRecallOnWake = true
            return outcome(ok: true, "deferred_approval_recall_until_wake")
        }

        let viewers = viewerDisplays(in: displays)
        if viewers.isEmpty {
            if !isSummon { recallHoldReason = (trimmed?.isEmpty == false) ? trimmed : "manual" }
            if let canvas = effectiveStageDisplay(in: displays),
                let curFrame = windowPositioner.readGeminiWindowFrame()
            {
                if !StageTopologyPlanner.isWindowFullyContained(curFrame, within: canvas.frame, inset: 0.0) {
                    _ = await relocateWindow(initialFrame: curFrame, stageFrame: canvas.frame, revealFirst: false)
                }
                return outcome(
                    "Headless environment active, kept Gemini.app window on headless canvas without raising.",
                    state: isSummon ? .backgroundMain : .pinnedForHuman)
            }
            return outcome(
                ok: false, "No online human viewer display available in headless environment.",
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
        guard let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true) else {
            return outcome(
                ok: false, "No online primary display available.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        if isSummon, currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }
        guard let winFrame = currentFrame else {
            return outcome(
                "Summoned Gemini.app (\(tag)), no open window frame reported yet.", state: .foregroundMain)
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)
        if StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) {
            if isSummon { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            return outcome(
                isSummon
                    ? "Gemini.app window is already on primary display (\(tag))."
                    : "Recalled and verified Gemini.app window on primary display.",
                state: endState)
        }
        guard await relocateWindow(
            initialFrame: winFrame, targetMain: targetMain, revealFirst: isSummon, persistIfUnset: isSummon)
        else {
            return outcome(
                ok: false, "Failed to verify Gemini.app window move onto primary display (\(tag)).",
                code: isSummon ? "WINDOW_SUMMON_VERIFICATION_FAILED" : "WINDOW_RECALL_VERIFICATION_FAILED")
        }
        return outcome(
            isSummon
                ? "Summoned Gemini.app window to primary display (\(tag))."
                : "Recalled and verified Gemini.app window on primary display.",
            state: endState)
    }

    internal func relocateWindow(
        initialFrame: StageRect, stageFrame: StageRect? = nil, targetMain: DisplayInfo? = nil,
        revealFirst: Bool = false, syncUnparked: Bool = false, persistIfUnset: Bool = false
    ) async -> Bool {
        guard let bounds = targetMain?.frame ?? stageFrame else { return false }
        let inset = (targetMain == nil) ? StageTopologyPlanner.safeWindowInset : 0.0
        let desired: StageRect? = targetMain.map { main in
            let vis =
                windowPositioner.visibleMainDisplayFrame().flatMap {
                    ($0.width > 0 && $0.height > 0 && $0.intersects(main.frame)) ? $0 : nil
                } ?? fallbackVisibleMainFrame(main.frame)
            let sz = StageSize(width: min(initialFrame.width, vis.width), height: min(initialFrame.height, vis.height))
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
            transientClampedMainFrame =
                lastMainScreenFrame.flatMap { Self.approximatelyEqual(desired, $0, tolerance: 2.0) ? nil : desired }
        }
        let resizeMain =
            desired.map { abs($0.width - initialFrame.width) > 0.5 || abs($0.height - initialFrame.height) > 0.5 }
            ?? false
        var topClearance = StageTopologyPlanner.initialTopClearance(
            isMainDisplay: desired != nil, bounds: bounds, inset: inset)
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = uptimeNanosecondsProvider()
        }
        var verified = false
        var curSize = initialFrame.size
        if let d = desired, abs(d.x - initialFrame.x) <= 1.0, abs(d.y - initialFrame.y) <= 1.0,
            StageTopologyPlanner.isWindowFullyContained(initialFrame, within: bounds, inset: 0.0)
        {
            if resizeMain { _ = windowPositioner.setGeminiWindowSize(d.size) }
            if revealFirst { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            verified = true
        }
        for attempt in 0..<maxWindowMoveAttempts where !verified {
            let maxSafe = StageTopologyPlanner.maxSafeWindowSize(
                within: bounds, inset: inset, topClearance: topClearance)
            if let d = desired, resizeMain {
                _ = windowPositioner.setGeminiWindowSize(d.size)
            } else if desired == nil, curSize.width > maxSafe.width || curSize.height > maxSafe.height {
                let clampedSize = StageSize(
                    width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height))
                if windowPositioner.setGeminiWindowSize(clampedSize) { curSize = clampedSize }
            }
            let targetOrigin =
                desired?.origin
                ?? StageTopologyPlanner.clampOriginWithTopClearance(
                    curSize, within: bounds, inset: inset, topClearance: topClearance, applyTopClearance: true)
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if revealFirst && attempt == 0 { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame() {
                curSize = actual.size
                verified = StageTopologyPlanner.isWindowFullyContained(actual, within: bounds, inset: inset)
                if !verified, desired == nil {
                    topClearance = StageTopologyPlanner.refinedObservedTopClearance(
                        afterFrame: actual, bounds: bounds, currentTopClearance: topClearance, inset: inset)
                }
            }
        }
        if verified, syncUnparked { windowState = resolvedUnparkedState() }
        if verified, persistIfUnset, let desired, lastMainScreenFrame == nil,
            StageWindowPrefsStore.isValidMainScreenFrame(desired)
        {
            saveMainFrame(desired)
        }
        return verified
    }

    internal func rescueToMainIfPossible(
        _ win: StageRect?, from displays: [DisplayInfo], excludingOwned: Bool
    ) async -> Bool? {
        guard let win,
            let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: excludingOwned)
        else { return nil }
        return await relocateWindow(initialFrame: win, targetMain: targetMain, syncUnparked: true)
    }

    internal func selectRecallTargetDisplay(
        from displays: [DisplayInfo], excludingOwnedForTeardown: Bool
    ) -> DisplayInfo? {
        let excluded: Set<UInt32> = excludingOwnedForTeardown ? ownedDisplayIDSet() : []
        let viewers = StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: excluded)
        if let expectedMain = expectedMainDisplayID, !excluded.contains(expectedMain),
            let hit = viewers.first(where: { $0.id == expectedMain })
        {
            return hit
        }
        return viewers.first(where: \.isMain) ?? viewers.first
    }

    internal func sleepIfNeeded(_ nanoseconds: UInt64) async {
        if nanoseconds > 0 { try? await Task.sleep(nanoseconds: nanoseconds) }
    }

    internal static func approximatelyEqual(_ a: StageRect, _ b: StageRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}
