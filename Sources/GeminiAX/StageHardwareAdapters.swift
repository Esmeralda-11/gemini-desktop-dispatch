@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import IOKit
import IOKit.graphics
import os

extension NSScreen {
    fileprivate var cgDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map {
            CGDirectDisplayID($0.uint32Value)
        }
    }
}

internal func fallbackVisibleMainFrame(_ b: StageRect) -> StageRect {
    let topBar = b.height > 440.0 ? 38.0 : 0.0
    return StageRect(
        x: b.minX,
        y: b.minY + topBar,
        width: b.width,
        height: max(1.0, b.height - topBar))
}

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
            height: Double(rect.size.height))
    }
}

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

public struct VirtualDisplayAllocation: Sendable, Equatable {
    public let token: UUID
    public let displayID: UInt32

    public init(token: UUID = UUID(), displayID: UInt32) {
        self.token = token
        self.displayID = displayID
    }
}

public enum VirtualStageError: Error, LocalizedError, Sendable, Equatable {
    case virtualDisplayUnavailable(String)
    case virtualDisplayCreateFailed(String)
    case virtualDisplayReconfigureFailed(String)
    case displayConfigurationFailed(String)
    case usurpedMainDisplayRolledBack(String)
    case windowMoveVerificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .virtualDisplayUnavailable(let m),
            .virtualDisplayCreateFailed(let m),
            .virtualDisplayReconfigureFailed(let m),
            .displayConfigurationFailed(let m),
            .usurpedMainDisplayRolledBack(let m),
            .windowMoveVerificationFailed(let m):
            m
        }
    }
}

public struct CursorFenceGeometry: Sendable, Equatable {
    public let stageFrame: StageRect
    public let mainFrame: StageRect
    public let otherPhysicalFrames: [StageRect]
    public let attachedEdge: StageAttachedEdge?
    public let hostFrame: StageRect?
    public let allowHardwareWarp: Bool

    public init(
        stageFrame: StageRect,
        mainFrame: StageRect,
        otherPhysicalFrames: [StageRect] = [],
        attachedEdge: StageAttachedEdge? = nil,
        hostFrame: StageRect? = nil,
        allowHardwareWarp: Bool = true
    ) {
        self.stageFrame = stageFrame
        self.mainFrame = mainFrame
        self.otherPhysicalFrames = otherPhysicalFrames
        self.attachedEdge = attachedEdge
        self.hostFrame = hostFrame
        self.allowHardwareWarp = allowHardwareWarp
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
            if bottomInset >= 16.0 && bottomInset > leftInset && bottomInset > rightInset {
                return .bottom
            }
        }
        return defaultsOrientation == .unknown ? .bottom : defaultsOrientation
    }

    public static func liveRead(mainFrame: StageRect?, visibleMainFrame: StageRect?)
        -> StageSystemEnvironment
    {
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
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let trusted = AXIsProcessTrustedWithOptions([promptKey: false] as CFDictionary)
        return StageSystemEnvironment(dockOrientation: dock, hotCorners: corners, axTrusted: trusted)
    }

    public static func deterministicDefault(
        mainFrame: StageRect?,
        visibleMainFrame: StageRect?
    ) -> StageSystemEnvironment {
        StageSystemEnvironment(
            dockOrientation: resolveDockOrientation(
                defaultsOrientation: .bottom,
                mainFrame: mainFrame,
                visibleMainFrame: visibleMainFrame),
            hotCorners: .allEnabled,
            axTrusted: true)
    }
}

public enum SystemSessionProbe {
    public static let screenIsLockedKey = "CGSSessionScreenIsLocked"
    public static let onConsoleKey = kCGSessionOnConsoleKey

    public static func isScreenLocked(in sessionDict: [String: Any]?) -> Bool {
        guard let sessionDict else { return false }
        if (sessionDict[screenIsLockedKey] as? NSNumber)?.boolValue == true {
            return true
        }
        if let onConsole = (sessionDict[onConsoleKey] as? NSNumber)?.boolValue, !onConsole {
            return true
        }
        return false
    }

    public static func liveIsScreenLocked() -> Bool {
        isScreenLocked(in: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    public static func defaultScreenLockReader(forLiveDisplay: Bool) -> (@Sendable () -> Bool) {
        if forLiveDisplay {
            return { SystemSessionProbe.liveIsScreenLocked() }
        }
        return { false }
    }

    public static func areAllOnlineHumanViewersAsleep(
        displays: [DisplayInfo],
        ownedStageIDs: Set<UInt32> = []
    ) -> Bool {
        let humanViewers = displays.filter {
            !ownedStageIDs.contains($0.id)
                && $0.frame.isValidPositive
                && $0.reclassified(ownedStageIDs: ownedStageIDs).role.isHumanViewer
        }
        return !humanViewers.isEmpty && humanViewers.allSatisfy(\.isAsleep)
    }

    public static func resolveInteractiveState(
        isScreenLocked: Bool,
        screenLockLatched: Bool = false,
        displaySleepLatched: Bool = false,
        sleepPaused: Bool = false,
        displays: [DisplayInfo],
        ownedStageIDs: Set<UInt32> = []
    ) -> SessionInteractiveState {
        if isScreenLocked || screenLockLatched {
            return .screenLocked
        }
        if displaySleepLatched
            || sleepPaused
            || areAllOnlineHumanViewersAsleep(displays: displays, ownedStageIDs: ownedStageIDs)
        {
            return .displayAsleepUnlocked
        }
        return .active
    }
}

public protocol SystemDisplayControlling: Sendable {
    var isVirtualDisplayAvailable: Bool { get }

    func onlineDisplays() -> [DisplayInfo]
    func mainDisplayID() -> UInt32
    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation
    func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws
    func destroyVirtualDisplay(token: UUID)
    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws
    func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorDisplayIDs: [UInt32]
    ) throws
}

extension SystemDisplayControlling {
    public func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorDisplayIDs: [UInt32]
    ) throws {
        _ = unmirrorDisplayIDs
        try configureDisplayOrigins(origins)
    }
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

// MARK: - Apple Silicon & IOKit Kernel Display Truth Probe

public struct KernelPhysicalFramebufferTruth: Sendable, Equatable {
    public struct VendorProductKey: Hashable, Sendable {
        public let vendor: UInt32
        public let product: UInt32

        public init(vendor: UInt32, product: UInt32) {
            self.vendor = vendor
            self.product = product
        }
    }

    public var isClamshellClosed: Bool
    public var physicalVendorProducts: Set<VendorProductKey>
    public var physicalVendors: Set<UInt32>
    public var productNamesByKey: [VendorProductKey: String]

    public init(
        isClamshellClosed: Bool = false,
        physicalVendorProducts: Set<VendorProductKey> = [],
        physicalVendors: Set<UInt32> = [],
        productNamesByKey: [VendorProductKey: String] = [:]
    ) {
        self.isClamshellClosed = isClamshellClosed
        self.physicalVendorProducts = physicalVendorProducts
        self.physicalVendors = physicalVendors
        self.productNamesByKey = productNamesByKey
    }

    public mutating func recordPhysicalFramebuffer(
        vendor: UInt32,
        product: UInt32,
        isBuiltInPanel: Bool = false,
        productName: String? = nil
    ) {
        guard vendor != 0,
            vendor != StageDisplayConstants.gddVendorID,
            vendor != StageDisplayConstants.unknownEDIDVendorID,
            vendor != 0xFFFF_FFFF
        else {
            return
        }
        if isBuiltInPanel && isClamshellClosed {
            return
        }
        let key = VendorProductKey(vendor: vendor, product: product)
        physicalVendorProducts.insert(key)
        physicalVendors.insert(vendor)
        if let trimmed = productName?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        {
            productNamesByKey[key] = trimmed
        }
    }

    public mutating func excludeClosedClamshellBuiltin(vendor: UInt32, product: UInt32) {
        guard isClamshellClosed, vendor != 0 else { return }
        let key = VendorProductKey(vendor: vendor, product: product)
        physicalVendorProducts.remove(key)
        productNamesByKey.removeValue(forKey: key)
        if !physicalVendorProducts.contains(where: { $0.vendor == vendor }) {
            physicalVendors.remove(vendor)
        }
    }

    public func hasPhysicalPort(vendorNumber: UInt32, modelNumber: UInt32) -> Bool {
        guard vendorNumber != 0,
            vendorNumber != StageDisplayConstants.gddVendorID,
            vendorNumber != StageDisplayConstants.unknownEDIDVendorID,
            vendorNumber != 0xFFFF_FFFF
        else {
            return false
        }
        let key = VendorProductKey(vendor: vendorNumber, product: modelNumber)
        return physicalVendorProducts.contains(key)
    }

    public static func decodePnPManufacturerID(_ raw: String?) -> UInt32? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            trimmed.utf8.count == 3
        else {
            return nil
        }
        let bytes = Array(trimmed.utf8)
        guard bytes.allSatisfy({ $0 >= 65 && $0 <= 90 }) else { return nil }
        let c0 = UInt32(bytes[0] - 64) & 0x1F
        let c1 = UInt32(bytes[1] - 64) & 0x1F
        let c2 = UInt32(bytes[2] - 64) & 0x1F
        return (c0 << 10) | (c1 << 5) | c2
    }

    public static func readAppleClamshellClosed() -> Bool {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(service) }
        guard
            let prop = IORegistryEntryCreateCFProperty(
                service,
                "AppleClamshellState" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue()
        else {
            return false
        }
        if let cfBool = cfSafeCast(prop, expectedTypeID: CFBooleanGetTypeID(), as: CFBoolean.self) {
            return CFBooleanGetValue(cfBool)
        }
        return (prop as? NSNumber)?.boolValue ?? false
    }

    public static func liveProbe() -> KernelPhysicalFramebufferTruth {
        var truth = KernelPhysicalFramebufferTruth(isClamshellClosed: readAppleClamshellClosed())
        collectAppleSiliconMobileFramebuffers(into: &truth)
        collectIODisplayConnectFallback(into: &truth)
        if truth.isClamshellClosed {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32)
            var count: UInt32 = 0
            if CGGetOnlineDisplayList(32, &ids, &count) == .success {
                for dispID in ids.prefix(Int(count)) where CGDisplayIsBuiltin(dispID) != 0 {
                    truth.excludeClosedClamshellBuiltin(
                        vendor: CGDisplayVendorNumber(dispID),
                        product: CGDisplayModelNumber(dispID))
                }
            }
        }
        return truth
    }

    private static func cfPropertyBool(_ value: CFTypeRef?) -> Bool? {
        guard let value else { return nil }
        if let cfBool = cfSafeCast(value, expectedTypeID: CFBooleanGetTypeID(), as: CFBoolean.self) {
            return CFBooleanGetValue(cfBool)
        }
        return (value as? NSNumber)?.boolValue
    }

    private static func isBuiltInIOServiceEntry(
        _ entry: io_service_t,
        displayAttributes: [String: Any]? = nil,
        displayInfo: [String: Any]? = nil
    ) -> Bool {
        if (displayInfo?["IODisplayIsBuiltIn"] as? NSNumber)?.boolValue == true {
            return true
        }
        if (displayAttributes?["BuiltIn"] as? NSNumber)?.boolValue == true {
            return true
        }
        if let transport = displayAttributes?["Transport"] as? [String: Any],
            let downstream = (transport["Downstream"] as? String)?.lowercased(),
            downstream == "edp" || downstream == "internal" || downstream == "mipi"
        {
            return true
        }
        let parentFlags = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        for key in ["BuiltIn", "built-in"] {
            let prop = IORegistryEntrySearchCFProperty(
                entry,
                kIOServicePlane,
                key as CFString,
                kCFAllocatorDefault,
                parentFlags)
            if cfPropertyBool(prop) == true {
                return true
            }
        }
        return false
    }

    private static func isVirtualIOServiceEntry(_ entry: io_service_t) -> Bool {
        let virtualFlag = IORegistryEntryCreateCFProperty(
            entry,
            "Virtual" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue()
        if cfPropertyBool(virtualFlag) == true {
            return true
        }
        var className = [CChar](repeating: 0, count: 128)
        if IOObjectGetClass(entry, &className) == KERN_SUCCESS {
            let cls = String(
                decoding: className.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self
            )
            .lowercased()
            if cls.contains("virtual") {
                return true
            }
        }
        var pathBuf = [CChar](repeating: 0, count: 512)
        if IORegistryEntryGetPath(entry, kIOServicePlane, &pathBuf) == KERN_SUCCESS {
            let path = String(
                decoding: pathBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self
            )
            .lowercased()
            if path.contains("virtualdisplay") || path.contains("cgvirtualdisplay") {
                return true
            }
        }
        return false
    }

    private static func collectAppleSiliconMobileFramebuffers(
        into truth: inout KernelPhysicalFramebufferTruth
    ) {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        let rc = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOMobileFramebuffer"),
            &iterator
        )
        guard rc == KERN_SUCCESS, iterator != IO_OBJECT_NULL else { return }
        defer { IOObjectRelease(iterator) }

        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(entry) }
            guard !isVirtualIOServiceEntry(entry) else { continue }
            guard
                let rawAttrs = IORegistryEntryCreateCFProperty(
                    entry,
                    "DisplayAttributes" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? [String: Any],
                let prodAttrs = rawAttrs["ProductAttributes"] as? [String: Any]
            else {
                continue
            }
            let legacyVendor = (prodAttrs["LegacyManufacturerID"] as? NSNumber)?.uint32Value
            let pnpVendor = decodePnPManufacturerID(prodAttrs["ManufacturerID"] as? String)
            guard let vendor = legacyVendor ?? pnpVendor else { continue }
            let product = (prodAttrs["ProductID"] as? NSNumber)?.uint32Value ?? 0
            let builtin = isBuiltInIOServiceEntry(entry, displayAttributes: rawAttrs)
            truth.recordPhysicalFramebuffer(
                vendor: vendor,
                product: product,
                isBuiltInPanel: builtin,
                productName: prodAttrs["ProductName"] as? String)
        }
    }

    private static func collectIODisplayConnectFallback(
        into truth: inout KernelPhysicalFramebufferTruth
    ) {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        let rc = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IODisplayConnect"),
            &iterator
        )
        guard rc == KERN_SUCCESS, iterator != IO_OBJECT_NULL else { return }
        defer { IOObjectRelease(iterator) }

        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(entry) }
            guard !isVirtualIOServiceEntry(entry) else { continue }
            guard
                let info = IODisplayCreateInfoDictionary(
                    entry,
                    UInt32(kIODisplayOnlyPreferredName)
                )?.takeRetainedValue() as? [String: Any],
                let vendor = (info[kDisplayVendorID] as? NSNumber)?.uint32Value
            else {
                continue
            }
            let product = (info[kDisplayProductID] as? NSNumber)?.uint32Value ?? 0
            let builtin = isBuiltInIOServiceEntry(entry, displayInfo: info)
            truth.recordPhysicalFramebuffer(
                vendor: vendor,
                product: product,
                isBuiltInPanel: builtin)
        }
    }
}

public final class LiveSystemDisplayController: SystemDisplayControlling, Sendable {
    private final class HandleBox: @unchecked Sendable {
        let rawHandle: GDDVirtualDisplayRef
        let displayID: UInt32

        init(_ h: GDDVirtualDisplayRef, displayID: UInt32) {
            self.rawHandle = h
            self.displayID = displayID
        }

        deinit {
            gdd_vd_destroy(rawHandle)
        }
    }

    private static let cachedScreenNames = OSAllocatedUnfairLock<[CGDirectDisplayID: String]>(
        initialState: [:])
    private let handles = OSAllocatedUnfairLock<[UUID: HandleBox]>(initialState: [:])
    private let kernelTruthProbe: @Sendable () -> KernelPhysicalFramebufferTruth

    public init(
        kernelTruthProbe: @escaping @Sendable () -> KernelPhysicalFramebufferTruth =
            KernelPhysicalFramebufferTruth.liveProbe
    ) {
        self.kernelTruthProbe = kernelTruthProbe
    }

    deinit {
        handles.withLock { $0.removeAll() }
    }

    public var isVirtualDisplayAvailable: Bool {
        gdd_vd_is_available()
    }

    public func mainDisplayID() -> UInt32 {
        CGMainDisplayID()
    }

    @MainActor
    public static func refreshCachedScreenNamesOnMainThread() {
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
        if Thread.isMainThread {
            MainActor.assumeIsolated { refreshCachedScreenNamesOnMainThread() }
        }
        return cachedScreenNames.withLock { $0 }
    }

    internal func activeOwnedDisplayIDs() -> Set<UInt32> {
        let snapshot = handles.withLock { Array($0.values) }
        var ids = Set<UInt32>()
        for box in snapshot where !gdd_vd_is_terminated(box.rawHandle) {
            ids.insert(box.displayID)
        }
        return ids
    }

    public func onlineDisplays() -> [DisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        let mainID = CGMainDisplayID()
        let names = Self.currentScreenNamesByID()
        let ownedIDs = activeOwnedDisplayIDs()
        let truth = kernelTruthProbe()

        return ids.prefix(Int(count)).map { dispID in
            let builtin = CGDisplayIsBuiltin(dispID) != 0
            let vendor = CGDisplayVendorNumber(dispID)
            let model = CGDisplayModelNumber(dispID)
            let serial = CGDisplaySerialNumber(dispID)
            let active = CGDisplayIsActive(dispID) != 0
            let asleep = CGDisplayIsAsleep(dispID) != 0
            let inMirrorSet = CGDisplayIsInMirrorSet(dispID) != 0
            let mirrorsID = CGDisplayMirrorsDisplay(dispID)
            let isOpenBuiltin = builtin && !truth.isClamshellClosed
            let hasPhysFB =
                isOpenBuiltin
                || (!builtin && truth.hasPhysicalPort(vendorNumber: vendor, modelNumber: model))
            let key = KernelPhysicalFramebufferTruth.VendorProductKey(vendor: vendor, product: model)
            let resolvedName: String? =
                if let cached = names[dispID], !cached.isEmpty {
                    cached
                } else if ownedIDs.contains(dispID) || vendor == StageDisplayConstants.gddVendorID {
                    StageDisplayConstants.stageDisplayName
                } else {
                    truth.productNamesByKey[key]
                }

            return DisplayInfo(
                id: dispID,
                frame: StageRect(CGDisplayBounds(dispID)),
                isMain: dispID == mainID,
                isBuiltin: builtin,
                vendorNumber: vendor,
                modelNumber: model,
                serialNumber: serial,
                name: resolvedName,
                isActive: active,
                isAsleep: asleep,
                isInMirrorSet: inMirrorSet,
                mirrorsDisplayID: mirrorsID,
                isClamshellClosed: truth.isClamshellClosed,
                hasPhysicalFramebuffer: hasPhysFB,
                ownedStageIDs: ownedIDs
            )
        }
    }

    public func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        guard isVirtualDisplayAvailable else {
            throw VirtualStageError.virtualDisplayUnavailable(
                "CGVirtualDisplay runtime API is unavailable.")
        }
        var createdID: CGDirectDisplayID = kCGNullDirectDisplay
        var rawErr: UnsafePointer<CChar>?
        guard
            let handle = spec.name.withCString({
                gdd_vd_create(
                    $0,
                    UInt32(max(320, spec.width)),
                    UInt32(max(240, spec.height)),
                    spec.refreshRate,
                    spec.hiDPI,
                    spec.productID,
                    spec.vendorID,
                    spec.serialNumber,
                    &createdID,
                    &rawErr)
            }),
            createdID != kCGNullDirectDisplay
        else {
            throw VirtualStageError.virtualDisplayCreateFailed(
                rawErr.map { String(cString: $0) } ?? "Unknown CGVirtualDisplay creation failure")
        }
        let alloc = VirtualDisplayAllocation(displayID: createdID)
        let box = HandleBox(handle, displayID: createdID)
        handles.withLock { $0[alloc.token] = box }
        return alloc
    }

    public func reconfigureVirtualDisplay(
        token: UUID,
        width: Int,
        height: Int,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false
    ) throws {
        guard let box = handles.withLock({ $0[token] }) else {
            throw VirtualStageError.virtualDisplayReconfigureFailed(
                "Virtual display handle not found for token \(token).")
        }
        var rawErr: UnsafePointer<CChar>?
        let ok = gdd_vd_reconfigure(
            box.rawHandle,
            UInt32(max(320, width)),
            UInt32(max(240, height)),
            refreshRate,
            hiDPI,
            &rawErr
        )
        if !ok {
            throw VirtualStageError.virtualDisplayReconfigureFailed(
                rawErr.map { String(cString: $0) } ?? "CGVirtualDisplay reconfigure failed")
        }
    }

    public func destroyVirtualDisplay(token: UUID) {
        _ = handles.withLock { $0.removeValue(forKey: token) }
    }

    public func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        try configureDisplayTopology(
            origins: origins,
            unmirrorDisplayIDs: Array(activeOwnedDisplayIDs()))
    }

    public func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorDisplayIDs: [UInt32]
    ) throws {
        let targetUnmirror = Set(unmirrorDisplayIDs).union(activeOwnedDisplayIDs())
        guard !origins.isEmpty || !targetUnmirror.isEmpty else { return }

        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 32)
        var onlineCount: UInt32 = 0
        let listedOK = (CGGetOnlineDisplayList(32, &onlineIDs, &onlineCount) == .success)
        let activeList = listedOK ? Array(onlineIDs.prefix(Int(onlineCount))) : []

        var displaysToUnmirror: [CGDirectDisplayID] = []
        for candidate in targetUnmirror where candidate != kCGNullDirectDisplay {
            if CGDisplayIsInMirrorSet(candidate) != 0
                || CGDisplayMirrorsDisplay(candidate) != kCGNullDirectDisplay
            {
                displaysToUnmirror.append(candidate)
            }
            for peer in activeList
            where peer != candidate && CGDisplayMirrorsDisplay(peer) == candidate {
                if !displaysToUnmirror.contains(peer) {
                    displaysToUnmirror.append(peer)
                }
            }
        }

        guard !origins.isEmpty || !displaysToUnmirror.isEmpty else { return }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else {
            throw VirtualStageError.displayConfigurationFailed("CGBeginDisplayConfiguration failed.")
        }
        for mirroredID in displaysToUnmirror {
            if CGConfigureDisplayMirrorOfDisplay(cfg, mirroredID, kCGNullDirectDisplay) != .success {
                _ = CGCancelDisplayConfiguration(cfg)
                throw VirtualStageError.displayConfigurationFailed(
                    "CGConfigureDisplayMirrorOfDisplay(unmirror) failed for display \(mirroredID).")
            }
        }
        if let bad = origins.first(where: {
            CGConfigureDisplayOrigin(
                cfg,
                $0.displayID,
                Int32($0.origin.x.rounded()),
                Int32($0.origin.y.rounded())
            ) != .success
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

    public init(ax: AXClient = AXClient()) {
        self.ax = ax
    }

    public func readGeminiWindowFrame() -> StageRect? {
        guard let win = locateWindow(),
            let pos: CGPoint = copyAXValue(win, kAXPositionAttribute, .cgPoint, .zero),
            let size: CGSize = copyAXValue(win, kAXSizeAttribute, .cgSize, .zero),
            size.width > 0,
            size.height > 0
        else {
            return nil
        }
        return StageRect(CGRect(origin: pos, size: size))
    }

    @discardableResult
    public func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        withUnsafePointer(to: origin.cgPoint) { setWindowAXValue(.cgPoint, $0, kAXPositionAttribute) }
    }

    @discardableResult
    public func setGeminiWindowSize(_ size: StageSize) -> Bool {
        guard size.width > 0 && size.height > 0 else { return false }
        return withUnsafePointer(to: size.cgSize) { setWindowAXValue(.cgSize, $0, kAXSizeAttribute) }
    }

    @MainActor
    public static func refreshCachedVisibleMainFrameOnMainThread() {
        let s = NSScreen.screens
        if s.isEmpty {
            cachedVisibleMainFrame.withLock { $0 = nil }
            return
        }
        let mainID = CGMainDisplayID()
        guard let firstScreen = s.first,
            firstScreen.cgDisplayID == mainID,
            let matchedMain = s.first(where: { $0.cgDisplayID == mainID })
        else {
            return
        }
        let vf = matchedMain.visibleFrame
        let h = Double(firstScreen.frame.height)
        guard vf.width > 0 && vf.height > 0 && h > 0 else { return }
        cachedVisibleMainFrame.withLock {
            $0 = StageRect(
                x: Double(vf.minX),
                y: h - Double(vf.maxY),
                width: Double(vf.width),
                height: Double(vf.height))
        }
    }

    public func visibleMainDisplayFrame() -> StageRect? {
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.refreshCachedVisibleMainFrameOnMainThread() }
        }
        let bounds = StageRect(CGDisplayBounds(CGMainDisplayID()))
        guard bounds.width > 0 && bounds.height > 0 else { return nil }
        let cached = Self.cachedVisibleMainFrame.withLock { $0 }.flatMap {
            bounds.contains($0.center) ? $0 : nil
        }
        return cached ?? fallbackVisibleMainFrame(bounds)
    }

    public func isGeminiFrontmost() -> Bool {
        guard let r = ax.runningApp() else { return false }
        let axFront =
            ax.isAXTrusted()
            ? copyAXBool(ax.appElement(for: r.processIdentifier), kAXFrontmostAttribute)
            : nil
        if let axFront {
            return axFront
        }
        if let liveFront = FocusGuard.liveFrontmostApp() {
            return liveFront.processIdentifier == r.processIdentifier
                || liveFront.bundleIdentifier == AXClient.geminiBundleIdentifier
        }
        return r.isActive
    }

    @discardableResult
    public func revealAndRaiseGeminiWindow() -> Bool {
        guard let r = ax.runningApp() else { return false }
        let appEl = ax.appElement(for: r.processIdentifier)
        if FocusGuard.isAppHidden(r) || r.isHidden {
            setAX(appEl, kAXHiddenAttribute, kCFBooleanFalse)
            _ = r.unhide()
        }
        let win = locateWindow(in: appEl, allowFallback: true)
        if let win {
            if copyAXBool(win, kAXMinimizedAttribute) == true {
                setAX(win, kAXMinimizedAttribute, kCFBooleanFalse)
            }
            setAX(win, kAXMainAttribute, kCFBooleanTrue)
            _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
        setAX(appEl, kAXFrontmostAttribute, kCFBooleanTrue)
        return r.activate() || win != nil
    }

    @discardableResult
    private func setAX(_ el: AXUIElement, _ attr: String, _ val: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(el, attr as CFString, val) == .success
    }

    private func locateWindow(in providedAppEl: AXUIElement? = nil, allowFallback: Bool = false)
        -> AXUIElement?
    {
        guard ax.isAXTrusted(),
            let appEl =
                providedAppEl ?? ax.runningApp().map({ ax.appElement(for: $0.processIdentifier) })
        else { return nil }
        let wins = ax.copyElementArrayAttribute(appEl, attribute: kAXWindowsAttribute)
        return ax.selectBestWindowElement(in: wins, allowFallback: allowFallback)
    }

    private func setWindowAXValue(_ type: AXValueType, _ ptr: UnsafeRawPointer, _ attr: String)
        -> Bool
    {
        guard let win = locateWindow(), let axVal = AXValueCreate(type, ptr) else { return false }
        return setAX(win, attr, axVal)
    }

    private func copyAXAttr<T>(
        _ el: AXUIElement, _ attr: String, _ tid: CFTypeID, as targetType: T.Type
    ) -> T? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success else {
            return nil
        }
        return cfSafeCast(raw, expectedTypeID: tid, as: targetType)
    }

    private func copyAXValue<T>(
        _ el: AXUIElement,
        _ attr: String,
        _ type: AXValueType,
        _ initial: T
    ) -> T? {
        guard let axVal = copyAXAttr(el, attr, AXValueGetTypeID(), as: AXValue.self),
            AXValueGetType(axVal) == type
        else {
            return nil
        }
        var out = initial
        return withUnsafeMutablePointer(to: &out) {
            AXValueGetValue(axVal, type, $0)
        } ? out : nil
    }

    private func copyAXBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        copyAXAttr(el, attr, CFBooleanGetTypeID(), as: CFBoolean.self).map {
            CFBooleanGetValue($0)
        }
    }
}
