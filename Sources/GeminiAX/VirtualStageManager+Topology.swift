@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

extension VirtualStageManager {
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
        cursorFenceSync.withLock { s in
            if let id = s.stageDisplayID {
                return [id]
            }
            return []
        }
    }

    nonisolated public func setObservedWorkloadCount(_ count: Int) {
        cursorFenceSync.withLock { $0.observedWorkloadCount = max(0, count) }
    }

    nonisolated public func setActiveRenderDemandProvider(_ provider: (@Sendable () -> Bool)?) {
        cursorFenceSync.withLock { $0.activeRenderDemandProvider = provider }
    }

    nonisolated public func isLiveRenderDemandActive() -> Bool {
        if automationState.probeState() != .idle {
            return true
        }
        let (count, provider) = cursorFenceSync.withLock {
            ($0.observedWorkloadCount, $0.activeRenderDemandProvider)
        }
        if count > 0 {
            return true
        }
        return provider?() ?? false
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
    /// Self-triggered callbacks fired while `internalTopologyMutationDepth > 0` are ignored atomically so
    /// `reconcileTopologyAfterSystemEvent` never loses its `entryFreezeGeneration` unfreeze match.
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
            if s.reconfigFreezeSequence == 0 {
                s.reconfigFreezeSequence = 1
            }
            let nextGen = s.reconfigFreezeSequence
            s.reconfigFreezeGeneration = nextGen
            s.reconfigFreezeExpiresAtNs = nowNs &+ timeoutNs
            return (nextGen, false, s.fastSnapshotSink, oldTask)
        }
        if skippedSelfMutation {
            return gen
        }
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
            if superseded {
                fallbackTask.cancel()
            }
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
        if wasFrozen {
            refreshCursorFenceGeometry()
        }
    }

    nonisolated public var isTopologyReconfigurationFrozen: Bool {
        let nowNs = uptimeNanosecondsProvider()
        let check = cursorFenceSync.withLock { s -> (frozen: Bool, expiredGen: UInt64) in
            guard s.reconfigFreezeGeneration != 0 else { return (false, 0) }
            if nowNs >= s.reconfigFreezeExpiresAtNs {
                return (false, s.reconfigFreezeGeneration)
            }
            return (true, 0)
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

    nonisolated internal func setSleepPaused(_ paused: Bool) {
        cursorFenceSync.withLock { $0.sleepPaused = paused }
        refreshCursorFenceGeometry()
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
                state.sleepPaused || (state.reconfigFreezeGeneration != 0 && expiredGen == 0)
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
                s.activeMode,
                s.leaseMode,
                s.stageDisplayID,
                s.expectedMainDisplayID,
                s.attachedEdge,
                s.hostDisplayID,
                s.generation,
                expiredTask
            )
        }
        snap.7?.cancel()
        let fresh = computeCursorFenceGeometry(
            activeMode: snap.0,
            leaseMode: snap.1,
            stageID: snap.2,
            expectedMainID: snap.3,
            attachedEdgeHint: snap.4,
            hostIDHint: snap.5
        )
        let sinkAndFast = cursorFenceSync.withLock {
            s -> ((@Sendable (CursorWallFastSnapshot, Bool) -> Void)?, CursorWallFastSnapshot) in
            if let adding { s.subscribers.insert(adding) }
            if s.generation == snap.6 { s.geometry = fresh }
            let paused = s.sleepPaused || (s.reconfigFreezeGeneration != 0)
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
            stageFrame: stageDisp.frame,
            hostFrames: allViewerFrames)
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
        guard
            leaseMode == .isolatedStage
                || (ownedStageAllocation == nil && activeStageDisplayID != nil)
        else {
            return nil
        }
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
            guard viewerDisplays(in: displays).isEmpty else { return nil }
            return activeStage(in: displays)
        }
        return isolatedStage(in: displays)
    }

    internal func primaryOrRecallMain(in displays: [DisplayInfo]) -> DisplayInfo? {
        selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true)
    }

    internal static func isParked(_ win: StageRect?, on stage: DisplayInfo?) -> Bool {
        guard let win, let stage else { return false }
        return StageTopologyPlanner.isWindowFullyContained(
            win,
            within: stage.frame,
            inset: StageTopologyPlanner.safeWindowInset)
    }

    internal static func isWindowOnDisplay(_ win: StageRect, _ disp: DisplayInfo) -> Bool {
        StageTopologyPlanner.isWindowFullyContained(
            win,
            within: disp.frame,
            inset: StageTopologyPlanner.safeWindowInset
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
        let resolvedLease: OwnedStageLeaseMode =
            if id != nil {
                (lease == .none) ? ((leaseMode == .none) ? .isolatedStage : leaseMode) : lease
            } else {
                .none
            }
        let mode: StageMode = (id != nil) ? .virtualStage : .keepBehind
        leaseMode = resolvedLease
        activeStageDisplayID = id
        expectedMainDisplayID = mainID
        activeMode = mode
        if id != nil {
            degradedReason = nil
            if windowState == .degradedKeepBehind {
                windowState = .backgroundMain
            }
            if resolvedLease == .headlessCanvas {
                lastAttachedEdge = nil
                lastHostDisplayID = nil
                lastCornerMargins = nil
            }
        } else {
            lastAttachedEdge = nil
            lastHostDisplayID = nil
            lastCornerMargins = nil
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
        let edgeHint = lastAttachedEdge
        let hostHint = lastHostDisplayID
        let marginsHint = lastCornerMargins
        let curPrefs = stagePrefs
        cursorFenceSync.withLock {
            $0.generation = $0.generation &+ 1
            $0.activeMode = mode
            $0.leaseMode = resolvedLease
            $0.stageDisplayID = id
            $0.expectedMainDisplayID = mainID
            $0.attachedEdge = edgeHint
            $0.hostDisplayID = hostHint
            $0.cornerMargins = marginsHint
            $0.stagePrefs = curPrefs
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
        if mirrored || overlapped {
            return (false, false, true)
        }
        return (true, false, false)
    }

    internal func configureAndProtectMain(
        _ origins: [(displayID: UInt32, origin: StagePoint)],
        mainID: UInt32,
        mainOrigin: StagePoint,
        stageID: UInt32,
        stageOrigin: StagePoint
    ) async -> (StageFallbackReason, String)? {
        _ = stageOrigin
        // Only unmirror our owned virtual stage (LiveSystemDisplayController also unmirrors any peer
        // mirroring stageID), preserving user-configured human-to-human mirror sets (e.g. projector).
        let unmirrorIDs = [stageID]
        do {
            try await withInternalTopologyMutationAsync(refreshFence: true) {
                try displayController.configureDisplayTopology(
                    origins: origins,
                    unmirrorDisplayIDs: unmirrorIDs
                )
                await sleepIfNeeded(topologySettleDelayNanoseconds)
            }
        } catch {
            return (
                .displayConfigurationFailed,
                "Display topology configuration failed: \(error.localizedDescription)"
            )
        }

        var check = isStageIsolatedFromViewer(mainID: mainID, stageID: stageID)
        let normalizedOrigins: [(displayID: UInt32, origin: StagePoint)] = origins.map { item in
            (
                item.displayID,
                StagePoint(x: item.origin.x - mainOrigin.x, y: item.origin.y - mainOrigin.y)
            )
        }
        for _ in 0..<maxMainDisplayCorrections where !check.ok {
            await withInternalTopologyMutationAsync(refreshFence: true) {
                try? displayController.configureDisplayTopology(
                    origins: normalizedOrigins,
                    unmirrorDisplayIDs: unmirrorIDs
                )
                await sleepIfNeeded(topologySettleDelayNanoseconds)
            }
            check = isStageIsolatedFromViewer(mainID: mainID, stageID: stageID)
        }
        if check.ok {
            return nil
        }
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
                        restoreOrigins.map { ($0.id, $0.frame.origin) }
                    )
                }
                if settle {
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                }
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
