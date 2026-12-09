@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CoreGraphics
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
        gateState: AutomationGateState, secondsSinceLastLeftClick: Double?, cursorLocation: StagePoint?, mainFrame: StageRect?,
        mainVisibleFrame: StageRect?, isCursorOverSystemSummonSurface: Bool = true,
        clickRecencyThresholdSeconds: Double = defaultClickRecencyThresholdSeconds, deferredRecheckMilliseconds: Int = defaultDeferredRecheckMilliseconds
    ) -> StageActivationDecision {
        if gateState == .idle { return .summonImmediately(source: "human_activate", recordHumanSummon: false) }
        if isCursorOverSystemSummonSurface,
           let clickAge = secondsSinceLastLeftClick, clickAge.isFinite, clickAge >= 0.0, clickAge < clickRecencyThresholdSeconds,
           let cursor = cursorLocation, let mainFrame, let mainVisibleFrame,
           StageTopologyPlanner.isPointInSummonHotzone(cursor, mainFrame: mainFrame, mainVisibleFrame: mainVisibleFrame) {
            return .summonImmediately(source: "human_passthrough_dock", recordHumanSummon: true)
        }
        return .ignoreAndScheduleRecheck(afterMilliseconds: max(1, deferredRecheckMilliseconds))
    }
    public static func shouldSummonOnDeferredRecheck(gateState: AutomationGateState, isGeminiFrontmost: Bool, isGeminiParkedOnStage: Bool) -> Bool {
        gateState == .idle && isGeminiFrontmost && isGeminiParkedOnStage
    }
}

@MainActor
public final class StageEventMonitor {
    public nonisolated static let disableCursorFenceEnvKey = "GDD_DISABLE_CURSOR_FENCE"
    public nonisolated static let defaultCursorFenceDebounceNanoseconds: UInt64 = 12_000_000

    public nonisolated static func isCursorFenceEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[disableCursorFenceEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return true }
        return !["1", "true", "yes", "on"].contains(raw)
    }

    private final class WeakCallbackBox: @unchecked Sendable {
        weak var monitor: StageEventMonitor?
        init(_ monitor: StageEventMonitor) { self.monitor = monitor }
    }
    private struct CursorFenceRuntimeState: Sendable {
        var isMonitoring = false, geometry: CursorFenceGeometry?, lastWarpUptimeNs: UInt64?
    }
    private struct CleanupState: @unchecked Sendable {
        var isStarted = false
        var workspaceTokens: [NSObjectProtocol] = [], appCenterTokens: [NSObjectProtocol] = []
        var globalMouseMonitorToken: Any?, fenceObserverToken: UUID?
        var axRegisteredNames: [String] = []
        var axObserver: AXObserver?
        var axObservedPID: pid_t?
        var axObservedAppHandle: AXElementHandle?
        var axCallbackBoxPtr: UnsafeMutableRawPointer?
        var deferredRecheckTask, frameDebounceTask, topologyDebounceTask: Task<Void, Never>?
    }
    private static let watchedAXNotifications = [
        kAXWindowCreatedNotification, kAXMainWindowChangedNotification,
        kAXWindowDeminiaturizedNotification, kAXMovedNotification, kAXResizedNotification,
    ]
    private let manager: VirtualStageManager, automationGate: StageAutomationGate, axClient: AXClient
    private let displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning
    private let deferredRecheckScheduleMilliseconds: [Int], cursorFenceDebounceNanoseconds: UInt64
    private let environmentProvider: @Sendable () -> [String: String]
    private let cursorLocationProvider: @Sendable () -> StagePoint?
    private let cursorWarpHandler: @Sendable (StagePoint) -> Void
    private let uptimeNanosecondsProvider: @Sendable () -> UInt64
    private let cleanupState = OSAllocatedUnfairLock<CleanupState>(initialState: CleanupState())
    private nonisolated let cursorFenceState = OSAllocatedUnfairLock<CursorFenceRuntimeState>(initialState: CursorFenceRuntimeState())

    public init(
        manager: VirtualStageManager, automationGate: StageAutomationGate = StageAutomationGate(),
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(), windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        axClient: AXClient = AXClient(), deferredRecheckScheduleMilliseconds: [Int] = StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = { CGEvent(source: nil).map { StagePoint($0.location) } },
        cursorWarpHandler: @escaping @Sendable (StagePoint) -> Void = { _ = CGWarpMouseCursorPosition($0.cgPoint); _ = CGAssociateMouseAndMouseCursorPosition(1) },
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        cursorFenceDebounceNanoseconds: UInt64 = StageEventMonitor.defaultCursorFenceDebounceNanoseconds
    ) {
        (self.manager, self.automationGate, self.deferredRecheckScheduleMilliseconds) = (manager, automationGate, deferredRecheckScheduleMilliseconds)
        (self.displayController, self.windowPositioner, self.axClient) = (displayController, windowPositioner, axClient)
        (self.environmentProvider, self.cursorLocationProvider, self.cursorWarpHandler) = (environmentProvider, cursorLocationProvider, cursorWarpHandler)
        (self.uptimeNanosecondsProvider, self.cursorFenceDebounceNanoseconds) = (uptimeNanosecondsProvider, cursorFenceDebounceNanoseconds)
    }

    deinit {
        cursorFenceState.withLock { $0 = CursorFenceRuntimeState() }
        let extracted = cleanupState.withLock { s -> CleanupState in
            let old = s; s = CleanupState(); return old
        }
        if let fenceObsID = extracted.fenceObserverToken { manager.removeCursorFenceObserver(fenceObsID) }
        [extracted.deferredRecheckTask, extracted.frameDebounceTask, extracted.topologyDebounceTask].forEach { $0?.cancel() }
        if let ptr = extracted.axCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeUnretainedValue().monitor = nil
        }
        guard !extracted.workspaceTokens.isEmpty || !extracted.appCenterTokens.isEmpty || extracted.globalMouseMonitorToken != nil
            || extracted.axObserver != nil || extracted.axCallbackBoxPtr != nil else { return }
        let mainCleanup: @Sendable () -> Void = {
            if let mouseToken = extracted.globalMouseMonitorToken { NSEvent.removeMonitor(mouseToken) }
            extracted.workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
            extracted.appCenterTokens.forEach { NotificationCenter.default.removeObserver($0) }
            if let observer = extracted.axObserver {
                if let appHandle = extracted.axObservedAppHandle {
                    extracted.axRegisteredNames.forEach { _ = AXObserverRemoveNotification(observer, appHandle.element, $0 as CFString) }
                }
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            }
            if let ptr = extracted.axCallbackBoxPtr {
                _ = Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeRetainedValue()
            }
        }
        if Thread.isMainThread { mainCleanup() } else { DispatchQueue.main.async(execute: mainCleanup) }
    }

    public func start() {
        let alreadyStarted = cleanupState.withLock { s -> Bool in
            if s.isStarted { return true }
            s.isStarted = true
            return false
        }
        guard !alreadyStarted else { return }
        LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
        LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
        var fenceObsToken: UUID?, mouseToken: Any?
        if Self.isCursorFenceEnabled(environment: environmentProvider()) {
            cursorFenceState.withLock { $0 = CursorFenceRuntimeState(isMonitoring: true) }
            let fenceBox = cursorFenceState
            fenceObsToken = manager.addCursorFenceObserver { geom in
                fenceBox.withLock { if $0.isMonitoring { $0.geometry = geom; if geom == nil { $0.lastWarpUptimeNs = nil } } }
            }
            mouseToken = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]) { [weak self] _ in _ = self?.evaluateCursorFence() }
        }
        let ws = NSWorkspace.shared.notificationCenter
        var wsTokens: [NSObjectProtocol] = []
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            wsTokens.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == AXClient.geminiBundleIdentifier else { return }
                let pid = app?.processIdentifier
                MainActor.assumeIsolated {
                    guard let mon = self else { return }
                    if name == NSWorkspace.didTerminateApplicationNotification { mon.teardownAXObserver() }
                    else if name == NSWorkspace.didDeactivateApplicationNotification {
                        mon.cancelDeferredRecheck()
                        let mgr = mon.manager
                        Task { await mgr.noteGeminiDeactivated() }
                    } else {
                        if let pid, pid > 0 { mon.attachAXObserverIfNeeded(pid: pid) }
                        if name == NSWorkspace.didActivateApplicationNotification || (name == NSWorkspace.didUnhideApplicationNotification && mon.windowPositioner.isGeminiFrontmost()) {
                            mon.evaluateGeminiActivation()
                        }
                    }
                }
            })
        }
        for (name, reason) in [(NSWorkspace.didWakeNotification, "system_wake"), (NSWorkspace.screensDidWakeNotification, "screens_wake"), (NSWorkspace.sessionDidBecomeActiveNotification, "session_active")] {
            wsTokens.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.scheduleTopologyReconcile(reason: reason) } })
        }
        let appToken = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
                LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
                self?.manager.refreshCursorFenceGeometry()
                self?.scheduleTopologyReconcile(reason: "screen_parameters_changed")
            }
        }
        cleanupState.withLockUnchecked {
            ($0.workspaceTokens, $0.appCenterTokens, $0.globalMouseMonitorToken, $0.fenceObserverToken) = (wsTokens, [appToken], mouseToken, fenceObsToken)
        }
        if let running = axClient.runningApp() { attachAXObserverIfNeeded(pid: running.processIdentifier) }
    }

    public func stop() {
        cursorFenceState.withLock { $0 = CursorFenceRuntimeState() }
        let extracted = cleanupState.withLockUnchecked { s -> CleanupState? in
            guard s.isStarted else { return nil }
            var detached = CleanupState()
            (detached.deferredRecheckTask, detached.frameDebounceTask, detached.topologyDebounceTask) = (s.deferredRecheckTask, s.frameDebounceTask, s.topologyDebounceTask)
            (detached.workspaceTokens, detached.appCenterTokens) = (s.workspaceTokens, s.appCenterTokens)
            (detached.globalMouseMonitorToken, detached.fenceObserverToken) = (s.globalMouseMonitorToken, s.fenceObserverToken)
            s.isStarted = false
            (s.deferredRecheckTask, s.frameDebounceTask, s.topologyDebounceTask) = (nil, nil, nil)
            (s.workspaceTokens, s.appCenterTokens) = ([], [])
            (s.globalMouseMonitorToken, s.fenceObserverToken) = (nil, nil)
            return detached
        }
        guard let extracted else { return }
        if let fenceObsID = extracted.fenceObserverToken { manager.removeCursorFenceObserver(fenceObsID) }
        if let mouseToken = extracted.globalMouseMonitorToken { NSEvent.removeMonitor(mouseToken) }
        [extracted.deferredRecheckTask, extracted.frameDebounceTask, extracted.topologyDebounceTask].forEach { $0?.cancel() }
        extracted.workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        extracted.appCenterTokens.forEach { NotificationCenter.default.removeObserver($0) }
        teardownAXObserver()
    }

    @discardableResult
    nonisolated internal func evaluateCursorFence() -> StagePoint? {
        guard let geom = cursorFenceState.withLock({ $0.isMonitoring ? $0.geometry : nil }),
              let cursor = cursorLocationProvider(),
              let clamped = StageTopologyPlanner.clampCursorOutOfVirtualStage(cursor: cursor, stageFrame: geom.stageFrame, mainFrame: geom.mainFrame, otherPhysicalFrames: geom.otherPhysicalFrames) else { return nil }
        let nowNs = uptimeNanosecondsProvider()
        let shouldWarp = cursorFenceState.withLock { s -> Bool in
            if let lastNs = s.lastWarpUptimeNs, cursorFenceDebounceNanoseconds > 0, nowNs >= lastNs, nowNs - lastNs < cursorFenceDebounceNanoseconds { return false }
            s.lastWarpUptimeNs = nowNs
            return true
        }
        guard shouldWarp else { return nil }
        cursorWarpHandler(clamped)
        return clamped
    }

    nonisolated internal var cachedCursorFenceGeometryForTesting: CursorFenceGeometry? {
        cursorFenceState.withLock { $0.isMonitoring ? $0.geometry : nil }
    }

    private func cancelDeferredRecheck() {
        cleanupState.withLock { s -> Task<Void, Never>? in
            defer { s.deferredRecheckTask = nil }
            return s.deferredRecheckTask
        }?.cancel()
    }

    private func cancelFrameDebounce() {
        cleanupState.withLock { s -> Task<Void, Never>? in
            defer { s.frameDebounceTask = nil }
            return s.frameDebounceTask
        }?.cancel()
    }

    internal func evaluateGeminiActivation(secondsSinceLastLeftClickOverride: Double? = nil, cursorLocationOverride: StagePoint? = nil) {
        let clickAge = secondsSinceLastLeftClickOverride ?? min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown), CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp))
        let cursor = cursorLocationOverride ?? CGEvent(source: nil).map { StagePoint($0.location) }
        let displays = displayController.onlineDisplays(), mainFrame = (displays.first(where: \.isMain) ?? displays.first)?.frame
        let overSystem = (cursorLocationOverride != nil) ? true : (cursor.map(Self.isCursorOverDockOrNotificationWindow) ?? false)
        cancelDeferredRecheck()
        switch StageActivationClassifier.classify(gateState: automationGate.probeState(), secondsSinceLastLeftClick: clickAge, cursorLocation: cursor, mainFrame: mainFrame, mainVisibleFrame: windowPositioner.visibleMainDisplayFrame() ?? mainFrame, isCursorOverSystemSummonSurface: overSystem) {
        case .summonImmediately(let source, let recordSummon):
            if recordSummon { automationGate.recordHumanSummon() }
            let mgr = manager
            Task.detached(priority: .userInitiated) { _ = await mgr.summonToMainDisplay(source: source) }
        case .ignoreAndScheduleRecheck(let delayMs):
            var ladder = deferredRecheckScheduleMilliseconds.isEmpty ? [max(1, delayMs)] : deferredRecheckScheduleMilliseconds
            if deferredRecheckScheduleMilliseconds == StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds { ladder[0] = max(1, delayMs) }
            let (mgr, gate, positioner) = (manager, automationGate, windowPositioner)
            let task = Task.detached(priority: .userInitiated) {
                for stepMs in ladder {
                    try? await Task.sleep(nanoseconds: UInt64(max(1, stepMs)) * 1_000_000)
                    guard !Task.isCancelled, positioner.isGeminiFrontmost() else { return }
                    if gate.probeState() == .idle {
                        let snap = await mgr.statusSnapshot()
                        guard !Task.isCancelled else { return }
                        let liveGate = gate.probeState()
                        if StageActivationClassifier.shouldSummonOnDeferredRecheck(
                            gateState: liveGate,
                            isGeminiFrontmost: positioner.isGeminiFrontmost(),
                            isGeminiParkedOnStage: snap.isGeminiParked
                        ) {
                            _ = await mgr.summonToMainDisplay(source: "deferred_cmd_tab")
                            return
                        }
                        if liveGate == .idle { return }
                    }
                }
            }
            cleanupState.withLock { $0.deferredRecheckTask = task }
        }
    }

    private static func isCursorOverDockOrNotificationWindow(at point: StagePoint) -> Bool {
        let infoList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        for entry in infoList {
            guard ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0) > 0.01,
                  let frame = FocusGuard.extractWindowFrame(from: entry[kCGWindowBounds as String]),
                  frame.width > 10, frame.height > 10, StageRect(frame).contains(point) else { continue }
            if let owner = (entry[kCGWindowOwnerName as String] as? String)?.lowercased(), ["dock", "notification center", "notificationcenter"].contains(owner) { return true }
            if ((entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) == 0 { return false }
        }
        return false
    }

    internal func handleAXNotification(_ notification: String) {
        if notification == kAXWindowDeminiaturizedNotification {
            let (mgr, gate) = (manager, automationGate)
            Task.detached(priority: .userInitiated) { if gate.probeState() == .idle { _ = await mgr.summonToMainDisplay(source: "window_deminiaturized") } }
        } else if notification == kAXWindowCreatedNotification || notification == kAXMainWindowChangedNotification {
            let (mgr, gate, positioner) = (manager, automationGate, windowPositioner)
            Task.detached(priority: .userInitiated) { [weak self] in
                var landedOnStage = false
                if gate.probeState() == .idle, positioner.isGeminiFrontmost() {
                    let snap = await mgr.statusSnapshot()
                    if gate.probeState() == .idle, positioner.isGeminiFrontmost() {
                        landedOnStage = snap.isGeminiParked || (snap.stageDisplay?.frame != nil && (snap.geminiWindowFrame ?? positioner.readGeminiWindowFrame()).map { snap.stageDisplay!.frame.contains($0.center) } == true)
                    }
                }
                if landedOnStage {
                    await MainActor.run { self?.cancelFrameDebounce() }
                    _ = await mgr.summonToMainDisplay(source: "window_created_on_stage")
                } else { await MainActor.run { self?.scheduleDebouncedFrameRecord() } }
            }
        } else if Self.watchedAXNotifications.contains(notification) {
            scheduleDebouncedFrameRecord()
        }
    }

    private func scheduleDebouncedFrameRecord() {
        cancelFrameDebounce()
        let (mgr, gate, positioner) = (manager, automationGate, windowPositioner)
        let task = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !Task.isCancelled, gate.probeState() == .idle, let frame = positioner.readGeminiWindowFrame() { _ = await mgr.recordMainScreenWindowFrameIfValid(frame) }
        }
        cleanupState.withLock { $0.frameDebounceTask = task }
    }
    private func scheduleTopologyReconcile(reason: String) {
        cleanupState.withLock { s -> Task<Void, Never>? in
            defer { s.topologyDebounceTask = nil }
            return s.topologyDebounceTask
        }?.cancel()
        let mgr = manager
        let task = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !Task.isCancelled { _ = await mgr.reconcileTopologyAfterSystemEvent(reason: reason) }
        }
        cleanupState.withLock { $0.topologyDebounceTask = task }
    }

    internal var hasAttachedAXObserverForTesting: Bool {
        cleanupState.withLock { $0.axObserver != nil }
    }

    private func attachAXObserverIfNeeded(pid: pid_t) {
        let alreadyAttached = cleanupState.withLock { $0.axObservedPID == pid && $0.axObserver != nil }
        guard pid > 0, axClient.isAXTrusted(), !alreadyAttached else { return }
        teardownAXObserver()
        var created: AXObserver?
        let err = AXObserverCreate(pid, { _, _, notification, refcon in
            guard let refcon else { return }
            let name = notification as String, box = Unmanaged<WeakCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            if Thread.isMainThread { MainActor.assumeIsolated { box.monitor?.handleAXNotification(name) } } else { Task { @MainActor in box.monitor?.handleAXNotification(name) } }
        }, &created)
        guard err == .success, let observer = created else { return }
        let rawPtr = Unmanaged.passRetained(WeakCallbackBox(self)).toOpaque(), appEl = AXUIElementCreateApplication(pid)
        let registered = Self.watchedAXNotifications.filter { [AXError.success, .notificationAlreadyRegistered].contains(AXObserverAddNotification(observer, appEl, $0 as CFString, rawPtr)) }
        guard !registered.isEmpty else {
            Unmanaged<WeakCallbackBox>.fromOpaque(rawPtr).takeRetainedValue().monitor = nil
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        cleanupState.withLockUnchecked {
            ($0.axObserver, $0.axObservedPID, $0.axObservedAppHandle, $0.axRegisteredNames, $0.axCallbackBoxPtr) = (observer, pid, AXElementHandle(appEl), registered, rawPtr)
        }
    }

    private func teardownAXObserver() {
        let old = cleanupState.withLockUnchecked { s -> CleanupState in
            var detached = CleanupState()
            (detached.axObserver, detached.axObservedAppHandle, detached.axRegisteredNames, detached.axCallbackBoxPtr) = (s.axObserver, s.axObservedAppHandle, s.axRegisteredNames, s.axCallbackBoxPtr)
            (s.axObserver, s.axObservedPID, s.axObservedAppHandle, s.axCallbackBoxPtr, s.axRegisteredNames) = (nil, nil, nil, nil, [])
            return detached
        }
        if let observer = old.axObserver {
            if let appHandle = old.axObservedAppHandle { old.axRegisteredNames.forEach { _ = AXObserverRemoveNotification(observer, appHandle.element, $0 as CFString) } }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        if let ptr = old.axCallbackBoxPtr { Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeRetainedValue().monitor = nil }
    }
}
