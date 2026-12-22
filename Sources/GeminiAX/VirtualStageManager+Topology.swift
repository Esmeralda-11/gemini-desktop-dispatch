@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

extension VirtualStageManager {
    internal static let explicitWakeReasons: Set<String> = ["system_wake", "screens_wake"]
    internal static let explicitUnlockReasons: Set<String> = ["screen_unlocked", "session_active"]

    internal nonisolated static func isExplicitWakeOrUnlockReason(_ reason: String) -> Bool {
        explicitWakeReasons.contains(reason) || explicitUnlockReasons.contains(reason)
    }

    private nonisolated static func activeWakeHealWindowLocked(
        _ s: inout StageSyncBridgeState, nowNs: UInt64
    ) -> WakeHealWindow? {
        guard let window = s.wakeHealWindow else { return nil }
        if nowNs >= window.deadlineNs {
            s.wakeHealWindow = nil
            return nil
        }
        return window
    }

    private nonisolated static func takeExpiredFreezeGenerationLocked(
        _ s: StageSyncBridgeState, nowNs: UInt64
    ) -> UInt64 {
        let freeze = s.topologyFreeze
        return (freeze.generation != 0 && nowNs >= freeze.expiresAtNs) ? freeze.generation : 0
    }

    private nonisolated static func clearExpiredFreezeTaskLocked(
        _ s: inout StageSyncBridgeState, nowNs: UInt64
    ) -> Task<Void, Never>? {
        guard s.topologyFreeze.generation != 0, nowNs >= s.topologyFreeze.expiresAtNs else {
            return nil
        }
        let task = s.topologyFreeze.timeoutTask
        s.topologyFreeze.timeoutTask = nil
        s.topologyFreeze.generation = 0
        s.topologyFreeze.expiresAtNs = 0
        return task
    }

    internal nonisolated static func evaluateStageMirrorAndOverlap(
        stage: DisplayInfo, in displays: [DisplayInfo], humanViewers: [DisplayInfo]
    ) -> (mirrored: Bool, overlapped: Bool) {
        let mirrored =
            stage.isInMirrorSet || stage.mirrorsDisplayID != 0
            || displays.contains(where: { $0.id != stage.id && $0.mirrorsDisplayID == stage.id })
            || humanViewers.contains(where: { $0.isInMirrorSet && $0.mirrorsDisplayID == stage.id })
        let overlapped = stage.isMain || humanViewers.contains(where: { stage.frame.intersects($0.frame) })
        return (mirrored, overlapped)
    }

    internal func maybeHotUpgradeCursorWallIfTrusted(displays: [DisplayInfo]) {
        guard stagePrefs.cursorWall else { return }
        let (diag, upgrader) = syncBridge.withLock { ($0.wallDiagnostics, $0.upgradeWallIfNeeded) }
        guard diag.backend == .nseventFallback, !diag.isTripped, let upgrader,
            readEnvironment(for: displays).axTrusted
        else { return }
        upgrader()
    }

    nonisolated public var currentOwnedStageDisplayIDs: Set<UInt32> {
        syncBridge.withLock { s in
            Set([s.stageDisplayID, s.ownedAllocatedDisplayID].compactMap { $0 })
        }
    }

    nonisolated public var currentSessionLatches: SessionLatchMask {
        syncBridge.withLock { $0.sessionLatches }
    }

    nonisolated public var currentSleepEpoch: UInt64 {
        syncBridge.withLock { $0.sleepEpoch }
    }

    nonisolated public func setObservedWorkloadCount(_ count: Int) {
        syncBridge.withLock { $0.observedWorkloadCount = max(0, count) }
    }

    nonisolated public func setActiveRenderDemandProvider(_ provider: (@Sendable () -> Bool)?) {
        syncBridge.withLock { $0.activeRenderDemandProvider = provider }
    }

    nonisolated public func setHasPendingApprovalProvider(_ provider: (@Sendable () -> Bool)?) {
        syncBridge.withLock { $0.hasPendingApprovalProvider = provider }
    }

    nonisolated public func setOnSystemSleepFrozenChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        syncBridge.withLock { $0.onSystemSleepFrozenChanged = handler }
    }

    nonisolated public func setOnWakeHeadlessSettled(_ handler: (@Sendable () -> Void)?) {
        syncBridge.withLock { $0.onWakeHeadlessSettled = handler }
    }

    nonisolated public func isLiveRenderDemandActive() -> Bool {
        if automationState.probeState() != .idle { return true }
        let (count, provider) = syncBridge.withLock { ($0.observedWorkloadCount, $0.activeRenderDemandProvider) }
        return count > 0 || (provider?() ?? false)
    }

    nonisolated public var isPerformingInternalTopologyMutation: Bool {
        syncBridge.withLock { $0.internalTopologyMutationDepth > 0 }
    }

    nonisolated internal func beginInternalTopologyMutation() {
        syncBridge.withLock { $0.internalTopologyMutationDepth += 1 }
    }

    nonisolated internal func endInternalTopologyMutation(refreshFence: Bool) {
        let reachedZero = syncBridge.withLock { s -> Bool in
            s.internalTopologyMutationDepth = max(0, s.internalTopologyMutationDepth - 1)
            return s.internalTopologyMutationDepth == 0
        }
        if reachedZero && refreshFence { refreshCursorFenceGeometry() }
    }

    internal func withInternalTopologyMutationAsync<T>(
        refreshFence: Bool = true, _ body: () async throws -> T
    ) async rethrows -> T {
        beginInternalTopologyMutation()
        defer { endInternalTopologyMutation(refreshFence: refreshFence) }
        return try await body()
    }

    nonisolated public var currentTopologyReconfigurationFreezeGeneration: UInt64 {
        syncBridge.withLock { $0.topologyFreeze.generation }
    }

    /// 0ms atomic freeze invoked synchronously on external `CGDisplayReconfigurationCallBack(.beginConfigurationFlag)`.
    @discardableResult
    nonisolated public func beginTopologyReconfigurationFreeze(
        reason: String = "cg_display_begin_configuration"
    ) -> UInt64 {
        _ = reason
        let nowNs = uptimeNanosecondsProvider()
        let timeoutNs = reconfigFreezeTimeoutNanoseconds
        let (gen, skippedSelfMutation, sink, prevTask) = syncBridge.withLock {
            s -> (UInt64, Bool, (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?, Task<Void, Never>?) in
            if s.internalTopologyMutationDepth > 0 {
                return (s.topologyFreeze.generation, true, nil, nil)
            }
            let oldTask = s.topologyFreeze.timeoutTask
            s.topologyFreeze.timeoutTask = nil
            s.topologyFreeze.sequence &+= 1
            if s.topologyFreeze.sequence == 0 { s.topologyFreeze.sequence = 1 }
            let nextGen = s.topologyFreeze.sequence
            s.topologyFreeze.generation = nextGen
            s.topologyFreeze.expiresAtNs = nowNs &+ timeoutNs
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
            let superseded = syncBridge.withLock { s -> Bool in
                guard s.topologyFreeze.generation == gen else { return true }
                s.topologyFreeze.timeoutTask = fallbackTask
                return false
            }
            if superseded { fallbackTask.cancel() }
        }
        return gen
    }

    nonisolated public func endTopologyReconfigurationFreeze(generation: UInt64? = nil) {
        let (wasFrozen, taskToCancel) = syncBridge.withLock { s -> (Bool, Task<Void, Never>?) in
            guard s.topologyFreeze.generation != 0 else { return (false, nil) }
            if let expected = generation, s.topologyFreeze.generation != expected {
                return (false, nil)
            }
            let t = s.topologyFreeze.timeoutTask
            s.topologyFreeze.timeoutTask = nil
            s.topologyFreeze.generation = 0
            s.topologyFreeze.expiresAtNs = 0
            return (true, t)
        }
        taskToCancel?.cancel()
        if wasFrozen { refreshCursorFenceGeometry() }
    }

    nonisolated public var isTopologyReconfigurationFrozen: Bool {
        let nowNs = uptimeNanosecondsProvider()
        let check = syncBridge.withLock { s -> (frozen: Bool, expiredGen: UInt64) in
            let expired = Self.takeExpiredFreezeGenerationLocked(s, nowNs: nowNs)
            return (s.topologyFreeze.generation != 0 && expired == 0, expired)
        }
        if check.expiredGen != 0 { endTopologyReconfigurationFreeze(generation: check.expiredGen) }
        return check.frozen
    }

    nonisolated internal func unregisterFenceSubscriber(_ id: UUID, clearingSink: Bool = false) {
        let staleTask = syncBridge.withLock { s -> Task<Void, Never>? in
            _ = s.subscribers.remove(id)
            if clearingSink && s.subscribers.isEmpty {
                s.fastSnapshotSink = nil
                s.upgradeWallIfNeeded = nil
                s.wallDiagnostics = CursorWallDiagnosticState()
                let t = s.topologyFreeze.timeoutTask
                s.topologyFreeze.timeoutTask = nil
                return t
            }
            return nil
        }
        staleTask?.cancel()
    }

    nonisolated internal func registerWallBindings(
        subscriberID: UUID?, sink: (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?,
        upgradeIfNeeded: (@Sendable () -> Void)? = nil
    ) {
        syncBridge.withLock { s in
            if let subscriberID { s.subscribers.insert(subscriberID) }
            s.fastSnapshotSink = sink
            s.upgradeWallIfNeeded = upgradeIfNeeded
        }
        refreshCursorFenceGeometry()
    }

    nonisolated internal func updateWallDiagnostics(_ diag: CursorWallDiagnosticState) {
        syncBridge.withLock { $0.wallDiagnostics = diag }
    }

    nonisolated internal func cancelWakeHeadlessSettleTask() {
        let old = syncBridge.withLock { s -> Task<Void, Never>? in
            let existing = s.wakeHeadlessSettleTask
            s.wakeHeadlessSettleTask = nil
            return existing
        }
        old?.cancel()
    }

    nonisolated public func recordSleepOrLockEvent(reason: String) {
        switch reason {
        case "screens_sleep":
            setDisplaySleepLatched(true)
        case "screen_locked", "session_resigned":
            setScreenLockLatched(true)
        default:
            setSleepPaused(true)
        }
    }

    nonisolated public func setSleepPaused(_ paused: Bool) {
        let displays = paused ? displayController.onlineDisplays() : []
        let owned = paused ? currentOwnedStageDisplayIDs : []
        let humanViewers =
            paused
            ? StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: owned)
            : []
        let outcome = syncBridge.withLock {
            s -> (cancelled: Task<Void, Never>?, notifyFreeze: (@Sendable (Bool) -> Void)?) in
            let wasSleeping = s.sessionLatches.contains(.systemSleep)
            var toCancel: Task<Void, Never>?
            if paused {
                s.hadPhysicalViewerBeforeSleep =
                    !humanViewers.isEmpty || s.hadPhysicalViewerBeforeDisplaySleep
                s.sessionLatches.insert(.systemSleep)
                s.sleepEpoch &+= 1
                s.wakeHealWindow?.intents.remove(.explicitWake)
                toCancel = s.wakeHeadlessSettleTask
                s.wakeHeadlessSettleTask = nil
                return (toCancel, wasSleeping ? nil : s.onSystemSleepFrozenChanged)
            }
            s.sessionLatches.remove(.systemSleep)
            s.hadPhysicalViewerBeforeSleep = false
            return (nil, wasSleeping ? s.onSystemSleepFrozenChanged : nil)
        }
        outcome.cancelled?.cancel()
        outcome.notifyFreeze?(paused)
        refreshCursorFenceGeometry()
    }

    nonisolated public func setDisplaySleepLatched(_ latched: Bool) {
        let displays = latched ? displayController.onlineDisplays() : []
        let owned = latched ? currentOwnedStageDisplayIDs : []
        let humanViewers =
            latched
            ? StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: owned)
            : []
        let cancelled = syncBridge.withLock { s -> Task<Void, Never>? in
            if latched {
                let hasViewer =
                    !humanViewers.isEmpty
                    || s.leaseMode == .isolatedStage
                    || s.expectedMainDisplayID != nil
                if hasViewer {
                    s.hadPhysicalViewerBeforeDisplaySleep = true
                }
                s.sessionLatches.insert(.displaySleep)
                s.sleepEpoch &+= 1
                s.wakeHealWindow?.intents.remove(.explicitWake)
                let old = s.wakeHeadlessSettleTask
                s.wakeHeadlessSettleTask = nil
                return old
            }
            s.sessionLatches.remove(.displaySleep)
            s.hadPhysicalViewerBeforeDisplaySleep = false
            return nil
        }
        cancelled?.cancel()
        refreshCursorFenceGeometry()
    }

    nonisolated public func setScreenLockLatched(_ latched: Bool) {
        let cancelled = syncBridge.withLock { s -> Task<Void, Never>? in
            if latched {
                s.sessionLatches.insert(.screenLocked)
                s.sleepEpoch &+= 1
                s.wakeHealWindow?.intents.remove(.explicitUnlock)
                let old = s.wakeHeadlessSettleTask
                s.wakeHeadlessSettleTask = nil
                return old
            }
            s.sessionLatches.remove(.screenLocked)
            return nil
        }
        cancelled?.cancel()
        refreshCursorFenceGeometry()
    }

    nonisolated public var hasPendingWakeHealWindow: Bool {
        let nowNs = uptimeNanosecondsProvider()
        return syncBridge.withLock { Self.activeWakeHealWindowLocked(&$0, nowNs: nowNs) != nil }
    }

    nonisolated internal var pendingExplicitWakeIntent: Bool {
        let nowNs = uptimeNanosecondsProvider()
        return syncBridge.withLock {
            Self.activeWakeHealWindowLocked(&$0, nowNs: nowNs)?.intents.contains(.explicitWake) ?? false
        }
    }

    nonisolated internal var pendingExplicitUnlockIntent: Bool {
        let nowNs = uptimeNanosecondsProvider()
        return syncBridge.withLock {
            Self.activeWakeHealWindowLocked(&$0, nowNs: nowNs)?.intents.contains(.explicitUnlock) ?? false
        }
    }

    nonisolated internal func armPendingWakeHealWindow(
        reason: String? = nil, includeExplicitWake: Bool = true
    ) {
        let expires = uptimeNanosecondsProvider() &+ Self.wakeHealLateDisplayWindowNanoseconds
        let nowNs = uptimeNanosecondsProvider()
        syncBridge.withLock { s in
            var intents = Self.activeWakeHealWindowLocked(&s, nowNs: nowNs)?.intents ?? []
            if let reason {
                if includeExplicitWake && Self.explicitWakeReasons.contains(reason) {
                    intents.insert(.explicitWake)
                }
                if Self.explicitUnlockReasons.contains(reason) {
                    intents.insert(.explicitUnlock)
                }
            }
            s.wakeHealWindow = WakeHealWindow(deadlineNs: expires, intents: intents)
        }
    }

    nonisolated internal func clearPendingWakeHealWindow() {
        syncBridge.withLock { $0.wakeHealWindow = nil }
    }

    /// Evaluates immediate latch unfreezing vs. DarkWake retention vs. 2.8s `wakeHeadlessSettleTask` scheduling.
    @discardableResult
    nonisolated public func recordWakeOrUnlockEvent(
        reason: String, displaysOverride: [DisplayInfo]? = nil
    ) -> Bool {
        let displays = displaysOverride ?? displayController.onlineDisplays()
        let ownedIDs = currentOwnedStageDisplayIDs
        let humanViewers = StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: ownedIDs)
        let hasAwakeHuman = humanViewers.contains { !$0.isAsleep }
        let allHumanAsleep = !humanViewers.isEmpty && humanViewers.allSatisfy(\.isAsleep)
        let liveLocked = screenLockReader()
        let isUnlock = Self.explicitUnlockReasons.contains(reason)

        if reason == "system_wake" {
            if hasAwakeHuman {
                armPendingWakeHealWindow(reason: reason)
                unfreezeSleepLatchesImmediately(clearScreenLock: false)
                return true
            }
            if allHumanAsleep {
                // DarkWake with sleeping physical viewer(s) online: keep `.systemSleep` & power freeze active.
                cancelWakeHeadlessSettleTask()
                refreshCursorFenceGeometry()
                return false
            }
            // 0 online human displays: hold `.systemSleep` and probe after 2.8s settle window.
            armPendingWakeHealWindow(reason: reason, includeExplicitWake: false)
            scheduleWakeHeadlessSettleTask()
            return false
        }

        if reason == "screens_wake" {
            armPendingWakeHealWindow(reason: reason)
            let holdDisplayForSlowDP = syncBridge.withLock { s -> Bool in
                humanViewers.isEmpty && s.hadPhysicalViewerBeforeDisplaySleep
            }
            if holdDisplayForSlowDP {
                unfreezeSystemSleepLatchOnly()
                scheduleWakeHeadlessSettleTask()
            } else {
                unfreezeSleepLatchesImmediately(clearScreenLock: false)
            }
            return true
        }

        if isUnlock {
            armPendingWakeHealWindow(reason: reason)
            guard !liveLocked else {
                refreshCursorFenceGeometry()
                return false
            }
            if hasAwakeHuman {
                unfreezeSleepLatchesImmediately(clearScreenLock: true)
                return true
            }
            let shouldArmSettle = syncBridge.withLock { s -> Bool in
                s.sessionLatches.remove(.screenLocked)
                return humanViewers.isEmpty
                    && (s.sessionLatches.contains(.systemSleep)
                        || s.sessionLatches.contains(.displaySleep))
            }
            if shouldArmSettle {
                scheduleWakeHeadlessSettleTask()
            } else {
                refreshCursorFenceGeometry()
            }
            return true
        }

        armPendingWakeHealWindow(reason: reason)
        return true
    }

    private nonisolated func unfreezeSystemSleepLatchOnly() {
        let notify = syncBridge.withLock { s -> (@Sendable (Bool) -> Void)? in
            let wasSys = s.sessionLatches.contains(.systemSleep)
            s.sessionLatches.remove(.systemSleep)
            s.hadPhysicalViewerBeforeSleep = false
            return wasSys ? s.onSystemSleepFrozenChanged : nil
        }
        notify?(false)
        refreshCursorFenceGeometry()
    }

    private nonisolated func unfreezeSleepLatchesImmediately(clearScreenLock: Bool) {
        let res = syncBridge.withLock {
            s -> (cancelled: Task<Void, Never>?, notify: (@Sendable (Bool) -> Void)?) in
            let oldTask = s.wakeHeadlessSettleTask
            s.wakeHeadlessSettleTask = nil
            let wasSys = s.sessionLatches.contains(.systemSleep)
            s.sessionLatches.remove([.systemSleep, .displaySleep])
            if clearScreenLock { s.sessionLatches.remove(.screenLocked) }
            s.hadPhysicalViewerBeforeDisplaySleep = false
            s.hadPhysicalViewerBeforeSleep = false
            return (oldTask, wasSys ? s.onSystemSleepFrozenChanged : nil)
        }
        res.cancelled?.cancel()
        res.notify?(false)
        refreshCursorFenceGeometry()
    }

    nonisolated internal func scheduleWakeHeadlessSettleTask() {
        let delayNs = wakeHeadlessSettleNanoseconds
        let epoch = syncBridge.withLock { $0.sleepEpoch }
        let settleTask = Task.detached(priority: .utility) { [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            await self.evaluateWakeHeadlessSettleOnExpiry(expectedEpoch: epoch)
        }
        let replaced = syncBridge.withLock { s -> (old: Task<Void, Never>?, stale: Bool) in
            guard s.sleepEpoch == epoch else { return (nil, true) }
            let prev = s.wakeHeadlessSettleTask
            s.wakeHeadlessSettleTask = settleTask
            return (prev, false)
        }
        replaced.old?.cancel()
        if replaced.stale { settleTask.cancel() }
    }

    internal func evaluateWakeHeadlessSettleOnExpiry(expectedEpoch: UInt64) async {
        guard !Task.isCancelled else { return }
        let displays = displayController.onlineDisplays()
        let ownedIDs = ownedDisplayIDSet()
        let humanViewers = StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: ownedIDs)
        if !humanViewers.isEmpty {
            cancelWakeHeadlessSettleTask()
            if humanViewers.contains(where: { !$0.isAsleep }) {
                _ = await healStageAfterWakeOrUnlock(reason: "cg_display_reconfigured")
            }
            return
        }
        let fullWakeCap = fullWakeCapabilityReader()
        let isClamshell = clamshellClosedReader() || displays.contains(where: \.isClamshellClosed)
        let liveLocked = screenLockReader()

        let verdict = syncBridge.withLock {
            s -> (
                proceed: Bool,
                notifyUnfreeze: (@Sendable (Bool) -> Void)?,
                notifyWakeSettled: (@Sendable () -> Void)?
            ) in
            guard s.sleepEpoch == expectedEpoch else { return (false, nil, nil) }
            s.wakeHeadlessSettleTask = nil
            if liveLocked || s.sessionLatches.contains(.screenLocked) {
                return (false, nil, nil)
            }
            if s.sessionLatches.contains(.systemSleep) {
                let allowFullWake: Bool
                switch fullWakeCap {
                case .some(true):
                    allowFullWake = true
                case .some(false):
                    // Hard veto: explicit DarkWake capability must never unfreeze regardless of heuristics.
                    allowFullWake = false
                case .none:
                    allowFullWake = !s.hadPhysicalViewerBeforeSleep && !isClamshell
                }
                guard allowFullWake else { return (false, nil, nil) }
                s.sessionLatches.remove([.systemSleep, .displaySleep])
                s.hadPhysicalViewerBeforeDisplaySleep = false
                s.hadPhysicalViewerBeforeSleep = false
                return (true, s.onSystemSleepFrozenChanged, s.onWakeHeadlessSettled)
            }
            if s.sessionLatches.contains(.displaySleep) {
                guard !isClamshell else { return (false, nil, nil) }
                s.sessionLatches.remove(.displaySleep)
                s.hadPhysicalViewerBeforeDisplaySleep = false
                return (true, nil, s.onWakeHeadlessSettled)
            }
            return (false, nil, nil)
        }
        verdict.notifyUnfreeze?(false)
        guard verdict.proceed else { return }
        refreshCursorFenceGeometry()
        verdict.notifyWakeSettled?()
        _ = await reconcileTopologyAfterSystemEvent(reason: "wake_headless_settle")
    }

    internal func clearWakeOrUnlockLatchesIfEligible(
        reason: String, displays: [DisplayInfo], armWindowIfExplicit: Bool = true
    ) {
        let isExplicitWakeOrUnlock = Self.isExplicitWakeOrUnlockReason(reason)
        if armWindowIfExplicit && isExplicitWakeOrUnlock {
            _ = recordWakeOrUnlockEvent(reason: reason, displaysOverride: displays)
        }
        let ownedIDs = ownedDisplayIDSet()
        let humanViewers = StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: ownedIDs)
        let hasAwakeHuman = humanViewers.contains { !$0.isAsleep }
        let allHumanAsleep = !humanViewers.isEmpty && humanViewers.allSatisfy(\.isAsleep)
        let liveLocked = screenLockReader()
        let nowNs = uptimeNanosecondsProvider()
        let explicitUnlock = Self.explicitUnlockReasons.contains(reason)

        let transition = syncBridge.withLock {
            s -> (cancelled: Task<Void, Never>?, notifyUnfreeze: (@Sendable (Bool) -> Void)?) in
            var toCancel: Task<Void, Never>?
            if !humanViewers.isEmpty, s.wakeHeadlessSettleTask != nil {
                toCancel = s.wakeHeadlessSettleTask
                s.wakeHeadlessSettleTask = nil
            }
            let activeWin = Self.activeWakeHealWindowLocked(&s, nowNs: nowNs)
            let hasIntent = activeWin != nil || isExplicitWakeOrUnlock
            guard hasIntent || toCancel != nil else { return (toCancel, nil) }

            if ((activeWin?.intents.contains(.explicitUnlock) == true) || explicitUnlock) && !liveLocked {
                s.sessionLatches.remove(.screenLocked)
            }
            if hasAwakeHuman && !allHumanAsleep && !liveLocked
                && !s.sessionLatches.contains(.screenLocked)
            {
                let wasSys = s.sessionLatches.contains(.systemSleep)
                s.sessionLatches.remove([.systemSleep, .displaySleep])
                s.hadPhysicalViewerBeforeDisplaySleep = false
                s.hadPhysicalViewerBeforeSleep = false
                return (toCancel, wasSys ? s.onSystemSleepFrozenChanged : nil)
            }
            return (toCancel, nil)
        }
        transition.cancelled?.cancel()
        transition.notifyUnfreeze?(false)
        if isExplicitWakeOrUnlock && !armWindowIfExplicit {
            refreshCursorFenceGeometry()
        }
    }

    nonisolated internal var currentFenceGeometry: CursorFenceGeometry? {
        syncBridge.withLock { $0.geometry }
    }

    nonisolated internal var currentFastSnapshot: CursorWallFastSnapshot {
        let nowNs = uptimeNanosecondsProvider()
        let s = syncBridge.withLock { state -> (CursorFenceGeometry?, StageUserPrefs, Bool, UInt64) in
            let expiredGen = Self.takeExpiredFreezeGenerationLocked(state, nowNs: nowNs)
            let paused =
                state.isSessionPausedForWall
                || (state.topologyFreeze.generation != 0 && expiredGen == 0)
            return (state.geometry, state.stagePrefs, paused, expiredGen)
        }
        if s.3 != 0 { endTopologyReconfigurationFreeze(generation: s.3) }
        return CursorWallFastSnapshot(
            geometry: s.2 ? nil : s.0, cursorWallEnabled: s.1.cursorWall && !s.2,
            passthroughHotkey: s.1.passthroughHotkey)
    }

    nonisolated internal var cursorFenceObserverCountForTesting: Int {
        syncBridge.withLock { $0.subscribers.count }
    }

    nonisolated internal func refreshCursorFenceGeometry(adding: UUID? = nil, resetCircuitBreaker: Bool = false) {
        let nowNs = uptimeNanosecondsProvider()
        let snap = syncBridge.withLock {
            s -> (
                StageMode, OwnedStageLeaseMode, UInt32?, UInt32?,
                StageAttachedEdge?, UInt32?, UInt64, Task<Void, Never>?
            ) in
            let expiredTask = Self.clearExpiredFreezeTaskLocked(&s, nowNs: nowNs)
            return (
                s.activeMode, s.leaseMode, s.stageDisplayID, s.expectedMainDisplayID,
                s.attachedEdge, s.hostDisplayID, s.generation, expiredTask
            )
        }
        snap.7?.cancel()
        let fresh = computeCursorFenceGeometry(
            activeMode: snap.0, leaseMode: snap.1, stageID: snap.2, expectedMainID: snap.3,
            attachedEdgeHint: snap.4, hostIDHint: snap.5)
        let sinkAndFast = syncBridge.withLock {
            s -> ((@Sendable (CursorWallFastSnapshot, Bool) -> Void)?, CursorWallFastSnapshot) in
            if let adding { s.subscribers.insert(adding) }
            if s.generation == snap.6 { s.geometry = fresh }
            let paused = s.isSessionPausedForWall || (s.topologyFreeze.generation != 0)
            let fast = CursorWallFastSnapshot(
                geometry: paused ? nil : s.geometry, cursorWallEnabled: s.stagePrefs.cursorWall && !paused,
                passthroughHotkey: s.stagePrefs.passthroughHotkey)
            return (s.fastSnapshotSink, fast)
        }
        sinkAndFast.0?(sinkAndFast.1, resetCircuitBreaker)
    }

    private nonisolated func computeCursorFenceGeometry(
        activeMode: StageMode, leaseMode: OwnedStageLeaseMode, stageID: UInt32?, expectedMainID: UInt32?,
        attachedEdgeHint: StageAttachedEdge?, hostIDHint: UInt32?
    ) -> CursorFenceGeometry? {
        guard activeMode == .virtualStage, leaseMode == .isolatedStage, let stageID else { return nil }
        let displays = displayController.onlineDisplays()
        let viewers = StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: [stageID])
        guard !viewers.isEmpty, let stageDisp = displays.first(where: { $0.id == stageID }),
            stageDisp.frame.isValidPositive,
            let mainDisp = viewers.first(where: \.isMain)
                ?? expectedMainID.flatMap({ id in viewers.first(where: { $0.id == id }) })
                ?? viewers.first,
            mainDisp.frame.isValidPositive
        else { return nil }
        let check = Self.evaluateStageMirrorAndOverlap(stage: stageDisp, in: displays, humanViewers: viewers)
        guard !check.mirrored, !check.overlapped else { return nil }

        let otherViewerFrames = viewers.compactMap {
            ($0.id != mainDisp.id && $0.frame.isValidPositive) ? $0.frame : nil
        }
        let inferred = StageTopologyPlanner.inferAttachedEdge(
            stageFrame: stageDisp.frame, hostFrames: [mainDisp.frame] + otherViewerFrames)
        let hostFrame =
            inferred?.hostFrame
            ?? hostIDHint.flatMap({ hid in viewers.first(where: { $0.id == hid })?.frame })
            ?? mainDisp.frame
        let edge = inferred?.edge ?? attachedEdgeHint ?? .diagonalCorner
        let hasExternalVirtualViewer = viewers.contains { $0.role == .externalVirtualViewer }
        return CursorFenceGeometry(
            stageFrame: stageDisp.frame, mainFrame: mainDisp.frame, otherPhysicalFrames: otherViewerFrames,
            attachedEdge: edge, hostFrame: hostFrame, allowHardwareWarp: !hasExternalVirtualViewer)
    }

    internal func mainDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first(where: \.isMain) ?? displays.first
    }

    internal func activeStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        activeStageDisplayID.flatMap { id in displays.first(where: { $0.id == id }) }
    }

    internal func isolatedStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        guard leaseMode == .isolatedStage, !viewerDisplays(in: displays).isEmpty, displays.count >= 2,
            let stage = activeStage(in: displays), stage.id != mainDisplay(in: displays)?.id
        else { return nil }
        let human = allHumanViewers(in: displays, excludingStageID: stage.id)
        let check = Self.evaluateStageMirrorAndOverlap(stage: stage, in: displays, humanViewers: human)
        return (!check.mirrored && !check.overlapped) ? stage : nil
    }

    internal func effectiveStageDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        if leaseMode == .headlessCanvas {
            return viewerDisplays(in: displays).isEmpty ? activeStage(in: displays) : nil
        }
        if let isolated = isolatedStage(in: displays) {
            return isolated
        }
        // Preserve parked virtual stage identity when external DP monitors drop HPD during display sleep.
        if sessionInteractiveState(for: displays) == .displayAsleepUnlocked,
            leaseMode == .isolatedStage,
            let owned = ownedStageAllocation,
            let stage = activeStage(in: displays),
            stage.id == owned.displayID
        {
            return stage
        }
        return nil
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
            win, within: disp.frame, inset: StageTopologyPlanner.safeWindowInset)
            || disp.frame.intersects(win)
    }

    @discardableResult
    internal func saveMainFrame(_ frame: StageRect) -> Bool {
        transientClampedMainFrame = nil
        lastMainScreenFrame = frame
        _ = prefsStore?.saveLastMainScreenFrame(frame)
        return true
    }

    internal func outcome(
        ok: Bool = true, _ message: String? = nil, code: String? = nil,
        state: StageWindowState? = nil, running: Bool? = nil
    ) -> StageOutcome {
        if let state { windowState = state }
        return StageOutcome(
            ok: ok, status: statusSnapshot(daemonRunning: running ?? (daemonPID != nil)),
            message: message, errorCode: code)
    }

    @discardableResult
    internal func setStage(
        id: UInt32? = nil, mainID: UInt32?, lease: OwnedStageLeaseMode = .none,
        degraded: StageFallbackReason? = nil, clearHold: Bool = false, msg: String? = nil
    ) -> StageOutcome {
        let curLease = leaseMode
        let resolvedLease: OwnedStageLeaseMode =
            if id != nil { (lease == .none) ? ((curLease == .none) ? .isolatedStage : curLease) : lease }
            else { .none }
        let mode: StageMode = (id != nil) ? .virtualStage : .keepBehind
        let clearPlacement = (id == nil || resolvedLease == .headlessCanvas)
        if id != nil {
            degradedReason = nil
            if windowState == .degradedKeepBehind { windowState = .backgroundMain }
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
        syncBridge.withLock {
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
            ? outcome(ok: degraded == nil, msg, code: degraded?.rawValue) : StageOutcome(ok: degraded == nil)
    }

    internal func isStageIsolatedFromViewer(mainID: UInt32, stageID: UInt32) -> (
        ok: Bool, mainUsurped: Bool, mirrorOrOverlap: Bool
    ) {
        let currentMainID = displayController.mainDisplayID()
        if currentMainID != mainID { return (false, true, false) }
        let live = displayController.onlineDisplays()
        let allHuman = allHumanViewers(in: live, excludingStageID: stageID)
        guard let liveStage = live.first(where: { $0.id == stageID }), allHuman.contains(where: { $0.id == mainID })
        else { return (false, currentMainID != mainID, true) }
        let check = Self.evaluateStageMirrorAndOverlap(stage: liveStage, in: live, humanViewers: allHuman)
        return (check.mirrored || check.overlapped) ? (false, false, true) : (true, false, false)
    }

    internal func configureAndProtectMain(
        _ origins: [(displayID: UInt32, origin: StagePoint)], mainID: UInt32, mainOrigin: StagePoint, stageID: UInt32
    ) async -> (StageFallbackReason, String)? {
        let unmirrorIDs = [stageID]
        do {
            try await withInternalTopologyMutationAsync(refreshFence: true) {
                try displayController.configureDisplayTopology(origins: origins, unmirrorDisplayIDs: unmirrorIDs)
                await sleepIfNeeded(topologySettleDelayNanoseconds)
            }
        } catch {
            return (.displayConfigurationFailed, "Display topology configuration failed: \(error.localizedDescription)")
        }

        var check = isStageIsolatedFromViewer(mainID: mainID, stageID: stageID)
        let normalizedOrigins = origins.map {
            ($0.displayID, StagePoint(x: $0.origin.x - mainOrigin.x, y: $0.origin.y - mainOrigin.y))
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
            return (.usurpedMainDisplayRollback, "Virtual stage usurped main display, rolled back immediately.")
        }
        return (
            .displayConfigurationFailed,
            "Virtual stage remained mirrored or overlapped external viewer, destroyed immediately."
        )
    }

    @discardableResult
    internal func teardownOwned(
        mainID: UInt32?, degraded: StageFallbackReason? = nil, clearHold: Bool = false,
        rescue: (wasParked: Bool, fallback: StageRect?, candidates: [DisplayInfo])? = nil,
        restoreOrigins: [DisplayInfo] = [], settle: Bool = false, msg: String? = nil
    ) async -> StageOutcome {
        if let r = rescue, r.wasParked, !r.candidates.isEmpty {
            _ = await rescueToMainIfPossible(
                windowPositioner.readGeminiWindowFrame() ?? r.fallback,
                from: r.candidates, excludingOwned: true)
        }
        let tokenToDestroy = ownedStageAllocation?.token
        ownedStageAllocation = nil
        if tokenToDestroy != nil || !restoreOrigins.isEmpty || settle {
            await withInternalTopologyMutationAsync(refreshFence: false) {
                if let token = tokenToDestroy { displayController.destroyVirtualDisplay(token: token) }
                if !restoreOrigins.isEmpty {
                    try? displayController.configureDisplayOrigins(restoreOrigins.map { ($0.id, $0.frame.origin) })
                }
                if settle { await sleepIfNeeded(topologySettleDelayNanoseconds) }
            }
        }
        return setStage(id: nil, mainID: mainID, lease: .none, degraded: degraded, clearHold: clearHold, msg: msg)
    }
}
