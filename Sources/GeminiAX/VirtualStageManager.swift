@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

public enum OwnedStageLeaseMode: String, Codable, Sendable, Equatable {
    case none
    case headlessCanvas = "headless_canvas"
    case isolatedStage = "isolated_stage"
}

/// Manages the single fixed-identity virtual display (`0x4744:0x4402:0x4744_0002`, `"GDD Virtual Stage"`):
/// - Pure headless idle: holds `0` virtual displays so remote clients (such as NetEase UU Remote)
///   detect true 0-display headless and create their native client-resolution virtual display.
/// - Pure headless active: leases `1` temporary `1920x1080` `HeadlessCanvas` at `(0, 0)` with air-wall disabled,
///   zero `lastMainScreenFrame` writes, and zero `revealAndRaiseGeminiWindow` focus steals.
/// - External viewer online (`.physicalViewer` or `.externalVirtualViewer`): atomically unmirrors, restores
///   all viewers to shifted coordinates, and isolates the single virtual stage outside all viewers.
public actor VirtualStageManager: StageControlling {
    public nonisolated static let defaultHeadlessIdleGraceNanoseconds: UInt64 = 15_000_000_000
    public nonisolated static let reconfigFreezeSafetyTimeoutNanoseconds: UInt64 = 5_000_000_000
    public nonisolated static let wakeHealLateDisplayWindowNanoseconds: UInt64 = 15_000_000_000

    internal struct CursorFenceSyncState: Sendable {
        var activeMode: StageMode = .keepBehind
        var leaseMode: OwnedStageLeaseMode = .none
        var stageDisplayID: UInt32?
        var expectedMainDisplayID: UInt32?
        var generation: UInt64 = 0
        var geometry: CursorFenceGeometry?
        var subscribers: Set<UUID> = []
        var attachedEdge: StageAttachedEdge?
        var hostDisplayID: UInt32?
        var cornerMargins: StageCornerMargins?
        var stagePrefs = StageUserPrefs(updatedAtMs: 0)
        var sleepPaused = false
        var displaySleepLatched = false
        var screenLockLatched = false
        var pendingWakeHealUntilNs: UInt64 = 0
        var internalTopologyMutationDepth: Int = 0
        var reconfigFreezeSequence: UInt64 = 0
        var reconfigFreezeGeneration: UInt64 = 0
        var reconfigFreezeExpiresAtNs: UInt64 = 0
        var reconfigFreezeTimeoutTask: Task<Void, Never>?
        var observedWorkloadCount: Int = 0
        var activeRenderDemandProvider: (@Sendable () -> Bool)?
        var wallDiagnostics = CursorWallDiagnosticState()
        var fastSnapshotSink: (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?
        var upgradeWallIfNeeded: (@Sendable () -> Void)?

        var isSessionPausedForWall: Bool {
            sleepPaused || displaySleepLatched || screenLockLatched
        }
    }

    internal nonisolated let displayController: any SystemDisplayControlling
    internal nonisolated let windowPositioner: any GeminiWindowPositioning
    internal nonisolated let prefsStore: StageWindowPrefsStore?
    internal nonisolated let stagePrefsStore: StageUserPrefsStore?
    internal nonisolated let systemEnvironmentReader: StageSystemEnvironmentReader
    internal nonisolated let screenLockReader: @Sendable () -> Bool
    internal nonisolated let automationState: StageAutomationState
    internal nonisolated let daemonPID: Int32?
    internal nonisolated let moveVerifyDelayNanoseconds: UInt64
    internal nonisolated let topologySettleDelayNanoseconds: UInt64
    internal nonisolated let headlessIdleGraceNanoseconds: UInt64
    internal nonisolated let reconfigFreezeTimeoutNanoseconds: UInt64
    internal nonisolated let uptimeNanosecondsProvider: @Sendable () -> UInt64
    internal nonisolated let maxMainDisplayCorrections: Int
    internal nonisolated let maxWindowMoveAttempts: Int
    internal nonisolated let cursorFenceSync = OSAllocatedUnfairLock<CursorFenceSyncState>(
        initialState: CursorFenceSyncState()
    )

    private var isStageTransactionActive = false
    private var stageTransactionWaiters: [CheckedContinuation<Void, Never>] = []

    internal var ownedStageAllocation: VirtualDisplayAllocation?
    internal var lastHeadlessActivityUptimeNs: UInt64 = 0
    internal var isWindowTransactionInFlight = false
    internal var windowState: StageWindowState = .backgroundMain
    internal var lastMainScreenFrame: StageRect?
    internal var transientClampedMainFrame: StageRect?
    internal var lastWindowTransactionEndedAtUptimeNs: UInt64?
    internal var recallHoldReason: String?
    internal var degradedReason: String?

    internal var leaseMode: OwnedStageLeaseMode {
        cursorFenceSync.withLock { $0.leaseMode }
    }
    internal var activeStageDisplayID: UInt32? {
        cursorFenceSync.withLock { $0.stageDisplayID }
    }
    internal var expectedMainDisplayID: UInt32? {
        cursorFenceSync.withLock { $0.expectedMainDisplayID }
    }
    internal var activeMode: StageMode {
        cursorFenceSync.withLock { $0.activeMode }
    }
    internal var stagePrefs: StageUserPrefs {
        get { cursorFenceSync.withLock { $0.stagePrefs } }
        set { cursorFenceSync.withLock { $0.stagePrefs = newValue } }
    }

    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        prefsStore: StageWindowPrefsStore? = nil,
        stagePrefsStore: StageUserPrefsStore? = nil,
        systemEnvironmentReader: StageSystemEnvironmentReader? = nil,
        screenLockReader: (@Sendable () -> Bool)? = nil,
        automationState: StageAutomationState = .shared,
        moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000,
        headlessIdleGraceNanoseconds: UInt64 = VirtualStageManager.defaultHeadlessIdleGraceNanoseconds,
        reconfigFreezeTimeoutNanoseconds: UInt64 =
            VirtualStageManager.reconfigFreezeSafetyTimeoutNanoseconds,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        },
        maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3,
        daemonPID: Int32? = nil
    ) {
        let isLiveDisplay = (displayController is LiveSystemDisplayController)
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.prefsStore = prefsStore
        self.stagePrefsStore = stagePrefsStore
        self.automationState = automationState
        let loadedPrefs = stagePrefsStore?.loadPrefs() ?? StageUserPrefs(updatedAtMs: 0)
        self.systemEnvironmentReader =
            systemEnvironmentReader
            ?? (isLiveDisplay
                ? StageSystemEnvironmentResolver.liveRead
                : StageSystemEnvironmentResolver.deterministicDefault)
        self.screenLockReader =
            screenLockReader
            ?? SystemSessionProbe.defaultScreenLockReader(forLiveDisplay: isLiveDisplay)
        self.lastMainScreenFrame = prefsStore?.loadLastMainScreenFrame()
        self.moveVerifyDelayNanoseconds = moveVerifyDelayNanoseconds
        self.topologySettleDelayNanoseconds = topologySettleDelayNanoseconds
        self.headlessIdleGraceNanoseconds = headlessIdleGraceNanoseconds
        self.reconfigFreezeTimeoutNanoseconds = reconfigFreezeTimeoutNanoseconds
        self.uptimeNanosecondsProvider = uptimeNanosecondsProvider
        self.maxMainDisplayCorrections = max(0, maxMainDisplayCorrections)
        self.maxWindowMoveAttempts = max(1, maxWindowMoveAttempts)
        self.daemonPID = daemonPID
        if loadedPrefs.backend == .none {
            self.degradedReason = "manual_stage_off"
        }
        self.cursorFenceSync.withLock { $0.stagePrefs = loadedPrefs }
    }

    deinit {
        cursorFenceSync.withLock { s -> Task<Void, Never>? in
            let t = s.reconfigFreezeTimeoutTask
            s.reconfigFreezeTimeoutTask = nil
            return t
        }?.cancel()
    }

    /// Non-reentrant FIFO async transaction gate serializing all multi-step stage mutations across `await`s.
    internal func withStageTransaction<T: Sendable>(
        _ operation: () async throws -> T
    ) async rethrows -> T {
        if isStageTransactionActive {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                stageTransactionWaiters.append(continuation)
            }
        } else {
            isStageTransactionActive = true
        }
        defer {
            if stageTransactionWaiters.isEmpty {
                isStageTransactionActive = false
            } else {
                stageTransactionWaiters.removeFirst().resume()
            }
        }
        return try await operation()
    }

    public var currentLeaseMode: OwnedStageLeaseMode { leaseMode }

    public func sessionInteractiveState() async -> SessionInteractiveState {
        sessionInteractiveState(for: displayController.onlineDisplays())
    }

    internal nonisolated func resolveSessionInteractiveState(
        displays: [DisplayInfo],
        ownedIDs: Set<UInt32>
    ) -> SessionInteractiveState {
        let latches = cursorFenceSync.withLock {
            ($0.screenLockLatched, $0.displaySleepLatched, $0.sleepPaused)
        }
        return SystemSessionProbe.resolveInteractiveState(
            isScreenLocked: screenLockReader(),
            screenLockLatched: latches.0,
            displaySleepLatched: latches.1,
            sleepPaused: latches.2,
            displays: displays,
            ownedStageIDs: ownedIDs)
    }

    internal func sessionInteractiveState(for displays: [DisplayInfo]) -> SessionInteractiveState {
        resolveSessionInteractiveState(displays: displays, ownedIDs: ownedDisplayIDSet())
    }

    public func isBackendDisabledByPrefs() -> Bool {
        reloadStagePrefsIfStored().backend == .none
    }

    @discardableResult
    internal func reloadStagePrefsIfStored() -> StageUserPrefs {
        if let saved = stagePrefsStore?.loadSavedPrefs() {
            stagePrefs = saved
        }
        return stagePrefs
    }

    internal func persistStagePrefs() {
        _ = stagePrefsStore?.savePrefs(stagePrefs)
    }

    internal func ownedDisplayIDSet() -> Set<UInt32> {
        Set([ownedStageAllocation?.displayID, activeStageDisplayID].compactMap { $0 })
    }

    internal func viewerDisplays(in displays: [DisplayInfo]) -> [DisplayInfo] {
        StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: ownedDisplayIDSet())
    }

    internal func allHumanViewers(
        in displays: [DisplayInfo],
        excludingStageID: UInt32? = nil
    ) -> [DisplayInfo] {
        var excluded = ownedDisplayIDSet()
        if let excludingStageID { excluded.insert(excludingStageID) }
        return displays.filter {
            !excluded.contains($0.id)
                && $0.frame.isValidPositive
                && $0.reclassified(ownedStageIDs: excluded).role.isHumanViewer
        }
    }

    internal func noteHeadlessCanvasActivity() {
        lastHeadlessActivityUptimeNs = uptimeNanosecondsProvider()
    }

    /// Reclaims the temporary `1920x1080` `HeadlessCanvas` back to `0` virtual displays once idle grace elapses.
    @discardableResult
    public func reclaimHeadlessCanvasIfIdle(force: Bool = false) async -> Bool {
        await withStageTransaction {
            await reclaimHeadlessCanvasIfIdleLocked(force: force)
        }
    }

    internal func reclaimHeadlessCanvasIfIdleLocked(force: Bool) async -> Bool {
        guard ownedStageAllocation != nil else { return false }
        let displays = displayController.onlineDisplays()
        guard sessionInteractiveState(for: displays) == .active else { return false }
        guard leaseMode == .headlessCanvas || viewerDisplays(in: displays).isEmpty else {
            return false
        }
        if leaseMode == .isolatedStage && hasPendingWakeHealWindow {
            return false
        }
        if isLiveRenderDemandActive() {
            noteHeadlessCanvasActivity()
            return false
        }
        if !force {
            let nowNs = uptimeNanosecondsProvider()
            if lastHeadlessActivityUptimeNs != 0
                && nowNs >= lastHeadlessActivityUptimeNs
                && (nowNs &- lastHeadlessActivityUptimeNs) < headlessIdleGraceNanoseconds
            {
                return false
            }
        }
        await teardownOwned(
            mainID: nil,
            settle: false,
            msg: "Reclaimed idle headless virtual canvas to 0 displays.")
        return true
    }

    internal func relocateParkedWindow(
        from initialFrame: StageRect, toStageFrame stageFrame: StageRect
    ) async -> Bool {
        let moved = await relocateWindow(initialFrame: initialFrame, stageFrame: stageFrame)
        if moved {
            windowState = .cloakedOnStage
        } else {
            degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
            windowState = .degradedKeepBehind
        }
        return moved
    }

    internal func readEnvironment(for displays: [DisplayInfo]) -> StageSystemEnvironment {
        let viewers = viewerDisplays(in: displays)
        let mFrame = (viewers.first(where: \.isMain) ?? viewers.first)?.frame
        return systemEnvironmentReader(mFrame, windowPositioner.visibleMainDisplayFrame())
    }

    internal func currentPlacementContext(for displays: [DisplayInfo]) -> StagePlacementContext {
        let env = readEnvironment(for: displays)
        let prefs = reloadStagePrefsIfStored()
        return StagePlacementContext(
            dockOrientation: env.dockOrientation,
            hotCorners: env.hotCorners,
            edgePreference: prefs.edge)
    }

    public func handle(_ directive: StageDirective) async -> StageOutcome {
        switch directive.action {
        case .status:
            return outcome()
        case .ensure:
            return await ensureStage(requestedWindowSize: directive.windowSize)
        case .park:
            return await parkGeminiWindow(respectRecallHold: directive.respectRecallHold ?? false)
        case .recall:
            return await recallGeminiWindow(reason: directive.reason)
        case .releaseHold:
            return releaseRecallHold(reason: directive.reason)
        case .summon:
            return await summonToMainDisplay(
                source: directive.source ?? directive.reason ?? "ipc_summon")
        case .configure:
            return await configureStage(directive)
        case .stop:
            return await withStageTransaction {
                let reason = directive.reason ?? "ipc_stop"
                let isDaemonShutdown =
                    reason == "daemon_shutdown"
                    || reason == "daemon_exit"
                    || reason == "draining_for_upgrade"
                    || reason.hasPrefix("signal_")
                if !isDaemonShutdown {
                    var prefs = stagePrefs
                    prefs.backend = .none
                    prefs.updatedAtMs = StageAutomationState.currentEpochMs()
                    stagePrefs = prefs
                    persistStagePrefs()
                }
                return await shutdownLocked(reason: reason, manualStageOff: !isDaemonShutdown)
            }
        }
    }

    internal func configureStage(_ directive: StageDirective) async -> StageOutcome {
        await withStageTransaction { await configureStageLocked(directive) }
    }

    private func configureStageLocked(_ directive: StageDirective) async -> StageOutcome {
        var prefs = reloadStagePrefsIfStored()
        var resetCircuit = false
        if let backend = directive.backendPreference {
            prefs.backend = backend
            if backend == .auto { resetCircuit = true }
        }
        if let edge = directive.edgePreference { prefs.edge = edge }
        if let wall = directive.cursorWallEnabled {
            prefs.cursorWall = wall
            if wall { resetCircuit = true }
        }
        if let hk = directive.passthroughHotkey { prefs.passthroughHotkey = hk }
        prefs.updatedAtMs = StageAutomationState.currentEpochMs()
        stagePrefs = prefs
        persistStagePrefs()

        if directive.backendPreference == StageBackendPreference.none {
            return await shutdownLocked(
                reason: directive.reason ?? "configure_backend_none", manualStageOff: true)
        }
        defer { refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit) }
        let displays = displayController.onlineDisplays()
        if directive.backendPreference == .auto {
            if degradedReason == "manual_stage_off" { degradedReason = nil }
            if viewerDisplays(in: displays).isEmpty && !isLiveRenderDemandActive() {
                return outcome("Enabled virtual stage (backend=auto, pure headless idle 0 displays).")
            }
            let ensured = await ensureStageLocked(requestedWindowSize: directive.windowSize)
            if directive.edgePreference != nil,
                ensured.ok,
                isolatedStage(in: displayController.onlineDisplays()) != nil
            {
                _ = await reconcileTopologyAfterSystemEventLocked(
                    reason: directive.reason ?? "configure_edge")
            }
            return outcome(ensured.message ?? "Enabled virtual stage (backend=auto).")
        }
        if directive.edgePreference != nil {
            if prefs.backend == .none {
                return outcome(
                    "Saved virtual stage edge preference '\(prefs.edge.rawValue)' (stage is off).")
            }
            if viewerDisplays(in: displays).isEmpty {
                return outcome(
                    "Saved virtual stage edge preference '\(prefs.edge.rawValue)' "
                        + "for external viewer sessions.")
            }
            return (activeStage(in: displays) != nil)
                ? await reconcileTopologyAfterSystemEventLocked(
                    reason: directive.reason ?? "configure_edge")
                : await ensureStageLocked(requestedWindowSize: directive.windowSize)
        }
        let wallState = prefs.cursorWall ? "on" : "off"
        return outcome(
            "Updated virtual stage preferences (backend=\(prefs.backend.rawValue), "
                + "edge=\(prefs.edge.rawValue), wall=\(wallState), "
                + "hotkey=\(prefs.passthroughHotkey.rawValue)).")
    }

    public func statusSnapshot(daemonRunning: Bool = true) -> StageStatusSnapshot {
        let prefs = reloadStagePrefsIfStored()
        let displays = displayController.onlineDisplays()
        let ownedIDs = ownedDisplayIDSet()
        let viewers = StageTopologyPlanner.extractViewerDisplays(
            from: displays, excludingIDs: ownedIDs)
        let isHeadless = viewers.isEmpty
        let stageDisp = effectiveStageDisplay(in: displays)
        let mainDisp: DisplayInfo? =
            if !viewers.isEmpty {
                viewers.first(where: \.isMain) ?? viewers.first
            } else if stageDisp == nil {
                displays.first(where: \.isMain)
            } else {
                nil
            }
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let effectiveMode: StageMode = (stageDisp != nil) ? .virtualStage : .keepBehind
        let effectiveWindowState: StageWindowState =
            (stageDisp == nil && windowState == .cloakedOnStage) ? .degradedKeepBehind : windowState
        let env = readEnvironment(for: displays)
        let syncHints = cursorFenceSync.withLock {
            ($0.attachedEdge, $0.cornerMargins, $0.hostDisplayID, $0.wallDiagnostics, $0.isSessionPausedForWall)
        }
        let inferred =
            (!isHeadless)
            ? stageDisp.flatMap {
                StageTopologyPlanner.inferAttachedEdge(
                    stageFrame: $0.frame, hostFrames: viewers.map(\.frame))
            }
            : nil
        let resolvedEdge: StageAttachedEdge? =
            (!isHeadless && stageDisp != nil) ? (inferred?.edge ?? syncHints.0) : nil
        let resolvedMargins: StageCornerMargins? =
            (!isHeadless && stageDisp != nil) ? (inferred?.margins ?? syncHints.1) : nil
        let resolvedHostID: UInt32? =
            (!isHeadless && stageDisp != nil)
            ? (viewers.first(where: { $0.frame == inferred?.hostFrame })?.id ?? syncHints.2
                ?? mainDisp?.id)
            : nil
        let wallDiag = syncHints.3
        let frozen = isTopologyReconfigurationFrozen || syncHints.4
        let allowHardwareWarp = !viewers.contains { $0.role == .externalVirtualViewer }
        let effectiveWallBackend: CursorWallBackend =
            (isHeadless || !prefs.cursorWall || wallDiag.backend == .disabled)
            ? .disabled : wallDiag.backend
        let wallCanEnforce =
            (effectiveWallBackend == .cgeventtap)
            || (effectiveWallBackend == .nseventFallback && allowHardwareWarp)

        return StageStatusSnapshot(
            daemonRunning: daemonRunning,
            daemonPID: daemonRunning ? (daemonPID ?? Darwin.getpid()) : nil,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            activeMode: effectiveMode,
            isHeadless: isHeadless,
            reusedExternalDisplay: false,
            mainDisplay: mainDisp,
            stageDisplay: stageDisp,
            geminiWindowFrame: winFrame,
            isGeminiParked: Self.isParked(winFrame, on: stageDisp),
            recallHoldReason: recallHoldReason,
            degradedReason: degradedReason,
            onlineDisplayCount: displays.count,
            windowState: effectiveWindowState,
            lastMainScreenFrame: lastMainScreenFrame,
            attachedEdge: resolvedEdge,
            hostDisplayID: resolvedHostID,
            cornerMargins: resolvedMargins,
            cursorWallBackend: effectiveWallBackend,
            cursorWallActive: effectiveMode == .virtualStage
                && !isHeadless
                && !frozen
                && prefs.cursorWall
                && wallDiag.isActive
                && wallCanEnforce,
            cursorWallTripped: wallDiag.isTripped,
            dockOrientation: env.dockOrientation,
            hotCorners: env.hotCorners,
            stagePrefs: prefs,
            axTrusted: env.axTrusted)
    }

    @discardableResult
    public func recordMainScreenWindowFrameIfValid(_ frame: StageRect) -> Bool {
        guard !isWindowTransactionInFlight,
            !isTopologyReconfigurationFrozen,
            !isPerformingInternalTopologyMutation,
            !cursorFenceSync.withLock({ $0.isSessionPausedForWall }),
            leaseMode != .headlessCanvas,
            StageWindowPrefsStore.isValidMainScreenFrame(frame)
        else {
            return false
        }
        let displays = displayController.onlineDisplays()
        guard sessionInteractiveState(for: displays) == .active else { return false }
        let ownedIDs = ownedDisplayIDSet()
        guard let mainDisp = primaryOrRecallMain(in: displays),
            mainDisp.reclassified(ownedStageIDs: ownedIDs).role.isHumanViewer,
            StageTopologyPlanner.isWindowFullyContained(frame, within: mainDisp.frame, inset: 0.0),
            !(isolatedStage(in: displays).map {
                $0.frame.contains(frame.center) || $0.frame.intersects(frame)
            } ?? false),
            !(lastMainScreenFrame != nil
                && ((transientClampedMainFrame.map {
                    Self.approximatelyEqual($0, frame, tolerance: 2.0)
                } ?? false)
                    || (lastWindowTransactionEndedAtUptimeNs.map {
                        uptimeNanosecondsProvider() &- $0 < 600_000_000
                    } ?? false)))
        else {
            return false
        }
        return saveMainFrame(frame)
    }

    public func noteGeminiDeactivated() {
        if windowState == .foregroundMain, recallHoldReason == nil {
            windowState = (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
        }
    }

    internal func recordPlacementMetadata(
        _ placement: StageResolvedPlacement,
        fallbackHostID: UInt32? = nil,
        keepExistingIfNil: Bool = false
    ) {
        let resolvedHost = placement.hostDisplay?.id ?? fallbackHostID
        cursorFenceSync.withLock { s in
            s.attachedEdge =
                keepExistingIfNil ? (placement.attachedEdge ?? s.attachedEdge) : placement.attachedEdge
            s.hostDisplayID = keepExistingIfNil ? (resolvedHost ?? s.hostDisplayID) : resolvedHost
            s.cornerMargins =
                keepExistingIfNil
                ? (placement.cornerMargins ?? s.cornerMargins) : placement.cornerMargins
        }
    }

    public func ensureStage(requestedWindowSize: StageSize? = nil) async -> StageOutcome {
        await withStageTransaction {
            await ensureStageLocked(requestedWindowSize: requestedWindowSize)
        }
    }

    internal func ensureStageLocked(requestedWindowSize: StageSize? = nil) async -> StageOutcome {
        var prefs = reloadStagePrefsIfStored()
        let displays = displayController.onlineDisplays()
        let sessionState = sessionInteractiveState(for: displays)
        guard sessionState == .active else {
            return outcome(
                "Deferred stage provisioning while session is '\(sessionState.rawValue)'.")
        }
        if prefs.backend == .none {
            prefs.backend = .auto
            prefs.updatedAtMs = StageAutomationState.currentEpochMs()
            stagePrefs = prefs
            persistStagePrefs()
        }
        if degradedReason == "manual_stage_off" {
            degradedReason = nil
        }

        let targetSize =
            requestedWindowSize
            ?? windowPositioner.readGeminiWindowFrame()?.size
            ?? StageDisplayConstants.defaultWindowSize
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        let viewers = viewerDisplays(in: displays)

        if viewers.isEmpty {
            noteHeadlessCanvasActivity()
            return await provisionHeadlessCanvasLocked(in: displays).outcome
        }

        return await provisionOrMigrateIsolatedStageLocked(
            displays: displays,
            viewers: viewers,
            targetSize: targetSize,
            exactSizeMatch: false,
            requireOnStageForRepark: true
        ).outcome
    }

    internal func provisionHeadlessCanvasLocked(
        in displays: [DisplayInfo],
        relocateFrom preWin: StageRect? = nil,
        requireExistingOwned: Bool = false
    ) async -> (outcome: StageOutcome, actionTag: String?) {
        let canvasSize = StageDisplayConstants.headlessCanvasSize
        var activeCanvasID: UInt32?
        var actionTag: String?
        if let owned = ownedStageAllocation,
            let existing = displays.first(where: { $0.id == owned.displayID })
        {
            guard displayController.isVirtualDisplayAvailable else {
                let out = setStage(
                    mainID: existing.id,
                    lease: .none,
                    degraded: .stageBecameMainDisplay,
                    msg: "Virtual display API unavailable while stage collided with sole display, "
                        + "degraded to keep_behind.")
                return (out, nil)
            }
            let needsResize =
                abs(existing.frame.width - canvasSize.width) > 1.0
                || abs(existing.frame.height - canvasSize.height) > 1.0
            let resizedOK: Bool =
                if needsResize {
                    await reconfigureOwnedVirtualDisplay(
                        token: owned.token,
                        width: Int(canvasSize.width),
                        height: Int(canvasSize.height))
                } else {
                    true
                }
            if resizedOK {
                let liveFrame =
                    displayController.onlineDisplays().first(where: { $0.id == existing.id })?.frame
                    ?? existing.frame
                if requireExistingOwned
                    || abs(liveFrame.x) > 1.0
                    || abs(liveFrame.y) > 1.0
                    || existing.isInMirrorSet
                    || existing.mirrorsDisplayID != 0
                {
                    await withInternalTopologyMutationAsync(refreshFence: true) {
                        try? displayController.configureDisplayTopology(
                            origins: [(existing.id, StagePoint(x: 0, y: 0))],
                            unmirrorDisplayIDs: [existing.id])
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                    }
                }
                activeCanvasID = existing.id
                actionTag = "transitioned_stage_to_headless_canvas"
            } else {
                await teardownOwned(mainID: nil, settle: true)
            }
        } else if requireExistingOwned {
            return (outcome(), nil)
        } else if ownedStageAllocation != nil {
            await teardownOwned(mainID: nil)
        }

        if activeCanvasID == nil {
            guard displayController.isVirtualDisplayAvailable else {
                let out = setStage(
                    mainID: nil,
                    lease: .none,
                    degraded: .virtualDisplayAPIUnavailable,
                    msg: "Virtual stage unavailable (virtual_display_api_unavailable), "
                        + "degraded to keep_behind.")
                return (out, nil)
            }
            do {
                let alloc = try await withInternalTopologyMutationAsync(refreshFence: true) {
                    let created = try displayController.createVirtualDisplay(
                        Self.makeStageDisplaySpec(size: canvasSize))
                    ownedStageAllocation = created
                    try displayController.configureDisplayTopology(
                        origins: [(created.displayID, StagePoint(x: 0, y: 0))],
                        unmirrorDisplayIDs: [created.displayID])
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                    return created
                }
                activeCanvasID = alloc.displayID
                actionTag = "recreated_headless_canvas"
            } catch {
                let out = await teardownOwned(
                    mainID: nil,
                    degraded: .displayConfigurationFailed,
                    settle: true,
                    msg: "Headless virtual canvas creation failed: \(error.localizedDescription)")
                return (out, "destroyed_unreconfigurable_headless_canvas")
            }
        }

        guard let canvasID = activeCanvasID else { return (outcome(), nil) }
        _ = setStage(id: canvasID, mainID: nil, lease: .headlessCanvas)
        if (requireExistingOwned || preWin != nil),
            let curWin = windowPositioner.readGeminiWindowFrame() ?? preWin,
            let liveCanvas = activeStage(in: displayController.onlineDisplays()),
            !Self.isParked(curWin, on: liveCanvas)
        {
            _ = await relocateParkedWindow(from: curWin, toStageFrame: liveCanvas.frame)
        }
        let msg =
            (actionTag == "recreated_headless_canvas")
            ? "Created on-demand 1920x1080 headless virtual canvas at (0, 0)."
            : "Headless 1920x1080 virtual canvas active."
        return (outcome(msg), actionTag)
    }

    internal static func makeStageDisplaySpec(size: StageSize) -> VirtualDisplaySpec {
        VirtualDisplaySpec(
            name: StageDisplayConstants.stageDisplayName,
            width: Int(size.width),
            height: Int(size.height),
            hiDPI: false,
            productID: StageDisplayConstants.gddStageProductID,
            vendorID: StageDisplayConstants.gddVendorID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber
        )
    }

    internal func reconfigureOwnedVirtualDisplay(
        token: UUID,
        width: Int,
        height: Int
    ) async -> Bool {
        await withInternalTopologyMutationAsync(refreshFence: true) {
            let ok =
                (try? displayController.reconfigureVirtualDisplay(
                    token: token,
                    width: width,
                    height: height,
                    refreshRate: 60.0,
                    hiDPI: false)) != nil
            if ok { await sleepIfNeeded(topologySettleDelayNanoseconds) }
            return ok
        }
    }

    internal func buildIsolatedTopologyOrigins(
        placement: StageResolvedPlacement,
        targetMain: DisplayInfo,
        stageID: UInt32,
        stageOrigin: StagePoint,
        normalizeMainToZero: Bool
    ) -> (
        origins: [(displayID: UInt32, origin: StagePoint)],
        mainOrigin: StagePoint,
        stageOrigin: StagePoint
    ) {
        let deltaX = normalizeMainToZero ? -targetMain.frame.origin.x : 0.0
        let deltaY = normalizeMainToZero ? -targetMain.frame.origin.y : 0.0
        let effectiveMainOrigin = StagePoint(
            x: targetMain.frame.origin.x + deltaX,
            y: targetMain.frame.origin.y + deltaY)
        let effectiveStageOrigin = StagePoint(
            x: stageOrigin.x + deltaX,
            y: stageOrigin.y + deltaY)
        var origins: [(displayID: UInt32, origin: StagePoint)] = [
            (targetMain.id, effectiveMainOrigin)
        ]
        var seenIDs: Set<UInt32> = [targetMain.id, stageID]
        for viewer in placement.viewerDisplays where !seenIDs.contains(viewer.id) {
            seenIDs.insert(viewer.id)
            // Preserve user-configured human-to-human mirror sets (e.g. MacBook + projector).
            if viewer.isInMirrorSet && viewer.mirrorsDisplayID != 0
                && viewer.mirrorsDisplayID != stageID
            {
                continue
            }
            origins.append(
                (
                    viewer.id,
                    StagePoint(
                        x: viewer.frame.origin.x + deltaX,
                        y: viewer.frame.origin.y + deltaY)
                ))
        }
        origins.append((stageID, effectiveStageOrigin))
        return (origins, effectiveMainOrigin, effectiveStageOrigin)
    }

    /// Unified provisioning, in-place resize, recreate fallback, multi-viewer origin shift,
    /// all-viewer isolation verification, and post-transition re-park / rescue.
    internal func provisionOrMigrateIsolatedStageLocked(
        displays: [DisplayInfo],
        viewers: [DisplayInfo],
        targetSize: StageSize,
        exactSizeMatch: Bool,
        requireOnStageForRepark: Bool
    ) async -> (outcome: StageOutcome, actionTag: String?) {
        if let owned = ownedStageAllocation,
            let existing = displays.first(where: { $0.id == owned.displayID })
        {
            let desiredPlacement = StageTopologyPlanner.resolvePlacement(
                displays: displays,
                windowSize: targetSize,
                virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
                context: currentPlacementContext(for: viewers),
                ownedStageIDs: ownedDisplayIDSet(),
                hasActiveRenderDemand: true
            )
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let onExisting = winBefore.map { Self.isWindowOnDisplay($0, existing) } ?? false

            guard
                case .createSingleStage(let targetMain, let desiredSize, let desiredOrigin) =
                    desiredPlacement.action
            else {
                let reason: StageFallbackReason =
                    if case .fallbackKeepBehind(let r) = desiredPlacement.action {
                        r
                    } else {
                        .displayConfigurationFailed
                    }
                let out = await teardownOwned(
                    mainID: viewers.first?.id ?? expectedMainDisplayID,
                    degraded: reason,
                    rescue: (onExisting, winBefore, viewers),
                    settle: true,
                    msg: "Virtual stage unavailable (\(reason.rawValue)), degraded to keep_behind."
                )
                return (out, "destroyed_unrelocatable_stage")
            }

            let allHuman = allHumanViewers(in: displays, excludingStageID: existing.id)
            let wasHeadlessCanvas = (leaseMode == .headlessCanvas)
            let wasMainCollision = existing.isMain || displayController.mainDisplayID() == existing.id
            let wasMirrored =
                existing.isInMirrorSet
                || existing.mirrorsDisplayID != 0
                || displays.contains(where: {
                    $0.id != existing.id && $0.mirrorsDisplayID == existing.id
                })
            let isOverlapping = allHuman.contains(where: { $0.frame.intersects(existing.frame) })
            let originChanged =
                abs(existing.frame.x - desiredOrigin.x) > 1.0
                || abs(existing.frame.y - desiredOrigin.y) > 1.0
            let heightNeedsShrink =
                (desiredPlacement.attachedEdge != .diagonalCorner)
                && (existing.frame.height > desiredSize.height + 1.0)
            let sizeMismatch =
                abs(existing.frame.width - desiredSize.width) > 1.0
                || abs(existing.frame.height - desiredSize.height) > 1.0
            let needsResize =
                exactSizeMatch
                ? sizeMismatch
                : (existing.frame.width < desiredSize.width
                    || existing.frame.height < desiredSize.height
                    || heightNeedsShrink
                    || (wasHeadlessCanvas && sizeMismatch))

            if !wasHeadlessCanvas
                && !wasMainCollision
                && !wasMirrored
                && !isOverlapping
                && !originChanged
                && !needsResize
                && displayController.mainDisplayID() == targetMain.id
            {
                recordPlacementMetadata(
                    desiredPlacement, fallbackHostID: targetMain.id, keepExistingIfNil: true)
                if degradedReason != nil && degradedReason != "manual_stage_off" {
                    degradedReason = nil
                }
                let out = setStage(
                    id: existing.id,
                    mainID: targetMain.id,
                    lease: .isolatedStage,
                    msg: "Virtual stage already active.")
                return (out, nil)
            }

            let wasHumanVisible =
                recallHoldReason != nil
                || windowState == .pinnedForHuman
                || windowState == .foregroundMain
                || windowPositioner.isGeminiFrontmost()
            let wasParked =
                !wasHumanVisible
                && (requireOnStageForRepark ? onExisting : (windowState == .cloakedOnStage || onExisting))

            var activeStageID = existing.id
            var didRecreateStage = false
            let configFail: (StageFallbackReason, String)? =
                await withInternalTopologyMutationAsync(refreshFence: true) {
                    if needsResize {
                        let resizedOK = await reconfigureOwnedVirtualDisplay(
                            token: owned.token,
                            width: Int(desiredSize.width),
                            height: Int(desiredSize.height))
                        if !resizedOK {
                            await teardownOwned(
                                mainID: targetMain.id,
                                rescue: (onExisting, winBefore, viewers),
                                settle: true)
                            do {
                                let alloc = try displayController.createVirtualDisplay(
                                    Self.makeStageDisplaySpec(size: desiredSize))
                                ownedStageAllocation = alloc
                                activeStageID = alloc.displayID
                                didRecreateStage = true
                            } catch {
                                return (
                                    .displayConfigurationFailed,
                                    "Virtual display recreation failed: "
                                        + error.localizedDescription
                                )
                            }
                        }
                    }
                    let topo = buildIsolatedTopologyOrigins(
                        placement: desiredPlacement,
                        targetMain: targetMain,
                        stageID: activeStageID,
                        stageOrigin: desiredOrigin,
                        normalizeMainToZero: wasHeadlessCanvas || wasMainCollision)
                    return await configureAndProtectMain(
                        topo.origins,
                        mainID: targetMain.id,
                        mainOrigin: topo.mainOrigin,
                        stageID: activeStageID,
                        stageOrigin: topo.stageOrigin)
                }
            if let fail = configFail {
                let failTag =
                    (fail.0 == .usurpedMainDisplayRollback)
                    ? "destroyed_usurping_stage"
                    : (wasMirrored ? "destroyed_mirrored_stage" : "destroyed_unrelocatable_stage")
                let out = await teardownOwned(
                    mainID: targetMain.id,
                    degraded: fail.0,
                    rescue: (onExisting, winBefore, viewers),
                    settle: true,
                    msg: fail.1)
                return (out, failTag)
            }

            recordPlacementMetadata(
                desiredPlacement,
                fallbackHostID: targetMain.id,
                keepExistingIfNil: !didRecreateStage)
            _ = setStage(id: activeStageID, mainID: targetMain.id, lease: .isolatedStage)
            let postDisplays = displayController.onlineDisplays()
            if wasParked,
                let rel = isolatedStage(in: postDisplays),
                let w = windowPositioner.readGeminiWindowFrame() ?? winBefore
            {
                _ = await relocateParkedWindow(from: w, toStageFrame: rel.frame)
            } else if onExisting && !wasParked {
                _ = await rescueToMainIfPossible(
                    windowPositioner.readGeminiWindowFrame() ?? winBefore,
                    from: viewerDisplays(in: postDisplays),
                    excludingOwned: true)
            }
            let actionTag: String =
                if didRecreateStage {
                    "recreated_and_isolated_stage"
                } else if wasMirrored {
                    "unmirrored_and_isolated_stage"
                } else if wasHeadlessCanvas || wasMainCollision {
                    "restored_non_stage_main_display"
                } else if isOverlapping {
                    "relocated_overlapping_stage"
                } else {
                    "migrated_stage_in_place"
                }
            let sizeDesc = "\(Int(desiredSize.width))x\(Int(desiredSize.height))"
            let msg =
                didRecreateStage
                ? "Recreated virtual stage to \(sizeDesc)."
                : "Reconfigured virtual stage to \(sizeDesc)."
            return (outcome(msg), actionTag)
        }

        if ownedStageAllocation != nil {
            await teardownOwned(mainID: viewers.first?.id ?? expectedMainDisplayID)
        }

        let refreshed = displayController.onlineDisplays()
        let refreshedViewers = viewerDisplays(in: refreshed)
        let freshPlacement = StageTopologyPlanner.resolvePlacement(
            displays: refreshed,
            windowSize: targetSize,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            context: currentPlacementContext(for: refreshedViewers),
            ownedStageIDs: ownedDisplayIDSet(),
            hasActiveRenderDemand: true
        )
        let targetMain: DisplayInfo
        let stageSize: StageSize
        let stageOrigin: StagePoint
        switch freshPlacement.action {
        case .fallbackKeepBehind(let reason):
            let out = setStage(
                mainID: refreshedViewers.first?.id ?? expectedMainDisplayID,
                lease: .none,
                degraded: reason,
                msg: "Virtual stage unavailable (\(reason.rawValue)), degraded to keep_behind.")
            return (out, "destroyed_unrelocatable_stage")
        case .createSingleStage(let main, let size, let origin):
            (targetMain, stageSize, stageOrigin) = (main, size, origin)
        case .leaseHeadlessCanvas, .teardownStage:
            return await provisionHeadlessCanvasLocked(in: refreshed)
        }

        let preAttemptDisplays = refreshed.filter { $0.id != ownedStageAllocation?.displayID }
        var fail: (StageFallbackReason, String)?
        do {
            let (alloc, cfgFail) = try await withInternalTopologyMutationAsync(refreshFence: true) {
                let created = try displayController.createVirtualDisplay(
                    Self.makeStageDisplaySpec(size: stageSize))
                ownedStageAllocation = created
                let topo = buildIsolatedTopologyOrigins(
                    placement: freshPlacement,
                    targetMain: targetMain,
                    stageID: created.displayID,
                    stageOrigin: stageOrigin,
                    normalizeMainToZero: false)
                let resFail = await configureAndProtectMain(
                    topo.origins,
                    mainID: targetMain.id,
                    mainOrigin: topo.mainOrigin,
                    stageID: created.displayID,
                    stageOrigin: topo.stageOrigin)
                return (created, resFail)
            }
            fail = cfgFail
            if fail == nil {
                recordPlacementMetadata(freshPlacement, fallbackHostID: targetMain.id)
                let edgeDesc = freshPlacement.attachedEdge?.rawValue ?? "diagonal_corner"
                let out = setStage(
                    id: alloc.displayID,
                    mainID: targetMain.id,
                    lease: .isolatedStage,
                    msg: "Created adaptive virtual stage display "
                        + "(\(Int(stageSize.width))x\(Int(stageSize.height)), edge=\(edgeDesc)) "
                        + "at (\(Int(stageOrigin.x)), \(Int(stageOrigin.y))).")
                return (out, "created_isolated_stage")
            }
        } catch {
            fail = (
                .displayConfigurationFailed,
                "Virtual display creation failed: \(error.localizedDescription)"
            )
        }
        let resolvedFail =
            fail ?? (.displayConfigurationFailed, "Virtual display configuration failed.")
        let out = await teardownOwned(
            mainID: targetMain.id,
            degraded: resolvedFail.0,
            restoreOrigins: preAttemptDisplays,
            settle: true,
            msg: resolvedFail.1)
        return (out, "destroyed_unrelocatable_stage")
    }

    public func shutdown(reason: String = "daemon_shutdown", manualStageOff: Bool = false) async
        -> StageOutcome
    {
        await withStageTransaction {
            await shutdownLocked(reason: reason, manualStageOff: manualStageOff)
        }
    }

    internal func shutdownLocked(
        reason: String = "daemon_shutdown",
        manualStageOff: Bool = false
    ) async -> StageOutcome {
        let displays = displayController.onlineDisplays()
        let viewers = viewerDisplays(in: displays)
        let ownedStageID = ownedStageAllocation?.displayID
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let isOnStage =
            winFrame.flatMap { w in
                (activeStageDisplayID ?? ownedStageID)
                    .flatMap { id in displays.first(where: { $0.id == id }) }
                    .map { Self.isWindowOnDisplay(w, $0) }
            } ?? false
        let surviving = viewers.map(\.frame)
        var recalled = true
        let isOffscreenOnViewers =
            if let winFrame, !surviving.isEmpty {
                StageTopologyPlanner.isWindowOffscreen(
                    windowFrame: winFrame, onlineDisplayFrames: surviving)
            } else {
                false
            }
        if !viewers.isEmpty,
            isOnStage || isOffscreenOnViewers,
            let ok = await rescueToMainIfPossible(winFrame, from: viewers, excludingOwned: true)
        {
            recalled = ok
        }
        await teardownOwned(mainID: viewers.first?.id, clearHold: true)
        degradedReason = manualStageOff ? "manual_stage_off" : nil
        windowState = .backgroundMain
        let okMsg =
            "Recalled Gemini.app window to primary display and stopped virtual stage (\(reason))."
        let errMsg =
            "Stopped virtual stage (\(reason)), Gemini.app window recall could not be verified."
        return outcome(
            ok: recalled,
            recalled ? okMsg : errMsg,
            code: recalled ? nil : "WINDOW_RECALL_VERIFICATION_FAILED",
            running: manualStageOff ? nil : false)
    }
}
