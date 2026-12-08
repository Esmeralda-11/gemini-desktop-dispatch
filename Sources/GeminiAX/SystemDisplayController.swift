@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import CVirtualDisplayBridge
import Foundation
import GDDCore
import os

// MARK: - CoreGraphics <-> GDDCore Stage Geometry Conversions

extension StagePoint {
    public init(_ point: CGPoint) {
        self.init(x: Double(point.x), y: Double(point.y))
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

extension StageSize {
    public init(_ size: CGSize) {
        self.init(width: Double(size.width), height: Double(size.height))
    }

    public var cgSize: CGSize {
        CGSize(width: width, height: height)
    }
}

extension StageRect {
    public init(_ rect: CGRect) {
        self.init(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

// MARK: - Protocols & Value Specs for 100% Deterministic Testing

/// Parameters used to allocate a dynamic virtual display through `SystemDisplayControlling`.
public struct VirtualDisplaySpec: Sendable, Equatable {
    public var name: String
    public var width: Int
    public var height: Int
    public var refreshRate: Double
    public var hiDPI: Bool
    public var productID: UInt32
    public var vendorID: UInt32
    public var serialNumber: UInt32

    public init(
        name: String,
        width: Int,
        height: Int,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false,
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

/// Sendable handle token representing a live virtual display allocation.
public struct VirtualDisplayAllocation: Sendable, Equatable {
    public let token: UUID
    public let displayID: UInt32

    public init(token: UUID = UUID(), displayID: UInt32) {
        self.token = token
        self.displayID = displayID
    }
}

/// Explicit errors surfaced by virtual stage display management and daemon startup.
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
        case .virtualDisplayUnavailable(let msg),
             .virtualDisplayCreateFailed(let msg),
             .virtualDisplayReconfigureFailed(let msg),
             .displayConfigurationFailed(let msg),
             .usurpedMainDisplayRolledBack(let msg),
             .windowMoveVerificationFailed(let msg),
             .daemonAlreadyRunning(let msg),
             .daemonSocketBindFailed(let msg):
            return msg
        }
    }
}

/// Side-effect boundary over `CoreGraphics` display queries, `CVirtualDisplayBridge`, and atomic origin transactions.
public protocol SystemDisplayControlling: Sendable {
    var isVirtualDisplayAvailable: Bool { get }
    func onlineDisplays() -> [DisplayInfo]
    func mainDisplayID() -> UInt32
    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation
    func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws
    func destroyVirtualDisplay(token: UUID)
    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws
}

/// Side-effect boundary over `Gemini.app` Accessibility window frame inspection and positioning.
public protocol GeminiWindowPositioning: Sendable {
    func readGeminiWindowFrame() -> StageRect?
    @discardableResult
    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool
    func visibleMainDisplayFrame() -> StageRect?
    func isGeminiFrontmost() -> Bool
    @discardableResult
    func revealAndRaiseGeminiWindow() -> Bool
    @discardableResult
    func setGeminiWindowSize(_ size: StageSize) -> Bool
}

extension GeminiWindowPositioning {
    public func visibleMainDisplayFrame() -> StageRect? { nil }
    public func isGeminiFrontmost() -> Bool { false }
    @discardableResult
    public func revealAndRaiseGeminiWindow() -> Bool { false }
    @discardableResult
    public func setGeminiWindowSize(_ size: StageSize) -> Bool { false }
}

// MARK: - Live Production Adapters

/// Production `CoreGraphics` + `CVirtualDisplayBridge` display controller.
public final class LiveSystemDisplayController: SystemDisplayControlling, Sendable {
    /// ARC-owned wrapper guaranteeing `gdd_vd_destroy` runs only after every concurrent
    /// caller holding a strong reference (e.g. an in-flight `reconfigureVirtualDisplay`) finishes.
    private final class HandleBox: @unchecked Sendable {
        let rawHandle: GDDVirtualDisplayRef

        init(rawHandle: GDDVirtualDisplayRef) {
            self.rawHandle = rawHandle
        }

        deinit {
            gdd_vd_destroy(rawHandle)
        }
    }

    private let handles = OSAllocatedUnfairLock<[UUID: HandleBox]>(initialState: [:])

    public init() {}

    deinit {
        handles.withLock { $0.removeAll() }
    }

    public var isVirtualDisplayAvailable: Bool {
        gdd_vd_is_available()
    }

    public func mainDisplayID() -> UInt32 {
        CGMainDisplayID()
    }

    public func onlineDisplays() -> [DisplayInfo] {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displayIDs.count), &displayIDs, &displayCount) == .success else {
            return []
        }

        let mainID = CGMainDisplayID()
        let screenNames = Self.currentScreenNamesByID()
        var results: [DisplayInfo] = []
        results.reserveCapacity(Int(displayCount))

        for idx in 0..<Int(displayCount) {
            let id = displayIDs[idx]
            let bounds = CGDisplayBounds(id)
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let serial = CGDisplaySerialNumber(id)
            let resolvedName: String?
            if let nsName = screenNames[id], !nsName.isEmpty {
                resolvedName = nsName
            } else if vendor == StageDisplayConstants.gddVendorID {
                resolvedName = (model == StageDisplayConstants.gddPrimaryProductID)
                    ? StageDisplayConstants.primaryDisplayName
                    : StageDisplayConstants.stageDisplayName
            } else {
                resolvedName = nil
            }
            results.append(
                DisplayInfo(
                    id: id,
                    frame: StageRect(bounds),
                    isMain: id == mainID,
                    isBuiltin: CGDisplayIsBuiltin(id) != 0,
                    vendorNumber: vendor,
                    modelNumber: model,
                    serialNumber: serial,
                    name: resolvedName
                )
            )
        }
        return results
    }

    public func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        guard isVirtualDisplayAvailable else {
            throw VirtualStageError.virtualDisplayUnavailable("CGVirtualDisplay runtime API is unavailable.")
        }
        var createdID: CGDirectDisplayID = kCGNullDirectDisplay
        var rawErr: UnsafePointer<CChar>? = nil
        let handle = spec.name.withCString { cName in
            gdd_vd_create(
                cName,
                UInt32(max(320, spec.width)),
                UInt32(max(240, spec.height)),
                spec.refreshRate,
                spec.hiDPI,
                spec.productID,
                spec.vendorID,
                spec.serialNumber,
                &createdID,
                &rawErr
            )
        }
        guard let handle, createdID != kCGNullDirectDisplay else {
            let detail = rawErr.map { String(cString: $0) } ?? "Unknown CGVirtualDisplay creation failure"
            throw VirtualStageError.virtualDisplayCreateFailed(detail)
        }
        let token = UUID()
        let box = HandleBox(rawHandle: handle)
        handles.withLock { $0[token] = box }
        return VirtualDisplayAllocation(token: token, displayID: createdID)
    }

    public func reconfigureVirtualDisplay(
        token: UUID,
        width: Int,
        height: Int,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false
    ) throws {
        guard let box = handles.withLock({ $0[token] }) else {
            throw VirtualStageError.virtualDisplayReconfigureFailed("Virtual display handle not found for token \(token).")
        }
        var rawErr: UnsafePointer<CChar>? = nil
        let ok = gdd_vd_reconfigure(
            box.rawHandle,
            UInt32(max(320, width)),
            UInt32(max(240, height)),
            refreshRate,
            hiDPI,
            &rawErr
        )
        if !ok {
            let detail = rawErr.map { String(cString: $0) } ?? "CGVirtualDisplay reconfigure failed"
            throw VirtualStageError.virtualDisplayReconfigureFailed(detail)
        }
    }

    public func destroyVirtualDisplay(token: UUID) {
        _ = handles.withLock { $0.removeValue(forKey: token) }
    }

    public func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        guard !origins.isEmpty else { return }
        var configRef: CGDisplayConfigRef? = nil
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let configRef else {
            throw VirtualStageError.displayConfigurationFailed(
                "CGBeginDisplayConfiguration failed (CGError \(beginErr.rawValue))."
            )
        }
        for entry in origins {
            let err = CGConfigureDisplayOrigin(
                configRef,
                entry.displayID,
                Int32(entry.origin.x.rounded()),
                Int32(entry.origin.y.rounded())
            )
            if err != .success {
                _ = CGCancelDisplayConfiguration(configRef)
                throw VirtualStageError.displayConfigurationFailed(
                    "CGConfigureDisplayOrigin failed for display \(entry.displayID) (CGError \(err.rawValue))."
                )
            }
        }
        // Note: `CGCompleteDisplayConfiguration` ALWAYS consumes and frees `configRef`,
        // regardless of whether it succeeds or fails — NEVER call `CGCancelDisplayConfiguration` afterward.
        let completeErr = CGCompleteDisplayConfiguration(configRef, .forSession)
        guard completeErr == .success else {
            throw VirtualStageError.displayConfigurationFailed(
                "CGCompleteDisplayConfiguration failed (CGError \(completeErr.rawValue))."
            )
        }
    }

    private static func currentScreenNamesByID() -> [CGDirectDisplayID: String] {
        guard Thread.isMainThread else { return [:] }
        var map: [CGDirectDisplayID: String] = [:]
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[key] as? NSNumber {
                map[CGDirectDisplayID(num.uint32Value)] = screen.localizedName
            }
        }
        return map
    }
}

/// Production Accessibility adapter for reading and moving `Gemini.app`'s main window without stealing focus.
public struct LiveGeminiWindowPositioner: GeminiWindowPositioning, Sendable {
    private let ax: AXClient

    public init(ax: AXClient = AXClient()) {
        self.ax = ax
    }

    public func readGeminiWindowFrame() -> StageRect? {
        guard let window = locatePrimaryGeminiWindow() else { return nil }
        guard let pos = copyPosition(window), let size = copySize(window),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return StageRect(x: Double(pos.x), y: Double(pos.y), width: Double(size.width), height: Double(size.height))
    }

    @discardableResult
    public func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        guard let window = locatePrimaryGeminiWindow() else { return false }
        var pt = origin.cgPoint
        guard let axVal = AXValueCreate(.cgPoint, &pt) else { return false }
        AXUIElementSetMessagingTimeout(window, 0.8)
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, axVal) == .success
    }

    private static let cachedVisibleMainFrame = OSAllocatedUnfairLock<StageRect?>(initialState: nil)

    /// Captures `NSScreen.screens` visible frame safely on the main thread (called on daemon startup
    /// and on `NSApplication.didChangeScreenParametersNotification`) so background actors never touch AppKit off-main-thread.
    @MainActor
    public static func refreshCachedVisibleMainFrameOnMainThread() {
        let mainID = CGMainDisplayID()
        let screens = NSScreen.screens
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard !screens.isEmpty else {
            cachedVisibleMainFrame.withLock { $0 = nil }
            return
        }
        let zeroScreenHeight = Double(screens[0].frame.size.height)
        guard let target = screens.first(where: { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == mainID }) ?? screens.first else {
            return
        }
        let vf = target.visibleFrame
        guard vf.width > 0, vf.height > 0, zeroScreenHeight > 0 else { return }
        let quartzY = zeroScreenHeight - Double(vf.origin.y + vf.size.height)
        let rect = StageRect(
            x: Double(vf.origin.x),
            y: quartzY,
            width: Double(vf.size.width),
            height: Double(vf.size.height)
        )
        cachedVisibleMainFrame.withLock { $0 = rect }
    }

    public func visibleMainDisplayFrame() -> StageRect? {
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.refreshCachedVisibleMainFrameOnMainThread() }
        }
        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        if let cached = Self.cachedVisibleMainFrame.withLock({ $0 }),
           bounds.width > 0, bounds.height > 0,
           StageRect(bounds).contains(cached.center) {
            return cached
        }
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let topInset = bounds.height > 440 ? 38.0 : 0.0
        return StageRect(
            x: Double(bounds.origin.x),
            y: Double(bounds.origin.y) + topInset,
            width: Double(bounds.size.width),
            height: max(1.0, Double(bounds.size.height) - topInset)
        )
    }

    public func isGeminiFrontmost() -> Bool {
        guard let running = ax.runningApp() else { return false }
        if ax.isAXTrusted() {
            let appEl = AXUIElementCreateApplication(running.processIdentifier)
            AXUIElementSetMessagingTimeout(appEl, 0.4)
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFrontmostAttribute as CFString, &raw) == .success,
               let raw,
               CFGetTypeID(raw) == CFBooleanGetTypeID() {
                return CFBooleanGetValue((raw as! CFBoolean))
            }
        }
        if let liveFront = FocusGuard.liveFrontmostApp() {
            return liveFront.processIdentifier == running.processIdentifier
                || liveFront.bundleIdentifier == AXClient.geminiBundleIdentifier
        }
        return running.isActive
    }

    @discardableResult
    public func revealAndRaiseGeminiWindow() -> Bool {
        guard let running = ax.runningApp() else { return false }
        let appEl = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.8)

        if FocusGuard.isAppHidden(running) || running.isHidden {
            _ = AXUIElementSetAttributeValue(appEl, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            _ = running.unhide()
        }

        var targetWindow: AXUIElement? = nil
        if ax.isAXTrusted() {
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw) == .success,
               let windows = raw as? [AXUIElement],
               !windows.isEmpty {
                let candidates = windows.enumerated().map { idx, win in
                    AXClient.WindowCandidate(index: idx, size: copySize(win), isMinimized: isMinimized(win))
                }
                if let bestIdx = AXClient.selectBestWindowIndex(from: candidates) {
                    targetWindow = windows[bestIdx]
                } else {
                    let minIdx = candidates.first(where: {
                        $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false
                    })?.index ?? 0
                    targetWindow = windows[minIdx]
                }
            }
        }

        if let win = targetWindow {
            AXUIElementSetMessagingTimeout(win, 0.8)
            if isMinimized(win) {
                _ = AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }

        _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let activated = running.activate()
        return targetWindow != nil || activated
    }

    @discardableResult
    public func setGeminiWindowSize(_ size: StageSize) -> Bool {
        guard size.width > 0, size.height > 0,
              let window = locatePrimaryGeminiWindow() else {
            return false
        }
        var cgSize = size.cgSize
        guard let axVal = AXValueCreate(.cgSize, &cgSize) else { return false }
        AXUIElementSetMessagingTimeout(window, 0.8)
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, axVal) == .success
    }

    private func locatePrimaryGeminiWindow() -> AXUIElement? {
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return nil }
        let appEl = AXUIElementCreateApplication(running.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw) == .success,
              let windows = raw as? [AXUIElement],
              !windows.isEmpty else {
            return nil
        }
        let candidates = windows.enumerated().map { idx, win in
            AXClient.WindowCandidate(
                index: idx,
                size: copySize(win),
                isMinimized: isMinimized(win)
            )
        }
        if let bestIdx = AXClient.selectBestWindowIndex(from: candidates) {
            return windows[bestIdx]
        }
        return nil
    }

    private func copyPosition(_ element: AXUIElement) -> CGPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = raw as! AXValue
        guard AXValueGetType(axVal) == .cgPoint else { return nil }
        var point = CGPoint.zero
        AXValueGetValue(axVal, .cgPoint, &point)
        return point
    }

    private func copySize(_ element: AXUIElement) -> CGSize? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = raw as! AXValue
        guard AXValueGetType(axVal) == .cgSize else { return nil }
        var size = CGSize.zero
        AXValueGetValue(axVal, .cgSize, &size)
        return size
    }

    private func isMinimized(_ element: AXUIElement) -> Bool {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == CFBooleanGetTypeID() else {
            return false
        }
        return CFBooleanGetValue((raw as! CFBoolean))
    }
}

