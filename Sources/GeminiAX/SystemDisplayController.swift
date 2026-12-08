@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import CVirtualDisplayBridge
import Foundation
import GDDCore
import os

extension StagePoint {
    public init(_ point: CGPoint) { self.init(x: Double(point.x), y: Double(point.y)) }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}
extension StageSize {
    public init(_ size: CGSize) { self.init(width: Double(size.width), height: Double(size.height)) }
    public var cgSize: CGSize { CGSize(width: width, height: height) }
}
extension StageRect {
    public init(_ rect: CGRect) { self.init(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height)) }
    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public struct VirtualDisplaySpec: Sendable, Equatable {
    public var name: String
    public var width, height: Int
    public var refreshRate: Double
    public var hiDPI: Bool
    public var productID, vendorID, serialNumber: UInt32
    public init(
        name: String, width: Int, height: Int, refreshRate: Double = 60.0, hiDPI: Bool = false,
        productID: UInt32 = StageDisplayConstants.gddStageProductID, vendorID: UInt32 = StageDisplayConstants.gddVendorID,
        serialNumber: UInt32 = StageDisplayConstants.gddStageSerialNumber
    ) {
        (self.name, self.width, self.height, self.refreshRate, self.hiDPI) = (name, width, height, refreshRate, hiDPI)
        (self.productID, self.vendorID, self.serialNumber) = (productID, vendorID, serialNumber)
    }
}

public struct VirtualDisplayAllocation: Sendable, Equatable {
    public let token: UUID, displayID: UInt32
    public init(token: UUID = UUID(), displayID: UInt32) { (self.token, self.displayID) = (token, displayID) }
}

public enum VirtualStageError: Error, LocalizedError, Sendable, Equatable {
    case virtualDisplayUnavailable(String), virtualDisplayCreateFailed(String), virtualDisplayReconfigureFailed(String)
    case displayConfigurationFailed(String), usurpedMainDisplayRolledBack(String), windowMoveVerificationFailed(String)
    case daemonAlreadyRunning(String), daemonSocketBindFailed(String)
    public var errorDescription: String? {
        switch self {
        case .virtualDisplayUnavailable(let m), .virtualDisplayCreateFailed(let m), .virtualDisplayReconfigureFailed(let m),
             .displayConfigurationFailed(let m), .usurpedMainDisplayRolledBack(let m), .windowMoveVerificationFailed(let m),
             .daemonAlreadyRunning(let m), .daemonSocketBindFailed(let m): return m
        }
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
        init(rawHandle: GDDVirtualDisplayRef) { self.rawHandle = rawHandle }
        deinit { gdd_vd_destroy(rawHandle) }
    }
    private static let cachedScreenNames = OSAllocatedUnfairLock<[CGDirectDisplayID: String]>(initialState: [:])
    private let handles = OSAllocatedUnfairLock<[UUID: HandleBox]>(initialState: [:])
    public init() {}
    deinit { handles.withLock { $0.removeAll() } }

    public var isVirtualDisplayAvailable: Bool { gdd_vd_is_available() }
    public func mainDisplayID() -> UInt32 { CGMainDisplayID() }

    @MainActor public static func refreshCachedScreenNamesOnMainThread() {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let map: [CGDirectDisplayID: String] = NSScreen.screens.reduce(into: [:]) { acc, screen in
            if let num = screen.deviceDescription[key] as? NSNumber {
                acc[CGDirectDisplayID(num.uint32Value)] = screen.localizedName
            }
        }
        cachedScreenNames.withLock { $0 = map }
    }

    internal static func seedCachedScreenNamesForTesting(_ names: [CGDirectDisplayID: String]) {
        cachedScreenNames.withLock { $0 = names }
    }

    public func onlineDisplays() -> [DisplayInfo] {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == .success else { return [] }
        let mainID = CGMainDisplayID(), screenNames = Self.currentScreenNamesByID()
        return (0..<Int(count)).map { idx in
            let id = displayIDs[idx], vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id)
            let fallback = (vendor == StageDisplayConstants.gddVendorID)
                ? (model == StageDisplayConstants.gddPrimaryProductID ? StageDisplayConstants.primaryDisplayName : StageDisplayConstants.stageDisplayName) : nil
            let name = (screenNames[id]?.isEmpty == false) ? screenNames[id] : fallback
            return DisplayInfo(id: id, frame: StageRect(CGDisplayBounds(id)), isMain: id == mainID, isBuiltin: CGDisplayIsBuiltin(id) != 0, vendorNumber: vendor, modelNumber: model, serialNumber: CGDisplaySerialNumber(id), name: name)
        }
    }

    public func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        guard isVirtualDisplayAvailable else { throw VirtualStageError.virtualDisplayUnavailable("CGVirtualDisplay runtime API is unavailable.") }
        var createdID: CGDirectDisplayID = kCGNullDirectDisplay, rawErr: UnsafePointer<CChar>? = nil
        let handle = spec.name.withCString { gdd_vd_create($0, UInt32(max(320, spec.width)), UInt32(max(240, spec.height)), spec.refreshRate, spec.hiDPI, spec.productID, spec.vendorID, spec.serialNumber, &createdID, &rawErr) }
        guard let handle, createdID != kCGNullDirectDisplay else {
            if let handle { gdd_vd_destroy(handle) }
            throw VirtualStageError.virtualDisplayCreateFailed(rawErr.map { String(cString: $0) } ?? "Unknown CGVirtualDisplay creation failure")
        }
        let token = UUID(), box = HandleBox(rawHandle: handle)
        handles.withLock { $0[token] = box }
        return VirtualDisplayAllocation(token: token, displayID: createdID)
    }

    public func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double = 60.0, hiDPI: Bool = false) throws {
        guard let box = handles.withLock({ $0[token] }) else { throw VirtualStageError.virtualDisplayReconfigureFailed("Virtual display handle not found for token \(token).") }
        var rawErr: UnsafePointer<CChar>? = nil
        if !gdd_vd_reconfigure(box.rawHandle, UInt32(max(320, width)), UInt32(max(240, height)), refreshRate, hiDPI, &rawErr) {
            throw VirtualStageError.virtualDisplayReconfigureFailed(rawErr.map { String(cString: $0) } ?? "CGVirtualDisplay reconfigure failed")
        }
    }
    public func destroyVirtualDisplay(token: UUID) { _ = handles.withLock { $0.removeValue(forKey: token) } }

    public func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        guard !origins.isEmpty else { return }
        var configRef: CGDisplayConfigRef? = nil
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let configRef else { throw VirtualStageError.displayConfigurationFailed("CGBeginDisplayConfiguration failed (CGError \(beginErr.rawValue)).") }
        for entry in origins {
            let err = CGConfigureDisplayOrigin(configRef, entry.displayID, Int32(entry.origin.x.rounded()), Int32(entry.origin.y.rounded()))
            if err != .success {
                _ = CGCancelDisplayConfiguration(configRef)
                throw VirtualStageError.displayConfigurationFailed("CGConfigureDisplayOrigin failed for display \(entry.displayID) (CGError \(err.rawValue)).")
            }
        }
        let completeErr = CGCompleteDisplayConfiguration(configRef, .forSession)
        guard completeErr == .success else { throw VirtualStageError.displayConfigurationFailed("CGCompleteDisplayConfiguration failed (CGError \(completeErr.rawValue)).") }
    }

    internal static func currentScreenNamesByID() -> [CGDirectDisplayID: String] {
        if Thread.isMainThread {
            MainActor.assumeIsolated { refreshCachedScreenNamesOnMainThread() }
        }
        return cachedScreenNames.withLock { $0 }
    }
}

public struct LiveGeminiWindowPositioner: GeminiWindowPositioning, Sendable {
    private static let cachedVisibleMainFrame = OSAllocatedUnfairLock<StageRect?>(initialState: nil)
    private let ax: AXClient
    public init(ax: AXClient = AXClient()) { self.ax = ax }

    public func readGeminiWindowFrame() -> StageRect? {
        guard let win = locatePrimaryGeminiWindow(),
              let pos: CGPoint = copyAXValue(win, attr: kAXPositionAttribute, type: .cgPoint, initial: .zero),
              let size: CGSize = copyAXValue(win, attr: kAXSizeAttribute, type: .cgSize, initial: .zero),
              size.width > 0, size.height > 0 else { return nil }
        return StageRect(x: Double(pos.x), y: Double(pos.y), width: Double(size.width), height: Double(size.height))
    }
    @discardableResult public func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        var pt = origin.cgPoint
        return setWindowAXValue(type: .cgPoint, ptr: &pt, attr: kAXPositionAttribute)
    }
    @discardableResult public func setGeminiWindowSize(_ size: StageSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        var cgSize = size.cgSize
        return setWindowAXValue(type: .cgSize, ptr: &cgSize, attr: kAXSizeAttribute)
    }

    @MainActor public static func refreshCachedVisibleMainFrameOnMainThread() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            cachedVisibleMainFrame.withLock { $0 = nil }
            return
        }
        let mainID = CGMainDisplayID(), key = NSDeviceDescriptionKey("NSScreenNumber"), zeroH = Double(screens[0].frame.size.height)
        guard let target = screens.first(where: { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == mainID }) ?? screens.first else { return }
        let vf = target.visibleFrame
        guard vf.width > 0, vf.height > 0, zeroH > 0 else { return }
        let rect = StageRect(x: Double(vf.origin.x), y: zeroH - Double(vf.origin.y + vf.size.height), width: Double(vf.size.width), height: Double(vf.size.height))
        cachedVisibleMainFrame.withLock { $0 = rect }
    }

    public func visibleMainDisplayFrame() -> StageRect? {
        if Thread.isMainThread { MainActor.assumeIsolated { Self.refreshCachedVisibleMainFrameOnMainThread() } }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        if let cached = Self.cachedVisibleMainFrame.withLock({ $0 }), bounds.width > 0, bounds.height > 0, StageRect(bounds).contains(cached.center) { return cached }
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let topInset = bounds.height > 440 ? 38.0 : 0.0
        return StageRect(x: Double(bounds.origin.x), y: Double(bounds.origin.y) + topInset, width: Double(bounds.size.width), height: max(1.0, Double(bounds.size.height) - topInset))
    }

    public func isGeminiFrontmost() -> Bool {
        guard let running = ax.runningApp() else { return false }
        if ax.isAXTrusted(), let front = copyAXBool(makeAppElement(running, timeout: 0.4), attr: kAXFrontmostAttribute) { return front }
        if let liveFront = FocusGuard.liveFrontmostApp() {
            return liveFront.processIdentifier == running.processIdentifier || liveFront.bundleIdentifier == AXClient.geminiBundleIdentifier
        }
        return running.isActive
    }

    @discardableResult public func revealAndRaiseGeminiWindow() -> Bool {
        guard let running = ax.runningApp() else { return false }
        let appEl = makeAppElement(running, timeout: 0.8)
        if FocusGuard.isAppHidden(running) || running.isHidden {
            _ = AXUIElementSetAttributeValue(appEl, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            _ = running.unhide()
        }
        let targetWindow = ax.isAXTrusted() ? selectWindow(in: appEl, allowFallback: true) : nil
        if let win = targetWindow {
            AXUIElementSetMessagingTimeout(win, 0.8)
            if copyAXBool(win, attr: kAXMinimizedAttribute) == true { _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let activated = running.activate()
        return targetWindow != nil || activated
    }

    private func makeAppElement(_ app: NSRunningApplication, timeout: Float) -> AXUIElement {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, timeout)
        return el
    }
    private func locatePrimaryGeminiWindow() -> AXUIElement? {
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return nil }
        return selectWindow(in: makeAppElement(running, timeout: 0.8), allowFallback: false)
    }
    private func selectWindow(in appEl: AXUIElement, allowFallback: Bool) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement], !windows.isEmpty else { return nil }
        let candidates = windows.enumerated().map {
            AXClient.WindowCandidate(index: $0, size: copyAXValue($1, attr: kAXSizeAttribute, type: .cgSize, initial: .zero), isMinimized: copyAXBool($1, attr: kAXMinimizedAttribute) ?? false)
        }
        if let bestIdx = AXClient.selectBestWindowIndex(from: candidates) { return windows[bestIdx] }
        guard allowFallback else { return nil }
        return windows[candidates.first(where: { $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false })?.index ?? 0]
    }
    private func setWindowAXValue(type: AXValueType, ptr: UnsafeRawPointer, attr: String) -> Bool {
        guard let win = locatePrimaryGeminiWindow(), let axVal = AXValueCreate(type, ptr) else { return false }
        AXUIElementSetMessagingTimeout(win, 0.8)
        return AXUIElementSetAttributeValue(win, attr as CFString, axVal) == .success
    }
    private func copyAXValue<T>(_ element: AXUIElement, attr: String, type: AXValueType, initial: T) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success, let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axVal = raw as! AXValue
        guard AXValueGetType(axVal) == type else { return nil }
        var out = initial
        return withUnsafeMutablePointer(to: &out) { AXValueGetValue(axVal, type, $0) } ? out : nil
    }
    private func copyAXBool(_ element: AXUIElement, attr: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &raw) == .success, let raw, CFGetTypeID(raw) == CFBooleanGetTypeID() else { return nil }
        return CFBooleanGetValue((raw as! CFBoolean))
    }
}
