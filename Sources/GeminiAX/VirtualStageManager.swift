@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CVirtualDisplayBridge
import Foundation
import GDDCore
import os

extension NSScreen {
    fileprivate var cgDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map {
            CGDirectDisplayID($0.uint32Value)
        }
    }
}

fileprivate func fallbackVisibleMainFrame(_ b: StageRect) -> StageRect {
    StageRect(
        x: b.minX, y: b.minY + (b.height > 440.0 ? 38.0 : 0.0), width: b.width,
        height: max(1.0, b.height - (b.height > 440.0 ? 38.0 : 0.0)))
}

extension StagePoint {
    public init(_ point: CGPoint) { self.init(x: Double(point.x), y: Double(point.y)) }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

extension StageSize {
    public init(_ size: CGSize) { self.init(width: Double(size.width), height: Double(size.height)) }
    public var cgSize: CGSize { CGSize(width: width, height: height) }
}

extension StageRect {
    public init(_ rect: CGRect) {
        self.init(
            x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width),
            height: Double(rect.size.height))
    }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public struct VirtualDisplaySpec: Sendable, Equatable {
    public var name: String, width: Int, height: Int, refreshRate: Double, hiDPI: Bool, productID: UInt32,
        vendorID: UInt32, serialNumber: UInt32
    public init(
        name: String, width: Int, height: Int, refreshRate: Double = 60.0, hiDPI: Bool = false,
        productID: UInt32 = StageDisplayConstants.gddStageProductID,
        vendorID: UInt32 = StageDisplayConstants.gddVendorID,
        serialNumber: UInt32 = StageDisplayConstants.gddStageSerialNumber
    ) {
        self.name = name
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.productID = productID
        self.vendorID = vendorID
        self.serialNumber = serialNumber
    }
}

public struct VirtualDisplayAllocation: Sendable, Equatable {
    public let token: UUID, displayID: UInt32
    public init(token: UUID = UUID(), displayID: UInt32) { (self.token, self.displayID) = (token, displayID) }
}

public enum VirtualStageError: Error, LocalizedError, Sendable, Equatable {
    case virtualDisplayUnavailable(String)
    case virtualDisplayCreateFailed(String)
    case virtualDisplayReconfigureFailed(String)
    case displayConfigurationFailed(String)
    case usurpedMainDisplayRolledBack(String)
    case windowMoveVerificationFailed(String)
    case daemonAlreadyRunning(String)
    case daemonSocketBindFailed(String)
    public var errorDescription: String? {
        switch self {
        case .virtualDisplayUnavailable(let m), .virtualDisplayCreateFailed(let m),
            .virtualDisplayReconfigureFailed(let m), .displayConfigurationFailed(let m),
            .usurpedMainDisplayRolledBack(let m), .windowMoveVerificationFailed(let m), .daemonAlreadyRunning(let m),
            .daemonSocketBindFailed(let m):
            m
        }
    }
}

public struct CursorFenceGeometry: Sendable, Equatable {
    public let stageFrame, mainFrame: StageRect, otherPhysicalFrames: [StageRect]
    public let attachedEdge: StageAttachedEdge?, hostFrame: StageRect?

    public init(
        stageFrame: StageRect,
        mainFrame: StageRect,
        otherPhysicalFrames: [StageRect] = [],
        attachedEdge: StageAttachedEdge? = nil,
        hostFrame: StageRect? = nil
    ) {
        self.stageFrame = stageFrame
        self.mainFrame = mainFrame
        self.otherPhysicalFrames = otherPhysicalFrames
        self.attachedEdge = attachedEdge
        self.hostFrame = hostFrame
    }
}

public typealias StageSystemEnvironmentReader =
    @Sendable (
        _ mainFrame: StageRect?, _ visibleMainFrame: StageRect?
    ) -> StageSystemEnvironment

public enum StageSystemEnvironmentResolver {
    public static func isHotCornerActionEnabled(_ rawCode: Int?) -> Bool {
        (rawCode ?? 0) >= 2
    }

    public static func resolveDockOrientation(
        defaultsOrientation: StageDockOrientation,
        mainFrame: StageRect?,
        visibleMainFrame: StageRect?
    ) -> StageDockOrientation {
        if let mf = mainFrame, let vf = visibleMainFrame,
            mf.width > 0, mf.height > 0, vf.width > 0, vf.height > 0, mf.intersects(vf)
        {
            let leftInset = max(0.0, vf.minX - mf.minX)
            let rightInset = max(0.0, mf.maxX - vf.maxX)
            let bottomInset = max(0.0, mf.maxY - vf.maxY)
            if leftInset >= 16.0 && leftInset > rightInset && leftInset > bottomInset { return .left }
            if rightInset >= 16.0 && rightInset > leftInset && rightInset > bottomInset { return .right }
            if bottomInset >= 16.0 && bottomInset > leftInset && bottomInset > rightInset { return .bottom }
        }
        return defaultsOrientation == .unknown ? .bottom : defaultsOrientation
    }

    public static func liveRead(mainFrame: StageRect?, visibleMainFrame: StageRect?) -> StageSystemEnvironment {
        let appID = "com.apple.dock" as CFString
        let rawOrient = CFPreferencesCopyAppValue("orientation" as CFString, appID) as? String
        let dock = resolveDockOrientation(
            defaultsOrientation: StageDockOrientation.parse(rawOrient),
            mainFrame: mainFrame,
            visibleMainFrame: visibleMainFrame)
        func cornerInt(_ key: String) -> Int? {
            (CFPreferencesCopyAppValue(key as CFString, appID) as? NSNumber)?.intValue
        }
        let corners = HotCornerConfig(
            topLeft: isHotCornerActionEnabled(cornerInt("wvous-tl-corner")),
            topRight: isHotCornerActionEnabled(cornerInt("wvous-tr-corner")),
            bottomLeft: isHotCornerActionEnabled(cornerInt("wvous-bl-corner")),
            bottomRight: isHotCornerActionEnabled(cornerInt("wvous-br-corner"))
        )
        let trusted = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary)
        return StageSystemEnvironment(dockOrientation: dock, hotCorners: corners, axTrusted: trusted)
    }

    public static func deterministicDefault(mainFrame: StageRect?, visibleMainFrame: StageRect?)
        -> StageSystemEnvironment
    {
        StageSystemEnvironment(
            dockOrientation: resolveDockOrientation(
                defaultsOrientation: .bottom, mainFrame: mainFrame, visibleMainFrame: visibleMainFrame),
            hotCorners: .allEnabled,
            axTrusted: true)
    }
}

public protocol SystemDisplayControlling: Sendable {
    var isVirtualDisplayAvailable: Bool { get }

    func onlineDisplays() -> [DisplayInfo]
    func mainDisplayID() -> UInt32
    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation
    func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws
    func destroyVirtualDisplay(token: UUID)
    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws
}

public protocol GeminiWindowPositioning: Sendable {
    func readGeminiWindowFrame() -> StageRect?
    @discardableResult func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool
    func visibleMainDisplayFrame() -> StageRect?
    func isGeminiFrontmost() -> Bool
    @discardableResult func revealAndRaiseGeminiWindow() -> Bool
    @discardableResult func setGeminiWindowSize(_ size: StageSize) -> Bool
}

extension GeminiWindowPositioning {
    public func visibleMainDisplayFrame() -> StageRect? { nil }

    public func isGeminiFrontmost() -> Bool { false }

    @discardableResult public func revealAndRaiseGeminiWindow() -> Bool { false }
    @discardableResult public func setGeminiWindowSize(_ size: StageSize) -> Bool { false }
}

public final class LiveSystemDisplayController: SystemDisplayControlling, Sendable {
    private final class HandleBox: @unchecked Sendable {
        let rawHandle: GDDVirtualDisplayRef
        init(_ h: GDDVirtualDisplayRef) { rawHandle = h }

        deinit { gdd_vd_destroy(rawHandle) }
    }
    private static let cachedScreenNames = OSAllocatedUnfairLock<[CGDirectDisplayID: String]>(initialState: [:])
    private let handles = OSAllocatedUnfairLock<[UUID: HandleBox]>(initialState: [:])
    public init() {}

    deinit { handles.withLock { $0.removeAll() } }
    public var isVirtualDisplayAvailable: Bool { gdd_vd_is_available() }

    public func mainDisplayID() -> UInt32 { CGMainDisplayID() }

    @MainActor public static func refreshCachedScreenNamesOnMainThread() {
        cachedScreenNames.withLock {
            $0 = Dictionary(
                NSScreen.screens.compactMap { s in s.cgDisplayID.map { ($0, s.localizedName) } },
                uniquingKeysWith: { _, v in v })
        }
    }

    internal static func seedCachedScreenNamesForTesting(_ names: [CGDirectDisplayID: String]) {
        cachedScreenNames.withLock { $0 = names }
    }

    internal static func currentScreenNamesByID() -> [CGDirectDisplayID: String] {
        if Thread.isMainThread { MainActor.assumeIsolated { refreshCachedScreenNamesOnMainThread() } }
        return cachedScreenNames.withLock { $0 }
    }

    public func onlineDisplays() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        let ok = CGGetOnlineDisplayList(32, &ids, &count) == .success
        let mainID = CGMainDisplayID()
        let names = Self.currentScreenNamesByID()
        return ok
            ? ids.prefix(Int(count)).map {
                DisplayInfo(
                    id: $0, frame: StageRect(CGDisplayBounds($0)), isMain: $0 == mainID,
                    isBuiltin: CGDisplayIsBuiltin($0) != 0, vendorNumber: CGDisplayVendorNumber($0),
                    modelNumber: CGDisplayModelNumber($0), serialNumber: CGDisplaySerialNumber($0),
                    name: (names[$0]?.isEmpty == false)
                        ? names[$0]
                        : ((CGDisplayVendorNumber($0) == StageDisplayConstants.gddVendorID)
                            ? (CGDisplayModelNumber($0) == StageDisplayConstants.gddPrimaryProductID
                                ? StageDisplayConstants.primaryDisplayName : StageDisplayConstants.stageDisplayName)
                            : nil))
            } : []
    }

    public func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        guard isVirtualDisplayAvailable else {
            throw VirtualStageError.virtualDisplayUnavailable("CGVirtualDisplay runtime API is unavailable.")
        }
        var createdID: CGDirectDisplayID = kCGNullDirectDisplay
        var rawErr: UnsafePointer<CChar>?
        guard
            let handle = spec.name.withCString({
                gdd_vd_create(
                    $0, UInt32(max(320, spec.width)), UInt32(max(240, spec.height)), spec.refreshRate, spec.hiDPI,
                    spec.productID, spec.vendorID, spec.serialNumber, &createdID, &rawErr)
            }), createdID != kCGNullDirectDisplay
        else {
            throw VirtualStageError.virtualDisplayCreateFailed(
                rawErr.map { String(cString: $0) } ?? "Unknown CGVirtualDisplay creation failure")
        }
        let alloc = VirtualDisplayAllocation(displayID: createdID)
        let box = HandleBox(handle)
        handles.withLock { $0[alloc.token] = box }
        return alloc
    }

    public func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double = 60.0, hiDPI: Bool = false
    ) throws {
        guard let box = handles.withLock({ $0[token] }) else {
            throw VirtualStageError.virtualDisplayReconfigureFailed(
                "Virtual display handle not found for token \(token).")
        }
        var rawErr: UnsafePointer<CChar>?
        if !gdd_vd_reconfigure(
            box.rawHandle, UInt32(max(320, width)), UInt32(max(240, height)), refreshRate, hiDPI, &rawErr)
        {
            throw VirtualStageError.virtualDisplayReconfigureFailed(
                rawErr.map { String(cString: $0) } ?? "CGVirtualDisplay reconfigure failed")
        }
    }

    public func destroyVirtualDisplay(token: UUID) { _ = handles.withLock { $0.removeValue(forKey: token) } }

    public func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        guard !origins.isEmpty else { return }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else {
            throw VirtualStageError.displayConfigurationFailed("CGBeginDisplayConfiguration failed.")
        }
        if let bad = origins.first(where: {
            CGConfigureDisplayOrigin(cfg, $0.displayID, Int32($0.origin.x.rounded()), Int32($0.origin.y.rounded()))
                != .success
        }) {
            _ = CGCancelDisplayConfiguration(cfg)
            throw VirtualStageError.displayConfigurationFailed(
                "CGConfigureDisplayOrigin failed for display \(bad.displayID).")
        }
        if CGCompleteDisplayConfiguration(cfg, .forSession) != .success {
            throw VirtualStageError.displayConfigurationFailed("CGCompleteDisplayConfiguration failed.")
        }
    }
}

public struct LiveGeminiWindowPositioner: GeminiWindowPositioning, Sendable {
    private static let cachedVisibleMainFrame = OSAllocatedUnfairLock<StageRect?>(initialState: nil)
    private let ax: AXClient
    public init(ax: AXClient = AXClient()) { self.ax = ax }

    public func readGeminiWindowFrame() -> StageRect? {
        guard let win = locateWindow(), let pos: CGPoint = copyAXValue(win, kAXPositionAttribute, .cgPoint, .zero),
            let size: CGSize = copyAXValue(win, kAXSizeAttribute, .cgSize, .zero), size.width > 0, size.height > 0
        else { return nil }
        return StageRect(CGRect(origin: pos, size: size))
    }

    @discardableResult public func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        withUnsafePointer(to: origin.cgPoint) { setWindowAXValue(.cgPoint, $0, kAXPositionAttribute) }
    }

    @discardableResult public func setGeminiWindowSize(_ size: StageSize) -> Bool {
        (size.width > 0 && size.height > 0)
            ? withUnsafePointer(to: size.cgSize) { setWindowAXValue(.cgSize, $0, kAXSizeAttribute) } : false
    }

    @MainActor public static func refreshCachedVisibleMainFrameOnMainThread() {
        let s = NSScreen.screens
        let empty = s.isEmpty
        let mainID = CGMainDisplayID()
        let vf = (s.first(where: { $0.cgDisplayID == mainID }) ?? s.first)?.visibleFrame ?? .zero
        let h = Double(s.first?.frame.height ?? 0)
        if empty || (vf.width > 0 && vf.height > 0 && h > 0) {
            cachedVisibleMainFrame.withLock {
                $0 =
                    empty
                    ? nil
                    : StageRect(
                        x: Double(vf.minX), y: h - Double(vf.maxY), width: Double(vf.width), height: Double(vf.height))
            }
        }
    }

    public func visibleMainDisplayFrame() -> StageRect? {
        if Thread.isMainThread { MainActor.assumeIsolated { Self.refreshCachedVisibleMainFrameOnMainThread() } }
        let bounds = StageRect(CGDisplayBounds(CGMainDisplayID()))
        return (bounds.width > 0 && bounds.height > 0)
            ? (Self.cachedVisibleMainFrame.withLock({ $0 }).flatMap { bounds.contains($0.center) ? $0 : nil }
                ?? fallbackVisibleMainFrame(bounds)) : nil
    }

    public func isGeminiFrontmost() -> Bool {
        guard let r = ax.runningApp() else { return false }
        return (ax.isAXTrusted() ? copyAXBool(ax.appElement(for: r.processIdentifier), kAXFrontmostAttribute) : nil)
            ?? FocusGuard.liveFrontmostApp().map {
                $0.processIdentifier == r.processIdentifier || $0.bundleIdentifier == AXClient.geminiBundleIdentifier
            } ?? r.isActive
    }

    @discardableResult public func revealAndRaiseGeminiWindow() -> Bool {
        guard let r = ax.runningApp() else { return false }
        let appEl = ax.appElement(for: r.processIdentifier)
        if FocusGuard.isAppHidden(r) || r.isHidden {
            setAX(appEl, kAXHiddenAttribute, kCFBooleanFalse)
            _ = r.unhide()
        }
        let win = locateWindow(in: appEl, allowFallback: true)
        if let win {
            if copyAXBool(win, kAXMinimizedAttribute) == true { setAX(win, kAXMinimizedAttribute, kCFBooleanFalse) }
            setAX(win, kAXMainAttribute, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        setAX(appEl, kAXFrontmostAttribute, kCFBooleanTrue)
        return r.activate() || win != nil
    }

    @discardableResult private func setAX(_ el: AXUIElement, _ attr: String, _ val: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(el, attr as CFString, val) == .success
    }

    private func locateWindow(in providedAppEl: AXUIElement? = nil, allowFallback: Bool = false) -> AXUIElement? {
        guard ax.isAXTrusted(),
            let appEl = providedAppEl ?? ax.runningApp().map({ ax.appElement(for: $0.processIdentifier) })
        else { return nil }
        let wins = ax.copyElementArrayAttribute(appEl, attribute: kAXWindowsAttribute)
        return ax.selectBestWindowElement(in: wins, allowFallback: allowFallback)
    }

    private func setWindowAXValue(_ type: AXValueType, _ ptr: UnsafeRawPointer, _ attr: String) -> Bool {
        guard let win = locateWindow(), let axVal = AXValueCreate(type, ptr) else { return false }
        return setAX(win, attr, axVal)
    }

    private func rawAX(_ el: AXUIElement, _ attr: String, _ tid: CFTypeID) -> CFTypeRef? {
        var raw: CFTypeRef?
        return
            (AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success && raw != nil
            && CFGetTypeID(raw!) == tid) ? raw : nil
    }

    private func copyAXValue<T>(_ el: AXUIElement, _ attr: String, _ type: AXValueType, _ initial: T) -> T? {
        guard let raw = rawAX(el, attr, AXValueGetTypeID()), AXValueGetType((raw as! AXValue)) == type else {
            return nil
        }
        var out = initial
        return withUnsafeMutablePointer(to: &out) { AXValueGetValue((raw as! AXValue), type, $0) } ? out : nil
    }

    private func copyAXBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        rawAX(el, attr, CFBooleanGetTypeID()).map { CFBooleanGetValue(($0 as! CFBoolean)) }
    }
}

// MARK: - Dedicated-Thread Session CGEventTap Zero-Stickiness Cursor Air-Wall

/// Stack-only, zero-ARC snapshot consumed by `CursorWallController` on its `.userInteractive` `CGEventTap` thread.
public struct CursorWallFastSnapshot: Sendable, Equatable {
    private static let zeroRect = StageRect(x: 0, y: 0, width: 0, height: 0)

    public var isEnabled: Bool = false
    public var stageMinX: Double = 0, stageMinY: Double = 0, stageMaxX: Double = 0, stageMaxY: Double = 0
    public var attachedEdge: StageAttachedEdge = .right
    public var hostMinX: Double = 0, hostMinY: Double = 0, hostMaxX: Double = 0, hostMaxY: Double = 0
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
        guard cursorWallEnabled, let g = geometry,
            g.stageFrame.width > 0, g.stageFrame.height > 0,
            g.mainFrame.width > 0, g.mainFrame.height > 0
        else {
            self.isEnabled = false
            return
        }
        self.isEnabled = true
        self.stageMinX = g.stageFrame.minX
        self.stageMinY = g.stageFrame.minY
        self.stageMaxX = g.stageFrame.maxX
        self.stageMaxY = g.stageFrame.maxY
        self.mainFrame = g.mainFrame
        let others = g.otherPhysicalFrames.filter { $0.width > 0 && $0.height > 0 }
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
            if let inferred = StageTopologyPlanner.inferAttachedEdge(stageFrame: g.stageFrame, hostFrames: allPhys) {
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
        guard isEnabled else { return nil }
        // 99.9% hot path: 4 float comparisons -> immediate pass-through!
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

    public init(backend: CursorWallBackend = .disabled, isActive: Bool = false, isTripped: Bool = false) {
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
    public static let circuitWindowNanoseconds: UInt64 = 10_000_000_000
    public static let maxTimeoutsInWindow: Int = 5
    public static let fallbackDebounceNanoseconds: UInt64 = 12_000_000
    public static let tapWarpMinIntervalNanoseconds: UInt64 = 8_000_000
    public static let tapWarpMinDistancePoints: Double = 2.0
    public static let tapWarpForceResyncNanoseconds: UInt64 = 32_000_000

    public typealias TapCreator = @Sendable (CGEventTapCallBack, UnsafeMutableRawPointer?) -> CFMachPort?
    public typealias TapEnabler = @Sendable (CFMachPort?, Bool) -> Void
    public typealias DiagnosticsSink = @Sendable (CursorWallDiagnosticState) -> Void

    private struct TimeoutRing: Sendable {
        var t0: UInt64 = 0, t1: UInt64 = 0, t2: UInt64 = 0, t3: UInt64 = 0, t4: UInt64 = 0, t5: UInt64 = 0
        var count: Int = 0
        var writeIdx: Int = 0
        var tripped: Bool = false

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
                return true
            }
            return false
        }
    }

    private final class WeakControllerBox: Sendable {
        private struct WeakRef: @unchecked Sendable { weak var value: CursorWallController? }
        private let lock: OSAllocatedUnfairLock<WeakRef>
        init(_ c: CursorWallController) { lock = OSAllocatedUnfairLock(initialState: WeakRef(value: c)) }
        var controller: CursorWallController? {
            get { lock.withLock { $0.value } }
            set { lock.withLock { $0.value = newValue } }
        }
    }

    private struct RuntimeState: @unchecked Sendable {
        var started = false
        var stopRequested = false
        var tapInstallTimedOut = false
        var upgradingToTap = false
        var sessionGeneration: UInt64 = 0
        var backend: CursorWallBackend = .disabled
        var tapPort: CFMachPort?
        var tapSource: CFRunLoopSource?
        var tapRunLoop: CFRunLoop?
        var callbackBox: WeakControllerBox?
        var globalMouseMonitorToken: Any?
        var lastFallbackWarpNs: UInt64 = 0
    }

    private struct TapWarpThrottleState: Sendable {
        var lastWarpNs: UInt64 = 0
        var lastX: Double = .nan
        var lastY: Double = .nan
    }

    private let fastSnapshotLock = OSAllocatedUnfairLock<CursorWallFastSnapshot>(initialState: CursorWallFastSnapshot())
    private let timeoutRingLock = OSAllocatedUnfairLock<TimeoutRing>(initialState: TimeoutRing())
    private let runtimeLock = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let tapWarpThrottleLock = OSAllocatedUnfairLock<TapWarpThrottleState>(initialState: TapWarpThrottleState())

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
    private let diagnosticsSink: DiagnosticsSink?

    public static func liveCreateSessionEventTap(
        callback: @escaping CGEventTapCallBack, userInfo: UnsafeMutableRawPointer?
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
        tapEnabler: @escaping TapEnabler = { port, en in if let port { CGEvent.tapEnable(tap: port, enable: en) } },
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        },
        modifierFlagsProvider: @escaping @Sendable () -> UInt64 = {
            CGEventSource.flagsState(.combinedSessionState).rawValue
        },
        warpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor.defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        fallbackDebounceNanoseconds: UInt64 = CursorWallController.fallbackDebounceNanoseconds,
        tapWarpMinIntervalNanoseconds: UInt64 = CursorWallController.tapWarpMinIntervalNanoseconds,
        tapWarpMinDistancePoints: Double = CursorWallController.tapWarpMinDistancePoints,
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
        self.diagnosticsSink = diagnosticsSink
    }

    deinit { stop() }

    public var diagnosticState: CursorWallDiagnosticState {
        let tripped = timeoutRingLock.withLock { $0.tripped }
        let snapEnabled = fastSnapshotLock.withLock { $0.isEnabled }
        let backend = runtimeLock.withLock { $0.backend }
        if tripped {
            return CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: true)
        }
        return CursorWallDiagnosticState(
            backend: backend,
            isActive: backend != .disabled && snapEnabled,
            isTripped: false)
    }

    public func updateSnapshot(_ snapshot: CursorWallFastSnapshot, resetCircuitBreaker: Bool = false) {
        if resetCircuitBreaker {
            tapWarpThrottleLock.withLock { $0 = TapWarpThrottleState() }
            let wasTripped = timeoutRingLock.withLock { r -> Bool in
                let prev = r.tripped
                r = TimeoutRing()
                return prev
            }
            if wasTripped {
                let port = runtimeLock.withLock { s -> CFMachPort? in
                    if s.tapPort != nil { s.backend = .cgeventtap }
                    return s.tapPort
                }
                if port != nil { tapEnabler(port, true) }
            }
        }
        let isTripped = timeoutRingLock.withLock { $0.tripped }
        let effective: CursorWallFastSnapshot = {
            var copy = snapshot
            if isTripped { copy.isEnabled = false }
            return copy
        }()
        fastSnapshotLock.withLock { $0 = effective }
        publishDiagnostics()
    }

    private func installSessionEventTapThread(generation gen: UInt64) -> Bool {
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0.0
        let box = WeakControllerBox(self)
        runtimeLock.withLockUnchecked { $0.callbackBox = box }
        let retainedPtr = Unmanaged.passRetained(box).toOpaque()
        let pointerValue = UInt(bitPattern: retainedPtr)
        let readyGate = DispatchSemaphore(value: 0)

        let thread = Thread { [tapCreator, tapEnabler, runtimeLock] in
            let rawPtr = UnsafeMutableRawPointer(bitPattern: pointerValue)!
            defer { Unmanaged<WeakControllerBox>.fromOpaque(rawPtr).release() }
            let port = tapCreator(
                { _, type, event, userInfo in
                    guard let userInfo,
                        let ctrl = Unmanaged<WeakControllerBox>.fromOpaque(userInfo).takeUnretainedValue()
                            .controller
                    else {
                        return Unmanaged.passUnretained(event)
                    }
                    return ctrl.processTapCallback(type: type, event: event)
                },
                rawPtr
            )
            guard let port, let loop = CFRunLoopGetCurrent(),
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            else {
                if let port { CFMachPortInvalidate(port) }
                readyGate.signal()
                return
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            let shouldRun = runtimeLock.withLockUnchecked { s -> Bool in
                if s.stopRequested || s.tapInstallTimedOut || s.sessionGeneration != gen { return false }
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
            s.tapInstallTimedOut = true
            return false
        }
    }

    public func start(installFallbackMonitorOnMainThread: Bool = true) {
        let gen: UInt64? = runtimeLock.withLock { s -> UInt64? in
            if s.started { return nil }
            s.started = true
            s.stopRequested = false
            s.tapInstallTimedOut = false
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
            // If `stop()` ran while `start()` was waiting for the tap thread, abort fallback setup.
            let stillCurrent = runtimeLock.withLock { $0.started && !$0.stopRequested && $0.sessionGeneration == gen }
            guard stillCurrent else { return }
        }

        // Graceful fallback to `NSEvent.addGlobalMonitorForEvents` with 12ms debounce if `CGEventTapCreate` failed
        // or session event tap was disabled for mock testing.
        if installFallbackMonitorOnMainThread {
            let installBlock: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let tok = NSEvent.addGlobalMonitorForEvents(matching: [
                    .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                ]) { [weak self] _ in
                    _ = self?.evaluateFallbackMonitorTick()
                }
                self.runtimeLock.withLockUnchecked {
                    if $0.started && !$0.stopRequested && $0.sessionGeneration == gen {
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
                if $0.sessionGeneration == gen { $0.backend = .disabled }
            }
            publishDiagnostics()
        }
    }

    /// Hot-upgrades a running `.nseventFallback` wall back to `.cgeventtap` once Accessibility permission recovers.
    @discardableResult
    public func tryUpgradeToEventTapIfNeeded() -> Bool {
        guard allowSessionEventTap, !timeoutRingLock.withLock({ $0.tripped }) else { return false }
        let gen: UInt64? = runtimeLock.withLock { s -> UInt64? in
            guard s.started, !s.stopRequested, !s.upgradingToTap, s.backend == .nseventFallback, s.tapPort == nil else {
                return nil
            }
            s.upgradingToTap = true
            s.tapInstallTimedOut = false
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
        old.callbackBox?.controller = nil
        if let port = old.tapPort {
            tapEnabler(port, false)
            CFMachPortInvalidate(port)
        }
        if let loop = old.tapRunLoop {
            if let src = old.tapSource { CFRunLoopRemoveSource(loop, src, .commonModes) }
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

    /// Hot-path `CGEventTap` callback handler: first-line timeout self-healing + 10s >5 circuit breaker,
    /// followed by zero-allocation 4-float fast pass-through and single-axis seam clamping.
    @inline(__always)
    private func processTapCallback(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        _ = handleEventCore(type: type, event: event)
        return Unmanaged.passUnretained(event)
    }

    @discardableResult
    internal func handleSimulatedEvent(type: CGEventType, event: CGEvent) -> StagePoint? {
        handleEventCore(type: type, event: event)
    }

    @inline(__always)
    private func handleEventCore(type: CGEventType, event: CGEvent) -> StagePoint? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let port = runtimeLock.withLockUnchecked { $0.tapPort }
            if type == .tapDisabledByTimeout {
                let nowNs = uptimeNanosecondsProvider()
                let trippedNow = timeoutRingLock.withLock { $0.recordAndCheckTrip(nowNs: nowNs) }
                if trippedNow {
                    fastSnapshotLock.withLock { $0.isEnabled = false }
                    runtimeLock.withLockUnchecked { $0.backend = .disabled }
                    tapEnabler(port, false)
                    publishDiagnosticsAsync()
                    return nil
                }
            } else if timeoutRingLock.withLock({ $0.tripped }) {
                return nil
            }
            tapEnabler(port, true)
            return nil
        }

        let snap = fastSnapshotLock.withLock { $0 }
        guard snap.isEnabled else { return nil }
        let loc = event.location
        guard
            let clamped = snap.evaluatePoint(
                x: Double(loc.x),
                y: Double(loc.y),
                flagsRaw: event.flags.rawValue,
                userData: event.getIntegerValueField(.eventSourceUserData))
        else {
            return nil
        }
        event.location = clamped.cgPoint
        if shouldPerformTapWarp(to: clamped) {
            warpHandler(clamped)
        }
        return clamped
    }

    /// Limits `CGWarpMouseCursorPosition` IPCs in the `CGEventTap` hot path to <= 125Hz (8ms) and >= 2pt deltas
    /// (with a 32ms resync safety net), preventing high-polling mice from triggering `tapDisabledByTimeout`.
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
        guard snap.isEnabled, let cursor = cursorLocationProvider() else { return nil }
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
            let clamped = snap.evaluatePoint(x: cursor.x, y: cursor.y, flagsRaw: resolvedFlags, userData: 0)
        else { return nil }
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

/// Manages the adaptive corner-avoiding virtual stage display (`GDD Virtual Stage`), headless primary display pair,
/// anti-usurpation main-display protection, 30ms verified window parking, and `CGEventTap` cursor air-wall.
public actor VirtualStageManager: StageControlling {
    public static let sideBySideVisibleRatioThreshold: Double = 0.40

    private struct CursorFenceSyncState: Sendable {
        var activeMode: StageMode = .keepBehind, reusedExternalDisplay = false, stageDisplayID: UInt32?,
            ownedPrimaryDisplayID: UInt32?, expectedMainDisplayID: UInt32?, generation: UInt64 = 0,
            geometry: CursorFenceGeometry?, subscribers: Set<UUID> = []
        var attachedEdge: StageAttachedEdge?, hostDisplayID: UInt32?, cornerMargins: StageCornerMargins?
        var stagePrefs = StageUserPrefs(updatedAtMs: 0), sleepPaused = false
        var wallDiagnostics = CursorWallDiagnosticState()
        var fastSnapshotSink: (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?
        var upgradeWallIfNeeded: (@Sendable () -> Void)?
    }

    private let displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning,
        prefsStore: StageWindowPrefsStore?, stagePrefsStore: StageUserPrefsStore?,
        systemEnvironmentReader: StageSystemEnvironmentReader, automationState: StageAutomationState, daemonPID: Int32?
    private let moveVerifyDelayNanoseconds, topologySettleDelayNanoseconds: UInt64, maxMainDisplayCorrections,
        maxWindowMoveAttempts: Int
    private nonisolated let cursorFenceSync = OSAllocatedUnfairLock<CursorFenceSyncState>(
        initialState: CursorFenceSyncState())
    private var ownedPrimaryAllocation, ownedStageAllocation: VirtualDisplayAllocation?, activeStageDisplayID,
        expectedMainDisplayID: UInt32?
    private var reusedExternalDisplay = false, isWindowTransactionInFlight = false, activeMode: StageMode = .keepBehind,
        windowState: StageWindowState = .backgroundMain
    private var lastMainScreenFrame, transientClampedMainFrame: StageRect?,
        lastWindowTransactionEndedAtUptimeNs: UInt64?, recallHoldReason, degradedReason: String?
    private var stagePrefs: StageUserPrefs
    private var lastAttachedEdge: StageAttachedEdge?, lastHostDisplayID: UInt32?,
        lastCornerMargins: StageCornerMargins?

    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        prefsStore: StageWindowPrefsStore? = nil,
        stagePrefsStore: StageUserPrefsStore? = nil,
        systemEnvironmentReader: StageSystemEnvironmentReader? = nil,
        automationState: StageAutomationState = .shared,
        moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000,
        maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3,
        daemonPID: Int32? = nil
    ) {
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.prefsStore = prefsStore
        self.stagePrefsStore = stagePrefsStore
        self.automationState = automationState
        let loadedPrefs = stagePrefsStore?.loadPrefs() ?? StageUserPrefs(updatedAtMs: 0)
        self.stagePrefs = loadedPrefs
        self.systemEnvironmentReader =
            systemEnvironmentReader
            ?? ((displayController is LiveSystemDisplayController)
                ? StageSystemEnvironmentResolver.liveRead
                : StageSystemEnvironmentResolver.deterministicDefault)
        self.lastMainScreenFrame = prefsStore?.loadLastMainScreenFrame()
        self.moveVerifyDelayNanoseconds = moveVerifyDelayNanoseconds
        self.topologySettleDelayNanoseconds = topologySettleDelayNanoseconds
        self.maxMainDisplayCorrections = max(0, maxMainDisplayCorrections)
        self.maxWindowMoveAttempts = max(1, maxWindowMoveAttempts)
        self.daemonPID = daemonPID
        if loadedPrefs.backend == .none {
            self.degradedReason = "manual_stage_off"
        }
        self.cursorFenceSync.withLock { $0.stagePrefs = loadedPrefs }
    }

    public func isBackendDisabledByPrefs() -> Bool {
        reloadStagePrefsIfStored().backend == .none
    }

    @discardableResult
    private func reloadStagePrefsIfStored() -> StageUserPrefs {
        if let saved = stagePrefsStore?.loadSavedPrefs() {
            stagePrefs = saved
            cursorFenceSync.withLock { $0.stagePrefs = saved }
        }
        return stagePrefs
    }

    private func persistStagePrefs() {
        let cur = stagePrefs
        cursorFenceSync.withLock { $0.stagePrefs = cur }
        _ = stagePrefsStore?.savePrefs(cur)
    }

    private func readEnvironment(for displays: [DisplayInfo]) -> StageSystemEnvironment {
        let mFrame = mainDisplay(in: displays)?.frame
        return systemEnvironmentReader(mFrame, windowPositioner.visibleMainDisplayFrame())
    }

    private func currentPlacementContext(for displays: [DisplayInfo]) -> StagePlacementContext {
        let env = readEnvironment(for: displays)
        let prefs = reloadStagePrefsIfStored()
        return StagePlacementContext(
            dockOrientation: env.dockOrientation,
            hotCorners: env.hotCorners,
            edgePreference: prefs.edge)
    }

    public func handle(_ directive: StageDirective) async -> StageOutcome {
        switch directive.action {
        case .status: return outcome()
        case .ensure: return await ensureStage(requestedWindowSize: directive.windowSize)
        case .park:
            return await parkGeminiWindow(
                respectRecallHold: directive.respectRecallHold ?? false, visibleAreaRatio: directive.visibleAreaRatio)
        case .recall: return await recallGeminiWindow(reason: directive.reason)
        case .releaseHold: return releaseRecallHold(reason: directive.reason)
        case .summon: return await summonToMainDisplay(source: directive.source ?? directive.reason ?? "ipc_summon")
        case .configure: return await configureStage(directive)
        case .stop:
            let reason = directive.reason ?? "ipc_stop"
            let isDaemonShutdown =
                reason == "daemon_shutdown" || reason == "daemon_exit" || reason == "draining_for_upgrade"
                || reason.hasPrefix("signal_")
            if !isDaemonShutdown {
                stagePrefs.backend = .none
                stagePrefs.updatedAtMs = StageAutomationState.currentEpochMs()
                persistStagePrefs()
            }
            return await shutdown(reason: reason, manualStageOff: !isDaemonShutdown)
        }
    }

    private func configureStage(_ directive: StageDirective) async -> StageOutcome {
        _ = reloadStagePrefsIfStored()
        var resetCircuit = false
        if let backend = directive.backendPreference {
            stagePrefs.backend = backend
            if backend == .auto { resetCircuit = true }
        }
        if let edge = directive.edgePreference {
            stagePrefs.edge = edge
        }
        if let wall = directive.cursorWallEnabled {
            stagePrefs.cursorWall = wall
            if wall { resetCircuit = true }
        }
        if let hk = directive.passthroughHotkey {
            stagePrefs.passthroughHotkey = hk
        }
        stagePrefs.updatedAtMs = StageAutomationState.currentEpochMs()
        persistStagePrefs()

        if directive.backendPreference == StageBackendPreference.none {
            return await shutdown(reason: directive.reason ?? "configure_backend_none", manualStageOff: true)
        }

        if directive.backendPreference == .auto {
            if degradedReason == "manual_stage_off" { degradedReason = nil }
            let ensured = await ensureStage(requestedWindowSize: directive.windowSize)
            if directive.edgePreference != nil, ensured.ok,
                isolatedStage(in: displayController.onlineDisplays()) != nil
            {
                _ = await reconcileTopologyAfterSystemEvent(reason: directive.reason ?? "configure_edge")
            }
            refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
            return outcome(ensured.message ?? "Enabled virtual stage (backend=auto).")
        }

        if directive.edgePreference != nil {
            if stagePrefs.backend == .none {
                refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
                return outcome("Saved virtual stage edge preference '\(stagePrefs.edge.rawValue)' (stage is off).")
            }
            if activeStage(in: displayController.onlineDisplays()) != nil {
                let migrated = await reconcileTopologyAfterSystemEvent(reason: directive.reason ?? "configure_edge")
                refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
                return migrated
            }
            let ensured = await ensureStage(requestedWindowSize: directive.windowSize)
            refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
            return ensured
        }

        refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
        return outcome(
            "Updated virtual stage preferences (backend=\(stagePrefs.backend.rawValue), edge=\(stagePrefs.edge.rawValue), wall=\(stagePrefs.cursorWall ? "on" : "off"), hotkey=\(stagePrefs.passthroughHotkey.rawValue))."
        )
    }

    public func statusSnapshot(daemonRunning: Bool = true) -> StageStatusSnapshot {
        let prefs = reloadStagePrefsIfStored()
        let displays = displayController.onlineDisplays()
        let mainDisp = mainDisplay(in: displays)
        let stageDisp = isolatedStage(in: displays)
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let effectiveMode: StageMode = (stageDisp != nil) ? .virtualStage : .keepBehind
        let effectiveWindowState: StageWindowState =
            (stageDisp == nil && windowState == .cloakedOnStage) ? .degradedKeepBehind : windowState
        let env = readEnvironment(for: displays)
        let physHosts = StageTopologyPlanner.extractPhysicalDisplays(
            from: displays,
            excludingIDs: Set([stageDisp?.id, ownedPrimaryAllocation?.displayID].compactMap { $0 }))
        let inferred = stageDisp.flatMap { st in
            StageTopologyPlanner.inferAttachedEdge(
                stageFrame: st.frame,
                hostFrames: (physHosts.isEmpty ? [mainDisp].compactMap { $0 } : physHosts).map(\.frame))
        }
        let resolvedEdge: StageAttachedEdge? = (stageDisp != nil) ? (inferred?.edge ?? lastAttachedEdge) : nil
        let resolvedMargins: StageCornerMargins? = (stageDisp != nil) ? (inferred?.margins ?? lastCornerMargins) : nil
        let resolvedHostID: UInt32? =
            (stageDisp != nil)
            ? (physHosts.first(where: { $0.frame == inferred?.hostFrame })?.id ?? lastHostDisplayID ?? mainDisp?.id)
            : nil
        let wallDiag = cursorFenceSync.withLock { $0.wallDiagnostics }
        let effectiveWallBackend: CursorWallBackend =
            (!prefs.cursorWall || wallDiag.backend == .disabled) ? .disabled : wallDiag.backend

        return StageStatusSnapshot(
            daemonRunning: daemonRunning, daemonPID: daemonRunning ? (daemonPID ?? Darwin.getpid()) : nil,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable, activeMode: effectiveMode,
            isHeadless: StageTopologyPlanner.isHeadlessEnvironment(displays: displays),
            reusedExternalDisplay: reusedExternalDisplay && stageDisp != nil, mainDisplay: mainDisp,
            stageDisplay: stageDisp, geminiWindowFrame: winFrame,
            isGeminiParked: Self.isParked(winFrame, on: stageDisp), recallHoldReason: recallHoldReason,
            degradedReason: degradedReason, onlineDisplayCount: displays.count, windowState: effectiveWindowState,
            lastMainScreenFrame: lastMainScreenFrame,
            attachedEdge: resolvedEdge, hostDisplayID: resolvedHostID, cornerMargins: resolvedMargins,
            cursorWallBackend: effectiveWallBackend,
            cursorWallActive: effectiveMode == .virtualStage && prefs.cursorWall && wallDiag.isActive,
            cursorWallTripped: wallDiag.isTripped,
            dockOrientation: env.dockOrientation, hotCorners: env.hotCorners, stagePrefs: prefs,
            axTrusted: env.axTrusted)
    }

    @discardableResult public func recordMainScreenWindowFrameIfValid(_ frame: StageRect) -> Bool {
        guard !isWindowTransactionInFlight, StageWindowPrefsStore.isValidMainScreenFrame(frame) else { return false }
        let displays = displayController.onlineDisplays()
        guard let mainDisp = primaryOrRecallMain(in: displays),
            StageTopologyPlanner.isWindowFullyContained(frame, within: mainDisp.frame, inset: 0.0),
            !(isolatedStage(in: displays).map { $0.frame.contains(frame.center) || $0.frame.intersects(frame) } ?? false),
            !(lastMainScreenFrame != nil
                && ((transientClampedMainFrame.map { Self.approximatelyEqual($0, frame, tolerance: 2.0) } ?? false)
                    || (lastWindowTransactionEndedAtUptimeNs.map {
                        DispatchTime.now().uptimeNanoseconds &- $0 < 600_000_000
                    } ?? false)))
        else { return false }
        return saveMainFrame(frame)
    }

    public func noteGeminiDeactivated() {
        if windowState == .foregroundMain, recallHoldReason == nil {
            windowState = (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
        }
    }

    private func hasUsableNonOwnedDisplay(in displays: [DisplayInfo]) -> Bool {
        displays.contains {
            $0.id != ownedStageAllocation?.displayID && $0.id != ownedPrimaryAllocation?.displayID
                && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
        }
    }

    private func shouldTreatWindowAsParked(winFrame: StageRect?, on stageDisp: DisplayInfo) -> Bool {
        (recallHoldReason == nil && windowState != .pinnedForHuman && windowState != .foregroundMain
            && !windowPositioner.isGeminiFrontmost())
            && (windowState == .cloakedOnStage || (winFrame.map { Self.isWindowOnDisplay($0, stageDisp) } ?? false))
    }

    public func ensureStage(requestedWindowSize: StageSize? = nil) async -> StageOutcome {
        _ = reloadStagePrefsIfStored()
        if stagePrefs.backend == .none {
            stagePrefs.backend = .auto
            stagePrefs.updatedAtMs = StageAutomationState.currentEpochMs()
            persistStagePrefs()
        }
        if degradedReason == "manual_stage_off" {
            degradedReason = nil
        }

        let targetSize =
            requestedWindowSize ?? windowPositioner.readGeminiWindowFrame()?.size
            ?? StageDisplayConstants.defaultWindowSize
        let displays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        if let existing = activeStage(in: displays) {
            if isolatedStage(in: displays) == nil {
                let win = windowPositioner.readGeminiWindowFrame()
                let wasParked = shouldTreatWindowAsParked(winFrame: win, on: existing)
                return await resolveStageMainCollision(
                    stageDisp: existing, displays: displays, targetSize: targetSize, wasParked: wasParked,
                    winBefore: win
                ).outcome
            }
            if reusedExternalDisplay {
                let minSize = StageTopologyPlanner.minimumReusableStageSize(windowSize: targetSize)
                if existing.frame.width >= minSize.width, existing.frame.height >= minSize.height {
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID, reused: true,
                        msg: "Virtual stage already active.")
                }
            } else if let ownedStage = ownedStageAllocation, ownedStage.displayID == existing.id {
                let nonOwned = displays.filter {
                    $0.id != existing.id && $0.id != ownedPrimaryAllocation?.displayID
                }
                let placementHosts: [DisplayInfo] =
                    if hasUsableNonOwnedDisplay(in: nonOwned) {
                        nonOwned
                    } else if let primaryAlloc = ownedPrimaryAllocation,
                        let primaryDisp = displays.first(where: { $0.id == primaryAlloc.displayID })
                    {
                        [primaryDisp]
                    } else {
                        nonOwned
                    }
                let desiredPlacement = StageTopologyPlanner.resolvePlacement(
                    displays: placementHosts, windowSize: targetSize, preferReuseExternal: false,
                    virtualDisplayAvailable: true,
                    context: currentPlacementContext(for: placementHosts))
                let desiredSize: StageSize =
                    switch desiredPlacement.action {
                    case .createSingleStage(_, let sz, _), .createHeadlessPair(_, let sz, _): sz
                    default: existing.frame.size
                    }
                let desiredOriginOpt: StagePoint? =
                    switch desiredPlacement.action {
                    case .createSingleStage(_, _, let orig), .createHeadlessPair(_, _, let orig): orig
                    default: nil
                    }
                let originAligned =
                    desiredOriginOpt.map {
                        abs(existing.frame.x - $0.x) <= 1.0 && abs(existing.frame.y - $0.y) <= 1.0
                    } ?? true
                let heightNeedsShrinkForCornerMargin =
                    (desiredPlacement.attachedEdge != .diagonalCorner)
                    && (existing.frame.height > desiredSize.height + 1.0)
                if originAligned && existing.frame.width >= desiredSize.width
                    && existing.frame.height >= desiredSize.height && !heightNeedsShrinkForCornerMargin
                {
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID, reused: false,
                        msg: "Virtual stage already active.")
                }
                let winBeforeEnsure = windowPositioner.readGeminiWindowFrame()
                let wasParkedBeforeEnsure =
                    shouldTreatWindowAsParked(winFrame: winBeforeEnsure, on: existing)
                    && (winBeforeEnsure.map { Self.isWindowOnDisplay($0, existing) } ?? false)
                let needsResize =
                    existing.frame.width < desiredSize.width || existing.frame.height < desiredSize.height
                    || heightNeedsShrinkForCornerMargin
                let resizedOK: Bool
                if needsResize {
                    resizedOK =
                        (try? displayController.reconfigureVirtualDisplay(
                            token: ownedStage.token, width: Int(desiredSize.width), height: Int(desiredSize.height),
                            refreshRate: 60.0, hiDPI: false)) != nil
                    if resizedOK { await sleepIfNeeded(topologySettleDelayNanoseconds) }
                } else {
                    resizedOK = true
                }
                if resizedOK {
                    let mainPair: (id: UInt32, origin: StagePoint)? =
                        switch desiredPlacement.action {
                        case .createSingleStage(let mainDisp, _, _): (mainDisp.id, mainDisp.frame.origin)
                        case .createHeadlessPair:
                            ownedPrimaryAllocation.map { ($0.displayID, StagePoint(x: 0, y: 0)) }
                                ?? expectedMainDisplayID.map { ($0, StagePoint(x: 0, y: 0)) }
                        default: nil
                        }
                    let liveStageFrame =
                        needsResize
                        ? (displayController.onlineDisplays().first(where: { $0.id == existing.id })?.frame
                            ?? existing.frame)
                        : existing.frame
                    let originChanged = desiredOriginOpt.map {
                        abs(liveStageFrame.x - $0.x) > 1.0 || abs(liveStageFrame.y - $0.y) > 1.0
                    } ?? false
                    if let desiredOrigin = desiredOriginOpt, let mainPair, needsResize || originChanged {
                        _ = await configureAndProtectMain(
                            [(mainPair.id, mainPair.origin), (existing.id, desiredOrigin)],
                            mainID: mainPair.id, mainOrigin: mainPair.origin,
                            stageID: existing.id, stageOrigin: desiredOrigin)
                    } else if !needsResize {
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                    }
                    lastAttachedEdge = desiredPlacement.attachedEdge ?? lastAttachedEdge
                    lastHostDisplayID = desiredPlacement.hostDisplay?.id ?? mainPair?.id ?? lastHostDisplayID
                    lastCornerMargins = desiredPlacement.cornerMargins ?? lastCornerMargins
                    if wasParkedBeforeEnsure && (needsResize || originChanged),
                        let rel = activeStage(in: displayController.onlineDisplays()),
                        let w = windowPositioner.readGeminiWindowFrame() ?? winBeforeEnsure
                    {
                        _ = await relocateWindow(initialFrame: w, stageFrame: rel.frame)
                    }
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID,
                        msg: "Reconfigured virtual stage to \(Int(desiredSize.width))x\(Int(desiredSize.height)).")
                }
                let win = windowPositioner.readGeminiWindowFrame()
                let preservePrimary = !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil
                await teardownOwned(
                    mainID: expectedMainDisplayID,
                    rescue: (win.map { Self.isWindowOnDisplay($0, existing) } ?? false, win, displays), settle: true,
                    preserveOwnedPrimary: preservePrimary)
            }
        } else if let ownedPrimary = ownedPrimaryAllocation, !hasUsableNonOwnedDisplay(in: displays),
            let primaryDisp = displays.first(where: { $0.id == ownedPrimary.displayID })
        {
            if let staleStage = ownedStageAllocation {
                displayController.destroyVirtualDisplay(token: staleStage.token)
            }
            ownedStageAllocation = nil
            return await createStageOnPromotedPrimary(
                primaryDisp, targetSize: targetSize, wasParked: false, winBefore: nil
            ).outcome
        } else if ownedStageAllocation != nil || ownedPrimaryAllocation != nil {
            await teardownOwned(
                mainID: expectedMainDisplayID,
                preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil)
        }
        let refreshed = displayController.onlineDisplays()
        let placement = StageTopologyPlanner.resolvePlacement(
            displays: refreshed, windowSize: targetSize, preferReuseExternal: true,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            context: currentPlacementContext(for: refreshed))
        let existingMain: DisplayInfo?
        let primarySize: StageSize?
        let stageSize: StageSize
        let stageOrigin: StagePoint
        switch placement.action {
        case .reuseExistingStage(let reusable, _):
            lastAttachedEdge = placement.attachedEdge
            lastHostDisplayID = placement.hostDisplay?.id
            lastCornerMargins = placement.cornerMargins
            return setStage(
                id: reusable.id, mainID: refreshed.first(where: \.isMain)?.id, reused: true,
                msg: "Reused existing external virtual display '\(reusable.name ?? String(reusable.id))'.")
        case .fallbackKeepBehind(let reason):
            return setStage(
                mainID: expectedMainDisplayID, degraded: reason,
                msg: "Virtual stage unavailable (\(reason.rawValue)), degraded to keep_behind.")
        case .createSingleStage(let main, let size, let origin):
            existingMain = main
            primarySize = nil
            stageSize = size
            stageOrigin = origin
        case .createHeadlessPair(let pSize, let size, let origin):
            existingMain = nil
            primarySize = pSize
            stageSize = size
            stageOrigin = origin
        }
        let placeholders =
            (existingMain == nil) ? refreshed.filter(StageTopologyPlanner.isHeadlessPlaceholderDisplay) : []
        let placeholderIDs = Set(placeholders.map(\.id))
        var fail: (StageFallbackReason, String)?
        do {
            if let primarySize {
                ownedPrimaryAllocation = try displayController.createVirtualDisplay(
                    VirtualDisplaySpec(
                        name: StageDisplayConstants.primaryDisplayName, width: Int(primarySize.width),
                        height: Int(primarySize.height), productID: StageDisplayConstants.gddPrimaryProductID,
                        vendorID: StageDisplayConstants.gddVendorID,
                        serialNumber: StageDisplayConstants.gddPrimarySerialNumber))
            }
            let stageSerial =
                (existingMain?.serialNumber == StageDisplayConstants.gddStageSerialNumber)
                ? (StageDisplayConstants.gddStageSerialNumber &+ 1) : StageDisplayConstants.gddStageSerialNumber
            ownedStageAllocation = try displayController.createVirtualDisplay(
                VirtualDisplaySpec(
                    name: StageDisplayConstants.stageDisplayName, width: Int(stageSize.width),
                    height: Int(stageSize.height), hiDPI: false, serialNumber: stageSerial))
            let mainID = existingMain?.id ?? ownedPrimaryAllocation!.displayID
            let mainOrigin = existingMain?.frame.origin ?? StagePoint(x: 0, y: 0)
            let stageID = ownedStageAllocation!.displayID
            let origins =
                [(mainID, mainOrigin), (stageID, stageOrigin)]
                + displayController.onlineDisplays().filter {
                    placeholderIDs.contains($0.id) && $0.id != mainID && $0.id != stageID
                }.enumerated().map {
                    ($1.id, StagePoint(x: -($1.frame.width > 0 ? $1.frame.width : 1920) * Double($0 + 1), y: 0))
                }
            fail = await configureAndProtectMain(
                origins, mainID: mainID, mainOrigin: mainOrigin, stageID: stageID, stageOrigin: stageOrigin)
            if fail == nil {
                lastAttachedEdge = placement.attachedEdge
                lastHostDisplayID = placement.hostDisplay?.id ?? mainID
                lastCornerMargins = placement.cornerMargins
                let edgeDesc = placement.attachedEdge?.rawValue ?? "diagonal_corner"
                return setStage(
                    id: stageID, mainID: mainID,
                    msg: ownedPrimaryAllocation != nil
                        ? "Created headless primary + virtual stage display pair."
                        : "Created adaptive virtual stage display (\(Int(stageSize.width))x\(Int(stageSize.height)), edge=\(edgeDesc)) at (\(Int(stageOrigin.x)), \(Int(stageOrigin.y)))."
                )
            }
        } catch {
            fail = (.displayConfigurationFailed, "Virtual display creation failed: \(error.localizedDescription)")
        }
        return await teardownOwned(
            mainID: expectedMainDisplayID, degraded: fail!.0, restorePlaceholders: placeholders, settle: true,
            preserveOwnedPrimary: (primarySize == nil) && !hasUsableNonOwnedDisplay(in: refreshed)
                && ownedPrimaryAllocation != nil, msg: fail!.1)
    }

    public func parkGeminiWindow(respectRecallHold: Bool = false, visibleAreaRatio: Double? = nil) async -> StageOutcome
    {
        let prefs = reloadStagePrefsIfStored()
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame { _ = recordMainScreenWindowFrameIfValid(initialFrame) }
        if prefs.backend == .none {
            return outcome(
                ok: respectRecallHold,
                respectRecallHold
                    ? "Skipped automatic park because virtual stage is persistently disabled (backend=none)."
                    : "Virtual stage is persistently disabled (backend=none); run `gdd stage on` to re-enable.",
                code: respectRecallHold ? nil : "STAGE_DISABLED_BY_PREFS",
                state: .backgroundMain)
        }
        if respectRecallHold {
            if degradedReason == "manual_stage_off" {
                return outcome(
                    "Skipped automatic park because virtual stage was manually stopped (stage-off).",
                    state: .backgroundMain)
            }
            if let hold = recallHoldReason {
                return outcome(
                    "Skipped automatic park while primary-display recall hold is active (\(hold)).",
                    state: .pinnedForHuman)
            }
            if windowPositioner.isGeminiFrontmost() {
                return outcome(
                    "Skipped automatic park because Gemini.app is currently frontmost.",
                    state: Self.isParked(initialFrame, on: isolatedStage(in: displayController.onlineDisplays()))
                        ? .cloakedOnStage : .foregroundMain)
            }
            if let ratio = visibleAreaRatio, ratio >= Self.sideBySideVisibleRatioThreshold, let cur = initialFrame,
                primaryOrRecallMain(in: displayController.onlineDisplays())?.frame.contains(cur.center) == true
            {
                return outcome(
                    String(
                        format: "Skipped automatic park for side-by-side reference (visibleAreaRatio=%.2f >= %.2f).",
                        ratio, Self.sideBySideVisibleRatioThreshold), state: .backgroundMain)
            }
        }
        recallHoldReason = nil
        let ensureResp = await ensureStage(requestedWindowSize: initialFrame?.size)
        guard ensureResp.ok else { return ensureResp }
        guard let winFrame = windowPositioner.readGeminiWindowFrame() ?? initialFrame else {
            return outcome(
                ok: false, "Gemini.app has no accessible main window to park.", code: "GEMINI_WINDOW_UNAVAILABLE")
        }
        let liveDisplays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: liveDisplays)
        let liveMain = mainDisplay(in: liveDisplays)
        guard let stageDisplay = isolatedStage(in: liveDisplays), !stageDisplay.isMain, stageDisplay.id != liveMain?.id,
            liveDisplays.count >= 2
        else {
            return setStage(
                mainID: liveMain?.id ?? expectedMainDisplayID, degraded: .stageBecameMainDisplay,
                msg: "Virtual stage display collided with main display; degraded to keep_behind.")
        }
        if Self.isParked(winFrame, on: stageDisplay) {
            return outcome("Gemini.app window is already parked on virtual stage.", state: .cloakedOnStage)
        }
        let parked = await relocateWindow(initialFrame: winFrame, stageFrame: stageDisplay.frame)
        degradedReason = parked ? nil : StageFallbackReason.windowParkVerificationFailed.rawValue
        return outcome(
            ok: parked,
            parked
                ? "Parked and verified Gemini.app window on virtual stage."
                : "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            code: degradedReason, state: parked ? .cloakedOnStage : .degradedKeepBehind)
    }

    public func recallGeminiWindow(reason: String? = nil) async -> StageOutcome {
        await bringWindowToMain(summonSource: nil, reason: reason)
    }

    public func summonToMainDisplay(source: String = "summon") async -> StageOutcome {
        await bringWindowToMain(summonSource: source, reason: nil)
    }

    @discardableResult
    public func summonToMainDisplayPreservingRecallHold(source: String) async -> StageOutcome {
        if let existingHold = recallHoldReason {
            return await recallGeminiWindow(reason: existingHold)
        }
        return await summonToMainDisplay(source: source)
    }

    @discardableResult
    public func summonIfFrontmostAndParkedWhileIdle(
        source: String = "foreground_parked_fallback"
    ) async -> StageOutcome? {
        guard activeMode == .virtualStage,
            !isWindowTransactionInFlight,
            automationState.probeState() == .idle,
            windowPositioner.isGeminiFrontmost()
        else { return nil }
        let displays = displayController.onlineDisplays()
        guard let stageDisp = isolatedStage(in: displays),
            let winFrame = windowPositioner.readGeminiWindowFrame()
        else { return nil }
        let onStage = Self.isParked(winFrame, on: stageDisp) || stageDisp.frame.contains(winFrame.center)
        guard onStage else { return nil }
        if let existingHold = recallHoldReason {
            return await recallGeminiWindow(reason: existingHold)
        }
        return await summonToMainDisplay(source: source)
    }

    public func releaseRecallHold(reason: String? = nil) -> StageOutcome {
        if let f = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty, let h = recallHoldReason, h != f
        {
            return outcome("Recall hold '\(h)' did not match '\(f)', hold retained.")
        }
        recallHoldReason = nil
        return outcome(
            "Released primary-display recall hold.",
            state: statusSnapshot(daemonRunning: daemonPID != nil).isGeminiParked
                ? .cloakedOnStage : resolvedUnparkedState())
    }

    @discardableResult public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageOutcome {
        setSleepPaused(false)
        var actions: [String] = []
        var displays = displayController.onlineDisplays()
        if activeStageDisplayID != nil, activeStage(in: displays) == nil {
            if let ownedPrimary = ownedPrimaryAllocation, !hasUsableNonOwnedDisplay(in: displays),
                let pDisp = displays.first(where: { $0.id == ownedPrimary.displayID })
            {
                if let staleStage = ownedStageAllocation {
                    displayController.destroyVirtualDisplay(token: staleStage.token)
                }
                ownedStageAllocation = nil
                setStage(mainID: pDisp.id, degraded: .stageBecameMainDisplay)
            } else {
                await teardownOwned(
                    mainID: expectedMainDisplayID,
                    preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil)
            }
            actions = ["invalidated_offline_stage"]
            displays = displayController.onlineDisplays()
        }
        if let stageDisp = activeStage(in: displays), isolatedStage(in: displays) == nil {
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let wasParked = shouldTreatWindowAsParked(winFrame: winBefore, on: stageDisp)
            let resolved = await resolveStageMainCollision(
                stageDisp: stageDisp, displays: displays,
                targetSize: winBefore?.size ?? StageDisplayConstants.defaultWindowSize, wasParked: wasParked,
                winBefore: winBefore)
            actions.append(resolved.action)
            displays = displayController.onlineDisplays()
        }
        if let ownedPrimary = ownedPrimaryAllocation {
            let physicalOthers = displays.filter {
                $0.id != ownedPrimary.displayID && $0.id != activeStageDisplayID
                    && $0.id != ownedStageAllocation?.displayID
                    && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
            }
            if let preferredPhysical = physicalOthers.first(where: \.isMain) ?? physicalOthers.first(where: \.isBuiltin)
                ?? physicalOthers.first
            {
                let pDispBefore = displays.first(where: { $0.id == ownedPrimary.displayID })
                let stageBefore = isolatedStage(in: displays)
                let winBeforePromote = windowPositioner.readGeminiWindowFrame()
                let wasOnOwnedPrimary =
                    winBeforePromote.map { w in
                        (pDispBefore.map { Self.isWindowOnDisplay(w, $0) } ?? false)
                            && !(stageBefore.map { Self.isWindowOnDisplay(w, $0) } ?? false)
                    } ?? false
                if pDispBefore?.isMain == true || displayController.mainDisplayID() == ownedPrimary.displayID {
                    let origins =
                        [(preferredPhysical.id, StagePoint(x: 0, y: 0))]
                        + (pDispBefore != nil
                            ? [
                                (
                                    ownedPrimary.displayID,
                                    StagePoint(x: max(1920.0, preferredPhysical.frame.width), y: 0)
                                )
                            ] : [])
                    try? displayController.configureDisplayOrigins(origins)
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                    for _ in 0..<maxMainDisplayCorrections
                    where displayController.mainDisplayID() == ownedPrimary.displayID {
                        try? displayController.configureDisplayOrigins(origins)
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                    }
                }
                let liveMainID = displayController.mainDisplayID()
                if liveMainID != ownedPrimary.displayID {
                    let postDisplays = displayController.onlineDisplays()
                    let refreshedPhysical = postDisplays.filter {
                        $0.id != ownedPrimary.displayID && $0.id != activeStageDisplayID
                            && $0.id != ownedStageAllocation?.displayID
                            && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
                    }
                    if let curWin = windowPositioner.readGeminiWindowFrame() ?? winBeforePromote,
                        (wasOnOwnedPrimary
                            || (postDisplays.first(where: { $0.id == ownedPrimary.displayID }).map {
                                Self.isWindowOnDisplay(curWin, $0)
                            } ?? false)), !refreshedPhysical.isEmpty
                    {
                        _ = await rescueToMainIfPossible(curWin, from: refreshedPhysical, excludingOwned: true)
                    }
                    displayController.destroyVirtualDisplay(token: ownedPrimary.token)
                    let newMainID =
                        refreshedPhysical.first(where: { $0.id == liveMainID })?.id ?? refreshedPhysical.first(
                            where: \.isMain)?.id ?? refreshedPhysical.first?.id ?? preferredPhysical.id
                    ownedPrimaryAllocation = nil
                    expectedMainDisplayID = newMainID
                    cursorFenceSync.withLock {
                        $0.generation = $0.generation &+ 1
                        $0.ownedPrimaryDisplayID = nil
                        $0.expectedMainDisplayID = newMainID
                    }
                    if degradedReason != nil, degradedReason != "manual_stage_off" {
                        degradedReason = nil
                        if windowState == .degradedKeepBehind { windowState = resolvedUnparkedState() }
                    }
                    actions.append("retired_promoted_primary_after_physical_reconnect")
                    displays = displayController.onlineDisplays()
                }
            }
        }
        if let stageDisp = isolatedStage(in: displays) {
            let stageID = stageDisp.id
            let others = displays.filter { $0.id != stageID }
            let isOverlapping = others.contains(where: { $0.frame.intersects(stageDisp.frame) })
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let onStage = winBefore.map { Self.isWindowOnDisplay($0, stageDisp) } ?? false
            let wasParked = shouldTreatWindowAsParked(winFrame: winBefore, on: stageDisp) && onStage

            if let ownedStage = ownedStageAllocation, ownedStage.displayID == stageID {
                let targetWinSize = winBefore?.size ?? StageDisplayConstants.defaultWindowSize
                let nonOwned = displays.filter {
                    $0.id != stageID && $0.id != ownedPrimaryAllocation?.displayID
                }
                let placementHosts: [DisplayInfo] =
                    if hasUsableNonOwnedDisplay(in: nonOwned) {
                        nonOwned
                    } else if let primaryAlloc = ownedPrimaryAllocation,
                        let primaryDisp = displays.first(where: { $0.id == primaryAlloc.displayID })
                    {
                        [primaryDisp]
                    } else {
                        nonOwned
                    }
                let desiredPlacement = StageTopologyPlanner.resolvePlacement(
                    displays: placementHosts, windowSize: targetWinSize, preferReuseExternal: false,
                    virtualDisplayAvailable: true,
                    context: currentPlacementContext(for: placementHosts))
                let migrationTarget: (mainID: UInt32, mainOrigin: StagePoint, size: StageSize, origin: StagePoint)? =
                    switch desiredPlacement.action {
                    case .createSingleStage(let mainDisp, let sz, let orig):
                        (mainDisp.id, mainDisp.frame.origin, sz, orig)
                    case .createHeadlessPair(_, let sz, let orig):
                        (ownedPrimaryAllocation?.displayID ?? expectedMainDisplayID ?? others.first?.id).map {
                            ($0, StagePoint(x: 0, y: 0), sz, orig)
                        }
                    default: nil
                    }
                if let mt = migrationTarget {
                    let sizeChanged =
                        abs(stageDisp.frame.width - mt.size.width) > 1.0
                        || abs(stageDisp.frame.height - mt.size.height) > 1.0
                    let originChanged =
                        abs(stageDisp.frame.x - mt.origin.x) > 1.0 || abs(stageDisp.frame.y - mt.origin.y) > 1.0
                    if isOverlapping || sizeChanged || originChanged {
                        if sizeChanged {
                            try? displayController.reconfigureVirtualDisplay(
                                token: ownedStage.token, width: Int(mt.size.width),
                                height: Int(mt.size.height), refreshRate: 60.0, hiDPI: false)
                            await sleepIfNeeded(topologySettleDelayNanoseconds)
                        }
                        if let fail = await configureAndProtectMain(
                            [(mt.mainID, mt.mainOrigin), (stageID, mt.origin)],
                            mainID: mt.mainID, mainOrigin: mt.mainOrigin,
                            stageID: stageID, stageOrigin: mt.origin)
                        {
                            if isOverlapping || fail.0 == .usurpedMainDisplayRollback {
                                await teardownOwned(
                                    mainID: expectedMainDisplayID, degraded: fail.0,
                                    rescue: (onStage, winBefore, others), settle: true,
                                    preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays)
                                        && ownedPrimaryAllocation != nil)
                                actions.append(
                                    fail.0 == .usurpedMainDisplayRollback
                                        ? "destroyed_usurping_stage" : "destroyed_unrelocatable_stage")
                            }
                        } else {
                            lastAttachedEdge = desiredPlacement.attachedEdge
                            lastHostDisplayID = desiredPlacement.hostDisplay?.id ?? mt.mainID
                            lastCornerMargins = desiredPlacement.cornerMargins
                            let syncedEdge = lastAttachedEdge
                            let syncedHost = lastHostDisplayID
                            cursorFenceSync.withLock {
                                $0.generation = $0.generation &+ 1
                                $0.attachedEdge = syncedEdge
                                $0.hostDisplayID = syncedHost
                            }
                            actions.append(isOverlapping ? "relocated_overlapping_stage" : "migrated_stage_in_place")
                            if wasParked, let rel = activeStage(in: displayController.onlineDisplays()),
                                let w = windowPositioner.readGeminiWindowFrame() ?? winBefore
                            {
                                let moved = await relocateWindow(initialFrame: w, stageFrame: rel.frame)
                                if moved {
                                    windowState = .cloakedOnStage
                                } else {
                                    degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
                                    windowState = .degradedKeepBehind
                                }
                            }
                        }
                    } else {
                        lastAttachedEdge = desiredPlacement.attachedEdge
                        lastHostDisplayID = desiredPlacement.hostDisplay?.id ?? mt.mainID
                        lastCornerMargins = desiredPlacement.cornerMargins
                    }
                } else if isOverlapping {
                    await teardownOwned(
                        mainID: expectedMainDisplayID, degraded: .displayConfigurationFailed,
                        rescue: (onStage, winBefore, others), settle: true,
                        preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil)
                    actions.append("destroyed_unrelocatable_stage")
                }
            } else if isOverlapping {
                if ownedStageAllocation?.displayID == stageID,
                    let mainDisp = others.first(where: \.isMain) ?? others.first
                {
                    let newOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
                        avoiding: others, fallbackMain: mainDisp.frame)
                    if let fail = await configureAndProtectMain(
                        [(mainDisp.id, mainDisp.frame.origin), (stageID, newOrigin)], mainID: mainDisp.id,
                        mainOrigin: mainDisp.frame.origin, stageID: stageID, stageOrigin: newOrigin)
                    {
                        await teardownOwned(
                            mainID: expectedMainDisplayID, degraded: fail.0, rescue: (onStage, winBefore, others),
                            settle: true,
                            preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays)
                                && ownedPrimaryAllocation != nil)
                        actions.append(
                            fail.0 == .usurpedMainDisplayRollback
                                ? "destroyed_usurping_stage" : "destroyed_unrelocatable_stage")
                    } else {
                        actions.append("relocated_overlapping_stage")
                        if wasParked, let rel = activeStage(in: displayController.onlineDisplays()),
                            let w = windowPositioner.readGeminiWindowFrame()
                        {
                            let moved = await relocateWindow(initialFrame: w, stageFrame: rel.frame)
                            if moved {
                                windowState = .cloakedOnStage
                            } else {
                                degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
                                windowState = .degradedKeepBehind
                            }
                        }
                    }
                } else {
                    setStage(mainID: expectedMainDisplayID)
                    actions.append("detached_overlapping_external_stage")
                    if onStage, await rescueToMainIfPossible(winBefore, from: others, excludingOwned: false) != nil {
                        actions.append("rescued_from_overlapping_external_stage")
                    }
                }
            }
            displays = displayController.onlineDisplays()
        }
        let onlineFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        if let w = windowPositioner.readGeminiWindowFrame(), !onlineFrames.isEmpty,
            StageTopologyPlanner.isWindowOffscreen(windowFrame: w, onlineDisplayFrames: onlineFrames),
            let ok = await rescueToMainIfPossible(w, from: displays, excludingOwned: false)
        {
            actions.append(ok ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
        }
        refreshCursorFenceGeometry()
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        return outcome(
            "Reconciled stage topology after '\(reason)' (\(actions.isEmpty ? "no_change" : actions.joined(separator: ",")))."
        )
    }

    public func shutdown(reason: String = "daemon_shutdown", manualStageOff: Bool = false) async -> StageOutcome {
        let displays = displayController.onlineDisplays()
        let ownedStageID = ownedStageAllocation?.displayID
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let preservePrimary = manualStageOff && !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil
        let isOnStage =
            winFrame.flatMap { w in
                (activeStageDisplayID ?? ownedStageID).flatMap { id in displays.first(where: { $0.id == id }) }.map {
                    Self.isWindowOnDisplay(w, $0)
                }
            } ?? false
        let surviving = displays.filter {
            $0.id != ownedStageID && (preservePrimary || $0.id != ownedPrimaryAllocation?.displayID)
                && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
        }.map(\.frame)
        var recalled = true
        if isOnStage
            || (winFrame != nil && !surviving.isEmpty
                && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame!, onlineDisplayFrames: surviving)),
            let ok = await rescueToMainIfPossible(winFrame, from: displays, excludingOwned: !preservePrimary)
        {
            recalled = ok
        }
        await teardownOwned(
            mainID: preservePrimary ? ownedPrimaryAllocation?.displayID : nil, clearHold: true,
            preserveOwnedPrimary: preservePrimary)
        degradedReason = manualStageOff ? "manual_stage_off" : nil
        windowState = .backgroundMain
        return outcome(
            ok: recalled,
            recalled
                ? "Recalled Gemini.app window to primary display and stopped virtual stage (\(reason))."
                : "Stopped virtual stage (\(reason)), Gemini.app window recall could not be verified.",
            code: recalled ? nil : "WINDOW_RECALL_VERIFICATION_FAILED", running: manualStageOff ? nil : false)
    }

    private func maybeHotUpgradeCursorWallIfTrusted(displays: [DisplayInfo]) {
        guard stagePrefs.cursorWall else { return }
        let (diag, upgrader) = cursorFenceSync.withLock { ($0.wallDiagnostics, $0.upgradeWallIfNeeded) }
        guard diag.backend == .nseventFallback, !diag.isTripped, let upgrader else { return }
        guard readEnvironment(for: displays).axTrusted else { return }
        upgrader()
    }

    nonisolated internal func unregisterFenceSubscriber(
        _ id: UUID, clearingSink: Bool = false
    ) {
        cursorFenceSync.withLock { s in
            _ = s.subscribers.remove(id)
            if clearingSink && s.subscribers.isEmpty {
                s.fastSnapshotSink = nil
                s.upgradeWallIfNeeded = nil
                s.wallDiagnostics = CursorWallDiagnosticState()
            }
        }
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

    nonisolated fileprivate var currentFenceGeometry: CursorFenceGeometry? { cursorFenceSync.withLock { $0.geometry } }
    nonisolated internal var currentFastSnapshot: CursorWallFastSnapshot {
        let s = cursorFenceSync.withLock { ($0.geometry, $0.stagePrefs, $0.sleepPaused) }
        return CursorWallFastSnapshot(
            geometry: s.2 ? nil : s.0,
            cursorWallEnabled: s.1.cursorWall && !s.2,
            passthroughHotkey: s.1.passthroughHotkey)
    }
    nonisolated internal var cursorFenceObserverCountForTesting: Int {
        cursorFenceSync.withLock { $0.subscribers.count }
    }

    nonisolated internal func refreshCursorFenceGeometry(adding: UUID? = nil, resetCircuitBreaker: Bool = false) {
        let snap = cursorFenceSync.withLock {
            (
                $0.activeMode, $0.reusedExternalDisplay, $0.stageDisplayID, $0.ownedPrimaryDisplayID,
                $0.expectedMainDisplayID, $0.attachedEdge, $0.hostDisplayID, $0.stagePrefs, $0.sleepPaused,
                $0.generation
            )
        }
        let fresh = computeCursorFenceGeometry(
            activeMode: snap.0, reused: snap.1, stageID: snap.2, ownedPrimaryID: snap.3,
            expectedMainID: snap.4, attachedEdgeHint: snap.5, hostIDHint: snap.6)
        let sinkAndFast = cursorFenceSync.withLock { s -> ((@Sendable (CursorWallFastSnapshot, Bool) -> Void)?, CursorWallFastSnapshot) in
            if let adding { s.subscribers.insert(adding) }
            if s.generation == snap.9 { s.geometry = fresh }
            let fast = CursorWallFastSnapshot(
                geometry: s.sleepPaused ? nil : s.geometry,
                cursorWallEnabled: s.stagePrefs.cursorWall && !s.sleepPaused,
                passthroughHotkey: s.stagePrefs.passthroughHotkey)
            return (s.fastSnapshotSink, fast)
        }
        sinkAndFast.0?(sinkAndFast.1, resetCircuitBreaker)
    }

    private nonisolated func computeCursorFenceGeometry(
        activeMode: StageMode, reused: Bool, stageID: UInt32?, ownedPrimaryID: UInt32?,
        expectedMainID: UInt32?, attachedEdgeHint: StageAttachedEdge?, hostIDHint: UInt32?
    ) -> CursorFenceGeometry? {
        guard activeMode == .virtualStage, !reused, let stageID else { return nil }
        let displays = displayController.onlineDisplays()
        // Pause cursor air-wall when zero real physical displays are online (e.g. headless pair or clamshell transition).
        let physicalDisplays = StageTopologyPlanner.extractPhysicalDisplays(
            from: displays, excludingIDs: Set([stageID, ownedPrimaryID].compactMap { $0 }))
        guard !physicalDisplays.isEmpty,
            let stageDisp = displays.first(where: { $0.id == stageID && !$0.isMain }),
            let mainDisp = physicalDisplays.first(where: \.isMain)
                ?? expectedMainID.flatMap({ id in physicalDisplays.first(where: { $0.id == id }) })
                ?? physicalDisplays.first,
            stageDisp.frame.width > 0, stageDisp.frame.height > 0,
            mainDisp.frame.width > 0, mainDisp.frame.height > 0
        else { return nil }

        let otherPhysFrames = physicalDisplays.compactMap {
            ($0.id != mainDisp.id && $0.frame.width > 0 && $0.frame.height > 0) ? $0.frame : nil
        }
        let allPhysFrames = [mainDisp.frame] + otherPhysFrames
        let inferred = StageTopologyPlanner.inferAttachedEdge(stageFrame: stageDisp.frame, hostFrames: allPhysFrames)
        let hostFrame =
            inferred?.hostFrame
            ?? hostIDHint.flatMap({ hid in physicalDisplays.first(where: { $0.id == hid })?.frame })
            ?? mainDisp.frame
        let edge = inferred?.edge ?? attachedEdgeHint ?? .diagonalCorner
        return CursorFenceGeometry(
            stageFrame: stageDisp.frame, mainFrame: mainDisp.frame,
            otherPhysicalFrames: otherPhysFrames, attachedEdge: edge, hostFrame: hostFrame)
    }

    private func mainDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first(where: \.isMain) ?? displays.first
    }

    private func activeStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        activeStageDisplayID.flatMap { id in displays.first(where: { $0.id == id }) }
    }

    private func isolatedStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        guard displays.count >= 2, let stage = activeStage(in: displays), !stage.isMain,
            stage.id != mainDisplay(in: displays)?.id
        else { return nil }
        return stage
    }

    private func createStageOnPromotedPrimary(
        _ primaryDisp: DisplayInfo, targetSize: StageSize, wasParked: Bool, winBefore: StageRect?
    ) async -> (created: Bool, outcome: StageOutcome) {
        guard displayController.isVirtualDisplayAvailable else {
            return (
                false,
                setStage(
                    mainID: primaryDisp.id, degraded: .stageBecameMainDisplay,
                    msg:
                        "Virtual stage became sole main display and virtual display API is unavailable; preserved main display and degraded to keep_behind."
                )
            )
        }
        let resolved = StageTopologyPlanner.resolvePlacement(
            displays: [primaryDisp], windowSize: targetSize, preferReuseExternal: false,
            virtualDisplayAvailable: true, context: currentPlacementContext(for: [primaryDisp]))
        let stageSize: StageSize
        let stageOrigin: StagePoint
        let attachedEdge: StageAttachedEdge
        let cornerMargins: StageCornerMargins
        switch resolved.action {
        case .createSingleStage(_, let sz, let orig):
            (stageSize, stageOrigin) = (sz, orig)
            attachedEdge = resolved.attachedEdge ?? .diagonalCorner
            cornerMargins = resolved.cornerMargins ?? StageCornerMargins()
        case .createHeadlessPair(_, let sz, let orig):
            (stageSize, stageOrigin) = (sz, orig)
            attachedEdge = resolved.attachedEdge ?? .diagonalCorner
            cornerMargins = resolved.cornerMargins ?? StageCornerMargins()
        default:
            stageSize = StageTopologyPlanner.computeStageSize(windowSize: targetSize)
            stageOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
                avoiding: [primaryDisp], fallbackMain: primaryDisp.frame)
            attachedEdge = .diagonalCorner
            cornerMargins = StageCornerMargins()
        }
        let stageSerial =
            (primaryDisp.serialNumber == StageDisplayConstants.gddStageSerialNumber)
            ? (StageDisplayConstants.gddStageSerialNumber &+ 1) : StageDisplayConstants.gddStageSerialNumber
        var createdAlloc: VirtualDisplayAllocation?
        do {
            let alloc = try displayController.createVirtualDisplay(
                VirtualDisplaySpec(
                    name: StageDisplayConstants.stageDisplayName, width: Int(stageSize.width),
                    height: Int(stageSize.height), hiDPI: false, serialNumber: stageSerial))
            createdAlloc = alloc
            if let fail = await configureAndProtectMain(
                [(primaryDisp.id, primaryDisp.frame.origin), (alloc.displayID, stageOrigin)], mainID: primaryDisp.id,
                mainOrigin: primaryDisp.frame.origin, stageID: alloc.displayID, stageOrigin: stageOrigin)
            {
                displayController.destroyVirtualDisplay(token: alloc.token)
                await sleepIfNeeded(topologySettleDelayNanoseconds)
                return (
                    false,
                    setStage(
                        mainID: primaryDisp.id,
                        degraded: fail.0 == .usurpedMainDisplayRollback
                            ? .usurpedMainDisplayRollback : .stageBecameMainDisplay,
                        msg: "Preserved sole main display after 2nd stage creation failed: \(fail.1)")
                )
            }
            ownedStageAllocation = alloc
            lastAttachedEdge = attachedEdge
            lastHostDisplayID = resolved.hostDisplay?.id ?? primaryDisp.id
            lastCornerMargins = cornerMargins
            let res = setStage(
                id: alloc.displayID, mainID: primaryDisp.id,
                msg: "Promoted sole display to primary and created isolated 2nd virtual stage display.")
            if wasParked, let newStage = isolatedStage(in: displayController.onlineDisplays()),
                let curWin = windowPositioner.readGeminiWindowFrame() ?? winBefore
            {
                let moved = await relocateWindow(initialFrame: curWin, stageFrame: newStage.frame)
                if moved {
                    windowState = .cloakedOnStage
                } else {
                    degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
                    windowState = .degradedKeepBehind
                }
                return (
                    true,
                    outcome(
                        ok: moved,
                        moved
                            ? "Promoted sole display to primary and migrated Gemini window to new virtual stage."
                            : "Promoted sole display to primary, but Gemini window migration to virtual stage failed verification.",
                        code: moved ? nil : degradedReason)
                )
            }
            return (true, res)
        } catch {
            if let createdAlloc { displayController.destroyVirtualDisplay(token: createdAlloc.token) }
            return (
                false,
                setStage(
                    mainID: primaryDisp.id, degraded: .stageBecameMainDisplay,
                    msg:
                        "Preserved sole main display after 2nd virtual stage creation failed: \(error.localizedDescription)"
                )
            )
        }
    }

    /// Resolves the remote/headless single-display collision where macOS promotes `GDD Virtual Stage`
    /// into the sole main display (e.g. ToDesk with physical monitor offline): never destroys the sole
    /// online display (which would black-screen remote desktop); instead promotes it in-place to
    /// `ownedPrimaryAllocation` and creates a second isolated diagonal stage, or degrades cleanly to `.keepBehind`.
    private func resolveStageMainCollision(
        stageDisp: DisplayInfo, displays: [DisplayInfo], targetSize: StageSize, wasParked: Bool, winBefore: StageRect?
    ) async -> (action: String, outcome: StageOutcome) {
        let others = displays.filter { $0.id != stageDisp.id }
        let hasSeparateOwnedPrimary =
            ownedPrimaryAllocation.map { p in others.contains(where: { $0.id == p.displayID }) } ?? false
        if !hasUsableNonOwnedDisplay(in: others), !hasSeparateOwnedPrimary {
            if let owned = ownedStageAllocation, owned.displayID == stageDisp.id {
                if let oldPrimary = ownedPrimaryAllocation, oldPrimary.displayID != owned.displayID {
                    displayController.destroyVirtualDisplay(token: oldPrimary.token)
                }
                ownedPrimaryAllocation = owned
                ownedStageAllocation = nil
            }
            setStage(mainID: stageDisp.id)
            let built = await createStageOnPromotedPrimary(
                stageDisp, targetSize: targetSize, wasParked: wasParked, winBefore: winBefore)
            return (
                built.created
                    ? "promoted_stage_to_primary_and_created_stage" : "preserved_sole_main_degraded_keep_behind",
                built.outcome
            )
        }
        let targetMain =
            expectedMainDisplayID.flatMap { id in
                others.first(where: { $0.id == id && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0) })
            } ?? others.first(where: { !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0) }) ?? others.first!
        var restoredOthers = others
        if let idx = restoredOthers.firstIndex(where: { $0.id == targetMain.id }) {
            restoredOthers[idx].frame.x = 0
            restoredOthers[idx].frame.y = 0
            restoredOthers[idx].isMain = true
        }
        let placement = StageTopologyPlanner.resolvePlacement(
            displays: restoredOthers, windowSize: targetSize, preferReuseExternal: false,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            context: currentPlacementContext(for: restoredOthers))
        let stageOrigin: StagePoint =
            switch placement.action {
            case .createSingleStage(_, let desiredSize, let desiredOrigin):
                {
                    if let ownedStage = ownedStageAllocation, ownedStage.displayID == stageDisp.id,
                        ownedPrimaryAllocation == nil,
                        abs(stageDisp.frame.width - desiredSize.width) > 1.0
                            || abs(stageDisp.frame.height - desiredSize.height) > 1.0
                    {
                        try? displayController.reconfigureVirtualDisplay(
                            token: ownedStage.token, width: Int(desiredSize.width), height: Int(desiredSize.height),
                            refreshRate: 60.0, hiDPI: false)
                    }
                    return desiredOrigin
                }()
            default:
                StageTopologyPlanner.computeDiagonalStageOrigin(
                    avoiding: restoredOthers,
                    fallbackMain: StageRect(origin: StagePoint(x: 0, y: 0), size: targetMain.frame.size))
            }
        if await configureAndProtectMain(
            [(targetMain.id, StagePoint(x: 0, y: 0)), (stageDisp.id, stageOrigin)], mainID: targetMain.id,
            mainOrigin: StagePoint(x: 0, y: 0), stageID: stageDisp.id, stageOrigin: stageOrigin) == nil
        {
            lastAttachedEdge = placement.attachedEdge
            lastHostDisplayID = placement.hostDisplay?.id ?? targetMain.id
            lastCornerMargins = placement.cornerMargins
            var res = setStage(
                id: stageDisp.id, mainID: targetMain.id, reused: reusedExternalDisplay,
                msg: "Restored primary display and kept virtual stage isolated.")
            if wasParked, let newStage = isolatedStage(in: displayController.onlineDisplays()),
                let curWin = windowPositioner.readGeminiWindowFrame() ?? winBefore
            {
                let moved = await relocateWindow(initialFrame: curWin, stageFrame: newStage.frame)
                if !moved { degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue }
                res = outcome(
                    ok: moved,
                    moved
                        ? "Restored primary display and kept Gemini window parked on virtual stage."
                        : "Restored primary display, but Gemini window move onto virtual stage failed verification.",
                    code: moved ? nil : degradedReason, state: moved ? .cloakedOnStage : .degradedKeepBehind)
            }
            return ("restored_non_stage_main_display", res)
        }
        if ownedStageAllocation?.displayID == stageDisp.id {
            let out = await teardownOwned(
                mainID: targetMain.id, degraded: .usurpedMainDisplayRollback, rescue: (wasParked, winBefore, others),
                settle: true,
                preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil,
                msg: "Stage usurped main display and could not restore primary; rolled back owned stage.")
            return ("destroyed_usurping_stage", out)
        }
        if wasParked { _ = await rescueToMainIfPossible(winBefore, from: others, excludingOwned: false) }
        return (
            "detached_main_colliding_external_stage",
            setStage(
                mainID: targetMain.id, degraded: .stageBecameMainDisplay,
                msg: "External stage became main display; detached and degraded to keep_behind.")
        )
    }

    private func primaryOrRecallMain(in displays: [DisplayInfo]) -> DisplayInfo? {
        selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) ?? displays.first(where: \.isMain)
    }

    private static func isParked(_ win: StageRect?, on stage: DisplayInfo?) -> Bool {
        (win != nil && stage != nil)
            && StageTopologyPlanner.isWindowFullyContained(
                win!, within: stage!.frame, inset: StageTopologyPlanner.safeWindowInset)
    }

    private static func isWindowOnDisplay(_ win: StageRect, _ disp: DisplayInfo) -> Bool {
        StageTopologyPlanner.isWindowFullyContained(
            win, within: disp.frame, inset: StageTopologyPlanner.safeWindowInset) || disp.frame.intersects(win)
    }

    @discardableResult private func saveMainFrame(_ frame: StageRect) -> Bool {
        transientClampedMainFrame = nil
        lastMainScreenFrame = frame
        _ = prefsStore?.saveLastMainScreenFrame(frame)
        return true
    }

    private func outcome(
        ok: Bool = true, _ message: String? = nil, code: String? = nil, state: StageWindowState? = nil,
        running: Bool? = nil
    ) -> StageOutcome {
        if let state { windowState = state }
        return StageOutcome(
            ok: ok, status: statusSnapshot(daemonRunning: running ?? (daemonPID != nil)), message: message,
            errorCode: code)
    }

    @discardableResult private func setStage(
        id: UInt32? = nil, mainID: UInt32?, reused: Bool = false, degraded: StageFallbackReason? = nil,
        clearHold: Bool = false, msg: String? = nil
    ) -> StageOutcome {
        let mode: StageMode = (id != nil) ? .virtualStage : .keepBehind
        let isReused = (id != nil && reused)
        activeStageDisplayID = id
        expectedMainDisplayID = mainID
        reusedExternalDisplay = isReused
        activeMode = mode
        if id != nil {
            degradedReason = nil
            windowState = windowState == .degradedKeepBehind ? .backgroundMain : windowState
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
        let ownedPrimaryID = ownedPrimaryAllocation?.displayID
        let edgeHint = lastAttachedEdge
        let hostHint = lastHostDisplayID
        let marginsHint = lastCornerMargins
        let curPrefs = stagePrefs
        cursorFenceSync.withLock {
            $0.generation = $0.generation &+ 1
            $0.activeMode = mode
            $0.reusedExternalDisplay = isReused
            $0.stageDisplayID = id
            $0.ownedPrimaryDisplayID = ownedPrimaryID
            $0.expectedMainDisplayID = mainID
            $0.attachedEdge = edgeHint
            $0.hostDisplayID = hostHint
            $0.cornerMargins = marginsHint
            $0.stagePrefs = curPrefs
        }
        refreshCursorFenceGeometry()
        return (msg != nil)
            ? outcome(ok: degraded == nil, msg, code: degraded?.rawValue) : StageOutcome(ok: degraded == nil)
    }

    private func resolvedUnparkedState() -> StageWindowState {
        (recallHoldReason != nil)
            ? .pinnedForHuman
            : (windowPositioner.isGeminiFrontmost()
                ? .foregroundMain : ((degradedReason != nil) ? .degradedKeepBehind : .backgroundMain))
    }

    private func bringWindowToMain(summonSource: String?, reason: String?) async -> StageOutcome {
        let isSummon = (summonSource != nil)
        if isSummon {
            automationState.recordHumanSummon()
        } else {
            automationState.preemptBackgroundCleanup()
        }
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = summonSource ?? reason ?? "manual"
        let endState: StageWindowState = isSummon ? .foregroundMain : .pinnedForHuman
        recallHoldReason = isSummon ? nil : ((trimmed?.isEmpty == false) ? trimmed : "manual")
        var currentFrame = windowPositioner.readGeminiWindowFrame()
        if !isSummon, currentFrame == nil {
            return outcome("No open Gemini.app window requires recall.", state: .pinnedForHuman)
        }
        guard
            let targetMain = selectRecallTargetDisplay(
                from: displayController.onlineDisplays(), excludingOwnedForTeardown: false)
        else {
            return outcome(
                ok: false, "No online primary display available.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        if isSummon, currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }
        guard let winFrame = currentFrame else {
            return outcome("Summoned Gemini.app (\(tag)), no open window frame reported yet.", state: .foregroundMain)
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)
        if StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) {
            if isSummon { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            return outcome(
                isSummon
                    ? "Gemini.app window is already on primary display (\(tag))."
                    : "Recalled and verified Gemini.app window on primary display.", state: endState)
        }
        guard
            await relocateWindow(
                initialFrame: winFrame, targetMain: targetMain, revealFirst: isSummon, persistIfUnset: isSummon)
        else {
            return outcome(
                ok: false, "Failed to verify Gemini.app window move onto primary display (\(tag)).",
                code: isSummon ? "WINDOW_SUMMON_VERIFICATION_FAILED" : "WINDOW_RECALL_VERIFICATION_FAILED")
        }
        return outcome(
            isSummon
                ? "Summoned Gemini.app window to primary display (\(tag))."
                : "Recalled and verified Gemini.app window on primary display.", state: endState)
    }

    private func relocateWindow(
        initialFrame: StageRect, stageFrame: StageRect? = nil, targetMain: DisplayInfo? = nil,
        revealFirst: Bool = false, syncUnparked: Bool = false, persistIfUnset: Bool = false
    ) async -> Bool {
        let bounds = targetMain?.frame ?? stageFrame!
        let inset = (targetMain == nil) ? StageTopologyPlanner.safeWindowInset : 0.0
        let desired: StageRect? = targetMain.map { main in
            let vis =
                windowPositioner.visibleMainDisplayFrame().flatMap {
                    ($0.width > 0 && $0.height > 0 && $0.intersects(main.frame)) ? $0 : nil
                } ?? fallbackVisibleMainFrame(main.frame)
            let sz = StageSize(width: min(initialFrame.width, vis.width), height: min(initialFrame.height, vis.height))
            return StageTopologyPlanner.clampFrame(
                lastMainScreenFrame
                    ?? (main.frame.contains(initialFrame.center)
                        ? initialFrame
                        : StageRect(
                            origin: StageTopologyPlanner.computeRecallWindowOrigin(
                                mainFrame: main.frame, windowSize: sz), size: sz)),
                toVisibleMain: vis)
        }
        if let desired {
            transientClampedMainFrame =
                (lastMainScreenFrame != nil && !Self.approximatelyEqual(desired, lastMainScreenFrame!, tolerance: 2.0))
                ? desired : nil
        }
        let resizeMain =
            desired.map { abs($0.width - initialFrame.width) > 0.5 || abs($0.height - initialFrame.height) > 0.5 }
            ?? false
        var topClearance = (desired == nil && bounds.height > 440.0) ? max(inset, 38.0) : inset
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = DispatchTime.now().uptimeNanoseconds
        }
        var verified = false
        var curSize = initialFrame.size
        if let d = desired, abs(d.x - initialFrame.x) <= 1.0, abs(d.y - initialFrame.y) <= 1.0,
            StageTopologyPlanner.isWindowFullyContained(initialFrame, within: bounds, inset: 0.0)
        {
            if resizeMain { _ = windowPositioner.setGeminiWindowSize(d.size) }
            if revealFirst { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            verified = true
        }
        for attempt in 0..<maxWindowMoveAttempts where !verified {
            let maxSafe = StageSize(
                width: max(StageWindowPrefsStore.minimumValidWidth, bounds.width - inset * 2.0),
                height: max(StageWindowPrefsStore.minimumValidHeight, bounds.height - topClearance - inset))
            if let d = desired, resizeMain {
                _ = windowPositioner.setGeminiWindowSize(d.size)
            } else if desired == nil, curSize.width > maxSafe.width || curSize.height > maxSafe.height,
                windowPositioner.setGeminiWindowSize(
                    StageSize(width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height)))
            {
                curSize = StageSize(
                    width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height))
            }
            let targetOrigin: StagePoint
            if let d = desired {
                targetOrigin = d.origin
            } else {
                var parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(stageFrame: bounds, windowSize: curSize)
                let minStageY = bounds.minY + topClearance
                let maxStageY = max(bounds.minY + inset, bounds.maxY - inset - curSize.height)
                if parkOrigin.y < minStageY {
                    parkOrigin.y = min(minStageY, maxStageY)
                }
                targetOrigin = parkOrigin
            }
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if revealFirst && attempt == 0 { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame() {
                curSize = actual.size
                verified = StageTopologyPlanner.isWindowFullyContained(actual, within: bounds, inset: inset)
                if !verified, desired == nil {
                    let onStageHorizontally = actual.midX >= bounds.minX && actual.midX <= bounds.maxX
                    let observedTop = actual.minY - bounds.minY
                    if onStageHorizontally, observedTop > topClearance, observedTop <= 96.0,
                        observedTop < bounds.height - StageWindowPrefsStore.minimumValidHeight - inset
                    {
                        topClearance = ceil(observedTop)
                    }
                }
            }
        }
        if verified, syncUnparked { windowState = resolvedUnparkedState() }
        if verified, persistIfUnset, let desired, lastMainScreenFrame == nil,
            StageWindowPrefsStore.isValidMainScreenFrame(desired)
        {
            saveMainFrame(desired)
        }
        return verified
    }

    private func rescueToMainIfPossible(_ win: StageRect?, from displays: [DisplayInfo], excludingOwned: Bool) async
        -> Bool?
    {
        guard let win,
            let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: excludingOwned)
        else { return nil }
        return await relocateWindow(initialFrame: win, targetMain: targetMain, syncUnparked: true)
    }

    private func configureAndProtectMain(
        _ origins: [(displayID: UInt32, origin: StagePoint)], mainID: UInt32, mainOrigin: StagePoint, stageID: UInt32,
        stageOrigin: StagePoint
    ) async -> (StageFallbackReason, String)? {
        do { try displayController.configureDisplayOrigins(origins) } catch {
            return (.displayConfigurationFailed, "Display origin configuration failed: \(error.localizedDescription)")
        }
        await sleepIfNeeded(topologySettleDelayNanoseconds)
        for _ in 0..<maxMainDisplayCorrections where displayController.mainDisplayID() != mainID {
            try? displayController.configureDisplayOrigins([
                (mainID, StagePoint(x: 0, y: 0)),
                (stageID, StagePoint(x: stageOrigin.x - mainOrigin.x, y: stageOrigin.y - mainOrigin.y)),
            ])
            await sleepIfNeeded(topologySettleDelayNanoseconds)
        }
        return displayController.mainDisplayID() == mainID
            ? nil : (.usurpedMainDisplayRollback, "Virtual stage usurped main display, rolled back immediately.")
    }

    @discardableResult private func teardownOwned(
        mainID: UInt32?, degraded: StageFallbackReason? = nil, clearHold: Bool = false,
        rescue: (wasParked: Bool, fallback: StageRect?, candidates: [DisplayInfo])? = nil,
        restorePlaceholders: [DisplayInfo] = [], settle: Bool = false, preserveOwnedPrimary: Bool = false,
        msg: String? = nil
    ) async -> StageOutcome {
        let preservedID = preserveOwnedPrimary ? ownedPrimaryAllocation?.displayID : nil
        if let r = rescue, r.wasParked {
            let preferred =
                preservedID.flatMap { id in r.candidates.first(where: { $0.id == id }).map { [$0] } } ?? r.candidates
            _ = await rescueToMainIfPossible(
                windowPositioner.readGeminiWindowFrame() ?? r.fallback, from: preferred,
                excludingOwned: !preserveOwnedPrimary)
        }
        if preserveOwnedPrimary {
            if let stageToken = ownedStageAllocation?.token {
                displayController.destroyVirtualDisplay(token: stageToken)
            }
            ownedStageAllocation = nil
            if let preservedID, displayController.mainDisplayID() != preservedID {
                try? displayController.configureDisplayOrigins([(preservedID, StagePoint(x: 0, y: 0))])
            }
        } else {
            [ownedStageAllocation?.token, ownedPrimaryAllocation?.token].compactMap { $0 }.forEach {
                displayController.destroyVirtualDisplay(token: $0)
            }
            ownedStageAllocation = nil
            ownedPrimaryAllocation = nil
            if !restorePlaceholders.isEmpty {
                try? displayController.configureDisplayOrigins(restorePlaceholders.map { ($0.id, $0.frame.origin) })
            }
        }
        if settle { await sleepIfNeeded(topologySettleDelayNanoseconds) }
        return setStage(mainID: preservedID ?? mainID, degraded: degraded, clearHold: clearHold, msg: msg)
    }

    private func selectRecallTargetDisplay(from displays: [DisplayInfo], excludingOwnedForTeardown: Bool)
        -> DisplayInfo?
    {
        let excluded = Set(
            [
                activeStageDisplayID, ownedStageAllocation?.displayID,
                excludingOwnedForTeardown ? ownedPrimaryAllocation?.displayID : nil,
            ].compactMap { $0 })
        if let expectedMain = expectedMainDisplayID, !excluded.contains(expectedMain),
            let hit = displays.first(where: { $0.id == expectedMain })
        {
            return hit
        }
        return displays.first(where: { $0.isMain && !excluded.contains($0.id) }) ?? displays.first(where: {
            !excluded.contains($0.id) && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
        }) ?? (excludingOwnedForTeardown ? nil : displays.first(where: \.isMain))
    }

    private func sleepIfNeeded(_ nanoseconds: UInt64) async {
        if nanoseconds > 0 { try? await Task.sleep(nanoseconds: nanoseconds) }
    }

    private static func approximatelyEqual(_ a: StageRect, _ b: StageRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}

public enum StageActivationDecision: Sendable, Equatable {
    case summonImmediately(source: String, recordHumanSummon: Bool)
    case ignoreAndScheduleRecheck(afterMilliseconds: Int)
}

public enum StageActivationClassifier {
    public static let defaultClickRecencyThresholdSeconds: Double = 0.30, defaultDeferredRecheckMilliseconds: Int = 150,
        defaultDeferredRecheckScheduleMilliseconds: [Int] = [150, 350, 650, 1100, 1800]
    public static func classify(
        gateState: AutomationGateState, secondsSinceLastLeftClick: Double?, cursorLocation: StagePoint?,
        mainFrame: StageRect?, mainVisibleFrame: StageRect?, isCursorOverSystemSummonSurface: Bool = true,
        clickRecencyThresholdSeconds: Double = defaultClickRecencyThresholdSeconds,
        deferredRecheckMilliseconds: Int = defaultDeferredRecheckMilliseconds
    ) -> StageActivationDecision {
        if gateState == .idle { return .summonImmediately(source: "human_activate", recordHumanSummon: false) }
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
    ) -> Bool { gateState == .idle && isGeminiFrontmost && isGeminiParkedOnStage }
}

fileprivate let cgDisplayReconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
    guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
    StageEventMonitor.handleCGDisplayReconfigurationCallback(userInfo: userInfo)
}

@MainActor public final class StageEventMonitor {
    public nonisolated static let defaultCursorFenceDebounceNanoseconds: UInt64 = 12_000_000,
        defaultTopologyDebounceNanoseconds: UInt64 = 1_000_000_000,
        defaultDockReclickSettleNanoseconds: UInt64 = 80_000_000,
        defaultIdleFallbackDelayNanoseconds: UInt64 = UInt64(StageAutomationState.defaultTailDebounceMs + 40)
            * 1_000_000
    public nonisolated static let systemSummonSurfaceBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
    ]

    public nonisolated static func defaultWarpCursor(_ point: StagePoint) {
        _ = CGWarpMouseCursorPosition(point.cgPoint)
        _ = CGAssociateMouseAndMouseCursorPosition(1)
    }

    private enum TaskKey: Sendable { case recheck, frame, topology, dockReclick, idleFallback }

    private final class WeakCallbackBox: Sendable {
        private struct WeakRef: @unchecked Sendable { weak var value: StageEventMonitor? }
        private let lock: OSAllocatedUnfairLock<WeakRef>
        init(_ monitor: StageEventMonitor) { lock = OSAllocatedUnfairLock(initialState: WeakRef(value: monitor)) }
        var monitor: StageEventMonitor? {
            get { lock.withLock { $0.value } }
            set { lock.withLock { $0.value = newValue } }
        }
    }

    private struct CleanupState: @unchecked Sendable {
        var isStarted = false, workspaceTokens: [NSObjectProtocol] = [], appCenterTokens: [NSObjectProtocol] = [],
            fenceSubscriberID: UUID?, cursorWallController: CursorWallController?,
            leftClickMonitorToken: Any?, idleReleaseObserverID: UUID?
        var cgDisplayCallbackBoxPtr: UnsafeMutableRawPointer?, cgDisplayCallbackRegistered = false
        var axRegisteredNames: [String] = [], axObserver: AXObserver?, axObservedPID: pid_t?,
            axObservedAppHandle: AXElementHandle?, axCallbackBoxPtr: UnsafeMutableRawPointer?,
            tasks: [TaskKey: Task<Void, Never>] = [:]
    }

    private static let watchedAXNotifications = [
        kAXWindowCreatedNotification, kAXMainWindowChangedNotification, kAXWindowDeminiaturizedNotification,
        kAXMovedNotification, kAXResizedNotification,
    ]
    private nonisolated let manager: VirtualStageManager, automationState: StageAutomationState, axClient: AXClient,
        displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning
    private nonisolated let deferredRecheckScheduleMilliseconds: [Int],
        cursorFenceEnabled: Bool, cursorLocationProvider: @Sendable () -> StagePoint?,
        cursorWarpHandler: @Sendable (StagePoint) -> Void,
        uptimeNanosecondsProvider: @Sendable () -> UInt64,
        cursorFenceDebounceNanoseconds: UInt64,
        dockReclickSettleNanoseconds: UInt64,
        idleFallbackDelayNanoseconds: UInt64,
        systemSummonSurfaceResolver: @Sendable (StagePoint) -> Bool,
        dockReclickTargetResolver: @Sendable (StagePoint) -> Bool,
        allowLiveSessionEventTap: Bool,
        cleanupState = OSAllocatedUnfairLock<CleanupState>(initialState: CleanupState())

    public init(
        manager: VirtualStageManager, automationState: StageAutomationState = .shared,
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(), axClient: AXClient = AXClient(),
        deferredRecheckScheduleMilliseconds: [Int] = StageActivationClassifier
            .defaultDeferredRecheckScheduleMilliseconds,
        cursorFenceEnabled: Bool = true,
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        }, cursorWarpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor.defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        cursorFenceDebounceNanoseconds: UInt64 = StageEventMonitor.defaultCursorFenceDebounceNanoseconds,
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
        self.dockReclickSettleNanoseconds = dockReclickSettleNanoseconds
        self.idleFallbackDelayNanoseconds = idleFallbackDelayNanoseconds
        self.systemSummonSurfaceResolver =
            systemSummonSurfaceResolver ?? { Self.isCursorOverDockOrNotificationWindow(at: $0) }
        self.dockReclickTargetResolver =
            dockReclickTargetResolver
            ?? systemSummonSurfaceResolver
            ?? { Self.isCursorOverGeminiDockItem(at: $0) }
        self.allowLiveSessionEventTap = allowLiveSessionEventTap ?? (displayController is LiveSystemDisplayController)
    }

    fileprivate nonisolated static func handleCGDisplayReconfigurationCallback(userInfo: UnsafeMutableRawPointer) {
        let mon = Unmanaged<WeakCallbackBox>.fromOpaque(userInfo).takeUnretainedValue().monitor
        guard let mon else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { mon.syncCachesAndFence(reconcileReason: "cg_display_reconfigured") }
        } else {
            Task { @MainActor in mon.syncCachesAndFence(reconcileReason: "cg_display_reconfigured") }
        }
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
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        if let ptr = s.axCallbackBoxPtr { Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeRetainedValue().monitor = nil }
    }

    private nonisolated func detachAndTeardown(requireStarted: Bool) {
        var ex: CleanupState?
        cleanupState.withLockUnchecked { if !requireStarted || $0.isStarted { (ex, $0) = ($0, CleanupState()) } }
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
            !ex.workspaceTokens.isEmpty || !ex.appCenterTokens.isEmpty || ex.leftClickMonitorToken != nil
                || ex.cgDisplayCallbackBoxPtr != nil || ex.axObserver != nil || ex.axCallbackBoxPtr != nil
        else { return }
        if Thread.isMainThread {
            Self.performMainThreadCleanup(ex)
        } else {
            DispatchQueue.main.async { Self.performMainThreadCleanup(ex) }
        }
    }

    deinit { detachAndTeardown(requireStarted: false) }

    fileprivate func syncCachesAndFence(adding fenceID: UUID? = nil, reconcileReason: String? = nil) {
        LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
        LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
        if fenceID != nil || reconcileReason != nil { manager.refreshCursorFenceGeometry(adding: fenceID) }
        if let reconcileReason { scheduleTopologyReconcile(reason: reconcileReason) }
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
            manager.updateWallDiagnostics(CursorWallDiagnosticState(backend: .disabled, isActive: false, isTripped: false))
        }

        var cgBoxPtr: UnsafeMutableRawPointer?
        var cgRegistered = false
        if displayController is LiveSystemDisplayController {
            let rawPtr = Unmanaged.passRetained(WeakCallbackBox(self)).toOpaque()
            if CGDisplayRegisterReconfigurationCallback(cgDisplayReconfigCallback, rawPtr) == .success {
                cgBoxPtr = rawPtr
                cgRegistered = true
            } else {
                Unmanaged<WeakCallbackBox>.fromOpaque(rawPtr).takeRetainedValue().monitor = nil
            }
        }

        let ws = NSWorkspace.shared.notificationCenter
        var wsTokens = [
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ].map { name in
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == AXClient.geminiBundleIdentifier, let pid = app?.processIdentifier else {
                    return
                }
                MainActor.assumeIsolated { self?.handleWorkspaceAppEvent(name, pid: pid) }
            }
        }
        wsTokens.append(
            ws.addObserver(forName: NSWorkspace.willLaunchApplicationNotification, object: nil, queue: .main) {
                [weak self] notif in
                let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier != AXClient.geminiBundleIdentifier else { return }
                MainActor.assumeIsolated { self?.setTask(.dockReclick) }
            })
        wsTokens.append(
            ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.manager.setSleepPaused(true) }
            })
        wsTokens += [
            (NSWorkspace.didWakeNotification, "system_wake"), (NSWorkspace.screensDidWakeNotification, "screens_wake"),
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
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCachesAndFence(reconcileReason: "screen_parameters_changed") }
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
        if let running = axClient.runningApp() { attachAXObserverIfNeeded(pid: running.processIdentifier) }
    }

    public func stop() { detachAndTeardown(requireStarted: true) }

    @discardableResult nonisolated internal func evaluateCursorFence() -> StagePoint? {
        guard cleanupState.withLock({ $0.fenceSubscriberID != nil }), let cursor = cursorLocationProvider() else {
            return nil
        }
        let fast = manager.currentFastSnapshot
        guard let clamped = fast.evaluatePoint(x: cursor.x, y: cursor.y, flagsRaw: 0, userData: 0) else {
            return nil
        }
        cursorWarpHandler(clamped)
        return clamped
    }
    nonisolated internal var cachedCursorFenceGeometryForTesting: CursorFenceGeometry? {
        cleanupState.withLock({ $0.fenceSubscriberID != nil }) ? manager.currentFenceGeometry : nil
    }
    internal var hasAttachedAXObserverForTesting: Bool { cleanupState.withLock { $0.axObserver != nil } }

    private func handleWorkspaceAppEvent(_ name: Notification.Name, pid: pid_t) {
        if name == NSWorkspace.didTerminateApplicationNotification { return teardownAXObserver() }
        if name == NSWorkspace.didDeactivateApplicationNotification {
            setTask(.dockReclick)
            setTask(.idleFallback)
            return setTask(.recheck, Task { [manager] in await manager.noteGeminiDeactivated() })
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
        cleanupState.withLockUnchecked { (old, $0.tasks[key]) = ($0.tasks[key], newTask) }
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
        let clickAge =
            secondsSinceLastLeftClickOverride
            ?? min(
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown),
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseUp))
        let cursor = cursorLocationOverride ?? CGEvent(source: nil).map { StagePoint($0.location) }
        let mainFrame =
            (displayController.onlineDisplays().first(where: \.isMain) ?? displayController.onlineDisplays().first)?
            .frame
        setTask(.recheck)
        if automationState.isOnlyBackgroundMaintenanceActive() {
            let keyAge = min(
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
                CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged))
            let recentHumanInput =
                (clickAge.isFinite && clickAge >= 0 && clickAge <= 1.5)
                || (keyAge.isFinite && keyAge >= 0 && keyAge <= 1.5)
            if recentHumanInput {
                automationState.recordHumanSummon()
                Task.detached(priority: .userInitiated) { [manager] in
                    _ = await manager.summonToMainDisplay(source: "preempt_bg_cleanup")
                }
                return
            }
        }
        switch StageActivationClassifier.classify(
            gateState: automationState.probeState(), secondsSinceLastLeftClick: clickAge, cursorLocation: cursor,
            mainFrame: mainFrame, mainVisibleFrame: windowPositioner.visibleMainDisplayFrame() ?? mainFrame,
            isCursorOverSystemSummonSurface: (cursorLocationOverride != nil)
                ? true : (cursor.map(systemSummonSurfaceResolver) ?? false))
        {
        case .summonImmediately(let source, let recordSummon):
            if recordSummon { automationState.recordHumanSummon() }
            Task.detached(priority: .userInitiated) { [manager] in _ = await manager.summonToMainDisplay(source: source)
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
        guard snapshot.activeMode == .virtualStage, let stage = snapshot.stageDisplay else { return false }
        if snapshot.isGeminiParked { return true }
        if let frame = snapshot.geminiWindowFrame ?? fallbackFrame {
            return stage.frame.contains(frame.center)
        }
        return false
    }

    /// Fallback summon when Gemini.app is already frontmost (so macOS suppresses `didActivateApplicationNotification`)
    /// and the user clicks Gemini's Dock icon again while Gemini's window is still parked on the stage.
    internal func handleGlobalLeftMouseUp(
        cursorLocationOverride: StagePoint? = nil, settleDelayOverrideNanoseconds: UInt64? = nil
    ) {
        guard windowPositioner.isGeminiFrontmost() else { return }
        guard let cursor = cursorLocationOverride ?? cursorLocationProvider() else { return }
        let displays = displayController.onlineDisplays()
        guard let mainFrame = (displays.first(where: \.isMain) ?? displays.first)?.frame else { return }
        let visibleMain = windowPositioner.visibleMainDisplayFrame() ?? mainFrame
        guard StageTopologyPlanner.isPointInSummonHotzone(cursor, mainFrame: mainFrame, mainVisibleFrame: visibleMain),
            dockReclickTargetResolver(cursor)
        else { return }
        let settleNs = settleDelayOverrideNanoseconds ?? dockReclickSettleNanoseconds
        setTask(
            .dockReclick,
            Task.detached(priority: .userInitiated) { [manager, automationState, windowPositioner] in
                if settleNs > 0 { try? await Task.sleep(nanoseconds: settleNs) }
                guard !Task.isCancelled, windowPositioner.isGeminiFrontmost() else { return }
                let snap = await manager.statusSnapshot()
                guard !Task.isCancelled, windowPositioner.isGeminiFrontmost(),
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
        if let urlPath {
            let lowerURL = urlPath.lowercased()
            if lowerURL.hasSuffix("/gemini.app") || lowerURL.hasSuffix("/gemini.app/")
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

    internal nonisolated static func isCursorOverGeminiDockItem(
        at point: StagePoint,
        windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = { pid in
            pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        }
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
                _ = await manager.summonIfFrontmostAndParkedWhileIdle(source: "foreground_parked_fallback")
            })
    }

    internal nonisolated static func isCursorOverDockOrNotificationWindow(
        at point: StagePoint,
        windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = { pid in
            pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        }
    ) -> Bool {
        isCursorOverSystemSurface(
            at: point, allowedBundleIdentifiers: systemSummonSurfaceBundleIdentifiers, windowList: windowList,
            bundleIdentifierForPID: bundleIdentifierForPID)
    }

    private nonisolated static func isCursorOverSystemSurface(
        at point: StagePoint,
        allowedBundleIdentifiers: Set<String>,
        windowList: [[String: Any]]? = nil,
        bundleIdentifierForPID: (pid_t) -> String? = { pid in
            pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        }
    ) -> Bool {
        let entries =
            windowList
            ?? ((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]) ?? [])
        var pidBundleCache: [pid_t: String?] = [:]
        for entry in entries {
            guard ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0) > 0.01,
                let frame = FocusGuard.extractWindowFrame(from: entry[kCGWindowBounds as String]), frame.width > 10,
                frame.height > 10, StageRect(frame).contains(point)
            else { continue }
            if let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber {
                let pid = pidNum.int32Value
                let bundleID: String?
                if let cached = pidBundleCache[pid] {
                    bundleID = cached
                } else {
                    let resolved = bundleIdentifierForPID(pid)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    pidBundleCache[pid] = resolved
                    bundleID = resolved
                }
                if let bundleID, allowedBundleIdentifiers.contains(bundleID) {
                    return true
                }
            }
            if ((entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0) == 0 { return false }
        }
        return false
    }

    internal func handleAXNotification(_ notification: String) {
        if notification == kAXWindowDeminiaturizedNotification {
            Task.detached(priority: .userInitiated) { [manager, automationState] in
                if automationState.probeState() == .idle {
                    _ = await manager.summonToMainDisplay(source: "window_deminiaturized")
                }
            }
        } else if notification == kAXWindowCreatedNotification || notification == kAXMainWindowChangedNotification {
            Task.detached(priority: .userInitiated) { [weak self, manager, automationState, windowPositioner] in
                let snap =
                    (automationState.probeState() == .idle && windowPositioner.isGeminiFrontmost())
                    ? await manager.statusSnapshot() : nil
                let onStage =
                    (snap != nil && automationState.probeState() == .idle && windowPositioner.isGeminiFrontmost())
                    && (snap!.isGeminiParked
                        || (snap!.stageDisplay.map { st in
                            (snap!.geminiWindowFrame ?? windowPositioner.readGeminiWindowFrame()).map {
                                st.frame.contains($0.center)
                            } ?? false
                        } ?? false))
                await MainActor.run {
                    if onStage { self?.setTask(.frame) } else { self?.scheduleDebouncedFrameRecord() }
                }
                if onStage { _ = await manager.summonToMainDisplay(source: "window_created_on_stage") }
            }
        } else if Self.watchedAXNotifications.contains(notification) {
            scheduleDebouncedFrameRecord()
        }
    }

    private func scheduleDebouncedFrameRecord() {
        scheduleDelayed(.frame, ns: 300_000_000) { [manager, automationState, windowPositioner] in
            if automationState.probeState() == .idle, let f = windowPositioner.readGeminiWindowFrame() {
                _ = await manager.recordMainScreenWindowFrameIfValid(f)
            }
        }
    }

    private func scheduleTopologyReconcile(reason: String) {
        scheduleDelayed(.topology, ns: Self.defaultTopologyDebounceNanoseconds) { [manager] in
            _ = await manager.reconcileTopologyAfterSystemEvent(reason: reason)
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
                    guard let refcon else { return }
                    let name = notification as String
                    let mon = Unmanaged<WeakCallbackBox>.fromOpaque(refcon).takeUnretainedValue().monitor
                    guard let mon else { return }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { mon.handleAXNotification(name) }
                    } else {
                        Task { @MainActor in mon.handleAXNotification(name) }
                    }
                }, &created) == .success, let observer = created
        else { return }
        let rawPtr = Unmanaged.passRetained(WeakCallbackBox(self)).toOpaque()
        let appEl = AXUIElementCreateApplication(pid)
        let registered = Self.watchedAXNotifications.filter {
            [AXError.success, .notificationAlreadyRegistered].contains(
                AXObserverAddNotification(observer, appEl, $0 as CFString, rawPtr))
        }
        guard !registered.isEmpty else {
            return Unmanaged<WeakCallbackBox>.fromOpaque(rawPtr).takeRetainedValue().monitor = nil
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
