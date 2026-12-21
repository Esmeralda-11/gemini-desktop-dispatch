@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

// MARK: - Dedicated-Thread Session CGEventTap Zero-Stickiness Cursor Air-Wall

/// Stack-only, zero-ARC snapshot consumed by `CursorWallController` on its `.userInteractive` `CGEventTap` thread.
public struct CursorWallFastSnapshot: Sendable, Equatable {
    private static let zeroRect = StageRect(x: 0, y: 0, width: 0, height: 0)

    public var isEnabled: Bool = false
    public var allowHardwareWarp: Bool = true
    public var stageMinX: Double = 0
    public var stageMinY: Double = 0
    public var stageMaxX: Double = 0
    public var stageMaxY: Double = 0
    public var attachedEdge: StageAttachedEdge = .right
    public var hostMinX: Double = 0
    public var hostMinY: Double = 0
    public var hostMaxX: Double = 0
    public var hostMaxY: Double = 0
    public var mainFrame: StageRect = CursorWallFastSnapshot.zeroRect
    public var otherPhysical0: StageRect = CursorWallFastSnapshot.zeroRect
    public var otherPhysical1: StageRect = CursorWallFastSnapshot.zeroRect
    public var otherPhysical2: StageRect = CursorWallFastSnapshot.zeroRect
    public var otherPhysical3: StageRect = CursorWallFastSnapshot.zeroRect
    public var otherPhysicalCount: Int = 0
    public var passthroughHotkey: StagePassthroughHotkey = .ctrlOpt
    public var automationMagic: Int64 = StageDisplayConstants.gddAutomationEventMagic

    public init() {}

    public init(
        geometry: CursorFenceGeometry?,
        cursorWallEnabled: Bool,
        passthroughHotkey: StagePassthroughHotkey,
        automationMagic: Int64 = StageDisplayConstants.gddAutomationEventMagic
    ) {
        self.passthroughHotkey = passthroughHotkey
        self.automationMagic = automationMagic
        guard cursorWallEnabled,
            let g = geometry,
            g.stageFrame.isValidPositive,
            g.mainFrame.isValidPositive
        else {
            self.isEnabled = false
            self.allowHardwareWarp = false
            return
        }
        self.isEnabled = true
        self.allowHardwareWarp = g.allowHardwareWarp
        self.stageMinX = g.stageFrame.minX
        self.stageMinY = g.stageFrame.minY
        self.stageMaxX = g.stageFrame.maxX
        self.stageMaxY = g.stageFrame.maxY
        self.mainFrame = g.mainFrame
        let others = g.otherPhysicalFrames.filter(\.isValidPositive)
        self.otherPhysicalCount = min(4, others.count)
        if others.count > 0 { self.otherPhysical0 = others[0] }
        if others.count > 1 { self.otherPhysical1 = others[1] }
        if others.count > 2 { self.otherPhysical2 = others[2] }
        if others.count > 3 { self.otherPhysical3 = others[3] }

        let allPhys = [g.mainFrame] + others
        let edgeAndHost: (edge: StageAttachedEdge, host: StageRect) = {
            if let e = g.attachedEdge, let hf = g.hostFrame, hf.width > 0, hf.height > 0 {
                return (e, hf)
            }
            if let inferred = StageTopologyPlanner.inferAttachedEdge(
                stageFrame: g.stageFrame, hostFrames: allPhys)
            {
                return (g.attachedEdge ?? inferred.edge, g.hostFrame ?? inferred.hostFrame)
            }
            return (g.attachedEdge ?? .diagonalCorner, g.hostFrame ?? g.mainFrame)
        }()
        self.attachedEdge = edgeAndHost.edge
        self.hostMinX = edgeAndHost.host.minX
        self.hostMinY = edgeAndHost.host.minY
        self.hostMaxX = edgeAndHost.host.maxX
        self.hostMaxY = edgeAndHost.host.maxY
    }

    @inline(__always)
    public func evaluatePoint(x: Double, y: Double, flagsRaw: UInt64, userData: Int64) -> StagePoint? {
        guard isEnabled, x.isFinite, y.isFinite else { return nil }
        if x < stageMinX || x >= stageMaxX || y < stageMinY || y >= stageMaxY {
            return nil
        }
        if userData == automationMagic { return nil }
        let flags = CGEventFlags(rawValue: flagsRaw)
        switch passthroughHotkey {
        case .ctrlOpt:
            if flags.contains([.maskControl, .maskAlternate]) { return nil }
        case .opt:
            if flags.contains(.maskAlternate) { return nil }
        case .none:
            break
        }
        let pt = StagePoint(x: x, y: y)
        if mainFrame.contains(pt) { return nil }
        if otherPhysicalCount > 0 && otherPhysical0.contains(pt) { return nil }
        if otherPhysicalCount > 1 && otherPhysical1.contains(pt) { return nil }
        if otherPhysicalCount > 2 && otherPhysical2.contains(pt) { return nil }
        if otherPhysicalCount > 3 && otherPhysical3.contains(pt) { return nil }

        switch attachedEdge {
        case .right:
            return StagePoint(
                x: max(hostMinX, hostMaxX - 1.0),
                y: min(max(y, hostMinY), max(hostMinY, hostMaxY - 1.0)))
        case .left:
            return StagePoint(
                x: hostMinX,
                y: min(max(y, hostMinY), max(hostMinY, hostMaxY - 1.0)))
        case .top:
            return StagePoint(
                x: min(max(x, hostMinX), max(hostMinX, hostMaxX - 1.0)),
                y: hostMinY)
        case .diagonalCorner:
            var bestPt = StagePoint(
                x: min(max(x, mainFrame.minX), max(mainFrame.minX, mainFrame.maxX - 1.0)),
                y: min(max(y, mainFrame.minY), max(mainFrame.minY, mainFrame.maxY - 1.0)))
            var bestDist = (x - bestPt.x) * (x - bestPt.x) + (y - bestPt.y) * (y - bestPt.y)
            @inline(__always) func consider(_ f: StageRect) {
                let c = StagePoint(
                    x: min(max(x, f.minX), max(f.minX, f.maxX - 1.0)),
                    y: min(max(y, f.minY), max(f.minY, f.maxY - 1.0)))
                let d = (x - c.x) * (x - c.x) + (y - c.y) * (y - c.y)
                if d < bestDist {
                    bestDist = d
                    bestPt = c
                }
            }
            if otherPhysicalCount > 0 { consider(otherPhysical0) }
            if otherPhysicalCount > 1 { consider(otherPhysical1) }
            if otherPhysicalCount > 2 { consider(otherPhysical2) }
            if otherPhysicalCount > 3 { consider(otherPhysical3) }
            return bestPt
        }
    }
}

public struct CursorWallDiagnosticState: Sendable, Equatable {
    public var backend: CursorWallBackend
    public var isActive: Bool
    public var isTripped: Bool

    public init(
        backend: CursorWallBackend = .disabled, isActive: Bool = false, isTripped: Bool = false
    ) {
        self.backend = backend
        self.isActive = isActive
        self.isTripped = isTripped
    }
}

public final class CursorWallController: Sendable {
    public static let subscribedEventMask: CGEventMask =
        (1 << CGEventType.mouseMoved.rawValue)
        | (1 << CGEventType.leftMouseDragged.rawValue)
        | (1 << CGEventType.rightMouseDragged.rawValue)
        | (1 << CGEventType.otherMouseDragged.rawValue)
        | (1 << CGEventType.leftMouseDown.rawValue)
        | (1 << CGEventType.leftMouseUp.rawValue)
        | (1 << CGEventType.rightMouseDown.rawValue)
        | (1 << CGEventType.rightMouseUp.rawValue)
        | (1 << CGEventType.otherMouseDown.rawValue)
        | (1 << CGEventType.otherMouseUp.rawValue)
        | (1 << CGEventType.scrollWheel.rawValue)
    public static let circuitWindowNanoseconds: UInt64 = 10_000_000_000
    public static let maxTimeoutsInWindow: Int = 5
    public static let circuitCooldownNanoseconds: UInt64 = 30_000_000_000
    public static let autoRecoveryWindowNanoseconds: UInt64 = 3_600_000_000_000
    public static let maxAutoRecoveriesPerHour: Int = 3
    public static let fallbackDebounceNanoseconds: UInt64 = 12_000_000
    public static let tapWarpMinIntervalNanoseconds: UInt64 = 8_000_000
    public static let tapWarpMinDistancePoints: Double = 2.0
    public static let tapWarpForceResyncNanoseconds: UInt64 = 32_000_000

    public typealias TapCreator =
        @Sendable (CGEventTapCallBack, UnsafeMutableRawPointer?) -> CFMachPort?
    public typealias TapEnabler = @Sendable (CFMachPort?, Bool) -> Void
    public typealias DiagnosticsSink = @Sendable (CursorWallDiagnosticState) -> Void

    private enum TapEventDisposition: Sendable, Equatable {
        case passthrough
        case clampedMove(StagePoint)
        case swallow
    }

    private struct TimeoutRing: Sendable {
        var t0: UInt64 = 0
        var t1: UInt64 = 0
        var t2: UInt64 = 0
        var t3: UInt64 = 0
        var t4: UInt64 = 0
        var t5: UInt64 = 0
        var count: Int = 0
        var writeIdx: Int = 0
        var tripped: Bool = false
        var trippedAtNs: UInt64 = 0
        var r0: UInt64 = 0
        var r1: UInt64 = 0
        var r2: UInt64 = 0
        var recoveryCount: Int = 0
        var recoveryWriteIdx: Int = 0

        mutating func recordAndCheckTrip(nowNs: UInt64) -> Bool {
            if tripped { return true }
            switch writeIdx {
            case 0: t0 = nowNs
            case 1: t1 = nowNs
            case 2: t2 = nowNs
            case 3: t3 = nowNs
            case 4: t4 = nowNs
            default: t5 = nowNs
            }
            writeIdx = (writeIdx + 1) % 6
            if count < 6 { count += 1 }
            var recent = 0
            let win = CursorWallController.circuitWindowNanoseconds
            if count > 0 && nowNs >= t0 && (nowNs &- t0) <= win { recent += 1 }
            if count > 1 && nowNs >= t1 && (nowNs &- t1) <= win { recent += 1 }
            if count > 2 && nowNs >= t2 && (nowNs &- t2) <= win { recent += 1 }
            if count > 3 && nowNs >= t3 && (nowNs &- t3) <= win { recent += 1 }
            if count > 4 && nowNs >= t4 && (nowNs &- t4) <= win { recent += 1 }
            if count > 5 && nowNs >= t5 && (nowNs &- t5) <= win { recent += 1 }
            if recent > CursorWallController.maxTimeoutsInWindow {
                tripped = true
                trippedAtNs = nowNs
                return true
            }
            return false
        }

        mutating func resetExplicitly() -> Bool {
            let wasTripped = tripped
            t0 = 0
            t1 = 0
            t2 = 0
            t3 = 0
            t4 = 0
            t5 = 0
            count = 0
            writeIdx = 0
            tripped = false
            trippedAtNs = 0
            return wasTripped
        }

        mutating func tryAutoHeal(nowNs: UInt64, cooldownNs: UInt64) -> Bool {
            guard tripped, cooldownNs > 0, nowNs >= trippedAtNs, (nowNs &- trippedAtNs) >= cooldownNs
            else {
                return false
            }
            var recoveriesInLastHour = 0
            let hourWin = CursorWallController.autoRecoveryWindowNanoseconds
            if recoveryCount > 0 && nowNs >= r0 && (nowNs &- r0) <= hourWin { recoveriesInLastHour += 1 }
            if recoveryCount > 1 && nowNs >= r1 && (nowNs &- r1) <= hourWin { recoveriesInLastHour += 1 }
            if recoveryCount > 2 && nowNs >= r2 && (nowNs &- r2) <= hourWin { recoveriesInLastHour += 1 }
            guard recoveriesInLastHour < CursorWallController.maxAutoRecoveriesPerHour else {
                return false
            }
            switch recoveryWriteIdx {
            case 0: r0 = nowNs
            case 1: r1 = nowNs
            default: r2 = nowNs
            }
            recoveryWriteIdx = (recoveryWriteIdx + 1) % 3
            if recoveryCount < 3 { recoveryCount += 1 }
            _ = resetExplicitly()
            return true
        }
    }

    private final class WeakControllerBox: Sendable {
        private struct WeakRef: @unchecked Sendable { weak var value: CursorWallController? }
        private let lock: OSAllocatedUnfairLock<WeakRef>

        init(_ c: CursorWallController) {
            lock = OSAllocatedUnfairLock(initialState: WeakRef(value: c))
        }

        var controller: CursorWallController? {
            get { lock.withLock { $0.value } }
            set { lock.withLock { $0.value = newValue } }
        }
    }

    private struct RuntimeState: @unchecked Sendable {
        var started = false
        var stopRequested = false
        var upgradingToTap = false
        var sessionGeneration: UInt64 = 0
        var tapInstallGeneration: UInt64 = 0
        var backend: CursorWallBackend = .disabled
        var tapPort: CFMachPort?
        var tapSource: CFRunLoopSource?
        var tapRunLoop: CFRunLoop?
        var callbackBox: WeakControllerBox?
        var globalMouseMonitorToken: Any?
        var lastFallbackWarpNs: UInt64 = 0
        var latestRequestedSnapshot = CursorWallFastSnapshot()
    }

    private struct TapWarpThrottleState: Sendable {
        var lastWarpNs: UInt64 = 0
        var lastX: Double = .nan
        var lastY: Double = .nan
    }

    private let fastSnapshotLock = OSAllocatedUnfairLock<CursorWallFastSnapshot>(
        initialState: CursorWallFastSnapshot()
    )
    private let timeoutRingLock = OSAllocatedUnfairLock<TimeoutRing>(initialState: TimeoutRing())
    private let runtimeLock = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let tapWarpThrottleLock = OSAllocatedUnfairLock<TapWarpThrottleState>(
        initialState: TapWarpThrottleState()
    )
    private let swallowedStageDownMaskLock = OSAllocatedUnfairLock<UInt8>(initialState: 0)

    private let allowSessionEventTap: Bool
    private let tapCreator: TapCreator
    private let tapEnabler: TapEnabler
    private let cursorLocationProvider: @Sendable () -> StagePoint?
    private let modifierFlagsProvider: @Sendable () -> UInt64
    private let warpHandler: @Sendable (StagePoint) -> Void
    private let uptimeNanosecondsProvider: @Sendable () -> UInt64
    private let fallbackDebounceNs: UInt64
    private let tapWarpMinIntervalNs: UInt64
    private let tapWarpMinDistancePts: Double
    private let circuitCooldownNs: UInt64
    private let diagnosticsSink: DiagnosticsSink?

    public static func liveCreateSessionEventTap(
        callback: @escaping CGEventTapCallBack,
        userInfo: UnsafeMutableRawPointer?
    ) -> CFMachPort? {
        CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: subscribedEventMask,
            callback: callback,
            userInfo: userInfo)
    }

    public init(
        allowSessionEventTap: Bool = true,
        tapCreator: TapCreator? = nil,
        tapEnabler: @escaping TapEnabler = { port, en in
            if let port { CGEvent.tapEnable(tap: port, enable: en) }
        },
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        },
        modifierFlagsProvider: @escaping @Sendable () -> UInt64 = {
            CGEventSource.flagsState(.combinedSessionState).rawValue
        },
        warpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor.defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        },
        fallbackDebounceNanoseconds: UInt64 = CursorWallController.fallbackDebounceNanoseconds,
        tapWarpMinIntervalNanoseconds: UInt64 = CursorWallController.tapWarpMinIntervalNanoseconds,
        tapWarpMinDistancePoints: Double = CursorWallController.tapWarpMinDistancePoints,
        circuitCooldownNanoseconds: UInt64 = CursorWallController.circuitCooldownNanoseconds,
        diagnosticsSink: DiagnosticsSink? = nil
    ) {
        self.allowSessionEventTap = allowSessionEventTap
        self.tapCreator = tapCreator ?? CursorWallController.liveCreateSessionEventTap
        self.tapEnabler = tapEnabler
        self.cursorLocationProvider = cursorLocationProvider
        self.modifierFlagsProvider = modifierFlagsProvider
        self.warpHandler = warpHandler
        self.uptimeNanosecondsProvider = uptimeNanosecondsProvider
        self.fallbackDebounceNs = fallbackDebounceNanoseconds
        self.tapWarpMinIntervalNs = tapWarpMinIntervalNanoseconds
        self.tapWarpMinDistancePts = max(0, tapWarpMinDistancePoints)
        self.circuitCooldownNs = circuitCooldownNanoseconds
        self.diagnosticsSink = diagnosticsSink
    }

    deinit {
        stop()
    }

    public var diagnosticState: CursorWallDiagnosticState {
        let tripped = timeoutRingLock.withLock { $0.tripped }
        let snap = fastSnapshotLock.withLock { $0 }
        let backend = runtimeLock.withLock { $0.backend }
        if tripped {
            return CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: true)
        }
        let canEnforce =
            (backend == .cgeventtap)
            || (backend == .nseventFallback && snap.allowHardwareWarp)
        return CursorWallDiagnosticState(
            backend: backend,
            isActive: snap.isEnabled && canEnforce,
            isTripped: false)
    }

    @discardableResult
    public func attemptCooldownSelfHealIfEligible() -> Bool {
        let nowNs = uptimeNanosecondsProvider()
        let healed = timeoutRingLock.withLock {
            $0.tryAutoHeal(nowNs: nowNs, cooldownNs: circuitCooldownNs)
        }
        guard healed else { return false }
        tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
        let (port, requestedSnap) = runtimeLock.withLock { s -> (CFMachPort?, CursorWallFastSnapshot) in
            if s.tapPort != nil {
                s.backend = .cgeventtap
            } else if s.globalMouseMonitorToken != nil {
                s.backend = .nseventFallback
            }
            return (s.tapPort, s.latestRequestedSnapshot)
        }
        if let port {
            tapEnabler(port, true)
        }
        fastSnapshotLock.withLock { $0 = requestedSnap }
        publishDiagnostics()
        return true
    }

    public func updateSnapshot(_ snapshot: CursorWallFastSnapshot, resetCircuitBreaker: Bool = false) {
        runtimeLock.withLock { $0.latestRequestedSnapshot = snapshot }
        if resetCircuitBreaker {
            tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
            let wasTripped = timeoutRingLock.withLock { $0.resetExplicitly() }
            if wasTripped {
                let port = runtimeLock.withLock { s -> CFMachPort? in
                    if s.tapPort != nil {
                        s.backend = .cgeventtap
                    } else if s.globalMouseMonitorToken != nil {
                        s.backend = .nseventFallback
                    }
                    return s.tapPort
                }
                if port != nil {
                    tapEnabler(port, true)
                }
            }
        } else {
            _ = attemptCooldownSelfHealIfEligible()
        }
        let isTripped = timeoutRingLock.withLock { $0.tripped }
        var effective = snapshot
        if isTripped {
            effective.isEnabled = false
        }
        let resolved = effective
        fastSnapshotLock.withLock { $0 = resolved }
        if !resolved.isEnabled {
            swallowedStageDownMaskLock.withLock { $0 = 0 }
        }
        publishDiagnostics()
    }

    private func installSessionEventTapThread(generation gen: UInt64) -> Bool {
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0.0
        let box = WeakControllerBox(self)
        let attemptGen: UInt64 = runtimeLock.withLockUnchecked { s in
            s.callbackBox = box
            s.tapInstallGeneration &+= 1
            return s.tapInstallGeneration
        }
        let retainedPtr = Unmanaged.passRetained(box).toOpaque()
        let pointerValue = UInt(bitPattern: retainedPtr)
        let readyGate = DispatchSemaphore(value: 0)

        let thread = Thread { [tapCreator, tapEnabler, runtimeLock] in
            let rawPtr = UnsafeMutableRawPointer(bitPattern: pointerValue)!
            defer { Unmanaged<WeakControllerBox>.fromOpaque(rawPtr).release() }
            let port = tapCreator(
                { _, type, event, userInfo in
                    guard let userInfo,
                        let ctrl = Unmanaged<WeakControllerBox>.fromOpaque(userInfo)
                            .takeUnretainedValue().controller
                    else {
                        return Unmanaged.passUnretained(event)
                    }
                    return ctrl.processTapCallback(type: type, event: event)
                },
                rawPtr
            )
            guard let port,
                let loop = CFRunLoopGetCurrent(),
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            else {
                if let port { CFMachPortInvalidate(port) }
                readyGate.signal()
                return
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            let shouldRun = runtimeLock.withLockUnchecked { s -> Bool in
                if s.stopRequested || s.sessionGeneration != gen
                    || s.tapInstallGeneration != attemptGen || s.tapPort != nil
                {
                    return false
                }
                s.tapPort = port
                s.tapSource = source
                s.tapRunLoop = loop
                s.backend = .cgeventtap
                return true
            }
            readyGate.signal()
            if shouldRun {
                tapEnabler(port, true)
                CFRunLoopRun()
                tapEnabler(port, false)
            }
            CFRunLoopRemoveSource(loop, source, .commonModes)
            CFMachPortInvalidate(port)
        }
        thread.name = "com.gdd.cursor-wall"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = readyGate.wait(timeout: .now() + .milliseconds(500))

        return runtimeLock.withLock { s -> Bool in
            guard s.sessionGeneration == gen else { return false }
            if s.tapPort != nil { return true }
            if s.tapInstallGeneration == attemptGen {
                s.tapInstallGeneration &+= 1
            }
            return false
        }
    }

    public func start(installFallbackMonitorOnMainThread: Bool = true) {
        let gen: UInt64? = runtimeLock.withLock { s -> UInt64? in
            if s.started { return nil }
            s.started = true
            s.stopRequested = false
            s.upgradingToTap = false
            s.sessionGeneration &+= 1
            return s.sessionGeneration
        }
        guard let gen else { return }

        if allowSessionEventTap {
            if installSessionEventTapThread(generation: gen) {
                publishDiagnostics()
                return
            }
            let stillCurrent = runtimeLock.withLock {
                $0.started && !$0.stopRequested && $0.sessionGeneration == gen
            }
            guard stillCurrent else { return }
        }

        if installFallbackMonitorOnMainThread {
            let installBlock: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let tok = NSEvent.addGlobalMonitorForEvents(matching: [
                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                ]) { [weak self] _ in
                    _ = self?.evaluateFallbackMonitorTick()
                }
                self.runtimeLock.withLockUnchecked {
                    if $0.started && !$0.stopRequested && $0.sessionGeneration == gen && $0.tapPort == nil {
                        $0.globalMouseMonitorToken = tok
                        $0.backend = .nseventFallback
                    } else if let tok {
                        NSEvent.removeMonitor(tok)
                    }
                }
                self.publishDiagnostics()
            }
            if Thread.isMainThread {
                installBlock()
            } else {
                DispatchQueue.main.async(execute: installBlock)
            }
        } else {
            runtimeLock.withLockUnchecked {
                if $0.sessionGeneration == gen && $0.tapPort == nil {
                    $0.backend = .disabled
                }
            }
            publishDiagnostics()
        }
    }

    @discardableResult
    public func tryUpgradeToEventTapIfNeeded() -> Bool {
        _ = attemptCooldownSelfHealIfEligible()
        guard allowSessionEventTap, !timeoutRingLock.withLock({ $0.tripped }) else { return false }
        let gen: UInt64? = runtimeLock.withLock { s -> UInt64? in
            guard s.started, !s.stopRequested, !s.upgradingToTap,
                s.backend == .nseventFallback, s.tapPort == nil
            else {
                return nil
            }
            s.upgradingToTap = true
            s.sessionGeneration &+= 1
            return s.sessionGeneration
        }
        guard let gen else { return false }
        let upgraded = installSessionEventTapThread(generation: gen)
        let oldMonitorToken: Any? = runtimeLock.withLockUnchecked { s -> Any? in
            s.upgradingToTap = false
            guard upgraded, s.sessionGeneration == gen, s.tapPort != nil else { return nil }
            let old = s.globalMouseMonitorToken
            s.globalMouseMonitorToken = nil
            return old
        }
        guard upgraded else { return false }
        if let oldMonitorToken {
            let box = MonitorTokenBox(oldMonitorToken)
            if Thread.isMainThread {
                NSEvent.removeMonitor(box.token)
            } else {
                DispatchQueue.main.async { NSEvent.removeMonitor(box.token) }
            }
        }
        tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
        publishDiagnostics()
        return true
    }

    public func stop() {
        var old = RuntimeState()
        var hadStarted = false
        runtimeLock.withLockUnchecked { s in
            guard s.started else { return }
            hadStarted = true
            old = s
            let nextGen = s.sessionGeneration &+ 1
            s = RuntimeState()
            s.sessionGeneration = nextGen
            s.stopRequested = true
        }
        guard hadStarted else { return }
        tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
        swallowedStageDownMaskLock.withLock { $0 = 0 }
        old.callbackBox?.controller = nil
        if let port = old.tapPort {
            tapEnabler(port, false)
            CFMachPortInvalidate(port)
        }
        if let loop = old.tapRunLoop {
            if let src = old.tapSource {
                CFRunLoopRemoveSource(loop, src, .commonModes)
            }
            CFRunLoopStop(loop)
            CFRunLoopWakeUp(loop)
        }
        if let token = old.globalMouseMonitorToken {
            let box = MonitorTokenBox(token)
            if Thread.isMainThread {
                NSEvent.removeMonitor(box.token)
            } else {
                DispatchQueue.main.async { NSEvent.removeMonitor(box.token) }
            }
        }
        publishDiagnostics()
    }

    private struct MonitorTokenBox: @unchecked Sendable {
        let token: Any
        init(_ token: Any) { self.token = token }
    }

    @inline(__always)
    private static func buttonBit(for type: CGEventType) -> UInt8 {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged:
            return 1 << 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged:
            return 1 << 1
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            return 1 << 2
        default:
            return 0
        }
    }

    @inline(__always)
    private static func isMouseDown(_ type: CGEventType) -> Bool {
        type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
    }

    @inline(__always)
    private static func isMouseUp(_ type: CGEventType) -> Bool {
        type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp
    }

    @inline(__always)
    private static func isMouseDragged(_ type: CGEventType) -> Bool {
        type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged
    }

    @inline(__always)
    internal func processTapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch evaluateTapDisposition(type: type, event: event) {
        case .swallow:
            return nil
        case .passthrough, .clampedMove:
            return Unmanaged.passUnretained(event)
        }
    }

    @discardableResult
    internal func handleSimulatedEvent(type: CGEventType, event: CGEvent) -> StagePoint? {
        if case .clampedMove(let clamped) = evaluateTapDisposition(type: type, event: event) {
            return clamped
        }
        return nil
    }

    @inline(__always)
    private func evaluateTapDisposition(type: CGEventType, event: CGEvent) -> TapEventDisposition {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let port = runtimeLock.withLockUnchecked { $0.tapPort }
            if type == .tapDisabledByTimeout {
                let nowNs = uptimeNanosecondsProvider()
                let trippedNow = timeoutRingLock.withLock { $0.recordAndCheckTrip(nowNs: nowNs) }
                if trippedNow {
                    fastSnapshotLock.withLock { $0.isEnabled = false }
                    swallowedStageDownMaskLock.withLock { $0 = 0 }
                    runtimeLock.withLockUnchecked { $0.backend = .disabled }
                    tapEnabler(port, false)
                    publishDiagnosticsAsync()
                    return .passthrough
                }
            } else if timeoutRingLock.withLock({ $0.tripped }) {
                return .passthrough
            }
            tapEnabler(port, true)
            return .passthrough
        }

        let snap = fastSnapshotLock.withLock { $0 }
        guard snap.isEnabled else { return .passthrough }

        let loc = event.location
        let flagsRaw = event.flags.rawValue
        let userData = event.getIntegerValueField(.eventSourceUserData)

        if type == .scrollWheel {
            guard !snap.allowHardwareWarp else { return .passthrough }
            let blocked =
                snap.evaluatePoint(
                    x: Double(loc.x), y: Double(loc.y), flagsRaw: flagsRaw, userData: userData) != nil
            return blocked ? .swallow : .passthrough
        }

        if Self.isMouseDown(type) {
            let bit = Self.buttonBit(for: type)
            guard !snap.allowHardwareWarp else {
                swallowedStageDownMaskLock.withLock { $0 &= ~bit }
                return .passthrough
            }
            let blocked =
                snap.evaluatePoint(
                    x: Double(loc.x), y: Double(loc.y), flagsRaw: flagsRaw, userData: userData) != nil
            if blocked {
                swallowedStageDownMaskLock.withLock { $0 |= bit }
                return .swallow
            }
            swallowedStageDownMaskLock.withLock { $0 &= ~bit }
            return .passthrough
        }

        if Self.isMouseUp(type) {
            let bit = Self.buttonBit(for: type)
            let wasSwallowed = swallowedStageDownMaskLock.withLock { mask -> Bool in
                let hit = (mask & bit) != 0
                mask &= ~bit
                return hit
            }
            if wasSwallowed {
                return .swallow
            }
            guard !snap.allowHardwareWarp,
                let clamped = snap.evaluatePoint(
                    x: Double(loc.x), y: Double(loc.y), flagsRaw: flagsRaw, userData: userData)
            else {
                return .passthrough
            }
            event.location = clamped.cgPoint
            return .clampedMove(clamped)
        }

        if Self.isMouseDragged(type) && !snap.allowHardwareWarp {
            let bit = Self.buttonBit(for: type)
            if (swallowedStageDownMaskLock.withLock { $0 } & bit) != 0 {
                return .swallow
            }
        }

        guard
            let clamped = snap.evaluatePoint(
                x: Double(loc.x),
                y: Double(loc.y),
                flagsRaw: flagsRaw,
                userData: userData)
        else {
            return .passthrough
        }
        event.location = clamped.cgPoint
        if snap.allowHardwareWarp && shouldPerformTapWarp(to: clamped) {
            warpHandler(clamped)
        }
        return .clampedMove(clamped)
    }

    @inline(__always)
    private func shouldPerformTapWarp(to clamped: StagePoint) -> Bool {
        let minInterval = tapWarpMinIntervalNs
        let minDistSq = tapWarpMinDistancePts * tapWarpMinDistancePts
        if minInterval == 0 && minDistSq <= 0 { return true }
        let nowNs = uptimeNanosecondsProvider()
        return tapWarpThrottleLock.withLock { st -> Bool in
            let hasPrev = st.lastWarpNs != 0 && !st.lastX.isNaN && !st.lastY.isNaN
            if !hasPrev {
                st.lastWarpNs = nowNs
                st.lastX = clamped.x
                st.lastY = clamped.y
                return true
            }
            let elapsed = nowNs >= st.lastWarpNs ? (nowNs &- st.lastWarpNs) : minInterval
            if minInterval > 0 && elapsed < minInterval {
                return false
            }
            if minDistSq > 0 {
                let dx = clamped.x - st.lastX
                let dy = clamped.y - st.lastY
                let distSq = dx * dx + dy * dy
                let stale = elapsed >= Self.tapWarpForceResyncNanoseconds
                if distSq < minDistSq && !stale {
                    return false
                }
            }
            st.lastWarpNs = nowNs
            st.lastX = clamped.x
            st.lastY = clamped.y
            return true
        }
    }

    @discardableResult
    internal func evaluateFallbackMonitorTick(flagsRaw: UInt64? = nil) -> StagePoint? {
        let snap = fastSnapshotLock.withLock { $0 }
        guard snap.isEnabled, snap.allowHardwareWarp, let cursor = cursorLocationProvider() else {
            return nil
        }
        let nowNs = uptimeNanosecondsProvider()
        let allowed = runtimeLock.withLockUnchecked { s -> Bool in
            if fallbackDebounceNs > 0 && s.lastFallbackWarpNs != 0
                && nowNs >= s.lastFallbackWarpNs && (nowNs &- s.lastFallbackWarpNs) < fallbackDebounceNs
            {
                return false
            }
            s.lastFallbackWarpNs = nowNs
            return true
        }
        let resolvedFlags = flagsRaw ?? modifierFlagsProvider()
        guard allowed,
            let clamped = snap.evaluatePoint(
                x: cursor.x, y: cursor.y, flagsRaw: resolvedFlags, userData: 0)
        else {
            return nil
        }
        warpHandler(clamped)
        return clamped
    }

    private func publishDiagnostics() {
        diagnosticsSink?(diagnosticState)
    }

    private func publishDiagnosticsAsync() {
        guard let sink = diagnosticsSink else { return }
        let snap = diagnosticState
        DispatchQueue.global(qos: .utility).async { sink(snap) }
    }
}
