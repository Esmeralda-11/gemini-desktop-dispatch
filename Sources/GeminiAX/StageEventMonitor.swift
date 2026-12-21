@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

public enum StageActivationDecision: Sendable, Equatable {
    case summonImmediately(source: String, recordHumanSummon: Bool)
    case ignoreAndScheduleRecheck(afterMilliseconds: Int)
}

public enum StageActivationClassifier {
    public static let defaultClickRecencyThresholdSeconds: Double = 0.30
    public static let defaultDeferredRecheckMilliseconds: Int = 150
    public static let defaultDeferredRecheckScheduleMilliseconds: [Int] = [150, 350, 650, 1100, 1800]

    public static func classify(
        gateState: AutomationGateState,
        secondsSinceLastLeftClick: Double?,
        cursorLocation: StagePoint?,
        mainFrame: StageRect?,
        mainVisibleFrame: StageRect?,
        isCursorOverSystemSummonSurface: Bool = true,
        clickRecencyThresholdSeconds: Double = defaultClickRecencyThresholdSeconds,
        deferredRecheckMilliseconds: Int = defaultDeferredRecheckMilliseconds
    ) -> StageActivationDecision {
        if gateState == .idle {
            return .summonImmediately(source: "human_activate", recordHumanSummon: false)
        }
        if isCursorOverSystemSummonSurface,
            let age = secondsSinceLastLeftClick,
            age.isFinite,
            age >= 0.0,
            age < clickRecencyThresholdSeconds,
            let pt = cursorLocation,
            let mainFrame,
            let mainVisibleFrame,
            StageTopologyPlanner.isPointInSummonHotzone(
                pt,
                mainFrame: mainFrame,
                mainVisibleFrame: mainVisibleFrame)
        {
            return .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true)
        }
        return .ignoreAndScheduleRecheck(afterMilliseconds: max(1, deferredRecheckMilliseconds))
    }

    public static func shouldSummonOnDeferredRecheck(
        gateState: AutomationGateState,
        isGeminiFrontmost: Bool,
        isGeminiParkedOnStage: Bool
    ) -> Bool {
        gateState == .idle && isGeminiFrontmost && isGeminiParkedOnStage
    }
}

private let cgDisplayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
    guard let userInfo else { return }
    StageEventMonitor.handleCGDisplayReconfigurationCallback(flags: flags, userInfo: userInfo)
}

@MainActor
public final class StageEventMonitor {
    public nonisolated static let defaultCursorFenceDebounceNanoseconds: UInt64 = 12_000_000
    public nonisolated static let defaultTopologyDebounceNanoseconds: UInt64 = 80_000_000
    public nonisolated static let defaultDockReclickSettleNanoseconds: UInt64 = 80_000_000
    public nonisolated static let defaultIdleFallbackDelayNanoseconds: UInt64 =
        UInt64(StageAutomationState.defaultTailDebounceMs + 40) * 1_000_000
    public nonisolated static let systemSummonSurfaceBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
    ]

    public nonisolated static func defaultWarpCursor(_ point: StagePoint) {
        _ = CGWarpMouseCursorPosition(point.cgPoint)
        _ = CGAssociateMouseAndMouseCursorPosition(1)
    }

    private enum TaskKey: Sendable {
        case recheck
        case frame
        case topology
        case dockReclick
        case idleFallback
    }

    private final class WeakCallbackBox: Sendable {
        private struct WeakRef: @unchecked Sendable { weak var value: StageEventMonitor? }
        private let lock: OSAllocatedUnfairLock<WeakRef>

        init(_ monitor: StageEventMonitor) {
            lock = OSAllocatedUnfairLock(initialState: WeakRef(value: monitor))
        }

        var monitor: StageEventMonitor? {
            get { lock.withLock { $0.value } }
            set { lock.withLock { $0.value = newValue } }
        }
    }

    private struct CleanupState: @unchecked Sendable {
        var isStarted = false
        var workspaceTokens: [NSObjectProtocol] = []
        var appCenterTokens: [NSObjectProtocol] = []
        var fenceSubscriberID: UUID?
        var cursorWallController: CursorWallController?
        var leftClickMonitorToken: Any?
        var idleReleaseObserverID: UUID?
        var cgDisplayCallbackBoxPtr: UnsafeMutableRawPointer?
        var cgDisplayCallbackRegistered = false
        var axRegisteredNames: [String] = []
        var axObserver: AXObserver?
        var axObservedPID: pid_t?
        var axObservedAppHandle: AXElementHandle?
        var axCallbackBoxPtr: UnsafeMutableRawPointer?
        var tasks: [TaskKey: Task<Void, Never>] = [:]
    }

    private static let watchedAXNotifications = [
        kAXWindowCreatedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXMovedNotification,
        kAXResizedNotification,
    ]

    private nonisolated let manager: VirtualStageManager
    private nonisolated let automationState: StageAutomationState
    private nonisolated let axClient: AXClient
    private nonisolated let displayController: any SystemDisplayControlling
    private nonisolated let windowPositioner: any GeminiWindowPositioning
    private nonisolated let deferredRecheckScheduleMilliseconds: [Int]
    private nonisolated let cursorFenceEnabled: Bool
    private nonisolated let cursorLocationProvider: @Sendable () -> StagePoint?
    private nonisolated let cursorWarpHandler: @Sendable (StagePoint) -> Void
    private nonisolated let uptimeNanosecondsProvider: @Sendable () -> UInt64
    private nonisolated let cursorFenceDebounceNanoseconds: UInt64
    private nonisolated let topologyDebounceNanoseconds: UInt64
    private nonisolated let dockReclickSettleNanoseconds: UInt64
    private nonisolated let idleFallbackDelayNanoseconds: UInt64
    private nonisolated let systemSummonSurfaceResolver: @Sendable (StagePoint) -> Bool
    private nonisolated let dockReclickTargetResolver: @Sendable (StagePoint) -> Bool
    private nonisolated let allowLiveSessionEventTap: Bool
    private nonisolated let cleanupState = OSAllocatedUnfairLock<CleanupState>(
        initialState: CleanupState())

    public init(
        manager: VirtualStageManager,
        automationState: StageAutomationState = .shared,
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        axClient: AXClient = AXClient(),
        deferredRecheckScheduleMilliseconds: [Int] =
            StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds,
        cursorFenceEnabled: Bool = true,
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        },
        cursorWarpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor
            .defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        },
        cursorFenceDebounceNanoseconds: UInt64 = StageEventMonitor
            .defaultCursorFenceDebounceNanoseconds,
        topologyDebounceNanoseconds: UInt64 = StageEventMonitor.defaultTopologyDebounceNanoseconds,
        dockReclickSettleNanoseconds: UInt64 = StageEventMonitor.defaultDockReclickSettleNanoseconds,
        idleFallbackDelayNanoseconds: UInt64 = StageEventMonitor.defaultIdleFallbackDelayNanoseconds,
        systemSummonSurfaceResolver: (@Sendable (StagePoint) -> Bool)? = nil,
        dockReclickTargetResolver: (@Sendable (StagePoint) -> Bool)? = nil,
        allowLiveSessionEventTap: Bool? = nil
    ) {
        self.manager = manager
        self.automationState = automationState
        self.deferredRecheckScheduleMilliseconds = deferredRecheckScheduleMilliseconds
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.axClient = axClient
        self.cursorFenceEnabled = cursorFenceEnabled
        self.cursorLocationProvider = cursorLocationProvider
        self.cursorWarpHandler = cursorWarpHandler
        self.uptimeNanosecondsProvider = uptimeNanosecondsProvider
        self.cursorFenceDebounceNanoseconds = cursorFenceDebounceNanoseconds
        self.topologyDebounceNanoseconds = topologyDebounceNanoseconds
        self.dockReclickSettleNanoseconds = dockReclickSettleNanoseconds
        self.idleFallbackDelayNanoseconds = idleFallbackDelayNanoseconds
        self.systemSummonSurfaceResolver =
            systemSummonSurfaceResolver ?? { Self.isCursorOverDockOrNotificationWindow(at: $0) }
        self.dockReclickTargetResolver =
            dockReclickTargetResolver
            ?? systemSummonSurfaceResolver
            ?? { Self.isCursorOverGeminiDockItem(at: $0) }
        self.allowLiveSessionEventTap =
            allowLiveSessionEventTap ?? (displayController is LiveSystemDisplayController)
    }

    fileprivate nonisolated static func handleCGDisplayReconfigurationCallback(
        flags: CGDisplayChangeSummaryFlags,
        userInfo: UnsafeMutableRawPointer
    ) {
        let mon = Unmanaged<WeakCallbackBox>.fromOpaque(userInfo).takeUnretainedValue().monitor
        guard let mon else { return }
        mon.handleDisplayReconfiguration(flags: flags)
    }

    /// 0ms atomic topology reconfiguration handler:
    /// - `.beginConfigurationFlag`: synchronously freezes cursor air-wall for external OS display changes
    ///   (ignoring self-triggered mutations while `manager.isPerformingInternalTopologyMutation` is active)
    ///   and cancels pending `.frame` tasks.
    /// - Completion callback: refreshes caches and schedules fast 80ms topology reconciliation.
    internal nonisolated func handleDisplayReconfiguration(flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.beginConfigurationFlag) {
            cancelTaskNonisolated(.frame)
            if !manager.isPerformingInternalTopologyMutation {
                manager.beginTopologyReconfigurationFreeze(reason: "cg_display_begin_configuration")
            }
            return
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                syncCachesAndFence(reconcileReason: "cg_display_reconfigured")
            }
        } else {
            Task { @MainActor [weak self] in
                self?.syncCachesAndFence(reconcileReason: "cg_display_reconfigured")
            }
        }
    }

    private nonisolated func cancelTaskNonisolated(_ key: TaskKey) {
        var old: Task<Void, Never>?
        cleanupState.withLockUnchecked {
            old = $0.tasks.removeValue(forKey: key)
        }
        old?.cancel()
    }

    private nonisolated static func performMainThreadCleanup(_ s: CleanupState) {
        if s.cgDisplayCallbackRegistered, let ptr = s.cgDisplayCallbackBoxPtr {
            _ = CGDisplayRemoveReconfigurationCallback(cgDisplayReconfigCallback, ptr)
        }
        if let ptr = s.cgDisplayCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeRetainedValue().monitor = nil
        }
        s.workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        s.appCenterTokens.forEach { NotificationCenter.default.removeObserver($0) }
        if let tok = s.leftClickMonitorToken { NSEvent.removeMonitor(tok) }
        if let observer = s.axObserver {
            if let appHandle = s.axObservedAppHandle {
                s.axRegisteredNames.forEach {
                    _ = AXObserverRemoveNotification(observer, appHandle.element, $0 as CFString)
                }
            }
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        if let ptr = s.axCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeRetainedValue().monitor = nil
        }
    }

    private nonisolated func detachAndTeardown(requireStarted: Bool) {
        var ex: CleanupState?
        cleanupState.withLockUnchecked {
            if !requireStarted || $0.isStarted {
                (ex, $0) = ($0, CleanupState())
            }
        }
        guard let ex else { return }
        ex.cursorWallController?.stop()
        if let fenceID = ex.fenceSubscriberID {
            manager.unregisterFenceSubscriber(fenceID, clearingSink: ex.cursorWallController != nil)
        }
        if let idleID = ex.idleReleaseObserverID {
            automationState.unregisterIdleReleaseHandler(idleID)
        }
        ex.tasks.values.forEach { $0.cancel() }
        if let ptr = ex.cgDisplayCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeUnretainedValue().monitor = nil
        }
        if let ptr = ex.axCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeUnretainedValue().monitor = nil
        }
        guard
            !ex.workspaceTokens.isEmpty || !ex.appCenterTokens.isEmpty
                || ex.leftClickMonitorToken != nil
                || ex.cgDisplayCallbackBoxPtr != nil || ex.axObserver != nil
                || ex.axCallbackBoxPtr != nil
        else {
            return
        }
        if Thread.isMainThread {
            Self.performMainThreadCleanup(ex)
        } else {
            DispatchQueue.main.async { Self.performMainThreadCleanup(ex) }
        }
    }

    deinit {
        detachAndTeardown(requireStarted: false)
    }

    fileprivate func syncCachesAndFence(adding fenceID: UUID? = nil, reconcileReason: String? = nil) {
        LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
        LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
        if fenceID != nil || reconcileReason != nil {
            manager.refreshCursorFenceGeometry(adding: fenceID)
        }
        if let reconcileReason {
            scheduleTopologyReconcile(reason: reconcileReason)
        }
    }

    public func start() {
        var prev = true
        cleanupState.withLockUnchecked { (prev, $0.isStarted) = ($0.isStarted, true) }
        guard !prev else { return }
        let fenceID: UUID? = cursorFenceEnabled ? UUID() : nil
        LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
        LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()

        var wallCtrl: CursorWallController?
        if let fenceID {
            let mgr = manager
            let ctrl = CursorWallController(
                allowSessionEventTap: allowLiveSessionEventTap,
                cursorLocationProvider: cursorLocationProvider,
                warpHandler: cursorWarpHandler,
                uptimeNanosecondsProvider: uptimeNanosecondsProvider,
                fallbackDebounceNanoseconds: cursorFenceDebounceNanoseconds,
                diagnosticsSink: { diag in mgr.updateWallDiagnostics(diag) }
            )
            mgr.registerWallBindings(
                subscriberID: fenceID,
                sink: { fastSnap, resetTrip in
                    ctrl.updateSnapshot(fastSnap, resetCircuitBreaker: resetTrip)
                },
                upgradeIfNeeded: {
                    _ = ctrl.tryUpgradeToEventTapIfNeeded()
                }
            )
            ctrl.start(installFallbackMonitorOnMainThread: allowLiveSessionEventTap)
            wallCtrl = ctrl
        } else {
            manager.updateWallDiagnostics(
                CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: false))
        }

        var cgBoxPtr: UnsafeMutableRawPointer?
        var cgRegistered = false
        if displayController is LiveSystemDisplayController {
            let rawPtr = Unmanaged.passRetained(WeakCallbackBox(self)).toOpaque()
            if CGDisplayRegisterReconfigurationCallback(cgDisplayReconfigCallback, rawPtr) == .success {
                cgBoxPtr = rawPtr
                cgRegistered = true
            } else {
                Unmanaged<WeakCallbackBox>.fromOpaque(rawPtr).release()
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        var wsTokens = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ].map { name in
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == AXClient.geminiBundleIdentifier,
                    let pid = app?.processIdentifier
                else {
                    return
                }
                MainActor.assumeIsolated { self?.handleWorkspaceAppEvent(name, pid: pid) }
            }
        }
        wsTokens.append(
            ws.addObserver(
                forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: .main
            ) {
                [weak self] notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier != AXClient.geminiBundleIdentifier else { return }
                MainActor.assumeIsolated { self?.setTask(.dockReclick) }
            })
        wsTokens.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.manager.setSleepPaused(true) }
            })
        wsTokens += [
            (NSWorkspace.didWakeNotification, "system_wake"),
            (NSWorkspace.screensDidWakeNotification, "screens_wake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session_active"),
        ].map { name, reason in
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.manager.setSleepPaused(false)
                    self?.syncCachesAndFence(reconcileReason: reason)
                }
            }
        }
        let appToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncCachesAndFence(reconcileReason: "screen_parameters_changed")
            }
        }
        let leftClickToken: Any? =
            allowLiveSessionEventTap
            ? NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
                if event.cgEvent?.getIntegerValueField(.eventSourceUserData)
                    == StageDisplayConstants.gddAutomationEventMagic
                {
                    return
                }
                MainActor.assumeIsolated { self?.handleGlobalLeftMouseUp() }
            } : nil
        let idleObserverID = automationState.registerIdleReleaseHandler { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleIdleForegroundFallback() }
        }
        cleanupState.withLockUnchecked {
            $0.workspaceTokens = wsTokens
            $0.appCenterTokens = [appToken]
            $0.fenceSubscriberID = fenceID
            $0.cursorWallController = wallCtrl
            $0.leftClickMonitorToken = leftClickToken
            $0.idleReleaseObserverID = idleObserverID
            $0.cgDisplayCallbackBoxPtr = cgBoxPtr
            $0.cgDisplayCallbackRegistered = cgRegistered
        }
        if let running = axClient.runningApp() {
            attachAXObserverIfNeeded(pid: running.processIdentifier)
        }
    }

    public func stop() {
        detachAndTeardown(requireStarted: true)
    }

    @discardableResult
    nonisolated internal func evaluateCursorFence() -> StagePoint? {
        guard cleanupState.withLock({ $0.fenceSubscriberID != nil }),
            let cursor = cursorLocationProvider()
        else {
            return nil
        }
        let fast = manager.currentFastSnapshot
        guard let clamped = fast.evaluatePoint(x: cursor.x, y: cursor.y, flagsRaw: 0, userData: 0)
        else {
            return nil
        }
        if fast.allowHardwareWarp {
            cursorWarpHandler(clamped)
        }
        return clamped
    }

    nonisolated internal var cachedCursorFenceGeometryForTesting: CursorFenceGeometry? {
        cleanupState.withLock({ $0.fenceSubscriberID != nil }) ? manager.currentFenceGeometry : nil
    }

    private func handleWorkspaceAppEvent(_ name: Notification.Name, pid: pid_t) {
        if name == NSWorkspace.didTerminateApplicationNotification {
            teardownAXObserver()
            return
        }
        if name == NSWorkspace.didDeactivateApplicationNotification {
            setTask(.dockReclick)
            setTask(.idleFallback)
            setTask(.recheck, Task { [manager] in await manager.noteGeminiDeactivated() })
            return
        }
        if pid > 0 {
            attachAXObserverIfNeeded(pid: pid)
        }
        if name == NSWorkspace.didActivateApplicationNotification
            || (name == NSWorkspace.didUnhideApplicationNotification
                && windowPositioner.isGeminiFrontmost())
        {
            evaluateGeminiActivation()
        }
    }

    private func setTask(_ key: TaskKey, _ newTask: Task<Void, Never>? = nil) {
        var old: Task<Void, Never>?
        cleanupState.withLockUnchecked { (old, $0.tasks[key]) = ($0.tasks[key], newTask) }
        old?.cancel()
    }

    private func scheduleDelayed(
        _ key: TaskKey, ns: UInt64, _ work: @escaping @Sendable () async -> Void
    ) {
        setTask(
            key,
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: ns)
                if !Task.isCancelled { await work() }
            })
    }

    internal func evaluateGeminiActivation(
        secondsSinceLastLeftClickOverride: Double? = nil,
        cursorLocationOverride: StagePoint? = nil
    ) {
        let displays = displayController.onlineDisplays()
        guard
            !StageTopologyPlanner.isHeadlessEnvironment(
                displays: displays,
                ownedStageIDs: manager.currentOwnedStageDisplayIDs
            )
        else {
            setTask(.recheck)
            return
        }
        let clickAge =
            secondsSinceLastLeftClickOverride
            ?? min(
                CGEventSource.secondsSinceLastEventType(
                    .combinedSessionState, eventType: .leftMouseDown),
                CGEventSource.secondsSinceLastEventType(
                    .combinedSessionState, eventType: .leftMouseUp))
        let cursor = cursorLocationOverride ?? CGEvent(source: nil).map { StagePoint($0.location) }
        let viewers = StageTopologyPlanner.extractViewerDisplays(
            from: displays,
            excludingIDs: manager.currentOwnedStageDisplayIDs)
        let mainFrame = (viewers.first(where: \.isMain) ?? viewers.first)?.frame
        setTask(.recheck)
        switch StageActivationClassifier.classify(
            gateState: automationState.probeState(),
            secondsSinceLastLeftClick: clickAge,
            cursorLocation: cursor,
            mainFrame: mainFrame,
            mainVisibleFrame: windowPositioner.visibleMainDisplayFrame() ?? mainFrame,
            isCursorOverSystemSummonSurface: (cursorLocationOverride != nil)
                ? true : (cursor.map(systemSummonSurfaceResolver) ?? false)
        ) {
        case .summonImmediately(let source, let recordSummon):
            if recordSummon { automationState.recordHumanSummon() }
            Task.detached(priority: .userInitiated) { [manager] in
                _ = await manager.summonToMainDisplay(source: source)
            }
        case .ignoreAndScheduleRecheck(let delayMs):
            let ladder =
                (deferredRecheckScheduleMilliseconds
                    == StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds)
                ? ([max(1, delayMs)] + deferredRecheckScheduleMilliseconds.dropFirst())
                : (deferredRecheckScheduleMilliseconds.isEmpty
                    ? [max(1, delayMs)] : deferredRecheckScheduleMilliseconds)
            setTask(
                .recheck,
                Task.detached(priority: .userInitiated) {
                    [manager, automationState, windowPositioner] in
                    for stepMs in ladder {
                        try? await Task.sleep(nanoseconds: UInt64(max(1, stepMs)) * 1_000_000)
                        guard !Task.isCancelled, windowPositioner.isGeminiFrontmost() else { return }
                        guard automationState.probeState() == .idle else { continue }
                        let snap = await manager.statusSnapshot()
                        guard !snap.isHeadless else { return }
                        let liveGate = automationState.probeState()
                        guard !Task.isCancelled else { return }
                        if StageActivationClassifier.shouldSummonOnDeferredRecheck(
                            gateState: liveGate,
                            isGeminiFrontmost: windowPositioner.isGeminiFrontmost(),
                            isGeminiParkedOnStage: Self.isWindowCurrentlyOnStage(
                                snapshot: snap,
                                fallbackFrame: windowPositioner.readGeminiWindowFrame())
                        ) {
                            _ = await manager.summonToMainDisplay(source: "deferred_cmd_tab")
                        }
                        if liveGate == .idle { return }
                    }
                })
        }
    }

    internal nonisolated static func isWindowCurrentlyOnStage(
        snapshot: StageStatusSnapshot,
        fallbackFrame: StageRect?
    ) -> Bool {
        guard !snapshot.isHeadless,
            snapshot.activeMode == .virtualStage,
            let stage = snapshot.stageDisplay
        else {
            return false
        }
        if snapshot.isGeminiParked { return true }
        if let frame = snapshot.geminiWindowFrame ?? fallbackFrame {
            return stage.frame.contains(frame.center)
        }
        return false
    }

    internal func handleGlobalLeftMouseUp(
        cursorLocationOverride: StagePoint? = nil,
        settleDelayOverrideNanoseconds: UInt64? = nil
    ) {
        guard windowPositioner.isGeminiFrontmost() else { return }
        guard let cursor = cursorLocationOverride ?? cursorLocationProvider() else { return }
        let displays = displayController.onlineDisplays()
        let viewers = StageTopologyPlanner.extractViewerDisplays(
            from: displays,
            excludingIDs: manager.currentOwnedStageDisplayIDs)
        guard let mainFrame = (viewers.first(where: \.isMain) ?? viewers.first)?.frame else { return }
        let visibleMain = windowPositioner.visibleMainDisplayFrame() ?? mainFrame
        guard
            StageTopologyPlanner.isPointInSummonHotzone(
                cursor,
                mainFrame: mainFrame,
                mainVisibleFrame: visibleMain),
            dockReclickTargetResolver(cursor)
        else {
            return
        }
        let settleNs = settleDelayOverrideNanoseconds ?? dockReclickSettleNanoseconds
        setTask(
            .dockReclick,
            Task.detached(priority: .userInitiated) {
                [manager, automationState, windowPositioner] in
                if settleNs > 0 { try? await Task.sleep(nanoseconds: settleNs) }
                guard !Task.isCancelled, windowPositioner.isGeminiFrontmost() else { return }
                let snap = await manager.statusSnapshot()
                guard !Task.isCancelled,
                    !snap.isHeadless,
                    windowPositioner.isGeminiFrontmost(),
                    Self.isWindowCurrentlyOnStage(
                        snapshot: snap,
                        fallbackFrame: windowPositioner.readGeminiWindowFrame())
                else {
                    return
                }
                automationState.recordHumanSummon()
                _ = await manager.summonToMainDisplayPreservingRecallHold(
                    source: "human_dock_reclick_fallback")
            })
    }

    internal nonisolated static func isGeminiDockItemAttributes(
        role: String?,
        subrole: String?,
        title: String?,
        urlPath: String?
    ) -> Bool {
        guard role == "AXDockItem", subrole == "AXApplicationDockItem" else { return false }
        if let urlPath {
            let lowerURL = urlPath.lowercased()
            if lowerURL.hasSuffix("/gemini.app")
                || lowerURL.hasSuffix("/gemini.app/")
                || lowerURL.contains("/gemini.app/")
            {
                return true
            }
        }
        if let title {
            let clean = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if clean == "gemini" || clean.hasPrefix("gemini ") { return true }
        }
        return false
    }

    private nonisolated static func defaultBundleIdentifier(for pid: pid_t) -> String? {
        pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
    }

    internal nonisolated static func isCursorOverGeminiDockItem(
        at point: StagePoint,
        windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> Bool {
        guard
            isCursorOverSystemSurface(
                at: point,
                allowedBundleIdentifiers: ["com.apple.dock"],
                windowList: windowList,
                bundleIdentifierForPID: bundleIdentifierForPID)
        else {
            return false
        }
        let systemWide = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        guard
            AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element)
                == .success,
            let hit = element
        else {
            return false
        }
        func readString(_ attr: String) -> String? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(hit, attr as CFString, &raw) == .success else {
                return nil
            }
            if let s = raw as? String { return s }
            if let u = raw as? URL { return u.path }
            return nil
        }
        return isGeminiDockItemAttributes(
            role: readString(kAXRoleAttribute),
            subrole: readString(kAXSubroleAttribute),
            title: readString(kAXTitleAttribute),
            urlPath: readString(kAXURLAttribute))
    }

    internal func scheduleIdleForegroundFallback(delayOverrideNanoseconds: UInt64? = nil) {
        let delayNs = delayOverrideNanoseconds ?? idleFallbackDelayNanoseconds
        setTask(
            .idleFallback,
            Task.detached(priority: .userInitiated) { [manager] in
                if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
                guard !Task.isCancelled else { return }
                _ = await manager.summonIfFrontmostAndParkedWhileIdle(
                    source: "foreground_parked_fallback")
            })
    }

    internal nonisolated static func isCursorOverDockOrNotificationWindow(
        at point: StagePoint,
        windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> Bool {
        isCursorOverSystemSurface(
            at: point,
            allowedBundleIdentifiers: systemSummonSurfaceBundleIdentifiers,
            windowList: windowList,
            bundleIdentifierForPID: bundleIdentifierForPID)
    }

    private nonisolated static func isCursorOverSystemSurface(
        at point: StagePoint,
        allowedBundleIdentifiers: Set<String>,
        windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> Bool {
        let entries =
            windowList
            ?? ((CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]) ?? [])
        var pidBundleCache: [pid_t: String?] = [:]
        for entry in entries {
            guard ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0) > 0.01,
                let frame = FocusGuard.extractWindowFrame(from: entry[kCGWindowBounds as String]),
                frame.width > 10,
                frame.height > 10,
                StageRect(frame).contains(point)
            else {
                continue
            }
            if let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber {
                let pid = pidNum.int32Value
                let bundleID: String?
                if let cached = pidBundleCache[pid] {
                    bundleID = cached
                } else {
                    let resolved = bundleIdentifierForPID(pid)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    pidBundleCache[pid] = resolved
                    bundleID = resolved
                }
                if let bundleID, allowedBundleIdentifiers.contains(bundleID) {
                    return true
                }
            }
            if ((entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) == 0 {
                return false
            }
        }
        return false
    }

    internal func handleAXNotification(_ notification: String) {
        if notification == kAXWindowDeminiaturizedNotification {
            Task.detached(priority: .userInitiated) { [manager, automationState] in
                guard automationState.probeState() == .idle else { return }
                let snap = await manager.statusSnapshot()
                guard !snap.isHeadless else { return }
                _ = await manager.summonToMainDisplay(source: "window_deminiaturized")
            }
        } else if notification == kAXWindowCreatedNotification
            || notification == kAXMainWindowChangedNotification
        {
            Task.detached(priority: .userInitiated) {
                [weak self, manager, automationState, windowPositioner] in
                let snap =
                    (automationState.probeState() == .idle && windowPositioner.isGeminiFrontmost())
                    ? await manager.statusSnapshot() : nil
                let onStage =
                    (snap != nil && snap!.isHeadless == false
                        && automationState.probeState() == .idle
                        && windowPositioner.isGeminiFrontmost())
                    && Self.isWindowCurrentlyOnStage(
                        snapshot: snap!,
                        fallbackFrame: windowPositioner.readGeminiWindowFrame())
                await MainActor.run {
                    if onStage {
                        self?.setTask(.frame)
                    } else {
                        self?.scheduleDebouncedFrameRecord()
                    }
                }
                if onStage {
                    _ = await manager.summonToMainDisplay(source: "window_created_on_stage")
                }
            }
        } else if Self.watchedAXNotifications.contains(notification) {
            guard !manager.isTopologyReconfigurationFrozen,
                !manager.isPerformingInternalTopologyMutation
            else {
                setTask(.frame)
                return
            }
            scheduleDebouncedFrameRecord()
        }
    }

    private func scheduleDebouncedFrameRecord() {
        scheduleDelayed(.frame, ns: 300_000_000) { [manager, automationState, windowPositioner] in
            guard !manager.isTopologyReconfigurationFrozen,
                !manager.isPerformingInternalTopologyMutation,
                automationState.probeState() == .idle,
                let f = windowPositioner.readGeminiWindowFrame()
            else {
                return
            }
            _ = await manager.recordMainScreenWindowFrameIfValid(f)
        }
    }

    private func scheduleTopologyReconcile(reason: String) {
        scheduleDelayed(.topology, ns: topologyDebounceNanoseconds) { [manager] in
            _ = await manager.reconcileTopologyAfterSystemEvent(reason: reason)
        }
    }

    private func attachAXObserverIfNeeded(pid: pid_t) {
        guard pid > 0,
            axClient.isAXTrusted(),
            !cleanupState.withLock({ $0.axObservedPID == pid && $0.axObserver != nil })
        else {
            return
        }
        teardownAXObserver()
        var created: AXObserver?
        guard
            AXObserverCreate(
                pid,
                { _, _, notification, refcon in
                    guard let refcon else { return }
                    let name = notification as String
                    let mon =
                        Unmanaged<WeakCallbackBox>.fromOpaque(refcon).takeUnretainedValue().monitor
                    guard let mon else { return }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { mon.handleAXNotification(name) }
                    } else {
                        Task { @MainActor in mon.handleAXNotification(name) }
                    }
                },
                &created) == .success,
            let observer = created
        else {
            return
        }
        let rawPtr = Unmanaged.passRetained(WeakCallbackBox(self)).toOpaque()
        let appEl = AXUIElementCreateApplication(pid)
        let registered = Self.watchedAXNotifications.filter {
            [AXError.success, .notificationAlreadyRegistered].contains(
                AXObserverAddNotification(observer, appEl, $0 as CFString, rawPtr))
        }
        guard !registered.isEmpty else {
            Unmanaged<WeakCallbackBox>.fromOpaque(rawPtr).release()
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        cleanupState.withLockUnchecked {
            $0.axObserver = observer
            $0.axObservedPID = pid
            $0.axObservedAppHandle = AXElementHandle(appEl)
            $0.axRegisteredNames = registered
            $0.axCallbackBoxPtr = rawPtr
        }
    }

    private func teardownAXObserver() {
        var ex = CleanupState()
        cleanupState.withLockUnchecked {
            ex.axObserver = $0.axObserver
            ex.axObservedAppHandle = $0.axObservedAppHandle
            ex.axRegisteredNames = $0.axRegisteredNames
            ex.axCallbackBoxPtr = $0.axCallbackBoxPtr
            $0.axObserver = nil
            $0.axObservedPID = nil
            $0.axObservedAppHandle = nil
            $0.axCallbackBoxPtr = nil
            $0.axRegisteredNames = []
        }
        Self.performMainThreadCleanup(ex)
    }
}
