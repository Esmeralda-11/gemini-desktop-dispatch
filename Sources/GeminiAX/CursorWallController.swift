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
        geometry: CursorFenceGeometry?, cursorWallEnabled: Bool, passthroughHotkey: StagePassthroughHotkey,
        automationMagic: Int64 = StageDisplayConstants.gddAutomationEventMagic
    ) {
        self.passthroughHotkey = passthroughHotkey
        self.automationMagic = automationMagic
        guard cursorWallEnabled, let g = geometry, g.stageFrame.isValidPositive, g.mainFrame.isValidPositive else {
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
        let edgeAndHost: (edge: StageAttachedEdge, host: StageRect) =
            if let e = g.attachedEdge, let hf = g.hostFrame, hf.width > 0, hf.height > 0 {
                (e, hf)
            } else if let inf = StageTopologyPlanner.inferAttachedEdge(stageFrame: g.stageFrame, hostFrames: allPhys) {
                (g.attachedEdge ?? inf.edge, g.hostFrame ?? inf.hostFrame)
            } else {
                (g.attachedEdge ?? .diagonalCorner, g.hostFrame ?? g.mainFrame)
            }
        self.attachedEdge = edgeAndHost.edge
        self.hostMinX = edgeAndHost.host.minX
        self.hostMinY = edgeAndHost.host.minY
        self.hostMaxX = edgeAndHost.host.maxX
        self.hostMaxY = edgeAndHost.host.maxY
    }

    @inline(__always)
    private static func clamp(_ x: Double, _ y: Double, to f: StageRect) -> StagePoint {
        StagePoint(
            x: min(max(x, f.minX), max(f.minX, f.maxX - 1.0)),
            y: min(max(y, f.minY), max(f.minY, f.maxY - 1.0)))
    }

    @inline(__always)
    public func evaluatePoint(x: Double, y: Double, flagsRaw: UInt64, userData: Int64) -> StagePoint? {
        guard isEnabled, x.isFinite, y.isFinite,
            x >= stageMinX, x < stageMaxX, y >= stageMinY, y < stageMaxY,
            userData != automationMagic
        else { return nil }
        let flags = CGEventFlags(rawValue: flagsRaw)
        if (passthroughHotkey == .ctrlOpt && flags.contains([.maskControl, .maskAlternate]))
            || (passthroughHotkey == .opt && flags.contains(.maskAlternate))
        { return nil }
        let pt = StagePoint(x: x, y: y)
        if mainFrame.contains(pt)
            || (otherPhysicalCount > 0 && otherPhysical0.contains(pt))
            || (otherPhysicalCount > 1 && otherPhysical1.contains(pt))
            || (otherPhysicalCount > 2 && otherPhysical2.contains(pt))
            || (otherPhysicalCount > 3 && otherPhysical3.contains(pt))
        { return nil }

        let hostY = min(max(y, hostMinY), max(hostMinY, hostMaxY - 1.0))
        switch attachedEdge {
        case .right: return StagePoint(x: max(hostMinX, hostMaxX - 1.0), y: hostY)
        case .left: return StagePoint(x: hostMinX, y: hostY)
        case .top: return StagePoint(x: min(max(x, hostMinX), max(hostMinX, hostMaxX - 1.0)), y: hostMinY)
        case .diagonalCorner:
            var bestPt = Self.clamp(x, y, to: mainFrame)
            var bestDist = (x - bestPt.x) * (x - bestPt.x) + (y - bestPt.y) * (y - bestPt.y)
            @inline(__always) func consider(_ f: StageRect) {
                let c = Self.clamp(x, y, to: f)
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

    public init(backend: CursorWallBackend = .disabled, isActive: Bool = false, isTripped: Bool = false) {
        self.backend = backend
        self.isActive = isActive
        self.isTripped = isTripped
    }
}

public final class CursorWallController: Sendable {
    public static let subscribedEventMask: CGEventMask = [
        CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel,
    ].reduce(0) { $0 | (1 << $1.rawValue) }
    public static let circuitWindowNanoseconds: UInt64 = 10_000_000_000
    public static let maxTimeoutsInWindow: Int = 5
    public static let circuitCooldownNanoseconds: UInt64 = 30_000_000_000
    public static let autoRecoveryWindowNanoseconds: UInt64 = 3_600_000_000_000
    public static let maxAutoRecoveriesPerHour: Int = 3
    public static let fallbackDebounceNanoseconds: UInt64 = 12_000_000
    public static let tapWarpMinIntervalNanoseconds: UInt64 = 8_000_000
    public static let tapWarpMinDistancePoints: Double = 2.0
    public static let tapWarpForceResyncNanoseconds: UInt64 = 32_000_000

    public typealias TapCreator = @Sendable (CGEventTapCallBack, UnsafeMutableRawPointer?) -> CFMachPort?
    public typealias TapEnabler = @Sendable (CFMachPort?, Bool) -> Void
    public typealias DiagnosticsSink = @Sendable (CursorWallDiagnosticState) -> Void

    private enum TapEventDisposition: Sendable, Equatable { case passthrough, clampedMove(StagePoint), swallow }

    private struct TimeoutRing: Sendable {
        var times: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0)
        var count: Int = 0
        var writeIdx: Int = 0
        var tripped: Bool = false
        var trippedAtNs: UInt64 = 0
        var recoveries: (UInt64, UInt64, UInt64) = (0, 0, 0)
        var recoveryCount: Int = 0
        var recoveryWriteIdx: Int = 0

        private static func withinWindow(_ t: UInt64, now: UInt64, win: UInt64) -> Int {
            (now >= t && (now &- t) <= win) ? 1 : 0
        }

        mutating func recordAndCheckTrip(nowNs: UInt64) -> Bool {
            if tripped { return true }
            withUnsafeMutableBytes(of: &times) { $0.bindMemory(to: UInt64.self)[writeIdx] = nowNs }
            writeIdx = (writeIdx + 1) % 6
            if count < 6 { count += 1 }
            let win = CursorWallController.circuitWindowNanoseconds
            let recent = withUnsafeBytes(of: times) { buf in
                let ptr = buf.bindMemory(to: UInt64.self)
                return (0..<count).reduce(0) { $0 + Self.withinWindow(ptr[$1], now: nowNs, win: win) }
            }
            if recent > CursorWallController.maxTimeoutsInWindow {
                tripped = true
                trippedAtNs = nowNs
                return true
            }
            return false
        }

        mutating func resetExplicitly() -> Bool {
            let wasTripped = tripped
            times = (0, 0, 0, 0, 0, 0)
            count = 0
            writeIdx = 0
            tripped = false
            trippedAtNs = 0
            return wasTripped
        }

        mutating func tryAutoHeal(nowNs: UInt64, cooldownNs: UInt64) -> Bool {
            guard tripped, cooldownNs > 0, nowNs >= trippedAtNs, (nowNs &- trippedAtNs) >= cooldownNs else {
                return false
            }
            let win = CursorWallController.autoRecoveryWindowNanoseconds
            let recent = withUnsafeBytes(of: recoveries) { buf in
                let ptr = buf.bindMemory(to: UInt64.self)
                return (0..<recoveryCount).reduce(0) { $0 + Self.withinWindow(ptr[$1], now: nowNs, win: win) }
            }
            guard recent < CursorWallController.maxAutoRecoveriesPerHour else { return false }
            withUnsafeMutableBytes(of: &recoveries) { $0.bindMemory(to: UInt64.self)[recoveryWriteIdx] = nowNs }
            recoveryWriteIdx = (recoveryWriteIdx + 1) % 3
            if recoveryCount < 3 { recoveryCount += 1 }
            _ = resetExplicitly()
            return true
        }
    }

    private static let tapCallbackRegistry = CallbackTokenRegistry<CursorWallController>()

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
        var tapCallbackTokenPtr: UnsafeMutableRawPointer?
        var globalMouseMonitorToken: Any?
        var lastFallbackWarpNs: UInt64 = 0
        var latestRequestedSnapshot = CursorWallFastSnapshot()
    }

    private struct TapWarpThrottleState: Sendable {
        var lastWarpNs: UInt64 = 0
        var lastX: Double = .nan
        var lastY: Double = .nan
    }

    private struct MonitorTokenBox: @unchecked Sendable { let token: Any }

    private let fastSnapshotLock = OSAllocatedUnfairLock<CursorWallFastSnapshot>(initialState: CursorWallFastSnapshot())
    private let timeoutRingLock = OSAllocatedUnfairLock<TimeoutRing>(initialState: TimeoutRing())
    private let runtimeLock = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let tapWarpThrottleLock = OSAllocatedUnfairLock<TapWarpThrottleState>(initialState: TapWarpThrottleState())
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
        callback: @escaping CGEventTapCallBack, userInfo: UnsafeMutableRawPointer?
    ) -> CFMachPort? {
        CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: subscribedEventMask, callback: callback, userInfo: userInfo)
    }

    public init(
        allowSessionEventTap: Bool = true, tapCreator: TapCreator? = nil,
        tapEnabler: @escaping TapEnabler = { if let port = $0 { CGEvent.tapEnable(tap: port, enable: $1) } },
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        },
        modifierFlagsProvider: @escaping @Sendable () -> UInt64 = {
            CGEventSource.flagsState(.combinedSessionState).rawValue
        },
        warpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor.defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.nowNs },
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

    deinit { stop() }

    public var diagnosticState: CursorWallDiagnosticState {
        if timeoutRingLock.withLock({ $0.tripped }) {
            return CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: true)
        }
        let snap = fastSnapshotLock.withLock { $0 }
        let backend = runtimeLock.withLock { $0.backend }
        let canEnforce = (backend == .cgeventtap) || (backend == .nseventFallback && snap.allowHardwareWarp)
        return CursorWallDiagnosticState(backend: backend, isActive: snap.isEnabled && canEnforce, isTripped: false)
    }

    private func restoreBackendAfterUnTrip() -> (port: CFMachPort?, requestedSnap: CursorWallFastSnapshot) {
        runtimeLock.withLock { s in
            if s.tapPort != nil { s.backend = .cgeventtap }
            else if s.globalMouseMonitorToken != nil { s.backend = .nseventFallback }
            return (s.tapPort, s.latestRequestedSnapshot)
        }
    }

    private static func removeMonitorOnMainThread(_ token: Any) {
        let box = MonitorTokenBox(token: token)
        if Thread.isMainThread { NSEvent.removeMonitor(box.token) }
        else { DispatchQueue.main.async { NSEvent.removeMonitor(box.token) } }
    }

    @discardableResult
    public func attemptCooldownSelfHealIfEligible() -> Bool {
        let nowNs = uptimeNanosecondsProvider()
        guard timeoutRingLock.withLock({ $0.tryAutoHeal(nowNs: nowNs, cooldownNs: circuitCooldownNs) }) else {
            return false
        }
        tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
        let (port, requestedSnap) = restoreBackendAfterUnTrip()
        if let port { tapEnabler(port, true) }
        fastSnapshotLock.withLock { $0 = requestedSnap }
        publishDiagnostics()
        return true
    }

    public func updateSnapshot(_ snapshot: CursorWallFastSnapshot, resetCircuitBreaker: Bool = false) {
        runtimeLock.withLock { $0.latestRequestedSnapshot = snapshot }
        if resetCircuitBreaker {
            tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
            if timeoutRingLock.withLock({ $0.resetExplicitly() }), let port = restoreBackendAfterUnTrip().port {
                tapEnabler(port, true)
            }
        } else {
            _ = attemptCooldownSelfHealIfEligible()
        }
        var effective = snapshot
        if timeoutRingLock.withLock({ $0.tripped }) { effective.isEnabled = false }
        let resolved = effective
        fastSnapshotLock.withLock { $0 = resolved }
        if !resolved.isEnabled { swallowedStageDownMaskLock.withLock { $0 = 0 } }
        publishDiagnostics()
    }

    private func installSessionEventTapThread(generation gen: UInt64) -> Bool {
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0.0
        let registeredPtr = Self.tapCallbackRegistry.register(self)
        let tokenBits = UInt(bitPattern: registeredPtr)
        let attemptGen: UInt64 = runtimeLock.withLockUnchecked { s in
            if let oldPtr = s.tapCallbackTokenPtr { Self.tapCallbackRegistry.unregister(oldPtr) }
            s.tapCallbackTokenPtr = registeredPtr
            s.tapInstallGeneration &+= 1
            return s.tapInstallGeneration
        }
        let readyGate = DispatchSemaphore(value: 0)
        let thread = Thread { [tapCreator, tapEnabler, runtimeLock] in
            guard let rawPtr = UnsafeMutableRawPointer(bitPattern: tokenBits) else {
                readyGate.signal()
                return
            }
            defer { Self.tapCallbackRegistry.unregister(rawPtr) }
            let port = tapCreator(
                { _, type, event, userInfo in
                    CursorWallController.tapCallbackRegistry.lookup(userInfo)?
                        .processTapCallback(type: type, event: event) ?? Unmanaged.passUnretained(event)
                },
                rawPtr)
            guard let port, let loop = CFRunLoopGetCurrent(),
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            else {
                if let port { CFMachPortInvalidate(port) }
                readyGate.signal()
                return
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            let shouldRun = runtimeLock.withLockUnchecked { s -> Bool in
                guard !s.stopRequested, s.sessionGeneration == gen, s.tapInstallGeneration == attemptGen,
                    s.tapPort == nil
                else { return false }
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
            if s.tapInstallGeneration == attemptGen { s.tapInstallGeneration &+= 1 }
            return false
        }
    }

    public func start(installFallbackMonitorOnMainThread: Bool = true) {
        guard let gen = runtimeLock.withLock({ s -> UInt64? in
            guard !s.started else { return nil }
            s.started = true
            s.stopRequested = false
            s.upgradingToTap = false
            s.sessionGeneration &+= 1
            return s.sessionGeneration
        }) else { return }
        if allowSessionEventTap {
            if installSessionEventTapThread(generation: gen) {
                publishDiagnostics()
                return
            }
            guard runtimeLock.withLock({ $0.started && !$0.stopRequested && $0.sessionGeneration == gen }) else {
                return
            }
        }
        if installFallbackMonitorOnMainThread {
            let installBlock: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let tok = NSEvent.addGlobalMonitorForEvents(
                    matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
                ) { [weak self] _ in _ = self?.evaluateFallbackMonitorTick() }
                self.runtimeLock.withLockUnchecked {
                    if $0.started && !$0.stopRequested && $0.sessionGeneration == gen && $0.tapPort == nil {
                        $0.globalMouseMonitorToken = tok
                        $0.backend = .nseventFallback
                    } else if let tok { NSEvent.removeMonitor(tok) }
                }
                self.publishDiagnostics()
            }
            if Thread.isMainThread { installBlock() } else { DispatchQueue.main.async(execute: installBlock) }
        } else {
            runtimeLock.withLockUnchecked {
                if $0.sessionGeneration == gen && $0.tapPort == nil { $0.backend = .disabled }
            }
            publishDiagnostics()
        }
    }

    @discardableResult
    public func tryUpgradeToEventTapIfNeeded() -> Bool {
        _ = attemptCooldownSelfHealIfEligible()
        guard allowSessionEventTap, !timeoutRingLock.withLock({ $0.tripped }) else { return false }
        guard let gen = runtimeLock.withLock({ s -> UInt64? in
            guard s.started, !s.stopRequested, !s.upgradingToTap, s.backend == .nseventFallback, s.tapPort == nil
            else { return nil }
            s.upgradingToTap = true
            s.sessionGeneration &+= 1
            return s.sessionGeneration
        }) else { return false }
        let upgraded = installSessionEventTapThread(generation: gen)
        let oldMonitorToken: Any? = runtimeLock.withLockUnchecked { s -> Any? in
            s.upgradingToTap = false
            guard upgraded, s.sessionGeneration == gen, s.tapPort != nil else { return nil }
            defer { s.globalMouseMonitorToken = nil }
            return s.globalMouseMonitorToken
        }
        guard upgraded else { return false }
        if let oldMonitorToken { Self.removeMonitorOnMainThread(oldMonitorToken) }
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
        Self.tapCallbackRegistry.unregister(old.tapCallbackTokenPtr)
        if let port = old.tapPort {
            tapEnabler(port, false)
            CFMachPortInvalidate(port)
        }
        if let loop = old.tapRunLoop {
            if let src = old.tapSource { CFRunLoopRemoveSource(loop, src, .commonModes) }
            CFRunLoopStop(loop)
            CFRunLoopWakeUp(loop)
        }
        if let token = old.globalMouseMonitorToken { Self.removeMonitorOnMainThread(token) }
        publishDiagnostics()
    }

    @inline(__always)
    private static func buttonBit(for type: CGEventType) -> UInt8 {
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: 1 << 0
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: 1 << 1
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged: 1 << 2
        default: 0
        }
    }

    @inline(__always)
    private static func isMouseDown(_ t: CGEventType) -> Bool {
        t == .leftMouseDown || t == .rightMouseDown || t == .otherMouseDown
    }
    @inline(__always)
    private static func isMouseUp(_ t: CGEventType) -> Bool {
        t == .leftMouseUp || t == .rightMouseUp || t == .otherMouseUp
    }
    @inline(__always)
    private static func isMouseDragged(_ t: CGEventType) -> Bool {
        t == .leftMouseDragged || t == .rightMouseDragged || t == .otherMouseDragged
    }

    @inline(__always)
    internal func processTapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        evaluateTapDisposition(type: type, event: event) == .swallow ? nil : Unmanaged.passUnretained(event)
    }

    @discardableResult
    internal func handleSimulatedEvent(type: CGEventType, event: CGEvent) -> StagePoint? {
        if case .clampedMove(let clamped) = evaluateTapDisposition(type: type, event: event) { return clamped }
        return nil
    }

    @inline(__always)
    private func evaluateTapDisposition(type: CGEventType, event: CGEvent) -> TapEventDisposition {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let port = runtimeLock.withLockUnchecked { $0.tapPort }
            if type == .tapDisabledByTimeout {
                let nowNs = uptimeNanosecondsProvider()
                if timeoutRingLock.withLock({ $0.recordAndCheckTrip(nowNs: nowNs) }) {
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
        let clampedPoint = snap.evaluatePoint(
            x: Double(loc.x), y: Double(loc.y), flagsRaw: event.flags.rawValue,
            userData: event.getIntegerValueField(.eventSourceUserData))
        if type == .scrollWheel { return (!snap.allowHardwareWarp && clampedPoint != nil) ? .swallow : .passthrough }
        if Self.isMouseDown(type) {
            let bit = Self.buttonBit(for: type)
            if !snap.allowHardwareWarp && clampedPoint != nil {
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
            if wasSwallowed { return .swallow }
            guard !snap.allowHardwareWarp, let clamped = clampedPoint else { return .passthrough }
            event.location = clamped.cgPoint
            return .clampedMove(clamped)
        }
        if Self.isMouseDragged(type) && !snap.allowHardwareWarp
            && (swallowedStageDownMaskLock.withLock { $0 } & Self.buttonBit(for: type)) != 0
        { return .swallow }
        guard let clamped = clampedPoint else { return .passthrough }
        event.location = clamped.cgPoint
        if snap.allowHardwareWarp && shouldPerformTapWarp(to: clamped) { warpHandler(clamped) }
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
            if hasPrev {
                let elapsed = nowNs >= st.lastWarpNs ? (nowNs &- st.lastWarpNs) : minInterval
                if minInterval > 0 && elapsed < minInterval { return false }
                if minDistSq > 0 {
                    let dx = clamped.x - st.lastX
                    let dy = clamped.y - st.lastY
                    if dx * dx + dy * dy < minDistSq && elapsed < Self.tapWarpForceResyncNanoseconds { return false }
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
        guard snap.isEnabled, snap.allowHardwareWarp, let cursor = cursorLocationProvider() else { return nil }
        let nowNs = uptimeNanosecondsProvider()
        let allowed = runtimeLock.withLockUnchecked { s -> Bool in
            if fallbackDebounceNs > 0 && s.lastFallbackWarpNs != 0 && nowNs >= s.lastFallbackWarpNs
                && (nowNs &- s.lastFallbackWarpNs) < fallbackDebounceNs
            { return false }
            s.lastFallbackWarpNs = nowNs
            return true
        }
        guard allowed,
            let clamped = snap.evaluatePoint(
                x: cursor.x, y: cursor.y, flagsRaw: flagsRaw ?? modifierFlagsProvider(), userData: 0)
        else { return nil }
        warpHandler(clamped)
        return clamped
    }

    private func publishDiagnostics() { diagnosticsSink?(diagnosticState) }
    private func publishDiagnosticsAsync() {
        guard let sink = diagnosticsSink else { return }
        let snap = diagnosticState
        DispatchQueue.global(qos: .utility).async { sink(snap) }
    }
}
