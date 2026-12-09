import Darwin
import Foundation
import os

public struct StagePoint: Codable, Sendable, Equatable {
    public var x, y: Double
    public init(x: Double, y: Double) { (self.x, self.y) = (x, y) }
}

public struct StageSize: Codable, Sendable, Equatable {
    public var width, height: Double
    public init(width: Double, height: Double) { (self.width, self.height) = (width, height) }
}

public struct StageRect: Codable, Sendable, Equatable {
    public var x, y, width, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(origin: StagePoint, size: StageSize) {
        self.init(x: origin.x, y: origin.y, width: size.width, height: size.height)
    }
    public var origin: StagePoint { StagePoint(x: x, y: y) }
    public var size: StageSize { StageSize(width: width, height: height) }
    public var minX: Double { min(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxX: Double { max(x, x + width) }
    public var maxY: Double { max(y, y + height) }
    public var midX: Double { (minX + maxX) * 0.5 }
    public var midY: Double { (minY + maxY) * 0.5 }
    public var center: StagePoint { StagePoint(x: midX, y: midY) }
    internal var isValidPositive: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width > 0 && height > 0 && maxX.isFinite
            && maxY.isFinite
    }

    public func contains(_ p: StagePoint) -> Bool {
        width > 0 && height > 0 && p.x >= minX && p.x < maxX && p.y >= minY && p.y < maxY
    }

    public func intersects(_ o: StageRect) -> Bool {
        width > 0 && height > 0 && o.width > 0 && o.height > 0 && max(minX, o.minX) < min(maxX, o.maxX)
            && max(minY, o.minY) < min(maxY, o.maxY)
    }
}

public enum AutomationGateState: String, Codable, Sendable, Equatable {
    case active
    case tailDebounce = "tail_debounce"
    case idle
}

public final class StageAutomationState: Sendable {
    public static let shared = StageAutomationState(), defaultTailDebounceMs: Int64 = 350

    private struct Inner: Sendable { var activeDepth = 0, lastReleasedMs: Int64?, latestHumanSummonMs: Int64? }
    private let lock = OSAllocatedUnfairLock<Inner>(initialState: Inner())
    public init() {}

    public static func currentEpochMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1_000.0).rounded()) }

    public func begin(nowMs: Int64 = StageAutomationState.currentEpochMs()) {
        lock.withLock { if nowMs != .min { $0.activeDepth += 1 } }
    }

    public func end(nowMs: Int64 = StageAutomationState.currentEpochMs()) {
        lock.withLock {
            $0 = Inner(
                activeDepth: max(0, $0.activeDepth - 1), lastReleasedMs: nowMs,
                latestHumanSummonMs: $0.latestHumanSummonMs)
        }
    }

    public func withAutomation<T>(_ body: () async throws -> T) async rethrows -> T {
        begin()
        defer { end() }
        return try await body()
    }

    public func probeState(
        nowMs: Int64 = StageAutomationState.currentEpochMs(),
        tailDebounceMs: Int64 = StageAutomationState.defaultTailDebounceMs
    ) -> AutomationGateState {
        lock.withLock { s in
            s.activeDepth > 0
                ? .active
                : ((tailDebounceMs > 0
                    && s.lastReleasedMs.map { (-1_000...tailDebounceMs).contains(nowMs - $0) } == true)
                    ? .tailDebounce : .idle)
        }
    }

    public func recordHumanSummon(atMs: Int64 = StageAutomationState.currentEpochMs()) {
        lock.withLock { $0.latestHumanSummonMs = atMs }
    }

    public func latestHumanSummonMs() -> Int64? { lock.withLock { $0.latestHumanSummonMs } }
}

public struct StageWindowPrefs: Codable, Sendable, Equatable {
    public var lastMainScreenFrame: StageRect, updatedAtMs: Int64
    public init(lastMainScreenFrame: StageRect, updatedAtMs: Int64) {
        self.lastMainScreenFrame = lastMainScreenFrame
        self.updatedAtMs = updatedAtMs
    }
}

public struct StageWindowPrefsStore: Sendable {
    public static let minimumValidWidth: Double = 480.0, minimumValidHeight: Double = 360.0
    public let fileURL: URL
    public init(stateDir: URL? = nil, filePath: String? = nil) {
        self.fileURL = URL(fileURLWithPath: filePath ?? GDDPaths.stageWindowPrefsPath(stateDir: stateDir))
    }

    public static func isValidMainScreenFrame(_ f: StageRect) -> Bool {
        f.isValidPositive && f.width >= minimumValidWidth && f.height >= minimumValidHeight
    }

    @discardableResult public func saveLastMainScreenFrame(
        _ frame: StageRect, updatedAtMs: Int64 = StageAutomationState.currentEpochMs()
    ) -> Bool {
        Self.isValidMainScreenFrame(frame)
            && (try? JSONEncoder().encode(StageWindowPrefs(lastMainScreenFrame: frame, updatedAtMs: updatedAtMs)))
                .flatMap { try? GDDPaths.atomicWritePrivate($0, to: fileURL) } != nil
    }

    public func loadLastMainScreenFrame() -> StageRect? { loadPrefs()?.lastMainScreenFrame }

    public func loadPrefs() -> StageWindowPrefs? {
        (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(StageWindowPrefs.self, from: $0) }.flatMap
        { Self.isValidMainScreenFrame($0.lastMainScreenFrame) ? $0 : nil }
    }
}

public enum StageMode: String, Codable, Sendable, Equatable, CaseIterable {
    case auto
    case virtualStage = "virtual_stage"
    case keepBehind = "keep_behind"
    case autoHide = "auto_hide"
    public static func parse(_ raw: String) -> StageMode? {
        [
            "auto": .auto, "virtual_stage": .virtualStage, "virtualstage": .virtualStage, "stage": .virtualStage,
            "keep_behind": .keepBehind, "keepbehind": .keepBehind, "auto_hide": .autoHide, "autohide": .autoHide,
        ][raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }
}

public enum StageDisplayConstants {
    public static let gddVendorID: UInt32 = 0x4744, crispVendorID: UInt32 = 0xEEEE,
        unknownEDIDVendorID: UInt32 = 0x756E_6B6E, gddPrimaryProductID: UInt32 = 0x4401,
        gddStageProductID: UInt32 = 0x4402, gddPrimarySerialNumber: UInt32 = 0x4744_0001,
        gddStageSerialNumber: UInt32 = 0x4744_0002
    public static let defaultPrimarySize = StageSize(width: 1920, height: 1080),
        minimumStageSize = StageSize(width: 1440, height: 900), defaultWindowSize = StageSize(width: 1280, height: 840),
        primaryDisplayName = "GDD Headless Primary", stageDisplayName = "GDD Virtual Stage"
}

public struct DisplayInfo: Codable, Sendable, Equatable {
    public var id: UInt32, frame: StageRect, isMain: Bool, isBuiltin: Bool, vendorNumber: UInt32, modelNumber: UInt32,
        serialNumber: UInt32, name: String?
    public init(
        id: UInt32, frame: StageRect, isMain: Bool, isBuiltin: Bool, vendorNumber: UInt32 = 0, modelNumber: UInt32 = 0,
        serialNumber: UInt32 = 0, name: String? = nil
    ) {
        self.id = id
        self.frame = frame
        self.isMain = isMain
        self.isBuiltin = isBuiltin
        self.vendorNumber = vendorNumber
        self.modelNumber = modelNumber
        self.serialNumber = serialNumber
        self.name = name
    }
}

public enum StageFallbackReason: String, Codable, Sendable, Equatable {
    case virtualDisplayAPIUnavailable = "virtual_display_api_unavailable"
    case primaryDisplayMissing = "primary_display_missing"
    case usurpedMainDisplayRollback = "usurped_main_display_rollback"
    case displayConfigurationFailed = "display_configuration_failed"
    case windowParkVerificationFailed = "window_park_verification_failed"
    case stageBecameMainDisplay = "stage_became_main_display"
}

public enum StageTopologyAction: Codable, Sendable, Equatable {
    case reuseExistingStage(display: DisplayInfo, parkOrigin: StagePoint)
    case createSingleStage(mainDisplay: DisplayInfo, stageSize: StageSize, stageOrigin: StagePoint)
    case createHeadlessPair(primarySize: StageSize, stageSize: StageSize, stageOrigin: StagePoint)
    case fallbackKeepBehind(reason: StageFallbackReason)
}

public enum StageWindowState: String, Codable, Sendable, Equatable, CaseIterable {
    case foregroundMain = "foreground_main"
    case backgroundMain = "background_main"
    case pinnedForHuman = "pinned_for_human"
    case cloakedOnStage = "cloaked_on_stage"
    case degradedKeepBehind = "degraded_keep_behind"
}

public struct StageStatusSnapshot: Codable, Sendable, Equatable {
    public var daemonRunning: Bool, daemonPID: Int32?, virtualDisplayAvailable: Bool, activeMode: StageMode,
        isHeadless: Bool, reusedExternalDisplay: Bool, mainDisplay: DisplayInfo?, stageDisplay: DisplayInfo?,
        geminiWindowFrame: StageRect?, isGeminiParked: Bool, recallHoldReason: String?, degradedReason: String?,
        onlineDisplayCount: Int, windowState: StageWindowState?, lastMainScreenFrame: StageRect?
    public init(
        daemonRunning: Bool, daemonPID: Int32? = nil, virtualDisplayAvailable: Bool, activeMode: StageMode,
        isHeadless: Bool, reusedExternalDisplay: Bool = false, mainDisplay: DisplayInfo? = nil,
        stageDisplay: DisplayInfo? = nil, geminiWindowFrame: StageRect? = nil, isGeminiParked: Bool = false,
        recallHoldReason: String? = nil, degradedReason: String? = nil, onlineDisplayCount: Int = 0,
        windowState: StageWindowState? = nil, lastMainScreenFrame: StageRect? = nil
    ) {
        self.daemonRunning = daemonRunning
        self.daemonPID = daemonPID
        self.virtualDisplayAvailable = virtualDisplayAvailable
        self.activeMode = activeMode
        self.isHeadless = isHeadless
        self.reusedExternalDisplay = reusedExternalDisplay
        self.mainDisplay = mainDisplay
        self.stageDisplay = stageDisplay
        self.geminiWindowFrame = geminiWindowFrame
        self.isGeminiParked = isGeminiParked
        self.recallHoldReason = recallHoldReason
        self.degradedReason = degradedReason
        self.onlineDisplayCount = onlineDisplayCount
        self.windowState = windowState
        self.lastMainScreenFrame = lastMainScreenFrame
    }
}

public enum StageAction: String, Codable, Sendable, Equatable {
    case status, ensure, park, recall, summon, stop
    case releaseHold = "release_hold"
}

public struct StageDirective: Codable, Sendable, Equatable {
    public var action: StageAction, windowSize: StageSize?, reason: String?, respectRecallHold: Bool?,
        visibleAreaRatio: Double?, source: String?
    public init(
        action: StageAction, windowSize: StageSize? = nil, reason: String? = nil, respectRecallHold: Bool? = nil,
        visibleAreaRatio: Double? = nil, source: String? = nil
    ) {
        self.action = action
        self.windowSize = windowSize
        self.reason = reason
        self.respectRecallHold = respectRecallHold
        self.visibleAreaRatio = visibleAreaRatio
        self.source = source
    }
    public static let status = StageDirective(action: .status), park = StageDirective(action: .park),
        stop = StageDirective(action: .stop)
    public static func ensure(windowSize: StageSize? = nil) -> StageDirective {
        StageDirective(action: .ensure, windowSize: windowSize)
    }

    public static func park(respectRecallHold: Bool, visibleAreaRatio: Double? = nil) -> StageDirective {
        StageDirective(action: .park, respectRecallHold: respectRecallHold, visibleAreaRatio: visibleAreaRatio)
    }

    public static func park(visibleAreaRatio: Double?) -> StageDirective {
        StageDirective(action: .park, visibleAreaRatio: visibleAreaRatio)
    }

    public static func recall(reason: String? = nil) -> StageDirective {
        StageDirective(action: .recall, reason: reason)
    }

    public static func releaseHold(reason: String? = nil) -> StageDirective {
        StageDirective(action: .releaseHold, reason: reason)
    }

    public static func summon(source: String? = nil) -> StageDirective {
        StageDirective(action: .summon, reason: source, source: source)
    }
}

public struct StageOutcome: Codable, Sendable, Equatable {
    public var ok: Bool, status: StageStatusSnapshot?, message: String?, errorCode: String?
    public init(ok: Bool, status: StageStatusSnapshot? = nil, message: String? = nil, errorCode: String? = nil) {
        self.ok = ok
        self.status = status
        self.message = message
        self.errorCode = errorCode
    }
}

public protocol StageControlling: Sendable {
    func handle(_ directive: StageDirective) async -> StageOutcome
    func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot
}

public enum StageTopologyPlanner {
    public static let safeWindowInset: Double = 24.0
    private static let headlessMarkers = [
        "headless", "dummy", "placeholder", "offline", "unplugged", "virtual framebuffer", "none",
    ]
    private static let virtualMarkers = [
        "crisp", "geministage", "gdd virtual stage", "virtual stage", "virtual display", "virtual", "deskpad",
        "fluffydisplay", "betterdisplay virtual",
    ]
    private static func finite(_ v: Double, fallback: Double = 0.0, min minV: Double = 0.0) -> Double {
        v.isFinite ? max(minV, v) : fallback
    }

    private static func effInset(_ wL: Double, _ dL: Double, _ ins: Double) -> Double {
        wL <= dL ? (dL >= wL + ins * 2.0 ? ins : max(0.0, floor((dL - wL) * 0.5))) : 0.0
    }

    public static func isWindowFullyContained(
        _ w: StageRect, within d: StageRect, inset: Double = 0.0, tolerance: Double = 2.0
    ) -> Bool {
        guard w.isValidPositive, d.isValidPositive else { return false }
        let ins = (inset.isFinite && inset > 0) ? inset : 0.0
        let tol = (tolerance.isFinite && tolerance >= 0) ? tolerance : 0.0
        func ok(_ w0: Double, _ w1: Double, _ wL: Double, _ d0: Double, _ d1: Double, _ dL: Double) -> Bool {
            wL <= dL
                ? (w0 >= d0 + effInset(wL, dL, ins) - tol && w1 <= d1 - effInset(wL, dL, ins) + tol)
                : (w0 >= d0 - tol && w0 <= max(d0, d1 - wL) + tol)
        }
        return ok(w.minX, w.maxX, w.width, d.minX, d.maxX, d.width)
            && ok(w.minY, w.maxY, w.height, d.minY, d.maxY, d.height)
    }

    public static func clampWindowOrigin(
        _ windowSize: StageSize, within df: StageRect, preferredOrigin: StagePoint? = nil,
        inset: Double = safeWindowInset
    ) -> StagePoint {
        let w = finite(windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        guard df.isValidPositive else {
            return (preferredOrigin?.x.isFinite == true && preferredOrigin?.y.isFinite == true)
                ? preferredOrigin! : StagePoint(x: 0, y: 0)
        }
        let ins = (inset.isFinite && inset > 0) ? inset : 0.0
        let ix = effInset(w, df.width, ins)
        let iy = effInset(h, df.height, ins)
        let dx =
            (preferredOrigin?.x.isFinite == true)
            ? preferredOrigin!.x : (df.minX + max(0.0, floor((df.width - w) * 0.5)))
        let dy =
            (preferredOrigin?.y.isFinite == true)
            ? preferredOrigin!.y : (df.minY + max(0.0, floor((df.height - h) * 0.5)))
        return StagePoint(
            x: min(max(dx, df.minX + ix), max(df.minX + ix, df.maxX - ix - w)),
            y: min(max(dy, df.minY + iy), max(df.minY + iy, df.maxY - iy - h)))
    }

    public static func isHeadlessEnvironment(displays: [DisplayInfo]) -> Bool {
        displays.isEmpty || (displays.count == 1 && isHeadlessPlaceholderDisplay(displays[0]))
    }

    public static func isHeadlessPlaceholderDisplay(_ d: DisplayInfo) -> Bool {
        if d.isBuiltin || d.vendorNumber == StageDisplayConstants.gddVendorID
            || d.vendorNumber == StageDisplayConstants.crispVendorID
        {
            return false
        }
        if d.id == 0 || d.frame.width <= 0 || d.frame.height <= 0 || (d.frame.width <= 640 && d.frame.height <= 480) {
            return true
        }
        if let n = d.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !n.isEmpty,
            (headlessMarkers.contains(where: n.contains) || virtualMarkers.contains(where: n.contains))
        {
            return headlessMarkers.contains(where: n.contains)
        }
        return d.vendorNumber == 0 || d.vendorNumber == StageDisplayConstants.unknownEDIDVendorID
            || d.vendorNumber == 0xFFFF_FFFF
    }

    public static func minimumReusableStageSize(windowSize: StageSize) -> StageSize {
        StageSize(
            width: max(StageDisplayConstants.minimumStageSize.width, ceil(finite(windowSize.width) + 64.0)),
            height: max(StageDisplayConstants.minimumStageSize.height, ceil(finite(windowSize.height) + 48.0)))
    }

    public static func computeStageSize(windowSize: StageSize) -> StageSize {
        StageSize(
            width: max(
                StageDisplayConstants.minimumStageSize.width, ceil((finite(windowSize.width) + 160.0) / 16.0) * 16.0),
            height: max(
                StageDisplayConstants.minimumStageSize.height, ceil((finite(windowSize.height) + 120.0) / 16.0) * 16.0))
    }

    public static func computeDiagonalStageOrigin(mainFrame: StageRect) -> StagePoint {
        StagePoint(x: mainFrame.maxX, y: mainFrame.maxY)
    }

    public static func computeDiagonalStageOrigin(avoiding displays: [DisplayInfo], fallbackMain: StageRect)
        -> StagePoint
    {
        let valid = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        return (valid.map(\.maxX).max()).flatMap { mx in valid.map(\.maxY).max().map { StagePoint(x: mx, y: $0) } }
            ?? computeDiagonalStageOrigin(mainFrame: fallbackMain)
    }

    public static func computeParkWindowOrigin(stageFrame: StageRect, windowSize: StageSize) -> StagePoint {
        clampWindowOrigin(windowSize, within: stageFrame, preferredOrigin: nil, inset: safeWindowInset)
    }

    public static func computeRecallWindowOrigin(mainFrame: StageRect, windowSize: StageSize) -> StagePoint {
        let w = finite(windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        let ins = (mainFrame.height > h + 80.0) ? 38.0 : 0.0
        let uH = max(1.0, mainFrame.height - ins)
        return StagePoint(
            x: mainFrame.minX + max(0.0, floor((mainFrame.width - min(w, mainFrame.width)) * 0.5)),
            y: mainFrame.minY + ins + max(0.0, floor((uH - min(h, uH)) * 0.5)))
    }

    public static func isWindowOffscreen(windowFrame: StageRect, onlineDisplayFrames: [StageRect]) -> Bool {
        !windowFrame.isValidPositive || onlineDisplayFrames.isEmpty
            || !onlineDisplayFrames.contains {
                isWindowFullyContained(windowFrame, within: $0, inset: 0.0, tolerance: 2.0)
            }
    }

    public static func isReusableVirtualStageDisplay(_ d: DisplayInfo) -> Bool {
        !d.isBuiltin
            && (d.vendorNumber == StageDisplayConstants.gddVendorID
                || d.vendorNumber == StageDisplayConstants.crispVendorID
                || (d.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).map {
                    !($0.isEmpty) && virtualMarkers.contains(where: $0.contains)
                } == true)
    }

    public static func findReusableExternalStage(displays: [DisplayInfo], minSize: StageSize) -> DisplayInfo? {
        displays.filter {
            !$0.isMain && !$0.isBuiltin && $0.frame.width >= minSize.width && $0.frame.height >= minSize.height
                && isReusableVirtualStageDisplay($0)
        }
        .sorted { a, b in
            (a.vendorNumber == StageDisplayConstants.gddVendorID)
                != (b.vendorNumber == StageDisplayConstants.gddVendorID)
                ? (a.vendorNumber == StageDisplayConstants.gddVendorID)
                : ((a.frame.width * a.frame.height != b.frame.width * b.frame.height)
                    ? (a.frame.width * a.frame.height > b.frame.width * b.frame.height) : (a.id < b.id))
        }.first
    }

    public static func planTopology(
        displays: [DisplayInfo], windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true, virtualDisplayAvailable: Bool
    ) -> StageTopologyAction {
        let stageSize = computeStageSize(windowSize: windowSize)
        if isHeadlessEnvironment(displays: displays) {
            return virtualDisplayAvailable
                ? .createHeadlessPair(
                    primarySize: StageDisplayConstants.defaultPrimarySize, stageSize: stageSize,
                    stageOrigin: StagePoint(
                        x: StageDisplayConstants.defaultPrimarySize.width,
                        y: StageDisplayConstants.defaultPrimarySize.height))
                : .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable)
        }
        guard let main = displays.first(where: \.isMain) ?? displays.first else {
            return .fallbackKeepBehind(reason: .primaryDisplayMissing)
        }
        if preferReuseExternal,
            let r = findReusableExternalStage(
                displays: displays, minSize: minimumReusableStageSize(windowSize: windowSize))
        {
            return .reuseExistingStage(
                display: r, parkOrigin: computeParkWindowOrigin(stageFrame: r.frame, windowSize: windowSize))
        }
        return virtualDisplayAvailable
            ? .createSingleStage(
                mainDisplay: main, stageSize: stageSize,
                stageOrigin: computeDiagonalStageOrigin(avoiding: displays, fallbackMain: main.frame))
            : .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable)
    }

    public static func clampFrame(_ frame: StageRect, toVisibleMain vm: StageRect) -> StageRect {
        guard vm.isValidPositive else { return frame }
        let w = min(
            (frame.width.isFinite && frame.width > 0) ? frame.width : StageDisplayConstants.defaultWindowSize.width,
            vm.width)
        let h = min(
            (frame.height.isFinite && frame.height > 0) ? frame.height : StageDisplayConstants.defaultWindowSize.height,
            vm.height)
        return StageRect(
            x: min(max(frame.x.isFinite ? frame.x : vm.minX, vm.minX), max(vm.minX, vm.maxX - w)),
            y: min(max(frame.y.isFinite ? frame.y : vm.minY, vm.minY), max(vm.minY, vm.maxY - h)), width: w, height: h)
    }

    public static func computeVisibleAreaRatio(target: StageRect, occludersAbove: [StageRect], within bounds: StageRect)
        -> Double
    {
        guard target.isValidPositive, bounds.isValidPositive, let base = intersectRect(target, bounds) else {
            return 0.0
        }
        let area = target.width * target.height
        let clipped = occludersAbove.compactMap { intersectRect($0, base) }
        if clipped.isEmpty { return min(1.0, max(0.0, (base.width * base.height) / area)) }
        let xs = ([base.minX, base.maxX] + clipped.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = ([base.minY, base.maxY] + clipped.flatMap { [$0.minY, $0.maxY] }).sorted()
        var vis = 0.0
        for ix in 0..<(xs.count - 1) where xs[ix + 1] > xs[ix] {
            let cw = xs[ix + 1] - xs[ix]
            let mx = (xs[ix] + xs[ix + 1]) * 0.5
            let act = clipped.filter { mx >= $0.minX && mx < $0.maxX }
            if act.isEmpty {
                vis += cw * base.height
            } else {
                for iy in 0..<(ys.count - 1)
                where ys[iy + 1] > ys[iy]
                    && !act.contains(where: {
                        ((ys[iy] + ys[iy + 1]) * 0.5) >= $0.minY && ((ys[iy] + ys[iy + 1]) * 0.5) < $0.maxY
                    })
                { vis += cw * (ys[iy + 1] - ys[iy]) }
            }
        }
        return min(1.0, max(0.0, vis / area))
    }

    public static func isPointInSummonHotzone(_ p: StagePoint, mainFrame mf: StageRect, mainVisibleFrame vf: StageRect)
        -> Bool
    {
        guard mf.contains(p) else { return false }
        if StageRect(
            x: mf.maxX - min(360.0, mf.width), y: mf.minY, width: min(360.0, mf.width), height: min(140.0, mf.height)
        ).contains(p) {
            return true
        }
        let topY = max(mf.minY, min(mf.maxY, vf.minY))
        let l = max(0.0, vf.minX - mf.minX)
        let r = max(0.0, mf.maxX - vf.maxX)
        let b = max(0.0, mf.maxY - vf.maxY)
        let bx = min(64.0, mf.width)
        return (l > 4.0 || r > 4.0 || b > 4.0)
            ? ((b > 4.0 && p.y >= mf.maxY - b) || (l > 4.0 && p.y >= topY && p.x < mf.minX + l)
                || (r > 4.0 && p.y >= topY && p.x >= mf.maxX - r))
            : (p.y >= mf.maxY - min(64.0, mf.height) || (p.y >= topY && (p.x < mf.minX + bx || p.x >= mf.maxX - bx)))
    }

    public static func clampCursorOutOfVirtualStage(
        cursor: StagePoint, stageFrame: StageRect, mainFrame: StageRect, otherPhysicalFrames: [StageRect] = []
    ) -> StagePoint? {
        guard cursor.x.isFinite, cursor.y.isFinite, stageFrame.isValidPositive, mainFrame.isValidPositive,
            stageFrame.contains(cursor), !mainFrame.contains(cursor),
            !otherPhysicalFrames.contains(where: { $0.isValidPositive && $0.contains(cursor) })
        else { return nil }
        let candidates = ([mainFrame] + otherPhysicalFrames.filter(\.isValidPositive)).map {
            f -> (pt: StagePoint, distSq: Double) in
            let pt = StagePoint(
                x: min(max(cursor.x, f.minX), max(f.minX, f.maxX - 1.0)),
                y: min(max(cursor.y, f.minY), max(f.minY, f.maxY - 1.0)))
            return (pt, (cursor.x - pt.x) * (cursor.x - pt.x) + (cursor.y - pt.y) * (cursor.y - pt.y))
        }
        return candidates.min { $0.distSq < $1.distSq }?.pt
    }

    private static func intersectRect(_ a: StageRect, _ b: StageRect) -> StageRect? {
        let x0 = max(a.minX, b.minX)
        let y0 = max(a.minY, b.minY)
        let x1 = min(a.maxX, b.maxX)
        let y1 = min(a.maxY, b.maxY)
        return (x1 > x0 && y1 > y0) ? StageRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}
