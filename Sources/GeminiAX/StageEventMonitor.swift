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
        gateState: AutomationGateState, secondsSinceLastLeftClick: Double?, cursorLocation: StagePoint?,
        mainFrame: StageRect?, mainVisibleFrame: StageRect?, isCursorOverSystemSummonSurface: Bool = true,
        clickRecencyThresholdSeconds: Double = defaultClickRecencyThresholdSeconds,
        deferredRecheckMilliseconds: Int = defaultDeferredRecheckMilliseconds
    ) -> StageActivationDecision {
        if gateState == .idle {
            return .summonImmediately(source: "human_activate", recordHumanSummon: false)
        }
        if isCursorOverSystemSummonSurface, let age = secondsSinceLastLeftClick, age.isFinite, age >= 0.0,
            age < clickRecencyThresholdSeconds, let pt = cursorLocation, let mainFrame, let mainVisibleFrame,
            StageTopologyPlanner.isPointInSummonHotzone(pt, mainFrame: mainFrame, mainVisibleFrame: mainVisibleFrame)
        {
            return .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true)
        }
        return .ignoreAndScheduleRecheck(afterMilliseconds: max(1, deferredRecheckMilliseconds))
    }

    public static func shouldSummonOnDeferredRecheck(
        gateState: AutomationGateState, isGeminiFrontmost: Bool, isGeminiParkedOnStage: Bool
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
    public nonisolated static let screenIsLockedNotification = Notification.Name("com.apple.screenIsLocked")
    public nonisolated static let screenIsUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
    public nonisolated static let defaultCursorFenceDebounceNanoseconds: UInt64 = 12_000_000
    public nonisolated static let defaultTopologyDebounceNanoseconds: UInt64 = 80_000_000
    public nonisolated static let defaultDockReclickSettleNanoseconds: UInt64 = 80_000_000
    public nonisolated static let defaultIdleFallbackDelayNanoseconds: UInt64 =
        UInt64(StageAutomationState.defaultTailDebounceMs + 40) * 1_000_000
    public nonisolated static let systemSummonSurfaceBundleIdentifiers: Set<String> = [
        "com.apple.dock", "com.apple.notificationcenterui",
    ]

    public nonisolated static func defaultWarpCursor(_ point: StagePoint) {
        _ = CGWarpMouseCursorPosition(point.cgPoint)
        _ = CGAssociateMouseAndMouseCursorPosition(1)
    }

    public nonisolated static let defaultUnlockRetryScheduleMilliseconds: [Int] = [80, 160, 320, 640, 1280]

    private enum TaskKey: Sendable, CaseIterable {
        case recheck, frame, topology, dockReclick, idleFallback, unlockRetry
    }

    private nonisolated static let callbackRegistry = CallbackTokenRegistry<StageEventMonitor>()
    private nonisolated static let wallUpgradeQueue = DispatchQueue(
        label: "com.gdd.cursor-wall-upgrade", qos: .utility)

    private struct CleanupState: @unchecked Sendable {
        var isStarted = false
        var generation: UInt64 = 0
        var upgradeInFlight = false
        var workspaceTokens: [NSObjectProtocol] = []
        var appCenterTokens: [NSObjectProtocol] = []
        var distributedTokens: [NSObjectProtocol] = []
        var fenceSubscriberID: UUID?
        var cursorWallController: CursorWallController?
        var leftClickMonitorToken: Any?
        var idleReleaseObserverID: UUID?
        var cgDisplayCallbackTokenPtr: UnsafeMutableRawPointer?
        var cgDisplayCallbackRegistered = false
        var axRegisteredNames: [String] = []
        var axObserver: AXObserver?
        var axObservedPID: pid_t?
        var axObservedAppHandle: AXElementHandle?
        var axCallbackTokenPtr: UnsafeMutableRawPointer?
        var pendingExplicitTopologyReason: String?
        var tasks: [TaskKey: Task<Void, Never>] = [:]
    }

    private static let watchedAXNotifications = [
        kAXWindowCreatedNotification, kAXMainWindowChangedNotification,
        kAXWindowDeminiaturizedNotification, kAXMovedNotification, kAXResizedNotification,
    ]

    private nonisolated let manager: VirtualStageManager
    private nonisolated let automationState: StageAutomationState
    private nonisolated let axClient: AXClient
    private nonisolated let displayController: any SystemDisplayControlling
    private nonisolated let windowPositioner: any GeminiWindowPositioning
    private nonisolated let deferredRecheckScheduleMilliseconds: [Int]
    private nonisolated let unlockRetryScheduleMilliseconds: [Int]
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
    private nonisolated let onSessionWakeOrUnlock: (@Sendable (String) -> Void)?
    private nonisolated let allowLiveSessionEventTap: Bool
    private nonisolated let cleanupState = OSAllocatedUnfairLock<CleanupState>(initialState: CleanupState())

    public init(
        manager: VirtualStageManager, automationState: StageAutomationState = .shared,
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        axClient: AXClient = AXClient(),
        deferredRecheckScheduleMilliseconds: [Int] =
            StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds,
        unlockRetryScheduleMilliseconds: [Int] = StageEventMonitor.defaultUnlockRetryScheduleMilliseconds,
        cursorFenceEnabled: Bool = true,
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        },
        cursorWarpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor.defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.nowNs },
        cursorFenceDebounceNanoseconds: UInt64 = StageEventMonitor.defaultCursorFenceDebounceNanoseconds,
        topologyDebounceNanoseconds: UInt64 = StageEventMonitor.defaultTopologyDebounceNanoseconds,
        dockReclickSettleNanoseconds: UInt64 = StageEventMonitor.defaultDockReclickSettleNanoseconds,
        idleFallbackDelayNanoseconds: UInt64 = StageEventMonitor.defaultIdleFallbackDelayNanoseconds,
        systemSummonSurfaceResolver: (@Sendable (StagePoint) -> Bool)? = nil,
        dockReclickTargetResolver: (@Sendable (StagePoint) -> Bool)? = nil,
        onSessionWakeOrUnlock: (@Sendable (String) -> Void)? = nil,
        allowLiveSessionEventTap: Bool? = nil
    ) {
        self.manager = manager
        self.automationState = automationState
        self.deferredRecheckScheduleMilliseconds = deferredRecheckScheduleMilliseconds
        self.unlockRetryScheduleMilliseconds = unlockRetryScheduleMilliseconds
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
            dockReclickTargetResolver ?? systemSummonSurfaceResolver ?? { Self.isCursorOverGeminiDockItem(at: $0) }
        self.onSessionWakeOrUnlock = onSessionWakeOrUnlock
        self.allowLiveSessionEventTap =
            allowLiveSessionEventTap ?? (displayController is LiveSystemDisplayController)
    }

    private nonisolated static func dispatchToMainActor(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            Task { @MainActor in work() }
        }
    }

    private func refreshMainThreadScreenCaches() {
        LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
        LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
    }

    private func primaryViewerMainFrame(in displays: [DisplayInfo]) -> StageRect? {
        let viewers = StageTopologyPlanner.extractViewerDisplays(
            from: displays, excludingIDs: manager.currentOwnedStageDisplayIDs)
        return (viewers.first(where: \.isMain) ?? viewers.first)?.frame
    }

    fileprivate nonisolated static func handleCGDisplayReconfigurationCallback(
        flags: CGDisplayChangeSummaryFlags, userInfo: UnsafeMutableRawPointer
    ) {
        callbackRegistry.lookup(userInfo)?.handleDisplayReconfiguration(flags: flags)
    }

    internal nonisolated func handleDisplayReconfiguration(flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.beginConfigurationFlag) {
            cancelTaskNonisolated(.frame)
            if !manager.isPerformingInternalTopologyMutation {
                manager.beginTopologyReconfigurationFreeze(reason: "cg_display_begin_configuration")
            }
            return
        }
        Self.dispatchToMainActor { [weak self] in
            self?.syncCachesAndFence(reconcileReason: "cg_display_reconfigured")
        }
    }

    private nonisolated func cancelTaskNonisolated(_ key: TaskKey) {
        var old: Task<Void, Never>?
        cleanupState.withLockUnchecked { old = $0.tasks.removeValue(forKey: key) }
        old?.cancel()
    }

    private nonisolated static func performMainThreadCleanup(_ s: CleanupState) {
        if s.cgDisplayCallbackRegistered, let ptr = s.cgDisplayCallbackTokenPtr {
            _ = CGDisplayRemoveReconfigurationCallback(cgDisplayReconfigCallback, ptr)
        }
        callbackRegistry.unregister(s.cgDisplayCallbackTokenPtr)
        s.workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        s.appCenterTokens.forEach { NotificationCenter.default.removeObserver($0) }
        s.distributedTokens.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        if let tok = s.leftClickMonitorToken { NSEvent.removeMonitor(tok) }
        if let observer = s.axObserver {
            if let appHandle = s.axObservedAppHandle {
                s.axRegisteredNames.forEach {
                    _ = AXObserverRemoveNotification(observer, appHandle.element, $0 as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        callbackRegistry.unregister(s.axCallbackTokenPtr)
    }

    private nonisolated func detachAndTeardown(requireStarted: Bool) {
        var ex: CleanupState?
        cleanupState.withLockUnchecked { s in
            if !requireStarted || s.isStarted {
                ex = s
                let nextGen = s.generation &+ 1
                s = CleanupState()
                s.generation = nextGen
            }
        }
        guard let ex else { return }
        ex.cursorWallController?.stop()
        if let fenceID = ex.fenceSubscriberID {
            manager.unregisterFenceSubscriber(fenceID, clearingSink: ex.cursorWallController != nil)
        }
        if let idleID = ex.idleReleaseObserverID { automationState.unregisterIdleReleaseHandler(idleID) }
        ex.tasks.values.forEach { $0.cancel() }
        Self.callbackRegistry.unregister(ex.cgDisplayCallbackTokenPtr)
        Self.callbackRegistry.unregister(ex.axCallbackTokenPtr)
        guard
            !ex.workspaceTokens.isEmpty || !ex.appCenterTokens.isEmpty || !ex.distributedTokens.isEmpty
                || ex.leftClickMonitorToken != nil || ex.cgDisplayCallbackTokenPtr != nil
                || ex.axObserver != nil || ex.axCallbackTokenPtr != nil
        else { return }
        if Thread.isMainThread {
            Self.performMainThreadCleanup(ex)
        } else {
            DispatchQueue.main.async { Self.performMainThreadCleanup(ex) }
        }
    }

    deinit { detachAndTeardown(requireStarted: false) }

    internal var registeredDistributedObserverCountForTesting: Int {
        cleanupState.withLock { $0.distributedTokens.count }
    }

    internal var registeredWorkspaceObserverCountForTesting: Int {
        cleanupState.withLock { $0.workspaceTokens.count }
    }

    internal func handleSessionSleepOrLockEvent(reason: String) {
        cleanupState.withLockUnchecked { $0.pendingExplicitTopologyReason = nil }
        TaskKey.allCases.forEach { setTask($0) }
        manager.recordSleepOrLockEvent(reason: reason)
    }

    internal func handleSessionWakeOrUnlockEvent(reason: String) {
        refreshMainThreadScreenCaches()
        let transition = manager.evaluateSessionWakeEvent(reason: reason)
        guard transition.unfrozen else {
            if transition.needsUnlockRetry { scheduleUnlockRetry(reason: reason) }
            return
        }
        setTask(.unlockRetry)
        cleanupState.withLockUnchecked { s in
            if let cur = s.pendingExplicitTopologyReason,
                VirtualStageManager.explicitUnlockReasons.contains(cur),
                !VirtualStageManager.explicitUnlockReasons.contains(reason)
            {
                return
            }
            s.pendingExplicitTopologyReason = reason
        }
        if transition.shouldNotifyWakeCallback { onSessionWakeOrUnlock?(reason) }
        scheduleTopologyConvergence(reason: reason)
    }

    private func scheduleUnlockRetry(reason: String) {
        let ladder = unlockRetryScheduleMilliseconds
        guard !ladder.isEmpty else { return }
        let expectedGen = cleanupState.withLockUnchecked { $0.generation }
        let expectedEpoch = manager.currentSleepEpoch
        setTask(
            .unlockRetry,
            Task.detached(priority: .utility) { [weak self] in
                for stepMs in ladder {
                    try? await Task.sleep(nanoseconds: UInt64(max(1, stepMs)) * 1_000_000)
                    guard !Task.isCancelled, let self else { return }
                    let resolved = await MainActor.run { [weak self] () -> Bool in
                        guard let self, !Task.isCancelled,
                            self.cleanupState.withLockUnchecked({
                                $0.isStarted && $0.generation == expectedGen
                            }),
                            self.manager.currentSleepEpoch == expectedEpoch
                        else { return true }
                        self.refreshMainThreadScreenCaches()
                        let tr = self.manager.evaluateSessionWakeEvent(reason: reason)
                        guard tr.unfrozen else { return !tr.needsUnlockRetry }
                        self.cleanupState.withLockUnchecked { $0.pendingExplicitTopologyReason = reason }
                        if tr.shouldNotifyWakeCallback { self.onSessionWakeOrUnlock?(reason) }
                        self.scheduleTopologyConvergence(reason: reason)
                        return true
                    }
                    if resolved { return }
                }
            })
    }

    fileprivate func syncCachesAndFence(adding fenceID: UUID? = nil, reconcileReason: String? = nil) {
        refreshMainThreadScreenCaches()
        if let reconcileReason {
            let pendingExplicit = cleanupState.withLockUnchecked { $0.pendingExplicitTopologyReason }
            let effectiveReason = pendingExplicit ?? reconcileReason
            let transition = manager.evaluateSessionWakeEvent(
                reason: reconcileReason, hasPendingExplicitReason: pendingExplicit != nil,
                armWindowIfExplicit: false)
            manager.refreshCursorFenceGeometry(adding: fenceID)
            if transition.shouldNotifyWakeCallback {
                onSessionWakeOrUnlock?(effectiveReason)
            }
            scheduleTopologyConvergence(reason: effectiveReason)
        } else if fenceID != nil {
            manager.refreshCursorFenceGeometry(adding: fenceID)
        }
    }

    public func start() {
        guard let startGen = cleanupState.withLockUnchecked({ s -> UInt64? in
            guard !s.isStarted else { return nil }
            s.isStarted = true
            s.generation &+= 1
            s.upgradeInFlight = false
            return s.generation
        }) else { return }
        let fenceID: UUID? = cursorFenceEnabled ? UUID() : nil
        refreshMainThreadScreenCaches()

        var wallCtrl: CursorWallController?
        if let fenceID {
            let mgr = manager
            let cleanupLock = cleanupState
            let ctrl = CursorWallController(
                allowSessionEventTap: allowLiveSessionEventTap, cursorLocationProvider: cursorLocationProvider,
                warpHandler: cursorWarpHandler, uptimeNanosecondsProvider: uptimeNanosecondsProvider,
                fallbackDebounceNanoseconds: cursorFenceDebounceNanoseconds,
                diagnosticsSink: { diag in
                    let active = cleanupLock.withLockUnchecked {
                        $0.isStarted && $0.generation == startGen
                    }
                    guard active else { return }
                    mgr.updateWallDiagnostics(diag, subscriberID: fenceID)
                })
            mgr.registerWallBindings(
                subscriberID: fenceID,
                sink: { ctrl.updateSnapshot($0, resetCircuitBreaker: $1) },
                upgradeIfNeeded: {
                    let shouldStart = cleanupLock.withLockUnchecked { s -> Bool in
                        guard s.isStarted, s.generation == startGen, !s.upgradeInFlight else {
                            return false
                        }
                        s.upgradeInFlight = true
                        return true
                    }
                    guard shouldStart else { return }
                    Self.wallUpgradeQueue.async {
                        defer {
                            cleanupLock.withLockUnchecked { s in
                                if s.generation == startGen { s.upgradeInFlight = false }
                            }
                        }
                        let stillValid = cleanupLock.withLockUnchecked {
                            $0.isStarted && $0.generation == startGen
                        }
                        guard stillValid else { return }
                        _ = ctrl.tryUpgradeToEventTapIfNeeded()
                    }
                })
            ctrl.start(installFallbackMonitorOnMainThread: allowLiveSessionEventTap)
            wallCtrl = ctrl
        } else {
            manager.updateWallDiagnostics(
                CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: false))
        }

        var cgTokenPtr: UnsafeMutableRawPointer?
        if displayController is LiveSystemDisplayController {
            let rawPtr = Self.callbackRegistry.register(self)
            if CGDisplayRegisterReconfigurationCallback(cgDisplayReconfigCallback, rawPtr) == .success {
                cgTokenPtr = rawPtr
            } else {
                Self.callbackRegistry.unregister(rawPtr)
            }
        }

        func add(
            _ center: NotificationCenter, _ name: Notification.Name,
            _ body: @escaping @MainActor @Sendable () -> Void
        ) -> NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated(body)
            }
        }
        let ws = NSWorkspace.shared.notificationCenter
        func addApp(
            _ name: Notification.Name, _ body: @escaping @MainActor @Sendable (String?, pid_t) -> Void
        ) -> NSObjectProtocol {
            ws.addObserver(forName: name, object: nil, queue: .main) { notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let bid = app?.bundleIdentifier
                let pid = app?.processIdentifier ?? 0
                MainActor.assumeIsolated { body(bid, pid) }
            }
        }
        var wsTokens = [
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ].map { name in
            addApp(name) { [weak self] bid, pid in
                guard bid == AXClient.geminiBundleIdentifier, pid > 0 else { return }
                self?.handleWorkspaceAppEvent(name, pid: pid)
            }
        }
        wsTokens.append(addApp(NSWorkspace.willLaunchApplicationNotification) { [weak self] bid, _ in
            if bid != AXClient.geminiBundleIdentifier { self?.setTask(.dockReclick) }
        })
        let sessionEvents: [(Notification.Name, String, Bool)] = [
            (NSWorkspace.willSleepNotification, "system_sleep", true),
            (NSWorkspace.screensDidSleepNotification, "screens_sleep", true),
            (NSWorkspace.sessionDidResignActiveNotification, "session_resigned", true),
            (NSWorkspace.didWakeNotification, "system_wake", false),
            (NSWorkspace.screensDidWakeNotification, "screens_wake", false),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session_active", false),
        ]
        wsTokens += sessionEvents.map { name, reason, isSleep in
            add(ws, name) { [weak self] in
                if isSleep { self?.handleSessionSleepOrLockEvent(reason: reason) }
                else { self?.handleSessionWakeOrUnlockEvent(reason: reason) }
            }
        }
        let dist = DistributedNotificationCenter.default()
        let distTokens = [
            add(dist, Self.screenIsLockedNotification) { [weak self] in
                self?.handleSessionSleepOrLockEvent(reason: "screen_locked")
            },
            add(dist, Self.screenIsUnlockedNotification) { [weak self] in
                self?.handleSessionWakeOrUnlockEvent(reason: "screen_unlocked")
            },
        ]
        let appToken = add(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.syncCachesAndFence(reconcileReason: "screen_parameters_changed")
        }
        let leftClickToken: Any? = allowLiveSessionEventTap
            ? NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] event in
                guard event.cgEvent?.getIntegerValueField(.eventSourceUserData)
                    != StageDisplayConstants.gddAutomationEventMagic
                else { return }
                MainActor.assumeIsolated { self?.handleGlobalLeftMouseUp() }
            } : nil
        let idleObserverID = automationState.registerIdleReleaseHandler { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleIdleForegroundFallback() }
        }
        cleanupState.withLockUnchecked {
            $0.workspaceTokens = wsTokens
            $0.appCenterTokens = [appToken]
            $0.distributedTokens = distTokens
            $0.fenceSubscriberID = fenceID
            $0.cursorWallController = wallCtrl
            $0.leftClickMonitorToken = leftClickToken
            $0.idleReleaseObserverID = idleObserverID
            $0.cgDisplayCallbackTokenPtr = cgTokenPtr
            $0.cgDisplayCallbackRegistered = (cgTokenPtr != nil)
        }
        if let running = axClient.runningApp() { attachAXObserverIfNeeded(pid: running.processIdentifier) }
    }

    public func stop() { detachAndTeardown(requireStarted: true) }

    @discardableResult
    nonisolated internal func evaluateCursorFence() -> StagePoint? {
        guard cleanupState.withLock({ $0.fenceSubscriberID != nil }), let cursor = cursorLocationProvider()
        else { return nil }
        let fast = manager.currentFastSnapshot
        guard let clamped = fast.evaluatePoint(x: cursor.x, y: cursor.y, flagsRaw: 0, userData: 0) else {
            return nil
        }
        if fast.allowHardwareWarp { cursorWarpHandler(clamped) }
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
        if pid > 0 { attachAXObserverIfNeeded(pid: pid) }
        if name == NSWorkspace.didActivateApplicationNotification
            || (name == NSWorkspace.didUnhideApplicationNotification && windowPositioner.isGeminiFrontmost())
        {
            evaluateGeminiActivation()
        }
    }

    private func setTask(_ key: TaskKey, _ newTask: Task<Void, Never>? = nil) {
        var old: Task<Void, Never>?
        cleanupState.withLockUnchecked { s in
            old = s.tasks[key]
            s.tasks[key] = newTask
        }
        old?.cancel()
    }

    private func scheduleDelayed(_ key: TaskKey, ns: UInt64, _ work: @escaping @Sendable () async -> Void) {
        setTask(
            key,
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: ns)
                if !Task.isCancelled { await work() }
            })
    }

    internal func evaluateGeminiActivation(
        secondsSinceLastLeftClickOverride: Double? = nil, cursorLocationOverride: StagePoint? = nil
    ) {
        let displays = displayController.onlineDisplays()
        guard !StageTopologyPlanner.isHeadlessEnvironment(
            displays: displays, ownedStageIDs: manager.currentOwnedStageDisplayIDs)
        else {
            setTask(.recheck)
            return
        }
        let clickAge =
            secondsSinceLastLeftClickOverride
            ?? min(
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp))
        let cursor = cursorLocationOverride ?? CGEvent(source: nil).map { StagePoint($0.location) }
        let mainFrame = primaryViewerMainFrame(in: displays)
        setTask(.recheck)
        switch StageActivationClassifier.classify(
            gateState: automationState.probeState(), secondsSinceLastLeftClick: clickAge, cursorLocation: cursor,
            mainFrame: mainFrame, mainVisibleFrame: windowPositioner.visibleMainDisplayFrame() ?? mainFrame,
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
                Task.detached(priority: .userInitiated) { [manager, automationState, windowPositioner] in
                    for stepMs in ladder {
                        try? await Task.sleep(nanoseconds: UInt64(max(1, stepMs)) * 1_000_000)
                        guard !Task.isCancelled, windowPositioner.isGeminiFrontmost() else { return }
                        guard automationState.probeState() == .idle else { continue }
                        let snap = await manager.statusSnapshot()
                        guard !snap.isHeadless else { return }
                        let liveGate = automationState.probeState()
                        guard !Task.isCancelled else { return }
                        if StageActivationClassifier.shouldSummonOnDeferredRecheck(
                            gateState: liveGate, isGeminiFrontmost: windowPositioner.isGeminiFrontmost(),
                            isGeminiParkedOnStage: Self.isWindowCurrentlyOnStage(
                                snapshot: snap, fallbackFrame: windowPositioner.readGeminiWindowFrame()))
                        {
                            _ = await manager.summonToMainDisplay(source: "deferred_cmd_tab")
                        }
                        if liveGate == .idle { return }
                    }
                })
        }
    }

    internal nonisolated static func isWindowCurrentlyOnStage(
        snapshot: StageStatusSnapshot, fallbackFrame: StageRect?
    ) -> Bool {
        guard !snapshot.isHeadless, snapshot.activeMode == .virtualStage, let stage = snapshot.stageDisplay
        else { return false }
        if snapshot.isGeminiParked { return true }
        return (snapshot.geminiWindowFrame ?? fallbackFrame).map { stage.frame.contains($0.center) } ?? false
    }

    internal func handleGlobalLeftMouseUp(
        cursorLocationOverride: StagePoint? = nil, settleDelayOverrideNanoseconds: UInt64? = nil
    ) {
        guard windowPositioner.isGeminiFrontmost(),
            let cursor = cursorLocationOverride ?? cursorLocationProvider(),
            let mainFrame = primaryViewerMainFrame(in: displayController.onlineDisplays())
        else { return }
        let visibleMain = windowPositioner.visibleMainDisplayFrame() ?? mainFrame
        guard StageTopologyPlanner.isPointInSummonHotzone(
            cursor, mainFrame: mainFrame, mainVisibleFrame: visibleMain),
            dockReclickTargetResolver(cursor)
        else { return }
        let settleNs = settleDelayOverrideNanoseconds ?? dockReclickSettleNanoseconds
        setTask(
            .dockReclick,
            Task.detached(priority: .userInitiated) { [manager, automationState, windowPositioner] in
                if settleNs > 0 { try? await Task.sleep(nanoseconds: settleNs) }
                guard !Task.isCancelled, windowPositioner.isGeminiFrontmost() else { return }
                let snap = await manager.statusSnapshot()
                guard !Task.isCancelled, !snap.isHeadless, windowPositioner.isGeminiFrontmost(),
                    Self.isWindowCurrentlyOnStage(
                        snapshot: snap, fallbackFrame: windowPositioner.readGeminiWindowFrame())
                else { return }
                automationState.recordHumanSummon()
                _ = await manager.summonToMainDisplayPreservingRecallHold(source: "human_dock_reclick_fallback")
            })
    }

    internal nonisolated static func isGeminiDockItemAttributes(
        role: String?, subrole: String?, title: String?, urlPath: String?
    ) -> Bool {
        guard role == "AXDockItem", subrole == "AXApplicationDockItem" else { return false }
        if let lowerURL = urlPath?.lowercased(),
            lowerURL.hasSuffix("/gemini.app") || lowerURL.hasSuffix("/gemini.app/")
                || lowerURL.contains("/gemini.app/")
        {
            return true
        }
        if let clean = title?.trimmedLower,
            clean == "gemini" || clean.hasPrefix("gemini ")
        {
            return true
        }
        return false
    }

    private nonisolated static func defaultBundleIdentifier(for pid: pid_t) -> String? {
        pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
    }

    internal nonisolated static func isCursorOverGeminiDockItem(
        at point: StagePoint, windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> Bool {
        guard isCursorOverSystemSurface(
            at: point, allowedBundleIdentifiers: ["com.apple.dock"], windowList: windowList,
            bundleIdentifierForPID: bundleIdentifierForPID)
        else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
            let hit = element
        else { return false }
        func readString(_ attr: String) -> String? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(hit, attr as CFString, &raw) == .success else { return nil }
            return (raw as? String) ?? (raw as? URL)?.path
        }
        return isGeminiDockItemAttributes(
            role: readString(kAXRoleAttribute), subrole: readString(kAXSubroleAttribute),
            title: readString(kAXTitleAttribute), urlPath: readString(kAXURLAttribute))
    }

    internal func scheduleIdleForegroundFallback(delayOverrideNanoseconds: UInt64? = nil) {
        let delayNs = delayOverrideNanoseconds ?? idleFallbackDelayNanoseconds
        setTask(
            .idleFallback,
            Task.detached(priority: .userInitiated) { [manager] in
                if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
                guard !Task.isCancelled else { return }
                _ = await manager.summonIfFrontmostAndParkedWhileIdle(source: "foreground_parked_fallback")
            })
    }

    internal nonisolated static func isCursorOverDockOrNotificationWindow(
        at point: StagePoint, windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> Bool {
        isCursorOverSystemSurface(
            at: point, allowedBundleIdentifiers: systemSummonSurfaceBundleIdentifiers,
            windowList: windowList, bundleIdentifierForPID: bundleIdentifierForPID)
    }

    private nonisolated static func isCursorOverSystemSurface(
        at point: StagePoint, allowedBundleIdentifiers: Set<String>, windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> Bool {
        let entries =
            windowList
            ?? ((CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [])
        var pidBundleCache: [pid_t: String?] = [:]
        for entry in entries {
            guard ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0) > 0.01,
                let frame = FocusGuard.extractWindowFrame(from: entry[kCGWindowBounds as String]),
                frame.width > 10, frame.height > 10, StageRect(frame).contains(point)
            else { continue }
            if let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value {
                let bundleID: String?
                if let cached = pidBundleCache[pid] {
                    bundleID = cached
                } else {
                    let resolved = bundleIdentifierForPID(pid)?.trimmedLower
                    pidBundleCache[pid] = resolved
                    bundleID = resolved
                }
                if let bundleID, allowedBundleIdentifiers.contains(bundleID) { return true }
            }
            if ((entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) == 0 { return false }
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
        } else if notification == kAXWindowCreatedNotification || notification == kAXMainWindowChangedNotification {
            Task.detached(priority: .userInitiated) { [weak self, manager, automationState, windowPositioner] in
                let snap =
                    (automationState.probeState() == .idle && windowPositioner.isGeminiFrontmost())
                    ? await manager.statusSnapshot() : nil
                let onStage =
                    if let snap, !snap.isHeadless, automationState.probeState() == .idle,
                        windowPositioner.isGeminiFrontmost()
                    {
                        Self.isWindowCurrentlyOnStage(
                            snapshot: snap, fallbackFrame: windowPositioner.readGeminiWindowFrame())
                    } else {
                        false
                    }
                await MainActor.run {
                    if onStage { self?.setTask(.frame) } else { self?.scheduleDebouncedFrameRecord() }
                }
                if onStage { _ = await manager.summonToMainDisplay(source: "window_created_on_stage") }
            }
        } else if Self.watchedAXNotifications.contains(notification) {
            guard !manager.isTopologyReconfigurationFrozen, !manager.isPerformingInternalTopologyMutation else {
                setTask(.frame)
                return
            }
            scheduleDebouncedFrameRecord()
        }
    }

    private func scheduleDebouncedFrameRecord() {
        scheduleDelayed(.frame, ns: 300_000_000) { [manager, automationState, windowPositioner] in
            guard !manager.isTopologyReconfigurationFrozen, !manager.isPerformingInternalTopologyMutation,
                automationState.probeState() == .idle, let f = windowPositioner.readGeminiWindowFrame()
            else { return }
            _ = await manager.recordMainScreenWindowFrameIfValid(f)
        }
    }

    private nonisolated func consumePendingExplicitTopologyReason(_ expected: String) {
        cleanupState.withLockUnchecked {
            if $0.pendingExplicitTopologyReason == expected { $0.pendingExplicitTopologyReason = nil }
        }
    }

    private func scheduleTopologyConvergence(reason: String) {
        scheduleDelayed(.topology, ns: topologyDebounceNanoseconds) { [weak self, manager] in
            self?.consumePendingExplicitTopologyReason(reason)
            if VirtualStageManager.isExplicitWakeOrUnlockReason(reason) || manager.hasPendingWakeHealWindow {
                _ = await manager.healStageAfterWakeOrUnlock(reason: reason)
            } else {
                _ = await manager.reconcileTopologyAfterSystemEvent(reason: reason)
            }
        }
    }

    private func attachAXObserverIfNeeded(pid: pid_t) {
        guard pid > 0, axClient.isAXTrusted(),
            !cleanupState.withLock({ $0.axObservedPID == pid && $0.axObserver != nil })
        else { return }
        teardownAXObserver()
        var created: AXObserver?
        guard
            AXObserverCreate(
                pid,
                { _, _, notification, refcon in
                    guard let mon = StageEventMonitor.callbackRegistry.lookup(refcon) else { return }
                    let name = notification as String
                    StageEventMonitor.dispatchToMainActor { mon.handleAXNotification(name) }
                },
                &created) == .success,
            let observer = created
        else { return }
        let rawPtr = Self.callbackRegistry.register(self)
        let appEl = AXUIElementCreateApplication(pid)
        let registered = Self.watchedAXNotifications.filter {
            [AXError.success, .notificationAlreadyRegistered].contains(
                AXObserverAddNotification(observer, appEl, $0 as CFString, rawPtr))
        }
        guard !registered.isEmpty else {
            Self.callbackRegistry.unregister(rawPtr)
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        cleanupState.withLockUnchecked {
            $0.axObserver = observer
            $0.axObservedPID = pid
            $0.axObservedAppHandle = AXElementHandle(appEl)
            $0.axRegisteredNames = registered
            $0.axCallbackTokenPtr = rawPtr
        }
    }

    private func teardownAXObserver() {
        var ex = CleanupState()
        cleanupState.withLockUnchecked {
            ex.axObserver = $0.axObserver
            ex.axObservedAppHandle = $0.axObservedAppHandle
            ex.axRegisteredNames = $0.axRegisteredNames
            ex.axCallbackTokenPtr = $0.axCallbackTokenPtr
            $0.axObserver = nil
            $0.axObservedPID = nil
            $0.axObservedAppHandle = nil
            $0.axCallbackTokenPtr = nil
            $0.axRegisteredNames = []
        }
        Self.callbackRegistry.unregister(ex.axCallbackTokenPtr)
        Self.performMainThreadCleanup(ex)
    }
}
