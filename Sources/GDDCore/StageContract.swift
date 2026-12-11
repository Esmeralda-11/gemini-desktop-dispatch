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
        case backend, edge
        case cursorWall = "cursor_wall"
        case passthroughHotkey = "passthrough_hotkey"
        case updatedAtMs = "updated_at_ms"
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case cursorWall, passthroughHotkey, updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        self.backend = (try? c.decodeIfPresent(StageBackendPreference.self, forKey: .backend)) ?? .auto
        self.edge = (try? c.decodeIfPresent(StageEdgePreference.self, forKey: .edge)) ?? .auto
        self.cursorWall =
            (try? c.decodeIfPresent(Bool.self, forKey: .cursorWall))
            ?? (try? legacy.decodeIfPresent(Bool.self, forKey: .cursorWall))
            ?? true
        self.passthroughHotkey =
            (try? c.decodeIfPresent(StagePassthroughHotkey.self, forKey: .passthroughHotkey))
            ?? (try? legacy.decodeIfPresent(StagePassthroughHotkey.self, forKey: .passthroughHotkey))
            ?? .ctrlOpt
        self.updatedAtMs =
            (try? c.decodeIfPresent(Int64.self, forKey: .updatedAtMs))
            ?? (try? legacy.decodeIfPresent(Int64.self, forKey: .updatedAtMs))
            ?? 0
    }
}

public struct StageUserPrefsStore: Sendable {
    public let stateDir: URL?
    public let fileURL: URL
    private let usesUnifiedConfig: Bool

    public init(stateDir: URL? = nil, filePath: String? = nil) {
        self.stateDir = stateDir
        if let filePath {
            self.fileURL = URL(fileURLWithPath: filePath)
            self.usesUnifiedConfig = false
        } else {
            self.fileURL = GDDConfigStore.configFileURL(stateDir: stateDir)
            self.usesUnifiedConfig = true
        }
    }

    public func loadSavedPrefs() -> StageUserPrefs? {
        if usesUnifiedConfig {
            guard GDDConfigStore.hasSavedStagePrefs(stateDir: stateDir) else { return nil }
            return GDDConfigStore.load(stateDir: stateDir).stage
        }
        guard !Security.isSymlink(fileURL.path), let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(StageUserPrefs.self, from: data)
    }

    public func loadPrefs() -> StageUserPrefs {
        loadSavedPrefs() ?? StageUserPrefs(updatedAtMs: 0)
    }

    @discardableResult public func savePrefs(_ prefs: StageUserPrefs) -> Bool {
        if usesUnifiedConfig {
            return (try? GDDConfigStore.update(stateDir: stateDir, nowMs: prefs.updatedAtMs) { $0.stage = prefs }) != nil
        }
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
        GDDPaths.resolveStateDirURL(stateDirPath: stateDirPath, socketPath: socketPath)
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
        let wantJSON = args.contains("--json")
        let parsed: ParsedCLIArgs
        do {
            parsed = try CLIParser.parse(
                args,
                valued: ["--socket", "--state-dir"],
                allowedFlags: ["--json"],
                helpTokens: ["-h", "--help", "help"],
                commandLabel: "`gdd stage`"
            )
        } catch {
            return .error(message: error.localizedDescription, outputJSON: wantJSON)
        }
        if parsed.helpRequested { return .helpRequested }
        var opts = StageCLIOptions(
            stateDirPath: parsed.expandedPath("--state-dir"),
            socketPath: parsed.expandedPath("--socket"),
            outputJSON: parsed.has("--json")
        )
        let positionals = parsed.positional
        guard let first = positionals.first?.lowercased() else { return .options(opts) }
        func noExtra(_ sub: StageCLISubcommand) -> StageCLIParseResult {
            guard positionals.count == 1 else {
                return .error(
                    message: "Unexpected extra argument '\(positionals[1])' after `gdd stage \(first)`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = sub
            return .options(opts)
        }
        switch first {
        case "status": return noExtra(.status)
        case "doctor": return noExtra(.doctor)
        case "on": return noExtra(.on)
        case "off": return noExtra(.off)
        case "park": return noExtra(.park)
        case "recall": return noExtra(.recall)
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
