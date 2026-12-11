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

internal func fallbackVisibleMainFrame(_ b: StageRect) -> StageRect {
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
