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

    private struct Inner: Sendable {
        var activeDepth = 0
        var backgroundMaintenanceDepth = 0
        var lastReleasedMs: Int64?
        var latestHumanSummonMs: Int64?
        var backgroundPreemptGeneration: UInt64 = 0
        var backgroundCancelHandlers: [UUID: @Sendable () -> Void] = [:]
        var idleReleaseHandlers: [UUID: @Sendable () -> Void] = [:]
    }
    private let lock = OSAllocatedUnfairLock<Inner>(initialState: Inner())
    public init() {}

    public static func currentEpochMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1_000.0).rounded()) }

    public func begin(
        nowMs: Int64 = StageAutomationState.currentEpochMs(), isBackgroundMaintenance: Bool = false
    ) {
        lock.withLock {
            if nowMs != .min {
                $0.activeDepth += 1
                if isBackgroundMaintenance { $0.backgroundMaintenanceDepth += 1 }
            }
        }
    }

    public func end(
        nowMs: Int64 = StageAutomationState.currentEpochMs(), isBackgroundMaintenance: Bool = false
    ) {
        let releaseHandlers: [@Sendable () -> Void] = lock.withLock { s in
            let wasActive = s.activeDepth > 0
            s.activeDepth = max(0, s.activeDepth - 1)
            if isBackgroundMaintenance {
                s.backgroundMaintenanceDepth = max(0, s.backgroundMaintenanceDepth - 1)
            }
            s.lastReleasedMs = nowMs
            return (wasActive && s.activeDepth == 0) ? Array(s.idleReleaseHandlers.values) : []
        }
        for notify in releaseHandlers { notify() }
    }

    public func registerIdleReleaseHandler(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { $0.idleReleaseHandlers[id] = handler }
        return id
    }

    public func unregisterIdleReleaseHandler(_ id: UUID) {
        _ = lock.withLock { $0.idleReleaseHandlers.removeValue(forKey: id) }
    }

    public func withAutomation<T>(
        isBackgroundMaintenance: Bool = false, _ body: () async throws -> T
    ) async rethrows -> T {
        begin(isBackgroundMaintenance: isBackgroundMaintenance)
        defer { end(isBackgroundMaintenance: isBackgroundMaintenance) }
        return try await body()
    }

    public func isOnlyBackgroundMaintenanceActive() -> Bool {
        lock.withLock { $0.activeDepth > 0 && $0.activeDepth == $0.backgroundMaintenanceDepth }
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

    public func currentBackgroundPreemptGeneration() -> UInt64 {
        lock.withLock { $0.backgroundPreemptGeneration }
    }

    public func registerBackgroundCleanupCancelHandler(
        expectedGeneration: UInt64? = nil, _ handler: @escaping @Sendable () -> Void
    ) -> UUID? {
        let id = UUID()
        let registered: Bool = lock.withLock { s in
            if let exp = expectedGeneration, s.backgroundPreemptGeneration != exp { return false }
            s.backgroundCancelHandlers[id] = handler
            return true
        }
        return registered ? id : nil
    }

    public func unregisterBackgroundCleanupCancelHandler(_ id: UUID) {
        _ = lock.withLock { $0.backgroundCancelHandlers.removeValue(forKey: id) }
    }

    public func preemptBackgroundCleanup() {
        let handlers: [@Sendable () -> Void] = lock.withLock { s in
            s.backgroundPreemptGeneration &+= 1
            let active = Array(s.backgroundCancelHandlers.values)
            s.backgroundCancelHandlers.removeAll()
            return active
        }
        for cancel in handlers { cancel() }
    }

    public func recordHumanSummon(atMs: Int64 = StageAutomationState.currentEpochMs()) {
        let handlers: [@Sendable () -> Void] = lock.withLock { s in
            s.latestHumanSummonMs = atMs
            s.backgroundPreemptGeneration &+= 1
            let active = Array(s.backgroundCancelHandlers.values)
            s.backgroundCancelHandlers.removeAll()
            return active
        }
        for cancel in handlers { cancel() }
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

// MARK: - v5.2.0 Adaptive Edge Topology, Cursor Wall & Persistent Stage Preferences

public enum StageBackendPreference: String, Codable, Sendable, Equatable, CaseIterable {
    case auto
    case none

    public static func parse(_ raw: String) -> StageBackendPreference? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "on", "enable", "enabled", "virtual_stage", "stage": StageBackendPreference.auto
        case "none", "off", "disable", "disabled": StageBackendPreference.none
        default: nil
        }
    }
}

public enum StageEdgePreference: String, Codable, Sendable, Equatable, CaseIterable {
    case auto
    case right
    case left
    case top
    case corner

    public static func parse(_ raw: String) -> StageEdgePreference? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto": .auto
        case "right": .right
        case "left": .left
        case "top": .top
        case "corner", "diagonal", "diagonal_corner": .corner
        default: nil
        }
    }
}

public enum StagePassthroughHotkey: String, Codable, Sendable, Equatable, CaseIterable {
    case ctrlOpt = "ctrl+opt"
    case opt = "opt"
    case none = "none"

    public static func parse(_ raw: String) -> StagePassthroughHotkey? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ctrl+opt", "ctrl-opt", "ctrl_opt", "control+option", "ctrl+option", "opt+ctrl": StagePassthroughHotkey.ctrlOpt
        case "opt", "option", "alt": StagePassthroughHotkey.opt
        case "none", "off", "disabled": StagePassthroughHotkey.none
        default: nil
        }
    }
}

public enum StageDockOrientation: String, Codable, Sendable, Equatable, CaseIterable {
    case bottom
    case left
    case right
    case unknown

    public static func parse(_ raw: String?) -> StageDockOrientation {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bottom": .bottom
        case "left": .left
        case "right": .right
        default: .unknown
        }
    }
}

public struct HotCornerConfig: Codable, Sendable, Equatable {
    public var topLeft: Bool, topRight: Bool, bottomLeft: Bool, bottomRight: Bool

    public init(topLeft: Bool = true, topRight: Bool = true, bottomLeft: Bool = true, bottomRight: Bool = true) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }

    public static let allEnabled = HotCornerConfig(topLeft: true, topRight: true, bottomLeft: true, bottomRight: true)
    public static let allDisabled = HotCornerConfig(
        topLeft: false, topRight: false, bottomLeft: false, bottomRight: false)
}

public struct StagePlacementContext: Codable, Sendable, Equatable {
    public var dockOrientation: StageDockOrientation
    public var hotCorners: HotCornerConfig
    public var edgePreference: StageEdgePreference

    public init(
        dockOrientation: StageDockOrientation = .bottom,
        hotCorners: HotCornerConfig = .allEnabled,
        edgePreference: StageEdgePreference = .auto
    ) {
        self.dockOrientation = dockOrientation
        self.hotCorners = hotCorners
        self.edgePreference = edgePreference
    }
}

public struct StageUserPrefs: Codable, Sendable, Equatable {
    public var backend: StageBackendPreference
    public var edge: StageEdgePreference
    public var cursorWall: Bool
    public var passthroughHotkey: StagePassthroughHotkey
    public var updatedAtMs: Int64

    public init(
        backend: StageBackendPreference = .auto,
        edge: StageEdgePreference = .auto,
        cursorWall: Bool = true,
        passthroughHotkey: StagePassthroughHotkey = .ctrlOpt,
        updatedAtMs: Int64 = StageAutomationState.currentEpochMs()
    ) {
        self.backend = backend
        self.edge = edge
        self.cursorWall = cursorWall
        self.passthroughHotkey = passthroughHotkey
        self.updatedAtMs = updatedAtMs
    }

    enum CodingKeys: String, CodingKey {
        case backend, edge, cursorWall, passthroughHotkey, updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.backend = (try? c.decodeIfPresent(StageBackendPreference.self, forKey: .backend)) ?? .auto
        self.edge = (try? c.decodeIfPresent(StageEdgePreference.self, forKey: .edge)) ?? .auto
        self.cursorWall = (try? c.decodeIfPresent(Bool.self, forKey: .cursorWall)) ?? true
        self.passthroughHotkey =
            (try? c.decodeIfPresent(StagePassthroughHotkey.self, forKey: .passthroughHotkey)) ?? .ctrlOpt
        self.updatedAtMs = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAtMs)) ?? 0
    }
}

public struct StageUserPrefsStore: Sendable {
    public let fileURL: URL

    public init(stateDir: URL? = nil, filePath: String? = nil) {
        self.fileURL = URL(fileURLWithPath: filePath ?? GDDPaths.stagePrefsPath(stateDir: stateDir))
    }

    public func loadSavedPrefs() -> StageUserPrefs? {
        guard !Security.isSymlink(fileURL.path), let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(StageUserPrefs.self, from: data)
    }

    public func loadPrefs() -> StageUserPrefs {
        loadSavedPrefs() ?? StageUserPrefs(updatedAtMs: 0)
    }

    @discardableResult public func savePrefs(_ prefs: StageUserPrefs) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(prefs) else { return false }
        return (try? GDDPaths.atomicWritePrivate(data, to: fileURL)) != nil
    }

    @discardableResult public func update(
        nowMs: Int64 = StageAutomationState.currentEpochMs(),
        _ transform: (inout StageUserPrefs) -> Void
    ) -> StageUserPrefs {
        var cur = loadPrefs()
        transform(&cur)
        cur.updatedAtMs = nowMs
        _ = savePrefs(cur)
        return cur
    }
}

public enum StageAttachedEdge: String, Codable, Sendable, Equatable, CaseIterable {
    case right
    case left
    case top
    case diagonalCorner = "diagonal_corner"
}

public enum CursorWallBackend: String, Codable, Sendable, Equatable, CaseIterable {
    case cgeventtap
    case nseventFallback = "nsevent_fallback"
    case disabled
}

public struct StageCornerMargins: Codable, Sendable, Equatable {
    public var top: Double?
    public var bottom: Double?
    public var left: Double?
    public var right: Double?

    public init(top: Double? = nil, bottom: Double? = nil, left: Double? = nil, right: Double? = nil) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }
}

public struct StageSystemEnvironment: Codable, Sendable, Equatable {
    public var dockOrientation: StageDockOrientation
    public var hotCorners: HotCornerConfig
    public var axTrusted: Bool

    public init(
        dockOrientation: StageDockOrientation = .bottom,
        hotCorners: HotCornerConfig = .allEnabled,
        axTrusted: Bool = true
    ) {
        self.dockOrientation = dockOrientation
        self.hotCorners = hotCorners
        self.axTrusted = axTrusted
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
    public static let gddAutomationEventMagic: Int64 = 0x4744_445F_4155_544F
    public static let adaptiveMinStageWidth: Double = 1120.0, adaptiveMaxStageWidth: Double = 1600.0,
        adaptiveMinStageHeight: Double = 720.0, adaptiveMaxStageHeight: Double = 896.0,
        secondaryDisplayMinGap: Double = 16.0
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

public struct StageResolvedPlacement: Codable, Sendable, Equatable {
    public var action: StageTopologyAction
    public var attachedEdge: StageAttachedEdge?
    public var hostDisplay: DisplayInfo?
    public var stageFrame: StageRect?
    public var cornerMargins: StageCornerMargins?

    public init(
        action: StageTopologyAction,
        attachedEdge: StageAttachedEdge? = nil,
        hostDisplay: DisplayInfo? = nil,
        stageFrame: StageRect? = nil,
        cornerMargins: StageCornerMargins? = nil
    ) {
        self.action = action
        self.attachedEdge = attachedEdge
        self.hostDisplay = hostDisplay
        self.stageFrame = stageFrame
        self.cornerMargins = cornerMargins
    }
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
    public var attachedEdge: StageAttachedEdge?, hostDisplayID: UInt32?, cornerMargins: StageCornerMargins?,
        cursorWallBackend: CursorWallBackend?, cursorWallActive: Bool?, cursorWallTripped: Bool?,
        dockOrientation: StageDockOrientation?, hotCorners: HotCornerConfig?, stagePrefs: StageUserPrefs?,
        axTrusted: Bool?

    public init(
        daemonRunning: Bool, daemonPID: Int32? = nil, virtualDisplayAvailable: Bool, activeMode: StageMode,
        isHeadless: Bool, reusedExternalDisplay: Bool = false, mainDisplay: DisplayInfo? = nil,
        stageDisplay: DisplayInfo? = nil, geminiWindowFrame: StageRect? = nil, isGeminiParked: Bool = false,
        recallHoldReason: String? = nil, degradedReason: String? = nil, onlineDisplayCount: Int = 0,
        windowState: StageWindowState? = nil, lastMainScreenFrame: StageRect? = nil,
        attachedEdge: StageAttachedEdge? = nil, hostDisplayID: UInt32? = nil, cornerMargins: StageCornerMargins? = nil,
        cursorWallBackend: CursorWallBackend? = nil, cursorWallActive: Bool? = nil, cursorWallTripped: Bool? = nil,
        dockOrientation: StageDockOrientation? = nil, hotCorners: HotCornerConfig? = nil,
        stagePrefs: StageUserPrefs? = nil, axTrusted: Bool? = nil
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
        self.attachedEdge = attachedEdge
        self.hostDisplayID = hostDisplayID
        self.cornerMargins = cornerMargins
        self.cursorWallBackend = cursorWallBackend
        self.cursorWallActive = cursorWallActive
        self.cursorWallTripped = cursorWallTripped
        self.dockOrientation = dockOrientation
        self.hotCorners = hotCorners
        self.stagePrefs = stagePrefs
        self.axTrusted = axTrusted
    }
}

public enum StageAction: String, Codable, Sendable, Equatable {
    case status, ensure, park, recall, summon, stop, configure
    case releaseHold = "release_hold"
}

public struct StageDirective: Codable, Sendable, Equatable {
    public var action: StageAction, windowSize: StageSize?, reason: String?, respectRecallHold: Bool?,
        visibleAreaRatio: Double?, source: String?
    public var backendPreference: StageBackendPreference?, edgePreference: StageEdgePreference?,
        cursorWallEnabled: Bool?, passthroughHotkey: StagePassthroughHotkey?

    public init(
        action: StageAction, windowSize: StageSize? = nil, reason: String? = nil, respectRecallHold: Bool? = nil,
        visibleAreaRatio: Double? = nil, source: String? = nil,
        backendPreference: StageBackendPreference? = nil, edgePreference: StageEdgePreference? = nil,
        cursorWallEnabled: Bool? = nil, passthroughHotkey: StagePassthroughHotkey? = nil
    ) {
        self.action = action
        self.windowSize = windowSize
        self.reason = reason
        self.respectRecallHold = respectRecallHold
        self.visibleAreaRatio = visibleAreaRatio
        self.source = source
        self.backendPreference = backendPreference
        self.edgePreference = edgePreference
        self.cursorWallEnabled = cursorWallEnabled
        self.passthroughHotkey = passthroughHotkey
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

    public static func configure(
        backend: StageBackendPreference? = nil,
        edge: StageEdgePreference? = nil,
        cursorWall: Bool? = nil,
        passthroughHotkey: StagePassthroughHotkey? = nil,
        reason: String? = nil
    ) -> StageDirective {
        StageDirective(
            action: .configure, reason: reason, backendPreference: backend, edgePreference: edge,
            cursorWallEnabled: cursorWall, passthroughHotkey: passthroughHotkey)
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

// MARK: - Top-Level `gdd stage` CLI Contract & Pure Parser

public enum StageCLISubcommand: Sendable, Equatable {
    case status
    case doctor
    case on
    case off
    case edge(StageEdgePreference)
    case wall(Bool)
    case hotkey(StagePassthroughHotkey)
    case park
    case recall

    public var directive: StageDirective {
        switch self {
        case .status, .doctor: .status
        case .on: .configure(backend: StageBackendPreference.auto, reason: "cli_stage_on")
        case .off: .configure(backend: StageBackendPreference.none, reason: "cli_stage_off")
        case .edge(let pref): .configure(edge: pref, reason: "cli_stage_edge")
        case .wall(let enabled): .configure(cursorWall: enabled, reason: "cli_stage_wall")
        case .hotkey(let key): .configure(passthroughHotkey: key, reason: "cli_stage_hotkey")
        case .park: .park
        case .recall: .recall(reason: "cli")
        }
    }

    public var shouldAutoBootstrapDaemon: Bool {
        switch self {
        case .status, .doctor, .off: false
        case .on, .edge, .wall, .hotkey, .park, .recall: true
        }
    }
}

public struct StageCLIOptions: Sendable, Equatable {
    public var subcommand: StageCLISubcommand = .status
    public var stateDirPath: String?
    public var socketPath: String?
    public var outputJSON = false

    public init(
        subcommand: StageCLISubcommand = .status,
        stateDirPath: String? = nil,
        socketPath: String? = nil,
        outputJSON: Bool = false
    ) {
        self.subcommand = subcommand
        self.stateDirPath = stateDirPath
        self.socketPath = socketPath
        self.outputJSON = outputJSON
    }

    public var resolvedStateDirURL: URL? {
        if let raw = stateDirPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath, isDirectory: true)
                .standardizedFileURL
        }
        if let p = socketPath?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty,
            p != GDDPaths.defaultDaemonSocketFilePath, !GDDPaths.isShortSocketFallbackPath(p)
        {
            return URL(fileURLWithPath: NSString(string: p).expandingTildeInPath).deletingLastPathComponent()
                .standardizedFileURL
        }
        return nil
    }
}

public enum StageCLIParseResult: Sendable, Equatable {
    case options(StageCLIOptions)
    case helpRequested
    case error(message: String, outputJSON: Bool)
}

public enum StageCLIParser {
    public static let usageLine =
        "Usage: gdd stage [status|doctor|on|off|edge <auto|right|left|top|corner>|wall <on|off>|hotkey <ctrl+opt|opt|none>|park|recall] [--state-dir PATH] [--socket PATH] [--json]"

    public static func parse(args: [String]) -> StageCLIParseResult {
        var opts = StageCLIOptions()
        var positionals: [String] = []
        var i = 0
        func assign(_ k: String, _ v: String) -> Bool {
            let p =
                v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? v : NSString(string: v).expandingTildeInPath
            if k == "--socket" {
                opts.socketPath = p
            } else if k == "--state-dir" {
                opts.stateDirPath = p
            } else {
                return false
            }
            return true
        }
        while i < args.count {
            let a = args[i]
            if a == "--json" {
                opts.outputJSON = true
            } else if ["-h", "--help", "help"].contains(a) {
                return .helpRequested
            } else if let eq = a.firstIndex(of: "="), a.hasPrefix("--"),
                assign(String(a[..<eq]), String(a[a.index(after: eq)...]))
            {
            } else if ["--socket", "--state-dir"].contains(a) {
                guard i + 1 < args.count else {
                    return .error(message: "Missing value for \(a).", outputJSON: opts.outputJSON)
                }
                _ = assign(a, args[i + 1])
                i += 1
            } else if a.hasPrefix("-") {
                return .error(message: "Unknown option '\(a)' for `gdd stage`.", outputJSON: opts.outputJSON)
            } else {
                positionals.append(a)
            }
            i += 1
        }
        guard let first = positionals.first?.lowercased() else { return .options(opts) }
        switch first {
        case "status":
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage status`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .status
        case "doctor":
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage doctor`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .doctor
        case "on":
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage on`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .on
        case "off":
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage off`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .off
        case "park":
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage park`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .park
        case "recall":
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage recall`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .recall
        case "edge":
            guard positionals.count == 2 else {
                return .error(
                    message: "Usage: gdd stage edge <auto|right|left|top|corner> [--json]",
                    outputJSON: opts.outputJSON)
            }
            guard let pref = StageEdgePreference.parse(positionals[1]) else {
                return .error(
                    message: "Invalid edge '\(positionals[1])'. Expected: auto, right, left, top, or corner.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .edge(pref)
        case "wall":
            guard positionals.count == 2 else {
                return .error(message: "Usage: gdd stage wall <on|off> [--json]", outputJSON: opts.outputJSON)
            }
            let raw = positionals[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["on", "true", "1", "enable", "enabled"].contains(raw) {
                opts.subcommand = .wall(true)
            } else if ["off", "false", "0", "disable", "disabled"].contains(raw) {
                opts.subcommand = .wall(false)
            } else {
                return .error(
                    message: "Invalid wall value '\(positionals[1])'. Expected: on or off.",
                    outputJSON: opts.outputJSON)
            }
        case "hotkey":
            guard positionals.count == 2 else {
                return .error(
                    message: "Usage: gdd stage hotkey <ctrl+opt|opt|none> [--json]", outputJSON: opts.outputJSON)
            }
            guard let hk = StagePassthroughHotkey.parse(positionals[1]) else {
                return .error(
                    message: "Invalid hotkey '\(positionals[1])'. Expected: ctrl+opt, opt, or none.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = .hotkey(hk)
        default:
            return .error(
                message: "Unknown `gdd stage` subcommand '\(positionals[0])'. \(usageLine)",
                outputJSON: opts.outputJSON)
        }
        return .options(opts)
    }
}

// MARK: - Pure Topology Planner & Single-Axis Cursor Clamping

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

    private static func alignUp16(_ v: Double) -> Double { ceil(v / 16.0) * 16.0 }
    private static func alignDown16(_ v: Double) -> Double { floor(v / 16.0) * 16.0 }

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

    /// Computes adaptive 1x non-HiDPI virtual stage width for left/right physical screen attachment:
    /// `min(1600, max(1120, ceil((windowW + 80)/16)*16))`, independent of host display width.
    public static func computeAdaptiveSideStageWidth(windowWidth: Double) -> Double {
        let w = finite(windowWidth, fallback: StageDisplayConstants.defaultWindowSize.width, min: 320.0)
        return min(
            StageDisplayConstants.adaptiveMaxStageWidth,
            max(StageDisplayConstants.adaptiveMinStageWidth, alignUp16(w + 80.0)))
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

    /// Extracts real physical displays (deduplicating exact-frame mirrored displays, filtering placeholders & virtual stages).
    public static func extractPhysicalDisplays(from displays: [DisplayInfo], excludingIDs: Set<UInt32> = [])
        -> [DisplayInfo]
    {
        let candidates = displays.filter {
            !excludingIDs.contains($0.id) && $0.frame.isValidPositive && !isHeadlessPlaceholderDisplay($0)
                && !isReusableVirtualStageDisplay($0)
        }.sorted { a, b in
            if a.isMain != b.isMain { return a.isMain }
            if a.isBuiltin != b.isBuiltin { return a.isBuiltin }
            return a.id < b.id
        }
        var unique: [DisplayInfo] = []
        for disp in candidates {
            if !unique.contains(where: {
                abs($0.frame.x - disp.frame.x) < 0.5 && abs($0.frame.y - disp.frame.y) < 0.5
                    && abs($0.frame.width - disp.frame.width) < 0.5 && abs($0.frame.height - disp.frame.height) < 0.5
            }) {
                unique.append(disp)
            }
        }
        return unique
    }

    private struct EdgeCandidate {
        let host: DisplayInfo
        let edge: StageAttachedEdge
        let rect: StageRect
        let margins: StageCornerMargins
        let avoidsDock: Bool
    }

    private static func computeSideVerticalPlacement(
        hostFrame: StageRect, edge: StageAttachedEdge, hotCorners: HotCornerConfig
    ) -> (y: Double, height: Double, margins: StageCornerMargins)? {
        let hostH = hostFrame.height
        guard hostH.isFinite && hostH > 0 else { return nil }
        let stageH: Double
        let y: Double
        if hostH >= 1100.0 {
            stageH = min(StageDisplayConstants.adaptiveMaxStageHeight, alignDown16(hostH - 224.0))
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 1060.0 {
            stageH = alignDown16(hostH - 208.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 960.0 {
            stageH = alignDown16(hostH - 160.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 860.0 {
            stageH = alignDown16(hostH - 128.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else if hostH >= 800.0 {
            stageH = alignDown16(hostH - 80.0)
            y = hostFrame.minY + floor((hostH - stageH) * 0.5)
        } else {
            // Tier 1 (< 800pt, e.g. 1366x768 or 1024x640): If at least one hot corner on the attached side is disabled,
            // preserve the enabled corner (>= 40pt physical wall) and extend past the disabled corner to reach 720pt.
            let (topEnabled, bottomEnabled) =
                (edge == .left)
                ? (hotCorners.topLeft, hotCorners.bottomLeft) : (hotCorners.topRight, hotCorners.bottomRight)
            guard hostH >= 120.0, !topEnabled || !bottomEnabled else { return nil }
            stageH = StageDisplayConstants.adaptiveMinStageHeight
            if !bottomEnabled {
                y = hostFrame.minY + 40.0
            } else {
                y = hostFrame.maxY - 40.0 - stageH
            }
        }
        guard stageH >= StageDisplayConstants.adaptiveMinStageHeight else { return nil }
        let seamOverlap = min(hostFrame.maxY, y + stageH) - max(hostFrame.minY, y)
        guard seamOverlap >= 64.0 else { return nil }
        let topM = max(0.0, y - hostFrame.minY)
        let botM = max(0.0, hostFrame.maxY - (y + stageH))
        return (y, stageH, StageCornerMargins(top: topM, bottom: botM))
    }

    private static func computeTopPlacement(
        hostFrame: StageRect, desiredSideWidth: Double
    ) -> (rect: StageRect, margins: StageCornerMargins)? {
        let hostW = hostFrame.width
        guard hostW.isFinite && hostW > 0 else { return nil }
        let margin = min(80.0, max(40.0, floor(hostW * 0.06)))
        let availW = hostW - margin * 2.0
        let alignedAvailW = alignDown16(availW)
        guard availW >= 800.0, alignedAvailW >= 800.0 else { return nil }
        let stageW = min(alignedAvailW, desiredSideWidth)
        let stageH = StageDisplayConstants.adaptiveMinStageHeight
        let x = hostFrame.minX + floor((hostW - stageW) * 0.5)
        let y = hostFrame.minY - stageH
        let rect = StageRect(x: x, y: y, width: stageW, height: stageH)
        return (
            rect,
            StageCornerMargins(left: max(0.0, x - hostFrame.minX), right: max(0.0, hostFrame.maxX - rect.maxX))
        )
    }

    private static func isEdgeInternallyShared(
        host: DisplayInfo, edge: StageAttachedEdge, allHosts: [DisplayInfo]
    ) -> Bool {
        let hf = host.frame
        for other in allHosts where other.id != host.id {
            let of = other.frame
            switch edge {
            case .right:
                let yOverlap = min(hf.maxY, of.maxY) - max(hf.minY, of.minY)
                if yOverlap > 0.0 && of.minX >= hf.maxX - 2.0 { return true }
                if yOverlap > -16.0 && abs(of.minX - hf.maxX) <= 32.0 { return true }
            case .left:
                let yOverlap = min(hf.maxY, of.maxY) - max(hf.minY, of.minY)
                if yOverlap > 0.0 && of.maxX <= hf.minX + 2.0 { return true }
                if yOverlap > -16.0 && abs(of.maxX - hf.minX) <= 32.0 { return true }
            case .top:
                let xOverlap = min(hf.maxX, of.maxX) - max(hf.minX, of.minX)
                if xOverlap > 0.0 && of.maxY <= hf.minY + 2.0 { return true }
                if xOverlap > -16.0 && abs(of.maxY - hf.minY) <= 32.0 { return true }
            case .diagonalCorner:
                break
            }
        }
        return false
    }

    private static func passesMultiDisplayCollisionAndGap(
        stageRect: StageRect, host: DisplayInfo, obstacles: [DisplayInfo]
    ) -> Bool {
        guard stageRect.isValidPositive else { return false }
        let gap = StageDisplayConstants.secondaryDisplayMinGap
        let padded = StageRect(
            x: stageRect.minX - gap, y: stageRect.minY - gap, width: stageRect.width + gap * 2.0,
            height: stageRect.height + gap * 2.0)
        for obs in obstacles where obs.frame.isValidPositive {
            if stageRect.intersects(obs.frame) { return false }
            let isMirroredHost =
                abs(obs.frame.x - host.frame.x) < 0.5 && abs(obs.frame.y - host.frame.y) < 0.5
                && abs(obs.frame.width - host.frame.width) < 0.5 && abs(obs.frame.height - host.frame.height) < 0.5
            if obs.id != host.id && !isMirroredHost && padded.intersects(obs.frame) { return false }
        }
        return true
    }

    public static func inferAttachedEdge(
        stageFrame: StageRect, hostFrames: [StageRect]
    ) -> (edge: StageAttachedEdge, hostFrame: StageRect, margins: StageCornerMargins)? {
        guard stageFrame.isValidPositive else { return nil }
        for hf in hostFrames where hf.isValidPositive {
            let yOverlap = min(hf.maxY, stageFrame.maxY) - max(hf.minY, stageFrame.minY)
            if yOverlap > 0 && abs(stageFrame.minX - hf.maxX) <= 2.0 {
                return (
                    .right, hf,
                    StageCornerMargins(
                        top: max(0.0, stageFrame.minY - hf.minY), bottom: max(0.0, hf.maxY - stageFrame.maxY))
                )
            }
            if yOverlap > 0 && abs(stageFrame.maxX - hf.minX) <= 2.0 {
                return (
                    .left, hf,
                    StageCornerMargins(
                        top: max(0.0, stageFrame.minY - hf.minY), bottom: max(0.0, hf.maxY - stageFrame.maxY))
                )
            }
            let xOverlap = min(hf.maxX, stageFrame.maxX) - max(hf.minX, stageFrame.minX)
            if xOverlap > 0 && abs(stageFrame.maxY - hf.minY) <= 2.0 {
                return (
                    .top, hf,
                    StageCornerMargins(
                        left: max(0.0, stageFrame.minX - hf.minX), right: max(0.0, hf.maxX - stageFrame.maxX))
                )
            }
        }
        if let first = hostFrames.first(where: \.isValidPositive) {
            return (.diagonalCorner, first, StageCornerMargins())
        }
        return nil
    }

    public static func resolvePlacement(
        displays: [DisplayInfo],
        windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true,
        virtualDisplayAvailable: Bool,
        context: StagePlacementContext = StagePlacementContext()
    ) -> StageResolvedPlacement {
        let legacyStageSize = computeStageSize(windowSize: windowSize)
        if isHeadlessEnvironment(displays: displays) {
            if !virtualDisplayAvailable {
                return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
            }
            let primarySize = StageDisplayConstants.defaultPrimarySize
            let primaryFrame = StageRect(origin: StagePoint(x: 0, y: 0), size: primarySize)
            if context.edgePreference == .corner {
                let origin = StagePoint(x: primarySize.width, y: primarySize.height)
                let rect = StageRect(origin: origin, size: legacyStageSize)
                return StageResolvedPlacement(
                    action: .createHeadlessPair(
                        primarySize: primarySize, stageSize: legacyStageSize, stageOrigin: origin),
                    attachedEdge: .diagonalCorner,
                    stageFrame: rect,
                    cornerMargins: StageCornerMargins())
            }
            let sideWidth = computeAdaptiveSideStageWidth(windowWidth: windowSize.width)
            if context.edgePreference == .top,
                let topSpan = computeTopPlacement(hostFrame: primaryFrame, desiredSideWidth: sideWidth)
            {
                return StageResolvedPlacement(
                    action: .createHeadlessPair(
                        primarySize: primarySize, stageSize: topSpan.rect.size, stageOrigin: topSpan.rect.origin),
                    attachedEdge: .top,
                    stageFrame: topSpan.rect,
                    cornerMargins: topSpan.margins)
            }
            let preferredSide: StageAttachedEdge =
                (context.edgePreference == .left
                    || (context.edgePreference == .auto && context.dockOrientation == .right))
                ? .left : .right
            if let vSpan = computeSideVerticalPlacement(
                hostFrame: primaryFrame, edge: preferredSide, hotCorners: context.hotCorners)
            {
                let x = (preferredSide == .right) ? primaryFrame.maxX : (primaryFrame.minX - sideWidth)
                let rect = StageRect(x: x, y: vSpan.y, width: sideWidth, height: vSpan.height)
                return StageResolvedPlacement(
                    action: .createHeadlessPair(
                        primarySize: primarySize, stageSize: rect.size, stageOrigin: rect.origin),
                    attachedEdge: preferredSide,
                    stageFrame: rect,
                    cornerMargins: vSpan.margins)
            }
            let origin = StagePoint(x: primarySize.width, y: primarySize.height)
            let rect = StageRect(origin: origin, size: legacyStageSize)
            return StageResolvedPlacement(
                action: .createHeadlessPair(
                    primarySize: primarySize, stageSize: legacyStageSize, stageOrigin: origin),
                attachedEdge: .diagonalCorner,
                stageFrame: rect,
                cornerMargins: StageCornerMargins())
        }
        guard let main = displays.first(where: \.isMain) ?? displays.first else {
            return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .primaryDisplayMissing))
        }
        if preferReuseExternal,
            let reusable = findReusableExternalStage(
                displays: displays, minSize: minimumReusableStageSize(windowSize: windowSize))
        {
            let phys = extractPhysicalDisplays(from: displays, excludingIDs: [reusable.id])
            let inferred = inferAttachedEdge(
                stageFrame: reusable.frame, hostFrames: (phys.isEmpty ? [main] : phys).map(\.frame))
            return StageResolvedPlacement(
                action: .reuseExistingStage(
                    display: reusable,
                    parkOrigin: computeParkWindowOrigin(stageFrame: reusable.frame, windowSize: windowSize)),
                attachedEdge: inferred?.edge ?? .diagonalCorner,
                hostDisplay: phys.first(where: { $0.frame == inferred?.hostFrame }) ?? main,
                stageFrame: reusable.frame,
                cornerMargins: inferred?.margins)
        }
        guard virtualDisplayAvailable else {
            return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable))
        }

        let physical = extractPhysicalDisplays(from: displays)
        let hosts = physical.isEmpty ? [main] : physical
        let obstacles = displays.filter { $0.frame.isValidPositive && !isHeadlessPlaceholderDisplay($0) }

        func buildDiagonalFallback() -> StageResolvedPlacement {
            let origin = computeDiagonalStageOrigin(avoiding: obstacles, fallbackMain: main.frame)
            let rect = StageRect(origin: origin, size: legacyStageSize)
            if obstacles.contains(where: { rect.intersects($0.frame) }) {
                return StageResolvedPlacement(action: .fallbackKeepBehind(reason: .displayConfigurationFailed))
            }
            return StageResolvedPlacement(
                action: .createSingleStage(mainDisplay: main, stageSize: legacyStageSize, stageOrigin: origin),
                attachedEdge: .diagonalCorner,
                hostDisplay: main,
                stageFrame: rect,
                cornerMargins: StageCornerMargins())
        }

        if context.edgePreference == .corner {
            return buildDiagonalFallback()
        }

        let sideWidth = computeAdaptiveSideStageWidth(windowWidth: windowSize.width)
        var candidates: [EdgeCandidate] = []
        for host in hosts {
            let hf = host.frame
            for side in [StageAttachedEdge.right, .left] {
                guard !isEdgeInternallyShared(host: host, edge: side, allHosts: hosts),
                    let vSpan = computeSideVerticalPlacement(
                        hostFrame: hf, edge: side, hotCorners: context.hotCorners)
                else { continue }
                let x = (side == .right) ? hf.maxX : (hf.minX - sideWidth)
                let rect = StageRect(x: x, y: vSpan.y, width: sideWidth, height: vSpan.height)
                guard passesMultiDisplayCollisionAndGap(stageRect: rect, host: host, obstacles: obstacles) else {
                    continue
                }
                let avoidsDock =
                    !((side == .left && context.dockOrientation == .left)
                        || (side == .right && context.dockOrientation == .right))
                candidates.append(
                    EdgeCandidate(
                        host: host, edge: side, rect: rect, margins: vSpan.margins, avoidsDock: avoidsDock))
            }
            if !isEdgeInternallyShared(host: host, edge: .top, allHosts: hosts),
                let topSpan = computeTopPlacement(hostFrame: hf, desiredSideWidth: sideWidth),
                passesMultiDisplayCollisionAndGap(stageRect: topSpan.rect, host: host, obstacles: obstacles)
            {
                candidates.append(
                    EdgeCandidate(
                        host: host, edge: .top, rect: topSpan.rect, margins: topSpan.margins, avoidsDock: true))
            }
        }

        func edgeRank(_ e: StageAttachedEdge) -> Int {
            switch e {
            case .right: 3
            case .left: 2
            case .top: 1
            case .diagonalCorner: 0
            }
        }

        func betterHost(_ a: EdgeCandidate, _ b: EdgeCandidate) -> Bool {
            if a.avoidsDock != b.avoidsDock { return a.avoidsDock }
            if abs(a.host.frame.height - b.host.frame.height) > 0.5 {
                return a.host.frame.height > b.host.frame.height
            }
            if abs(a.host.frame.width - b.host.frame.width) > 0.5 {
                return a.host.frame.width > b.host.frame.width
            }
            if a.host.isMain != b.host.isMain { return a.host.isMain }
            return a.host.id < b.host.id
        }

        var chosen: EdgeCandidate?
        if context.edgePreference != .auto {
            let targetEdge: StageAttachedEdge =
                switch context.edgePreference {
                case .right: .right
                case .left: .left
                case .top: .top
                case .auto, .corner: .right
                }
            chosen = candidates.filter { $0.edge == targetEdge }.sorted(by: betterHost).first
        }

        if chosen == nil {
            chosen =
                candidates.filter(\.avoidsDock).sorted { a, b in
                    let ra = edgeRank(a.edge)
                    let rb = edgeRank(b.edge)
                    return ra != rb ? (ra > rb) : betterHost(a, b)
                }.first
        }

        if let winner = chosen {
            return StageResolvedPlacement(
                action: .createSingleStage(
                    mainDisplay: main, stageSize: winner.rect.size, stageOrigin: winner.rect.origin),
                attachedEdge: winner.edge,
                hostDisplay: winner.host,
                stageFrame: winner.rect,
                cornerMargins: winner.margins)
        }

        return buildDiagonalFallback()
    }

    public static func planTopology(
        displays: [DisplayInfo], windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true, virtualDisplayAvailable: Bool
    ) -> StageTopologyAction {
        planTopology(
            displays: displays, windowSize: windowSize, preferReuseExternal: preferReuseExternal,
            virtualDisplayAvailable: virtualDisplayAvailable, context: StagePlacementContext())
    }

    public static func planTopology(
        displays: [DisplayInfo], windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true, virtualDisplayAvailable: Bool,
        context: StagePlacementContext
    ) -> StageTopologyAction {
        resolvePlacement(
            displays: displays, windowSize: windowSize, preferReuseExternal: preferReuseExternal,
            virtualDisplayAvailable: virtualDisplayAvailable, context: context
        ).action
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

    /// Single-axis seam-hugging cursor clamping:
    /// - `.right` seam: clamps `x` to `hostFrame.maxX - 1.0`, `y` glides freely within `[hostFrame.minY, hostFrame.maxY - 1.0]`
    /// - `.left` seam: clamps `x` to `hostFrame.minX`, `y` glides freely within `[hostFrame.minY, hostFrame.maxY - 1.0]`
    /// - `.top` seam: clamps `y` to `hostFrame.minY`, `x` glides freely within `[hostFrame.minX, hostFrame.maxX - 1.0]`
    /// - `.diagonalCorner`: clamps to nearest physical screen edge pixel across all physical displays.
    /// Never intercepts cursor movement inside or between real physical displays.
    public static func clampCursorOutOfVirtualStage(
        cursor: StagePoint,
        stageFrame: StageRect,
        mainFrame: StageRect,
        otherPhysicalFrames: [StageRect] = [],
        attachedEdge: StageAttachedEdge? = nil,
        hostFrame: StageRect? = nil
    ) -> StagePoint? {
        guard cursor.x.isFinite, cursor.y.isFinite, stageFrame.isValidPositive, mainFrame.isValidPositive,
            stageFrame.contains(cursor), !mainFrame.contains(cursor)
        else { return nil }
        let validOthers = otherPhysicalFrames.filter(\.isValidPositive)
        guard !validOthers.contains(where: { $0.contains(cursor) }) else { return nil }

        let allPhysical = [mainFrame] + validOthers
        let resolvedEdgeAndHost: (edge: StageAttachedEdge, host: StageRect) = {
            if let explicitEdge = attachedEdge {
                if let explicitHost = hostFrame, explicitHost.isValidPositive {
                    return (explicitEdge, explicitHost)
                }
                if let matched = inferAttachedEdge(stageFrame: stageFrame, hostFrames: allPhysical),
                    matched.edge == explicitEdge
                {
                    return (explicitEdge, matched.hostFrame)
                }
                return (explicitEdge, mainFrame)
            }
            if let inferred = inferAttachedEdge(stageFrame: stageFrame, hostFrames: allPhysical) {
                return (inferred.edge, inferred.hostFrame)
            }
            return (.diagonalCorner, mainFrame)
        }()

        let hf = resolvedEdgeAndHost.host
        switch resolvedEdgeAndHost.edge {
        case .right:
            return StagePoint(
                x: max(hf.minX, hf.maxX - 1.0),
                y: min(max(cursor.y, hf.minY), max(hf.minY, hf.maxY - 1.0)))
        case .left:
            return StagePoint(
                x: hf.minX,
                y: min(max(cursor.y, hf.minY), max(hf.minY, hf.maxY - 1.0)))
        case .top:
            return StagePoint(
                x: min(max(cursor.x, hf.minX), max(hf.minX, hf.maxX - 1.0)),
                y: hf.minY)
        case .diagonalCorner:
            let candidates = allPhysical.map { f -> (pt: StagePoint, distSq: Double) in
                let pt = StagePoint(
                    x: min(max(cursor.x, f.minX), max(f.minX, f.maxX - 1.0)),
                    y: min(max(cursor.y, f.minY), max(f.minY, f.maxY - 1.0)))
                return (pt, (cursor.x - pt.x) * (cursor.x - pt.x) + (cursor.y - pt.y) * (cursor.y - pt.y))
            }
            return candidates.min { $0.distSq < $1.distSq }?.pt
        }
    }

    private static func intersectRect(_ a: StageRect, _ b: StageRect) -> StageRect? {
        let x0 = max(a.minX, b.minX)
        let y0 = max(a.minY, b.minY)
        let x1 = min(a.maxX, b.maxX)
        let y1 = min(a.maxY, b.maxY)
        return (x1 > x0 && y1 > y0) ? StageRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}
