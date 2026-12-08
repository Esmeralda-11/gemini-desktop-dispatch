@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation
import GDDCore

/// Pure decision returned by `StageActivationClassifier.classify(...)`.
public enum StageActivationDecision: Sendable, Equatable {
    case summonImmediately(source: String, recordHumanSummon: Bool)
    case ignoreAndScheduleRecheck(afterMilliseconds: Int)
}

/// 100% deterministic four-way activation arbiter distinguishing human Dock/Cmd+Tab/notification
/// summons from background GDD Accessibility automation focus bounces.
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
           let clickAge = secondsSinceLastLeftClick,
           clickAge.isFinite, clickAge >= 0.0, clickAge < clickRecencyThresholdSeconds,
           let cursor = cursorLocation, let mainFrame, let mainVisibleFrame,
           StageTopologyPlanner.isPointInSummonHotzone(cursor, mainFrame: mainFrame, mainVisibleFrame: mainVisibleFrame) {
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

/// Main-thread (`RunLoop.main`) zero-UI, zero-Input-Monitoring event observer driving primary-screen
/// summoning, 300ms window preference recording, and 1.2s wake/display-hotplug self-healing.
@MainActor
public final class StageEventMonitor {
    private final class WeakCallbackBox: @unchecked Sendable {
        weak var monitor: StageEventMonitor?
        init(_ monitor: StageEventMonitor) { self.monitor = monitor }
    }

    private static let watchedAXNotifications: [String] = [
        kAXWindowCreatedNotification,
        kAXMainWindowChangedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXMovedNotification,
        kAXResizedNotification,
    ]

    private let manager: VirtualStageManager
    private let automationGate: StageAutomationGate
    private let displayController: any SystemDisplayControlling
    private let windowPositioner: any GeminiWindowPositioning
    private let axClient: AXClient
    private let deferredRecheckScheduleMilliseconds: [Int]

    private var workspaceTokens: [NSObjectProtocol] = []
    private var appCenterTokens: [NSObjectProtocol] = []
    private var axObserver: AXObserver?
    private var axObservedPID: pid_t?
    private var axObservedAppHandle: AXElementHandle?
    private var axRegisteredNames: [String] = []
    private var axCallbackBoxPtr: UnsafeMutableRawPointer?
    private var deferredRecheckTask: Task<Void, Never>?
    private var frameDebounceTask: Task<Void, Never>?
    private var topologyDebounceTask: Task<Void, Never>?
    private var isStarted: Bool = false

    public init(
        manager: VirtualStageManager,
        automationGate: StageAutomationGate = StageAutomationGate(),
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        axClient: AXClient = AXClient(),
        deferredRecheckScheduleMilliseconds: [Int] = StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds
    ) {
        self.manager = manager
        self.automationGate = automationGate
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.axClient = axClient
        self.deferredRecheckScheduleMilliseconds = deferredRecheckScheduleMilliseconds
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        let ws = NSWorkspace.shared.notificationCenter

        observeApp(ws, NSWorkspace.didActivateApplicationNotification) { mon, bundle, pid in
            guard bundle == AXClient.geminiBundleIdentifier else { return }
            if let pid, pid > 0 { mon.attachAXObserverIfNeeded(pid: pid) }
            mon.evaluateGeminiActivation()
        }
        observeApp(ws, NSWorkspace.didDeactivateApplicationNotification) { mon, bundle, _ in
            guard bundle == AXClient.geminiBundleIdentifier else { return }
            mon.deferredRecheckTask?.cancel()
            mon.deferredRecheckTask = nil
            let mgr = mon.manager
            Task { await mgr.noteGeminiDeactivated() }
        }
        observeApp(ws, NSWorkspace.didUnhideApplicationNotification) { mon, bundle, pid in
            guard bundle == AXClient.geminiBundleIdentifier else { return }
            if let pid, pid > 0 { mon.attachAXObserverIfNeeded(pid: pid) }
            if mon.windowPositioner.isGeminiFrontmost() { mon.evaluateGeminiActivation() }
        }
        observeApp(ws, NSWorkspace.didLaunchApplicationNotification) { mon, bundle, pid in
            if bundle == AXClient.geminiBundleIdentifier, let pid, pid > 0 { mon.attachAXObserverIfNeeded(pid: pid) }
        }
        observeApp(ws, NSWorkspace.didTerminateApplicationNotification) { mon, bundle, _ in
            if bundle == AXClient.geminiBundleIdentifier { mon.teardownAXObserver() }
        }

        for (name, reason) in [
            (NSWorkspace.didWakeNotification, "system_wake"),
            (NSWorkspace.screensDidWakeNotification, "screens_wake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session_active"),
        ] {
            workspaceTokens.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleTopologyReconcile(reason: reason) }
            })
        }
        appCenterTokens.append(
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
                    self?.scheduleTopologyReconcile(reason: "screen_parameters_changed")
                }
            }
        )
        if let running = axClient.runningApp() {
            attachAXObserverIfNeeded(pid: running.processIdentifier)
        }
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        deferredRecheckTask?.cancel(); deferredRecheckTask = nil
        frameDebounceTask?.cancel(); frameDebounceTask = nil
        topologyDebounceTask?.cancel(); topologyDebounceTask = nil
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceTokens.removeAll()
        appCenterTokens.forEach { NotificationCenter.default.removeObserver($0) }
        appCenterTokens.removeAll()
        teardownAXObserver()
    }

    private func observeApp(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        handler: @escaping @MainActor (StageEventMonitor, String?, pid_t?) -> Void
    ) {
        workspaceTokens.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notif in
            let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier
            let pid = app?.processIdentifier
            MainActor.assumeIsolated {
                if let self { handler(self, bundle, pid) }
            }
        })
    }

    internal func evaluateGeminiActivation(
        secondsSinceLastLeftClickOverride: Double? = nil,
        cursorLocationOverride: StagePoint? = nil
    ) {
        let gateState = automationGate.probeState()
        let clickAge = secondsSinceLastLeftClickOverride ?? min(
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp)
        )
        let cursor = cursorLocationOverride ?? CGEvent(source: nil).map { StagePoint($0.location) }
        let displays = displayController.onlineDisplays()
        let mainFrame = (displays.first(where: \.isMain) ?? displays.first)?.frame
        let cursorOverSystemSurface: Bool
        if cursorLocationOverride != nil {
            cursorOverSystemSurface = true
        } else if let cursor {
            cursorOverSystemSurface = Self.isCursorOverDockOrNotificationWindow(at: cursor)
        } else {
            cursorOverSystemSurface = false
        }
        let decision = StageActivationClassifier.classify(
            gateState: gateState,
            secondsSinceLastLeftClick: clickAge,
            cursorLocation: cursor,
            mainFrame: mainFrame,
            mainVisibleFrame: windowPositioner.visibleMainDisplayFrame() ?? mainFrame,
            isCursorOverSystemSummonSurface: cursorOverSystemSurface
        )

        switch decision {
        case .summonImmediately(let source, let recordSummon):
            deferredRecheckTask?.cancel(); deferredRecheckTask = nil
            if recordSummon { automationGate.recordHumanSummon() }
            let mgr = manager
            Task.detached(priority: .userInitiated) { _ = await mgr.summonToMainDisplay(source: source) }
        case .ignoreAndScheduleRecheck(let delayMs):
            deferredRecheckTask?.cancel()
            let configured = deferredRecheckScheduleMilliseconds
            var ladder = configured.isEmpty ? [max(1, delayMs)] : configured
            if configured == StageActivationClassifier.defaultDeferredRecheckScheduleMilliseconds {
                ladder[0] = max(1, delayMs)
            }
            let (mgr, gate, positioner) = (manager, automationGate, windowPositioner)
            deferredRecheckTask = Task.detached(priority: .userInitiated) {
                for stepMs in ladder {
                    try? await Task.sleep(nanoseconds: UInt64(max(1, stepMs)) * 1_000_000)
                    guard !Task.isCancelled else { return }
                    guard positioner.isGeminiFrontmost() else { return }
                    let currentGate = gate.probeState()
                    if currentGate == .idle {
                        let snap = await mgr.statusSnapshot()
                        guard !Task.isCancelled else { return }
                        if StageActivationClassifier.shouldSummonOnDeferredRecheck(
                            gateState: .idle,
                            isGeminiFrontmost: positioner.isGeminiFrontmost(),
                            isGeminiParkedOnStage: snap.isGeminiParked
                        ) {
                            _ = await mgr.summonToMainDisplay(source: "deferred_cmd_tab")
                        }
                        return
                    }
                }
            }
        }
    }

    /// Zero-permission Quartz window-list check confirming whether `point` sits directly over a
    /// `Dock` or `NotificationCenter` window, eliminating false-positive summons when the user clicks
    /// a browser/editor toolbar or status bar inside edge zones during background GDD automation.
    private static func isCursorOverDockOrNotificationWindow(at point: StagePoint) -> Bool {
        let infoList = (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]]) ?? []
        let allowedOwners: Set<String> = ["dock", "notification center", "notificationcenter"]
        for entry in infoList {
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let frame = FocusGuard.extractWindowFrame(from: entry[kCGWindowBounds as String]),
                  frame.width > 10, frame.height > 10 else { continue }
            let rect = StageRect(frame)
            guard rect.contains(point) else { continue }
            if let owner = (entry[kCGWindowOwnerName as String] as? String)?.lowercased(),
               allowedOwners.contains(owner) {
                return true
            }
            // First opaque normal-layer window under cursor belongs to a regular app -> not Dock/Notification.
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer == 0 {
                return false
            }
        }
        return false
    }

    internal func handleAXNotification(_ notification: String) {
        if notification == kAXWindowDeminiaturizedNotification {
            let (mgr, gate) = (manager, automationGate)
            Task.detached(priority: .userInitiated) {
                guard gate.probeState() == .idle else { return }
                _ = await mgr.summonToMainDisplay(source: "window_deminiaturized")
            }
        } else if notification == kAXWindowCreatedNotification || notification == kAXMainWindowChangedNotification {
            let (mgr, gate, positioner) = (manager, automationGate, windowPositioner)
            Task.detached(priority: .userInitiated) { [weak self] in
                guard gate.probeState() == .idle, positioner.isGeminiFrontmost() else {
                    await MainActor.run { self?.scheduleDebouncedFrameRecord() }
                    return
                }
                let snap = await mgr.statusSnapshot()
                guard gate.probeState() == .idle, positioner.isGeminiFrontmost() else {
                    await MainActor.run { self?.scheduleDebouncedFrameRecord() }
                    return
                }
                let landedOnStage: Bool
                if snap.isGeminiParked {
                    landedOnStage = true
                } else if let stageFrame = snap.stageDisplay?.frame,
                          let winFrame = snap.geminiWindowFrame ?? positioner.readGeminiWindowFrame() {
                    landedOnStage = stageFrame.contains(winFrame.center)
                } else {
                    landedOnStage = false
                }
                if landedOnStage {
                    await MainActor.run {
                        self?.frameDebounceTask?.cancel()
                        self?.frameDebounceTask = nil
                    }
                    _ = await mgr.summonToMainDisplay(source: "window_created_on_stage")
                } else {
                    await MainActor.run { self?.scheduleDebouncedFrameRecord() }
                }
            }
        } else if Self.watchedAXNotifications.contains(notification) {
            scheduleDebouncedFrameRecord()
        }
    }

    private func scheduleDebouncedFrameRecord() {
        frameDebounceTask?.cancel()
        let (mgr, gate, positioner) = (manager, automationGate, windowPositioner)
        frameDebounceTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, gate.probeState() == .idle, let frame = positioner.readGeminiWindowFrame() else { return }
            _ = await mgr.recordMainScreenWindowFrameIfValid(frame)
        }
    }

    private func scheduleTopologyReconcile(reason: String) {
        topologyDebounceTask?.cancel()
        let mgr = manager
        topologyDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            _ = await mgr.reconcileTopologyAfterSystemEvent(reason: reason)
        }
    }

    private func attachAXObserverIfNeeded(pid: pid_t) {
        guard pid > 0, axClient.isAXTrusted() else { return }
        if axObservedPID == pid, axObserver != nil { return }
        teardownAXObserver()

        var created: AXObserver?
        let err = AXObserverCreate(pid, { _, _, notification, refcon in
            guard let refcon else { return }
            let name = notification as String
            let box = Unmanaged<WeakCallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            if Thread.isMainThread {
                MainActor.assumeIsolated { box.monitor?.handleAXNotification(name) }
            } else {
                Task { @MainActor in box.monitor?.handleAXNotification(name) }
            }
        }, &created)
        guard err == .success, let observer = created else { return }

        let rawPtr = Unmanaged.passRetained(WeakCallbackBox(self)).toOpaque()
        let appEl = AXUIElementCreateApplication(pid)
        var registered: [String] = []
        for notif in Self.watchedAXNotifications {
            let addErr = AXObserverAddNotification(observer, appEl, notif as CFString, rawPtr)
            if addErr == .success || addErr == .notificationAlreadyRegistered { registered.append(notif) }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        (axObserver, axObservedPID, axObservedAppHandle, axRegisteredNames, axCallbackBoxPtr) =
            (observer, pid, AXElementHandle(appEl), registered, rawPtr)
    }

    private func teardownAXObserver() {
        if let observer = axObserver {
            if let appHandle = axObservedAppHandle {
                axRegisteredNames.forEach { _ = AXObserverRemoveNotification(observer, appHandle.element, $0 as CFString) }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        if let ptr = axCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeRetainedValue().monitor = nil
        }
        (axObserver, axObservedPID, axObservedAppHandle, axCallbackBoxPtr) = (nil, nil, nil, nil)
        axRegisteredNames.removeAll()
    }
}
