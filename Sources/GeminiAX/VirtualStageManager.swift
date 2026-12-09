@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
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
    public init(stageFrame: StageRect, mainFrame: StageRect, otherPhysicalFrames: [StageRect] = []) {
        self.stageFrame = stageFrame
        self.mainFrame = mainFrame
        self.otherPhysicalFrames = otherPhysicalFrames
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
        let cands = wins.enumerated().map {
            AXClient.WindowCandidate(
                index: $0, size: copyAXValue($1, kAXSizeAttribute, .cgSize, .zero),
                isMinimized: copyAXBool($1, kAXMinimizedAttribute) ?? false)
        }
        return wins.isEmpty
            ? nil
            : (AXClient.selectBestWindowIndex(from: cands).map { wins[$0] }
                ?? (allowFallback
                    ? wins[
                        cands.first(where: { $0.size.map { $0.width >= 400 && $0.height >= 300 } ?? false })?.index ?? 0
                    ] : nil))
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

/// Manages the diagonal off-corner virtual stage display (`GDD Virtual Stage`), headless primary display pair,
/// anti-usurpation main-display protection, 30ms verified window parking, and cursor electronic fence.
public actor VirtualStageManager: StageControlling {
    public static let sideBySideVisibleRatioThreshold: Double = 0.40

    private struct CursorFenceSyncState: Sendable {
        var activeMode: StageMode = .keepBehind, reusedExternalDisplay = false, stageDisplayID: UInt32?,
            expectedMainDisplayID: UInt32?, generation: UInt64 = 0, geometry: CursorFenceGeometry?,
            subscribers: Set<UUID> = []
    }
    private let displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning,
        prefsStore: StageWindowPrefsStore?, daemonPID: Int32?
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
    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        prefsStore: StageWindowPrefsStore? = nil, moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000, maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3, daemonPID: Int32? = nil
    ) {
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.prefsStore = prefsStore
        self.lastMainScreenFrame = prefsStore?.loadLastMainScreenFrame()
        self.moveVerifyDelayNanoseconds = moveVerifyDelayNanoseconds
        self.topologySettleDelayNanoseconds = topologySettleDelayNanoseconds
        self.maxMainDisplayCorrections = max(0, maxMainDisplayCorrections)
        self.maxWindowMoveAttempts = max(1, maxWindowMoveAttempts)
        self.daemonPID = daemonPID
    }

    public func handle(_ directive: StageDirective) async -> StageOutcome {
        switch directive.action {
        case .status: outcome()
        case .ensure: await ensureStage(requestedWindowSize: directive.windowSize)
        case .park:
            await parkGeminiWindow(
                respectRecallHold: directive.respectRecallHold ?? false, visibleAreaRatio: directive.visibleAreaRatio)
        case .recall: await recallGeminiWindow(reason: directive.reason)
        case .releaseHold: releaseRecallHold(reason: directive.reason)
        case .summon: await summonToMainDisplay(source: directive.source ?? directive.reason ?? "ipc_summon")
        case .stop: await shutdown(reason: directive.reason ?? "ipc_stop", manualStageOff: true)
        }
    }

    public func statusSnapshot(daemonRunning: Bool = true) -> StageStatusSnapshot {
        let displays = displayController.onlineDisplays()
        let mainDisp = mainDisplay(in: displays)
        let stageDisp = isolatedStage(in: displays)
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let effectiveMode: StageMode = (stageDisp != nil) ? .virtualStage : .keepBehind
        let effectiveWindowState: StageWindowState =
            (stageDisp == nil && windowState == .cloakedOnStage) ? .degradedKeepBehind : windowState
        FocusGuard.updateVirtualStageActiveCache(daemonRunning && effectiveMode == .virtualStage)
        return StageStatusSnapshot(
            daemonRunning: daemonRunning, daemonPID: daemonRunning ? (daemonPID ?? Darwin.getpid()) : nil,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable, activeMode: effectiveMode,
            isHeadless: StageTopologyPlanner.isHeadlessEnvironment(displays: displays),
            reusedExternalDisplay: reusedExternalDisplay && stageDisp != nil, mainDisplay: mainDisp,
            stageDisplay: stageDisp, geminiWindowFrame: winFrame,
            isGeminiParked: Self.isParked(winFrame, on: stageDisp), recallHoldReason: recallHoldReason,
            degradedReason: degradedReason, onlineDisplayCount: displays.count, windowState: effectiveWindowState,
            lastMainScreenFrame: lastMainScreenFrame)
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
        let targetSize =
            requestedWindowSize ?? windowPositioner.readGeminiWindowFrame()?.size
            ?? StageDisplayConstants.defaultWindowSize
        let requiredSize = StageTopologyPlanner.computeStageSize(windowSize: targetSize)
        let displays = displayController.onlineDisplays()
        if let existing = activeStage(in: displays) {
            if isolatedStage(in: displays) == nil {
                let win = windowPositioner.readGeminiWindowFrame()
                let wasParked = shouldTreatWindowAsParked(winFrame: win, on: existing)
                return await resolveStageMainCollision(
                    stageDisp: existing, displays: displays, targetSize: targetSize, wasParked: wasParked,
                    winBefore: win
                ).outcome
            }
            let minSize =
                reusedExternalDisplay
                ? StageTopologyPlanner.minimumReusableStageSize(windowSize: targetSize) : requiredSize
            if existing.frame.width >= minSize.width, existing.frame.height >= minSize.height {
                return setStage(
                    id: existing.id, mainID: expectedMainDisplayID, reused: reusedExternalDisplay,
                    msg: "Virtual stage already active.")
            }
            if let ownedStage = ownedStageAllocation, ownedStage.displayID == existing.id {
                if (try? displayController.reconfigureVirtualDisplay(
                    token: ownedStage.token, width: Int(requiredSize.width), height: Int(requiredSize.height),
                    refreshRate: 60.0, hiDPI: false)) != nil
                {
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID,
                        msg: "Reconfigured virtual stage to \(Int(requiredSize.width))x\(Int(requiredSize.height)).")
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
        let existingMain: DisplayInfo?
        let primarySize: StageSize?
        let stageSize: StageSize
        let stageOrigin: StagePoint
        switch StageTopologyPlanner.planTopology(
            displays: refreshed, windowSize: targetSize, preferReuseExternal: true,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable)
        {
        case .reuseExistingStage(let reusable, _):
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
                    height: Int(stageSize.height), serialNumber: stageSerial))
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
                return setStage(
                    id: stageID, mainID: mainID,
                    msg: ownedPrimaryAllocation != nil
                        ? "Created headless primary + diagonal stage virtual display pair."
                        : "Created diagonal virtual stage display (\(Int(stageSize.width))x\(Int(stageSize.height))) at (\(Int(stageOrigin.x)), \(Int(stageOrigin.y)))."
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
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame { _ = recordMainScreenWindowFrameIfValid(initialFrame) }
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
        if let stageDisp = isolatedStage(in: displays),
            displays.contains(where: { $0.id != stageDisp.id && $0.frame.intersects(stageDisp.frame) })
        {
            let stageID = stageDisp.id
            let others = displays.filter { $0.id != stageID }
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let onStage = winBefore.map { Self.isWindowOnDisplay($0, stageDisp) } ?? false
            let wasParked = shouldTreatWindowAsParked(winFrame: winBefore, on: stageDisp) && onStage
            if ownedStageAllocation?.displayID == stageID, let mainDisp = others.first(where: \.isMain) ?? others.first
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
                        preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil)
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

    nonisolated fileprivate func unregisterFenceSubscriber(_ id: UUID) {
        _ = cursorFenceSync.withLock { $0.subscribers.remove(id) }
    }
    nonisolated fileprivate var currentFenceGeometry: CursorFenceGeometry? { cursorFenceSync.withLock { $0.geometry } }
    nonisolated internal var cursorFenceObserverCountForTesting: Int {
        cursorFenceSync.withLock { $0.subscribers.count }
    }

    nonisolated internal func refreshCursorFenceGeometry(adding: UUID? = nil) {
        let snap = cursorFenceSync.withLock {
            ($0.activeMode, $0.reusedExternalDisplay, $0.stageDisplayID, $0.expectedMainDisplayID, $0.generation)
        }
        let fresh = computeCursorFenceGeometry(
            activeMode: snap.0, reused: snap.1, stageID: snap.2, expectedMainID: snap.3)
        cursorFenceSync.withLock { s in
            if let adding { s.subscribers.insert(adding) }
            if s.generation == snap.4 { s.geometry = fresh }
        }
    }

    private nonisolated func computeCursorFenceGeometry(
        activeMode: StageMode, reused: Bool, stageID: UInt32?, expectedMainID: UInt32?
    ) -> CursorFenceGeometry? {
        guard activeMode == .virtualStage, !reused, let stageID else { return nil }
        let displays = displayController.onlineDisplays()
        guard let stageDisp = displays.first(where: { $0.id == stageID && !$0.isMain }),
            let mainDisp = displays.first(where: { $0.isMain && $0.id != stageID }) ?? expectedMainID.flatMap({ id in
                displays.first(where: { $0.id == id && $0.id != stageID })
            }) ?? displays.first(where: { $0.id != stageID }), stageDisp.frame.width > 0, stageDisp.frame.height > 0,
            mainDisp.frame.width > 0, mainDisp.frame.height > 0
        else { return nil }
        return CursorFenceGeometry(
            stageFrame: stageDisp.frame, mainFrame: mainDisp.frame,
            otherPhysicalFrames: displays.compactMap {
                ($0.id != stageDisp.id && $0.id != mainDisp.id && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
                    && $0.frame.width > 0 && $0.frame.height > 0) ? $0.frame : nil
            })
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
        let stageSize = StageTopologyPlanner.computeStageSize(windowSize: targetSize)
        let stageOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
            avoiding: [primaryDisp], fallbackMain: primaryDisp.frame)
        let stageSerial =
            (primaryDisp.serialNumber == StageDisplayConstants.gddStageSerialNumber)
            ? (StageDisplayConstants.gddStageSerialNumber &+ 1) : StageDisplayConstants.gddStageSerialNumber
        var createdAlloc: VirtualDisplayAllocation?
        do {
            let alloc = try displayController.createVirtualDisplay(
                VirtualDisplaySpec(
                    name: StageDisplayConstants.stageDisplayName, width: Int(stageSize.width),
                    height: Int(stageSize.height), serialNumber: stageSerial))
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
        let stageOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
            avoiding: others, fallbackMain: StageRect(origin: StagePoint(x: 0, y: 0), size: targetMain.frame.size))
        if await configureAndProtectMain(
            [(targetMain.id, StagePoint(x: 0, y: 0)), (stageDisp.id, stageOrigin)], mainID: targetMain.id,
            mainOrigin: StagePoint(x: 0, y: 0), stageID: stageDisp.id, stageOrigin: stageOrigin) == nil
        {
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
        FocusGuard.updateVirtualStageActiveCache(mode == .virtualStage)
        cursorFenceSync.withLock {
            $0.generation = $0.generation &+ 1
            $0.activeMode = mode
            $0.reusedExternalDisplay = isReused
            $0.stageDisplayID = id
            $0.expectedMainDisplayID = mainID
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
        let maxSafe = StageSize(
            width: max(StageWindowPrefsStore.minimumValidWidth, bounds.width - inset * 2.0),
            height: max(StageWindowPrefsStore.minimumValidHeight, bounds.height - inset * 2.0))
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
            if let d = desired, resizeMain {
                _ = windowPositioner.setGeminiWindowSize(d.size)
            } else if desired == nil, curSize.width > maxSafe.width || curSize.height > maxSafe.height,
                windowPositioner.setGeminiWindowSize(
                    StageSize(width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height)))
            {
                curSize = StageSize(
                    width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height))
            }
            _ = windowPositioner.setGeminiWindowOrigin(
                desired?.origin ?? StageTopologyPlanner.computeParkWindowOrigin(stageFrame: bounds, windowSize: curSize)
            )
            if revealFirst && attempt == 0 { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame() {
                curSize = actual.size
                verified = StageTopologyPlanner.isWindowFullyContained(actual, within: bounds, inset: inset)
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

@MainActor public final class StageEventMonitor {
    public nonisolated static let disableCursorFenceEnvKey = "GDD_DISABLE_CURSOR_FENCE",
        defaultCursorFenceDebounceNanoseconds: UInt64 = 12_000_000
    public nonisolated static func isCursorFenceEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !["1", "true", "yes", "on"].contains(
            environment[disableCursorFenceEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")
    }

    public nonisolated static func defaultWarpCursor(_ point: StagePoint) {
        _ = CGWarpMouseCursorPosition(point.cgPoint)
        _ = CGAssociateMouseAndMouseCursorPosition(1)
    }

    private enum TaskKey: Sendable { case recheck, frame, topology }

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
            globalMouseMonitorToken: Any?, fenceSubscriberID: UUID?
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
        environmentProvider: @Sendable () -> [String: String], cursorLocationProvider: @Sendable () -> StagePoint?,
        cursorWarpHandler: @Sendable (StagePoint) -> Void,
        cleanupState = OSAllocatedUnfairLock<CleanupState>(initialState: CleanupState())
    public init(
        manager: VirtualStageManager, automationState: StageAutomationState = .shared,
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(), axClient: AXClient = AXClient(),
        deferredRecheckScheduleMilliseconds: [Int] = StageActivationClassifier
            .defaultDeferredRecheckScheduleMilliseconds,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        cursorLocationProvider: @escaping @Sendable () -> StagePoint? = {
            CGEvent(source: nil).map { StagePoint($0.location) }
        }, cursorWarpHandler: @escaping @Sendable (StagePoint) -> Void = StageEventMonitor.defaultWarpCursor,
        uptimeNanosecondsProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        cursorFenceDebounceNanoseconds: UInt64 = StageEventMonitor.defaultCursorFenceDebounceNanoseconds
    ) {
        _ = (uptimeNanosecondsProvider, cursorFenceDebounceNanoseconds)
        self.manager = manager
        self.automationState = automationState
        self.deferredRecheckScheduleMilliseconds = deferredRecheckScheduleMilliseconds
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.axClient = axClient
        self.environmentProvider = environmentProvider
        self.cursorLocationProvider = cursorLocationProvider
        self.cursorWarpHandler = cursorWarpHandler
    }

    private nonisolated static func performMainThreadCleanup(_ s: CleanupState) {
        if let mouseToken = s.globalMouseMonitorToken { NSEvent.removeMonitor(mouseToken) }
        s.workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        s.appCenterTokens.forEach { NotificationCenter.default.removeObserver($0) }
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
        if let fenceID = ex.fenceSubscriberID { manager.unregisterFenceSubscriber(fenceID) }
        ex.tasks.values.forEach { $0.cancel() }
        if let ptr = ex.axCallbackBoxPtr {
            Unmanaged<WeakCallbackBox>.fromOpaque(ptr).takeUnretainedValue().monitor = nil
        }
        guard
            !ex.workspaceTokens.isEmpty || !ex.appCenterTokens.isEmpty || ex.globalMouseMonitorToken != nil
                || ex.axObserver != nil || ex.axCallbackBoxPtr != nil
        else { return }
        if Thread.isMainThread {
            Self.performMainThreadCleanup(ex)
        } else {
            DispatchQueue.main.async { Self.performMainThreadCleanup(ex) }
        }
    }

    deinit { detachAndTeardown(requireStarted: false) }

    private func syncCachesAndFence(adding fenceID: UUID? = nil, reconcileReason: String? = nil) {
        LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
        LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
        if fenceID != nil || reconcileReason != nil { manager.refreshCursorFenceGeometry(adding: fenceID) }
        if let reconcileReason { scheduleTopologyReconcile(reason: reconcileReason) }
    }

    public func start() {
        var prev = true
        cleanupState.withLockUnchecked { (prev, $0.isStarted) = ($0.isStarted, true) }
        guard !prev else { return }
        let fenceID: UUID? = Self.isCursorFenceEnabled(environment: environmentProvider()) ? UUID() : nil
        syncCachesAndFence(adding: fenceID)
        let mouseToken: Any? =
            (fenceID != nil)
            ? NSEvent.addGlobalMonitorForEvents(matching: [
                .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            ]) { [weak self] _ in _ = self?.evaluateCursorFence() } : nil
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
        wsTokens += [
            (NSWorkspace.didWakeNotification, "system_wake"), (NSWorkspace.screensDidWakeNotification, "screens_wake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session_active"),
        ].map { name, reason in
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleTopologyReconcile(reason: reason) }
            }
        }
        let appToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncCachesAndFence(reconcileReason: "screen_parameters_changed") }
        }
        cleanupState.withLockUnchecked {
            $0.workspaceTokens = wsTokens
            $0.appCenterTokens = [appToken]
            $0.globalMouseMonitorToken = mouseToken
            $0.fenceSubscriberID = fenceID
        }
        if let running = axClient.runningApp() { attachAXObserverIfNeeded(pid: running.processIdentifier) }
    }

    public func stop() { detachAndTeardown(requireStarted: true) }

    @discardableResult nonisolated internal func evaluateCursorFence() -> StagePoint? {
        guard let geom = cachedCursorFenceGeometryForTesting, let cursor = cursorLocationProvider(),
            let clamped = StageTopologyPlanner.clampCursorOutOfVirtualStage(
                cursor: cursor, stageFrame: geom.stageFrame, mainFrame: geom.mainFrame,
                otherPhysicalFrames: geom.otherPhysicalFrames)
        else { return nil }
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
        switch StageActivationClassifier.classify(
            gateState: automationState.probeState(), secondsSinceLastLeftClick: clickAge, cursorLocation: cursor,
            mainFrame: mainFrame, mainVisibleFrame: windowPositioner.visibleMainDisplayFrame() ?? mainFrame,
            isCursorOverSystemSummonSurface: (cursorLocationOverride != nil)
                ? true : (cursor.map(Self.isCursorOverDockOrNotificationWindow) ?? false))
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
                            isGeminiParkedOnStage: snap.isGeminiParked)
                        {
                            _ = await manager.summonToMainDisplay(source: "deferred_cmd_tab")
                        }
                        if liveGate == .idle { return }
                    }
                })
        }
    }

    private static func isCursorOverDockOrNotificationWindow(at point: StagePoint) -> Bool {
        for entry
            in (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]) ?? []
        {
            guard ((entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0) > 0.01,
                let frame = FocusGuard.extractWindowFrame(from: entry[kCGWindowBounds as String]), frame.width > 10,
                frame.height > 10, StageRect(frame).contains(point)
            else { continue }
            if let owner = (entry[kCGWindowOwnerName as String] as? String)?.lowercased(),
                ["dock", "notification center", "notificationcenter"].contains(owner)
            {
                return true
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
        scheduleDelayed(.topology, ns: 1_200_000_000) { [manager] in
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
