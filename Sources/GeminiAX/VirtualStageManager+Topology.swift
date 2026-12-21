@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

extension VirtualStageManager {
    internal static let explicitWakeReasons: Set<String> = [
        "system_wake",
        "screens_wake",
    ]
    internal static let explicitUnlockReasons: Set<String> = [
        "screen_unlocked",
        "session_active",
    ]

    internal nonisolated static func isExplicitWakeOrUnlockReason(_ reason: String) -> Bool {
        explicitWakeReasons.contains(reason) || explicitUnlockReasons.contains(reason)
    }

    internal func maybeHotUpgradeCursorWallIfTrusted(displays: [DisplayInfo]) {
        guard stagePrefs.cursorWall else { return }
        let (diag, upgrader) = cursorFenceSync.withLock {
            ($0.wallDiagnostics, $0.upgradeWallIfNeeded)
        }
        guard diag.backend == .nseventFallback, !diag.isTripped, let upgrader else { return }
        guard readEnvironment(for: displays).axTrusted else { return }
        upgrader()
    }

    nonisolated public var currentOwnedStageDisplayIDs: Set<UInt32> {
        cursorFenceSync.withLock { $0.stageDisplayID.map { [$0] } ?? [] }
    }

    nonisolated public func setObservedWorkloadCount(_ count: Int) {
        cursorFenceSync.withLock { $0.observedWorkloadCount = max(0, count) }
    }

    nonisolated public func setActiveRenderDemandProvider(_ provider: (@Sendable () -> Bool)?) {
        cursorFenceSync.withLock { $0.activeRenderDemandProvider = provider }
    }

    nonisolated public func isLiveRenderDemandActive() -> Bool {
        if automationState.probeState() != .idle { return true }
        let (count, provider) = cursorFenceSync.withLock {
            ($0.observedWorkloadCount, $0.activeRenderDemandProvider)
        }
        return count > 0 || (provider?() ?? false)
    }

    nonisolated public var isPerformingInternalTopologyMutation: Bool {
        cursorFenceSync.withLock { $0.internalTopologyMutationDepth > 0 }
    }

    nonisolated internal func beginInternalTopologyMutation() {
        cursorFenceSync.withLock { $0.internalTopologyMutationDepth += 1 }
    }

    nonisolated internal func endInternalTopologyMutation(refreshFence: Bool) {
        let reachedZero = cursorFenceSync.withLock { s -> Bool in
            s.internalTopologyMutationDepth = max(0, s.internalTopologyMutationDepth - 1)
            return s.internalTopologyMutationDepth == 0
        }
        if reachedZero && refreshFence {
            refreshCursorFenceGeometry()
        }
    }

    internal func withInternalTopologyMutationAsync<T>(
        refreshFence: Bool = true,
        _ body: () async throws -> T
    ) async rethrows -> T {
        beginInternalTopologyMutation()
        defer { endInternalTopologyMutation(refreshFence: refreshFence) }
        return try await body()
    }

    nonisolated public var currentTopologyReconfigurationFreezeGeneration: UInt64 {
        cursorFenceSync.withLock { $0.reconfigFreezeGeneration }
    }

    /// 0ms atomic freeze invoked synchronously upon external
    /// `CGDisplayReconfigurationCallBack(.beginConfigurationFlag)`.
    @discardableResult
    nonisolated public func beginTopologyReconfigurationFreeze(
        reason: String = "cg_display_begin_configuration"
    ) -> UInt64 {
        _ = reason
        let nowNs = uptimeNanosecondsProvider()
        let timeoutNs = reconfigFreezeTimeoutNanoseconds
        let (gen, skippedSelfMutation, sink, prevTask) = cursorFenceSync.withLock {
            s -> (
                UInt64,
                Bool,
                (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?,
                Task<Void, Never>?
            ) in
            if s.internalTopologyMutationDepth > 0 {
                return (s.reconfigFreezeGeneration, true, nil, nil)
            }
            let oldTask = s.reconfigFreezeTimeoutTask
            s.reconfigFreezeTimeoutTask = nil
            s.reconfigFreezeSequence &+= 1
            if s.reconfigFreezeSequence == 0 { s.reconfigFreezeSequence = 1 }
            let nextGen = s.reconfigFreezeSequence
            s.reconfigFreezeGeneration = nextGen
            s.reconfigFreezeExpiresAtNs = nowNs &+ timeoutNs
            return (nextGen, false, s.fastSnapshotSink, oldTask)
        }
        if skippedSelfMutation { return gen }
        prevTask?.cancel()
        sink?(CursorWallFastSnapshot(), false)
        if timeoutNs > 0 {
            let fallbackTask = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return }
                self?.endTopologyReconfigurationFreeze(generation: gen)
            }
            let superseded = cursorFenceSync.withLock { s -> Bool in
                guard s.reconfigFreezeGeneration == gen else { return true }
                s.reconfigFreezeTimeoutTask = fallbackTask
                return false
            }
            if superseded { fallbackTask.cancel() }
        }
        return gen
    }

    nonisolated public func endTopologyReconfigurationFreeze(generation: UInt64? = nil) {
        let (wasFrozen, taskToCancel) = cursorFenceSync.withLock {
            s -> (Bool, Task<Void, Never>?) in
            guard s.reconfigFreezeGeneration != 0 else { return (false, nil) }
            if let expected = generation, s.reconfigFreezeGeneration != expected {
                return (false, nil)
            }
            let t = s.reconfigFreezeTimeoutTask
            s.reconfigFreezeTimeoutTask = nil
            s.reconfigFreezeGeneration = 0
            s.reconfigFreezeExpiresAtNs = 0
            return (true, t)
        }
        taskToCancel?.cancel()
        if wasFrozen { refreshCursorFenceGeometry() }
    }

    nonisolated public var isTopologyReconfigurationFrozen: Bool {
        let nowNs = uptimeNanosecondsProvider()
        let check = cursorFenceSync.withLock { s -> (frozen: Bool, expiredGen: UInt64) in
            guard s.reconfigFreezeGeneration != 0 else { return (false, 0) }
            return (nowNs >= s.reconfigFreezeExpiresAtNs)
                ? (false, s.reconfigFreezeGeneration) : (true, 0)
        }
        if check.expiredGen != 0 {
            endTopologyReconfigurationFreeze(generation: check.expiredGen)
        }
        return check.frozen
    }

    nonisolated internal func unregisterFenceSubscriber(
        _ id: UUID,
        clearingSink: Bool = false
    ) {
        let staleTask = cursorFenceSync.withLock { s -> Task<Void, Never>? in
            _ = s.subscribers.remove(id)
            if clearingSink && s.subscribers.isEmpty {
                s.fastSnapshotSink = nil
                s.upgradeWallIfNeeded = nil
                s.wallDiagnostics = CursorWallDiagnosticState()
                let t = s.reconfigFreezeTimeoutTask
                s.reconfigFreezeTimeoutTask = nil
                return t
            }
            return nil
        }
        staleTask?.cancel()
    }

    nonisolated internal func registerWallBindings(
        subscriberID: UUID?,
        sink: (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?,
        upgradeIfNeeded: (@Sendable () -> Void)? = nil
    ) {
        cursorFenceSync.withLock { s in
            if let subscriberID { s.subscribers.insert(subscriberID) }
            s.fastSnapshotSink = sink
            s.upgradeWallIfNeeded = upgradeIfNeeded
        }
        refreshCursorFenceGeometry()
    }

    nonisolated internal func updateWallDiagnostics(_ diag: CursorWallDiagnosticState) {
        cursorFenceSync.withLock { $0.wallDiagnostics = diag }
    }

    nonisolated public func setSleepPaused(_ paused: Bool) {
        cursorFenceSync.withLock { $0.sleepPaused = paused }
        refreshCursorFenceGeometry()
    }

    nonisolated public func setDisplaySleepLatched(_ latched: Bool) {
        cursorFenceSync.withLock { $0.displaySleepLatched = latched }
        refreshCursorFenceGeometry()
    }

    nonisolated public func setScreenLockLatched(_ latched: Bool) {
        cursorFenceSync.withLock { $0.screenLockLatched = latched }
        refreshCursorFenceGeometry()
    }

    nonisolated public var hasPendingWakeHealWindow: Bool {
        let nowNs = uptimeNanosecondsProvider()
        return cursorFenceSync.withLock { s in
            guard s.pendingWakeHealUntilNs != 0 else { return false }
            if nowNs >= s.pendingWakeHealUntilNs {
                s.pendingWakeHealUntilNs = 0
                return false
            }
            return true
        }
    }

    nonisolated internal func armPendingWakeHealWindow() {
        let expires =
            uptimeNanosecondsProvider() &+ Self.wakeHealLateDisplayWindowNanoseconds
        cursorFenceSync.withLock { $0.pendingWakeHealUntilNs = expires }
    }

    nonisolated internal func clearPendingWakeHealWindow() {
        cursorFenceSync.withLock { $0.pendingWakeHealUntilNs = 0 }
    }

    /// Clears sleep/lock latches ONLY on explicit wake or unlock reasons, preserving screen-lock
    /// freeze when screens wake onto the macOS Lock Screen and preserving DP HPD sleep latch
    /// across arbitrary `cg_display_reconfigured` / `screen_parameters_changed` events.
    internal func clearWakeOrUnlockLatchesIfEligible(
        reason: String,
        displays: [DisplayInfo]
    ) {
        let isWake = Self.explicitWakeReasons.contains(reason)
        let isUnlock = Self.explicitUnlockReasons.contains(reason)
        guard isWake || isUnlock else { return }
        let liveLocked = screenLockReader()
        let allHumanAsleep = SystemSessionProbe.areAllOnlineHumanViewersAsleep(
            displays: displays, ownedStageIDs: ownedDisplayIDSet())
        cursorFenceSync.withLock { s in
            if isWake {
                s.sleepPaused = false
                if !allHumanAsleep {
                    s.displaySleepLatched = false
                }
            }
            if isUnlock && !liveLocked {
                s.screenLockLatched = false
                s.sleepPaused = false
                if !allHumanAsleep {
                    s.displaySleepLatched = false
                }
            }
        }
    }

    nonisolated internal var currentFenceGeometry: CursorFenceGeometry? {
        cursorFenceSync.withLock { $0.geometry }
    }

    nonisolated internal var currentFastSnapshot: CursorWallFastSnapshot {
        let nowNs = uptimeNanosecondsProvider()
        let s = cursorFenceSync.withLock {
            state -> (CursorFenceGeometry?, StageUserPrefs, Bool, UInt64) in
            var expiredGen: UInt64 = 0
            if state.reconfigFreezeGeneration != 0 && nowNs >= state.reconfigFreezeExpiresAtNs {
                expiredGen = state.reconfigFreezeGeneration
            }
            let paused =
                state.isSessionPausedForWall
                || (state.reconfigFreezeGeneration != 0 && expiredGen == 0)
            return (state.geometry, state.stagePrefs, paused, expiredGen)
        }
        if s.3 != 0 {
            endTopologyReconfigurationFreeze(generation: s.3)
        }
        return CursorWallFastSnapshot(
            geometry: s.2 ? nil : s.0,
            cursorWallEnabled: s.1.cursorWall && !s.2,
            passthroughHotkey: s.1.passthroughHotkey)
    }

    nonisolated internal var cursorFenceObserverCountForTesting: Int {
        cursorFenceSync.withLock { $0.subscribers.count }
    }

    nonisolated internal func refreshCursorFenceGeometry(
        adding: UUID? = nil,
        resetCircuitBreaker: Bool = false
    ) {
        let nowNs = uptimeNanosecondsProvider()
        let snap = cursorFenceSync.withLock {
            s -> (
                StageMode,
                OwnedStageLeaseMode,
                UInt32?,
                UInt32?,
                StageAttachedEdge?,
                UInt32?,
                UInt64,
                Task<Void, Never>?
            ) in
            var expiredTask: Task<Void, Never>?
            if s.reconfigFreezeGeneration != 0 && nowNs >= s.reconfigFreezeExpiresAtNs {
                expiredTask = s.reconfigFreezeTimeoutTask
                s.reconfigFreezeTimeoutTask = nil
                s.reconfigFreezeGeneration = 0
                s.reconfigFreezeExpiresAtNs = 0
            }
            return (
                s.activeMode, s.leaseMode, s.stageDisplayID, s.expectedMainDisplayID,
                s.attachedEdge, s.hostDisplayID, s.generation, expiredTask
            )
        }
        snap.7?.cancel()
        let fresh = computeCursorFenceGeometry(
            activeMode: snap.0,
            leaseMode: snap.1,
            stageID: snap.2,
            expectedMainID: snap.3,
            attachedEdgeHint: snap.4,
            hostIDHint: snap.5)
        let sinkAndFast = cursorFenceSync.withLock {
            s -> ((@Sendable (CursorWallFastSnapshot, Bool) -> Void)?, CursorWallFastSnapshot) in
            if let adding { s.subscribers.insert(adding) }
            if s.generation == snap.6 { s.geometry = fresh }
            let paused = s.isSessionPausedForWall || (s.reconfigFreezeGeneration != 0)
            let fast = CursorWallFastSnapshot(
                geometry: paused ? nil : s.geometry,
                cursorWallEnabled: s.stagePrefs.cursorWall && !paused,
                passthroughHotkey: s.stagePrefs.passthroughHotkey)
            return (s.fastSnapshotSink, fast)
        }
        sinkAndFast.0?(sinkAndFast.1, resetCircuitBreaker)
    }

    private nonisolated func computeCursorFenceGeometry(
        activeMode: StageMode,
        leaseMode: OwnedStageLeaseMode,
        stageID: UInt32?,
        expectedMainID: UInt32?,
        attachedEdgeHint: StageAttachedEdge?,
        hostIDHint: UInt32?
    ) -> CursorFenceGeometry? {
        guard activeMode == .virtualStage,
            leaseMode == .isolatedStage,
            let stageID
        else {
            return nil
        }
        let displays = displayController.onlineDisplays()
        let viewers = StageTopologyPlanner.extractViewerDisplays(
            from: displays, excludingIDs: [stageID])
        guard !viewers.isEmpty,
            let stageDisp = displays.first(where: {
                $0.id == stageID && !$0.isMain && !$0.isInMirrorSet && $0.mirrorsDisplayID == 0
            }),
            let mainDisp = viewers.first(where: \.isMain)
                ?? expectedMainID.flatMap({ id in viewers.first(where: { $0.id == id }) })
                ?? viewers.first,
            stageDisp.frame.width > 0,
            stageDisp.frame.height > 0,
            mainDisp.frame.width > 0,
            mainDisp.frame.height > 0
        else {
            return nil
        }

        let otherViewerFrames = viewers.compactMap {
            ($0.id != mainDisp.id && $0.frame.width > 0 && $0.frame.height > 0) ? $0.frame : nil
        }
        let allViewerFrames = [mainDisp.frame] + otherViewerFrames
        guard !allViewerFrames.contains(where: { stageDisp.frame.intersects($0) }) else {
            return nil
        }
        let inferred = StageTopologyPlanner.inferAttachedEdge(
            stageFrame: stageDisp.frame, hostFrames: allViewerFrames)
        let hostFrame =
            inferred?.hostFrame
            ?? hostIDHint.flatMap({ hid in viewers.first(where: { $0.id == hid })?.frame })
            ?? mainDisp.frame
        let edge = inferred?.edge ?? attachedEdgeHint ?? .diagonalCorner
        let hasExternalVirtualViewer = viewers.contains { $0.role == .externalVirtualViewer }

        return CursorFenceGeometry(
            stageFrame: stageDisp.frame,
            mainFrame: mainDisp.frame,
            otherPhysicalFrames: otherViewerFrames,
            attachedEdge: edge,
            hostFrame: hostFrame,
            allowHardwareWarp: !hasExternalVirtualViewer)
    }

    internal func mainDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first(where: \.isMain) ?? displays.first
    }

    internal func activeStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        activeStageDisplayID.flatMap { id in displays.first(where: { $0.id == id }) }
    }

    internal func isolatedStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        guard leaseMode == .isolatedStage else { return nil }
        let viewers = viewerDisplays(in: displays)
        guard !viewers.isEmpty,
            displays.count >= 2,
            let stage = activeStage(in: displays),
            !stage.isMain,
            !stage.isInMirrorSet,
            stage.mirrorsDisplayID == 0,
            stage.id != mainDisplay(in: displays)?.id,
            !displays.contains(where: { $0.id != stage.id && $0.mirrorsDisplayID == stage.id }),
            !allHumanViewers(in: displays, excludingStageID: stage.id).contains(where: {
                $0.frame.intersects(stage.frame)
            })
        else {
            return nil
        }
        return stage
    }

    internal func effectiveStageDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        if leaseMode == .headlessCanvas {
            return viewerDisplays(in: displays).isEmpty ? activeStage(in: displays) : nil
        }
        return isolatedStage(in: displays)
    }

    internal func primaryOrRecallMain(in displays: [DisplayInfo]) -> DisplayInfo? {
        selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true)
    }

    internal static func isParked(_ win: StageRect?, on stage: DisplayInfo?) -> Bool {
        guard let win, let stage else { return false }
        return StageTopologyPlanner.isWindowFullyContained(
            win, within: stage.frame, inset: StageTopologyPlanner.safeWindowInset)
    }

    internal static func isWindowOnDisplay(_ win: StageRect, _ disp: DisplayInfo) -> Bool {
        StageTopologyPlanner.isWindowFullyContained(
            win, within: disp.frame, inset: StageTopologyPlanner.safeWindowInset
        ) || disp.frame.intersects(win)
    }

    @discardableResult
    internal func saveMainFrame(_ frame: StageRect) -> Bool {
        transientClampedMainFrame = nil
        lastMainScreenFrame = frame
        _ = prefsStore?.saveLastMainScreenFrame(frame)
        return true
    }

    internal func outcome(
        ok: Bool = true,
        _ message: String? = nil,
        code: String? = nil,
        state: StageWindowState? = nil,
        running: Bool? = nil
    ) -> StageOutcome {
        if let state { windowState = state }
        return StageOutcome(
            ok: ok,
            status: statusSnapshot(daemonRunning: running ?? (daemonPID != nil)),
            message: message,
            errorCode: code)
    }

    @discardableResult
    internal func setStage(
        id: UInt32? = nil,
        mainID: UInt32?,
        lease: OwnedStageLeaseMode = .none,
        degraded: StageFallbackReason? = nil,
        clearHold: Bool = false,
        msg: String? = nil
    ) -> StageOutcome {
        let curLease = leaseMode
        let resolvedLease: OwnedStageLeaseMode =
            if id != nil {
                (lease == .none) ? ((curLease == .none) ? .isolatedStage : curLease) : lease
            } else {
                .none
            }
        let mode: StageMode = (id != nil) ? .virtualStage : .keepBehind
        let clearPlacement = (id == nil || resolvedLease == .headlessCanvas)
        if id != nil {
            degradedReason = nil
            if windowState == .degradedKeepBehind {
                windowState = .backgroundMain
            }
        } else {
            if let degraded {
                recallHoldReason = clearHold ? nil : recallHoldReason
                degradedReason = degraded.rawValue
                windowState = .degradedKeepBehind
            } else if clearHold {
                recallHoldReason = nil
                degradedReason = nil
            }
            if windowState == .cloakedOnStage {
                windowState = (degraded != nil) ? .degradedKeepBehind : resolvedUnparkedState()
            }
        }
        cursorFenceSync.withLock {
            $0.generation &+= 1
            $0.activeMode = mode
            $0.leaseMode = resolvedLease
            $0.stageDisplayID = id
            $0.expectedMainDisplayID = mainID
            if clearPlacement {
                $0.attachedEdge = nil
                $0.hostDisplayID = nil
                $0.cornerMargins = nil
            }
        }
        refreshCursorFenceGeometry()
        return (msg != nil)
            ? outcome(ok: degraded == nil, msg, code: degraded?.rawValue)
            : StageOutcome(ok: degraded == nil)
    }

    internal func isStageIsolatedFromViewer(mainID: UInt32, stageID: UInt32) -> (
        ok: Bool, mainUsurped: Bool, mirrorOrOverlap: Bool
    ) {
        let currentMainID = displayController.mainDisplayID()
        if currentMainID != mainID {
            return (false, true, false)
        }
        let live = displayController.onlineDisplays()
        let allHuman = allHumanViewers(in: live, excludingStageID: stageID)
        guard let liveStage = live.first(where: { $0.id == stageID }),
            allHuman.contains(where: { $0.id == mainID })
        else {
            return (false, currentMainID != mainID, true)
        }
        let mirrored =
            liveStage.isInMirrorSet
            || liveStage.mirrorsDisplayID != 0
            || live.contains(where: { $0.id != stageID && $0.mirrorsDisplayID == stageID })
            || allHuman.contains(where: { $0.isInMirrorSet && $0.mirrorsDisplayID == stageID })
        let overlapped =
            liveStage.isMain
            || allHuman.contains(where: { liveStage.frame.intersects($0.frame) })
        return (mirrored || overlapped) ? (false, false, true) : (true, false, false)
    }

    internal func configureAndProtectMain(
        _ origins: [(displayID: UInt32, origin: StagePoint)],
        mainID: UInt32,
        mainOrigin: StagePoint,
        stageID: UInt32,
        stageOrigin: StagePoint
    ) async -> (StageFallbackReason, String)? {
        _ = stageOrigin
        let unmirrorIDs = [stageID]
        do {
            try await withInternalTopologyMutationAsync(refreshFence: true) {
                try displayController.configureDisplayTopology(
                    origins: origins, unmirrorDisplayIDs: unmirrorIDs)
                await sleepIfNeeded(topologySettleDelayNanoseconds)
            }
        } catch {
            return (
                .displayConfigurationFailed,
                "Display topology configuration failed: \(error.localizedDescription)"
            )
        }

        var check = isStageIsolatedFromViewer(mainID: mainID, stageID: stageID)
        let normalizedOrigins = origins.map { item in
            (
                item.displayID,
                StagePoint(x: item.origin.x - mainOrigin.x, y: item.origin.y - mainOrigin.y)
            )
        }
        for _ in 0..<maxMainDisplayCorrections where !check.ok {
            await withInternalTopologyMutationAsync(refreshFence: true) {
                try? displayController.configureDisplayTopology(
                    origins: normalizedOrigins, unmirrorDisplayIDs: unmirrorIDs)
                await sleepIfNeeded(topologySettleDelayNanoseconds)
            }
            check = isStageIsolatedFromViewer(mainID: mainID, stageID: stageID)
        }
        if check.ok { return nil }
        if check.mainUsurped {
            return (
                .usurpedMainDisplayRollback,
                "Virtual stage usurped main display, rolled back immediately."
            )
        }
        return (
            .displayConfigurationFailed,
            "Virtual stage remained mirrored or overlapped external viewer, destroyed immediately."
        )
    }

    @discardableResult
    internal func teardownOwned(
        mainID: UInt32?,
        degraded: StageFallbackReason? = nil,
        clearHold: Bool = false,
        rescue: (wasParked: Bool, fallback: StageRect?, candidates: [DisplayInfo])? = nil,
        restoreOrigins: [DisplayInfo] = [],
        settle: Bool = false,
        msg: String? = nil
    ) async -> StageOutcome {
        if let r = rescue, r.wasParked, !r.candidates.isEmpty {
            _ = await rescueToMainIfPossible(
                windowPositioner.readGeminiWindowFrame() ?? r.fallback,
                from: r.candidates,
                excludingOwned: true)
        }
        let tokenToDestroy = ownedStageAllocation?.token
        ownedStageAllocation = nil
        if tokenToDestroy != nil || !restoreOrigins.isEmpty || settle {
            await withInternalTopologyMutationAsync(refreshFence: false) {
                if let token = tokenToDestroy {
                    displayController.destroyVirtualDisplay(token: token)
                }
                if !restoreOrigins.isEmpty {
                    try? displayController.configureDisplayOrigins(
                        restoreOrigins.map { ($0.id, $0.frame.origin) })
                }
                if settle { await sleepIfNeeded(topologySettleDelayNanoseconds) }
            }
        }
        return setStage(
            id: nil,
            mainID: mainID,
            lease: .none,
            degraded: degraded,
            clearHold: clearHold,
            msg: msg)
    }
}
