import Foundation

/// 2D point in global display coordinates (pure `Foundation` model, zero `AppKit`/`CoreGraphics` dependency).
public struct StagePoint: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// 2D logical dimensions in points for displays and windows.
public struct StageSize: Codable, Sendable, Equatable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// Axis-aligned rectangle in global display coordinates.
public struct StageRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(origin: StagePoint, size: StageSize) {
        self.x = origin.x
        self.y = origin.y
        self.width = size.width
        self.height = size.height
    }

    public var origin: StagePoint {
        StagePoint(x: x, y: y)
    }

    public var size: StageSize {
        StageSize(width: width, height: height)
    }

    public var minX: Double { min(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxX: Double { max(x, x + width) }
    public var maxY: Double { max(y, y + height) }
    public var midX: Double { (minX + maxX) / 2.0 }
    public var midY: Double { (minY + maxY) / 2.0 }

    /// Geometric center point of the rectangle.
    public var center: StagePoint {
        StagePoint(x: midX, y: midY)
    }

    /// Half-open point containment (`minX <= p.x < maxX && minY <= p.y < maxY`) for positive-area bounds.
    public func contains(_ point: StagePoint) -> Bool {
        guard width > 0, height > 0 else { return false }
        return point.x >= minX && point.x < maxX && point.y >= minY && point.y < maxY
    }

    /// Strict positive-area rectangle intersection (touching corners/edges alone do NOT intersect).
    public func intersects(_ other: StageRect) -> Bool {
        guard width > 0, height > 0, other.width > 0, other.height > 0 else { return false }
        return max(minX, other.minX) < min(maxX, other.maxX)
            && max(minY, other.minY) < min(maxY, other.maxY)
    }
}

/// Configured background window & virtual stage operating mode (`GDD_STAGE_MODE`).
public enum StageMode: String, Codable, Sendable, Equatable, CaseIterable {
    /// Automatically uses `.virtualStage` when active/available, degrading cleanly to `.keepBehind`.
    case auto = "auto"
    /// Parks `Gemini.app` on an off-corner virtual display stage with zero primary-screen occlusion.
    case virtualStage = "virtual_stage"
    /// Keeps `Gemini.app` resident behind the user's active window without hiding.
    case keepBehind = "keep_behind"
    /// Explicitly hides `Gemini.app` after background Accessibility interactions.
    case autoHide = "auto_hide"

    /// Parses snake_case or compact/camelCase stage mode strings case-insensitively.
    public static func parse(_ raw: String) -> StageMode? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "auto":
            return .auto
        case "virtual_stage", "virtualstage", "stage":
            return .virtualStage
        case "keep_behind", "keepbehind":
            return .keepBehind
        case "auto_hide", "autohide":
            return .autoHide
        default:
            return nil
        }
    }
}

/// Hardware/virtual display identifiers and default sizing constants used by `StageTopologyPlanner`.
public enum StageDisplayConstants {
    /// Vendor identifier (`"GD"`) stamped on GDD-created virtual displays.
    public static let gddVendorID: UInt32 = 0x4744
    /// Vendor identifier stamped by `Crisp.app` virtual displays (live-verified `0xEEEE`).
    public static let crispVendorID: UInt32 = 0xEEEE
    /// Product identifier for the headless primary virtual display.
    public static let gddPrimaryProductID: UInt32 = 0x4401
    /// Product identifier for the diagonal virtual stage secondary display.
    public static let gddStageProductID: UInt32 = 0x4402
    /// Serial number for the headless primary virtual display.
    public static let gddPrimarySerialNumber: UInt32 = 0x4744_0001
    /// Serial number for the diagonal virtual stage secondary display.
    public static let gddStageSerialNumber: UInt32 = 0x4744_0002
    /// CoreGraphics `'unkn'` vendor code reported by macOS when no physical EDID monitor is attached.
    public static let unknownEDIDVendorID: UInt32 = 0x756E_6B6E
    /// Default primary screen resolution synthesized on headless hosts.
    public static let defaultPrimarySize = StageSize(width: 1920, height: 1080)
    /// Minimum virtual stage resolution (`1440 × 900`).
    public static let minimumStageSize = StageSize(width: 1440, height: 900)
    /// Default fallback window size when `Gemini.app` has not yet opened a window.
    public static let defaultWindowSize = StageSize(width: 1280, height: 840)
    /// Human-readable display names for GDD virtual screens.
    public static let primaryDisplayName = "GDD Headless Primary"
    public static let stageDisplayName = "GDD Virtual Stage"
}

/// Pure value snapshot describing an online macOS display.
public struct DisplayInfo: Codable, Sendable, Equatable {
    public var id: UInt32
    public var frame: StageRect
    public var isMain: Bool
    public var isBuiltin: Bool
    public var vendorNumber: UInt32
    public var modelNumber: UInt32
    public var serialNumber: UInt32
    public var name: String?

    public init(
        id: UInt32,
        frame: StageRect,
        isMain: Bool,
        isBuiltin: Bool,
        vendorNumber: UInt32 = 0,
        modelNumber: UInt32 = 0,
        serialNumber: UInt32 = 0,
        name: String? = nil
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

/// Structured degradation reason when virtual stage falls back to `keepBehind`.
public enum StageFallbackReason: String, Codable, Sendable, Equatable {
    case virtualDisplayAPIUnavailable = "virtual_display_api_unavailable"
    case primaryDisplayMissing = "primary_display_missing"
    case usurpedMainDisplayRollback = "usurped_main_display_rollback"
    case displayConfigurationFailed = "display_configuration_failed"
    case windowParkVerificationFailed = "window_park_verification_failed"
}

/// Deterministic topology action produced by `StageTopologyPlanner.planTopology(...)`.
public enum StageTopologyAction: Codable, Sendable, Equatable {
    /// Reuses an existing sufficiently large non-main virtual display (such as `Crisp` or an active GDD stage).
    case reuseExistingStage(display: DisplayInfo, parkOrigin: StagePoint)
    /// Creates a single diagonal secondary virtual stage anchored at `(mainDisplay.frame.maxX, mainDisplay.frame.maxY)`.
    case createSingleStage(mainDisplay: DisplayInfo, stageSize: StageSize, stageOrigin: StagePoint)
    /// Creates a primary `(0, 0)` + diagonal secondary virtual display pair on a headless Mac.
    case createHeadlessPair(primarySize: StageSize, stageSize: StageSize, stageOrigin: StagePoint)
    /// Degrades cleanly to `keepBehind` when virtual display creation is unavailable or unsafe.
    case fallbackKeepBehind(reason: StageFallbackReason)
}

/// Five-state window lifecycle tracked by `VirtualStageManager` across primary screen and virtual stage.
public enum StageWindowState: String, Codable, Sendable, Equatable, CaseIterable {
    case foregroundMain = "foreground_main"
    case backgroundMain = "background_main"
    case pinnedForHuman = "pinned_for_human"
    case cloakedOnStage = "cloaked_on_stage"
    case degradedKeepBehind = "degraded_keep_behind"
}

/// Observable status snapshot of the virtual stage daemon and current display/window topology.
public struct StageStatusSnapshot: Codable, Sendable, Equatable {
    public var daemonRunning: Bool
    public var daemonPID: Int32?
    public var virtualDisplayAvailable: Bool
    public var activeMode: StageMode
    public var isHeadless: Bool
    public var reusedExternalDisplay: Bool
    public var mainDisplay: DisplayInfo?
    public var stageDisplay: DisplayInfo?
    public var geminiWindowFrame: StageRect?
    public var isGeminiParked: Bool
    public var recallHoldReason: String?
    public var degradedReason: String?
    public var onlineDisplayCount: Int
    public var windowState: StageWindowState?
    public var lastMainScreenFrame: StageRect?

    public init(
        daemonRunning: Bool,
        daemonPID: Int32? = nil,
        virtualDisplayAvailable: Bool,
        activeMode: StageMode,
        isHeadless: Bool,
        reusedExternalDisplay: Bool = false,
        mainDisplay: DisplayInfo? = nil,
        stageDisplay: DisplayInfo? = nil,
        geminiWindowFrame: StageRect? = nil,
        isGeminiParked: Bool = false,
        recallHoldReason: String? = nil,
        degradedReason: String? = nil,
        onlineDisplayCount: Int = 0,
        windowState: StageWindowState? = nil,
        lastMainScreenFrame: StageRect? = nil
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

/// Supported cross-process Unix socket commands for `VirtualStageDaemon`.
public enum StageIPCAction: String, Codable, Sendable, Equatable {
    case status
    case ensure
    case park
    case recall
    case releaseHold = "release_hold"
    case summon
    case stop
}

/// IPC request envelope sent over `<state_dir>/stage.sock`.
public struct StageIPCRequest: Codable, Sendable, Equatable {
    public var action: StageIPCAction
    public var windowSize: StageSize?
    public var reason: String?
    /// When `true`, `.park` refuses to move `Gemini.app` off the primary display if an active
    /// `recallHoldReason` (such as `"needs_approval"`, `"setup"`, or manual recall) is held,
    /// if `Gemini.app` is currently frontmost, or if side-by-side visible area ratio is `>= 0.40`.
    public var respectRecallHold: Bool?
    public var visibleAreaRatio: Double?
    public var source: String?

    public init(
        action: StageIPCAction,
        windowSize: StageSize? = nil,
        reason: String? = nil,
        respectRecallHold: Bool? = nil,
        visibleAreaRatio: Double? = nil,
        source: String? = nil
    ) {
        self.action = action
        self.windowSize = windowSize
        self.reason = reason
        self.respectRecallHold = respectRecallHold
        self.visibleAreaRatio = visibleAreaRatio
        self.source = source
    }

    public static let status = StageIPCRequest(action: .status)
    public static func ensure(windowSize: StageSize? = nil) -> StageIPCRequest {
        StageIPCRequest(action: .ensure, windowSize: windowSize)
    }
    public static let park = StageIPCRequest(action: .park)
    public static func park(respectRecallHold: Bool, visibleAreaRatio: Double? = nil) -> StageIPCRequest {
        StageIPCRequest(
            action: .park,
            respectRecallHold: respectRecallHold,
            visibleAreaRatio: visibleAreaRatio
        )
    }
    public static func park(visibleAreaRatio: Double?) -> StageIPCRequest {
        StageIPCRequest(action: .park, visibleAreaRatio: visibleAreaRatio)
    }
    public static func recall(reason: String? = nil) -> StageIPCRequest {
        StageIPCRequest(action: .recall, reason: reason)
    }
    public static func releaseHold(reason: String? = nil) -> StageIPCRequest {
        StageIPCRequest(action: .releaseHold, reason: reason)
    }
    public static func summon(source: String? = nil) -> StageIPCRequest {
        StageIPCRequest(action: .summon, reason: source, source: source)
    }
    public static let stop = StageIPCRequest(action: .stop)
}

/// IPC response envelope returned by `VirtualStageDaemon`.
public struct StageIPCResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var status: StageStatusSnapshot?
    public var message: String?
    public var errorCode: String?

    public init(
        ok: Bool,
        status: StageStatusSnapshot? = nil,
        message: String? = nil,
        errorCode: String? = nil
    ) {
        self.ok = ok
        self.status = status
        self.message = message
        self.errorCode = errorCode
    }
}

/// Pure, side-effect-free display topology and window geometry planner (100% deterministic unit-testable).
public enum StageTopologyPlanner {
    private static let headlessNameMarkers: [String] = [
        "headless",
        "dummy",
        "placeholder",
        "offline",
        "unplugged",
        "virtual framebuffer",
        "none",
    ]

    private static let reusableVirtualDisplayNameMarkers: [String] = [
        "crisp",
        "geministage",
        "gdd virtual stage",
        "virtual stage",
        "virtual display",
        "virtual",
        "deskpad",
        "fluffydisplay",
        "betterdisplay virtual",
    ]

    /// Returns `true` when `displays` represents a headless Mac (zero online displays, or a single
    /// non-builtin OS headless placeholder framebuffer without a physical EDID monitor).
    public static func isHeadlessEnvironment(displays: [DisplayInfo]) -> Bool {
        if displays.isEmpty {
            return true
        }
        guard displays.count == 1 else {
            return false
        }
        return isHeadlessPlaceholderDisplay(displays[0])
    }

    /// Identifies a single non-builtin OS placeholder framebuffer synthesized when no physical display is attached.
    public static func isHeadlessPlaceholderDisplay(_ display: DisplayInfo) -> Bool {
        if display.isBuiltin {
            return false
        }
        // Already-created GDD or Crisp virtual displays are active virtual screens, not OS placeholders.
        if display.vendorNumber == StageDisplayConstants.gddVendorID
            || display.vendorNumber == StageDisplayConstants.crispVendorID {
            return false
        }
        if display.id == 0 || display.frame.width <= 0 || display.frame.height <= 0 {
            return true
        }
        if display.frame.width <= 640 && display.frame.height <= 480 {
            return true
        }
        if let rawName = display.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawName.isEmpty {
            if headlessNameMarkers.contains(where: { rawName.contains($0) }) {
                return true
            }
            // Known external virtual display tools (e.g. Crisp) are active displays, not headless placeholders.
            if reusableVirtualDisplayNameMarkers.contains(where: { rawName.contains($0) }) {
                return false
            }
        }
        if display.vendorNumber == 0
            || display.vendorNumber == StageDisplayConstants.unknownEDIDVendorID
            || display.vendorNumber == 0xFFFF_FFFF {
            return true
        }
        return false
    }

    /// Minimum dimensions accepted when reusing an already-online external virtual stage (such as `Crisp`'s
    /// `1440×900` `GeminiStage` for a `1286×752` window), avoiding duplicate display creation while ensuring safe margin.
    public static func minimumReusableStageSize(windowSize: StageSize) -> StageSize {
        let safeW = windowSize.width.isFinite ? max(0.0, windowSize.width) : 0.0
        let safeH = windowSize.height.isFinite ? max(0.0, windowSize.height) : 0.0
        return StageSize(
            width: max(StageDisplayConstants.minimumStageSize.width, ceil(safeW + 64.0)),
            height: max(StageDisplayConstants.minimumStageSize.height, ceil(safeH + 48.0))
        )
    }

    /// Computes 16px-aligned stage resolution with margin:
    /// `max(1440, ceil((w + 160)/16)*16) × max(900, ceil((h + 120)/16)*16)`,
    /// eliminating silent WindowServer rejections when `Gemini.app` window width exceeds 1280px (e.g. `1286px`).
    public static func computeStageSize(windowSize: StageSize) -> StageSize {
        let safeW = windowSize.width.isFinite ? max(0.0, windowSize.width) : 0.0
        let safeH = windowSize.height.isFinite ? max(0.0, windowSize.height) : 0.0
        let alignedW = ceil((safeW + 160.0) / 16.0) * 16.0
        let alignedH = ceil((safeH + 120.0) / 16.0) * 16.0
        return StageSize(
            width: max(StageDisplayConstants.minimumStageSize.width, alignedW),
            height: max(StageDisplayConstants.minimumStageSize.height, alignedH)
        )
    }

    /// Places the virtual stage diagonally at `(mainFrame.maxX, mainFrame.maxY)` so the two screens share
    /// zero edge length (preventing accidental mouse drift while preserving all 4 primary Hot Corners).
    public static func computeDiagonalStageOrigin(mainFrame: StageRect) -> StagePoint {
        StagePoint(x: mainFrame.maxX, y: mainFrame.maxY)
    }

    /// Multi-monitor-safe diagonal anchor: places the virtual stage beyond the bottom-right corner of the
    /// union bounding box of all existing online displays so a right-side physical monitor is never overlapped.
    public static func computeDiagonalStageOrigin(avoiding displays: [DisplayInfo], fallbackMain: StageRect) -> StagePoint {
        let validFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        guard let maxX = validFrames.map(\.maxX).max(),
              let maxY = validFrames.map(\.maxY).max() else {
            return computeDiagonalStageOrigin(mainFrame: fallbackMain)
        }
        return StagePoint(x: maxX, y: maxY)
    }

    /// Computes the target top-left window origin to park `Gemini.app` cleanly centered inside `stageFrame`.
    public static func computeParkWindowOrigin(stageFrame: StageRect, windowSize: StageSize) -> StagePoint {
        let safeW = windowSize.width.isFinite ? max(1.0, windowSize.width) : StageDisplayConstants.defaultWindowSize.width
        let safeH = windowSize.height.isFinite ? max(1.0, windowSize.height) : StageDisplayConstants.defaultWindowSize.height
        let dx = max(0.0, floor((stageFrame.width - safeW) / 2.0))
        let dy = max(0.0, floor((stageFrame.height - safeH) / 2.0))
        return StagePoint(x: stageFrame.minX + dx, y: stageFrame.minY + dy)
    }

    /// Computes the target top-left window origin when recalling `Gemini.app` back onto `mainFrame`
    /// (respecting a 38pt macOS menu bar top inset whenever vertical space allows).
    public static func computeRecallWindowOrigin(mainFrame: StageRect, windowSize: StageSize) -> StagePoint {
        let safeW = windowSize.width.isFinite ? max(1.0, windowSize.width) : StageDisplayConstants.defaultWindowSize.width
        let safeH = windowSize.height.isFinite ? max(1.0, windowSize.height) : StageDisplayConstants.defaultWindowSize.height
        let menuBarInset = (mainFrame.height > safeH + 80.0) ? 38.0 : 0.0
        let usableMinY = mainFrame.minY + menuBarInset
        let usableHeight = max(1.0, mainFrame.height - menuBarInset)
        let dx = max(0.0, floor((mainFrame.width - min(safeW, mainFrame.width)) / 2.0))
        let dy = max(0.0, floor((usableHeight - min(safeH, usableHeight)) / 2.0))
        return StagePoint(x: mainFrame.minX + dx, y: usableMinY + dy)
    }

    /// Returns `true` if `windowFrame`'s geometric center does not fall inside any online display rectangle.
    public static func isWindowOffscreen(windowFrame: StageRect, onlineDisplayFrames: [StageRect]) -> Bool {
        guard windowFrame.width > 0, windowFrame.height > 0, !onlineDisplayFrames.isEmpty else {
            return true
        }
        let center = windowFrame.center
        return !onlineDisplayFrames.contains { $0.contains(center) }
    }

    /// Finds an already-online non-main external virtual display (e.g. `Crisp` or an existing GDD stage)
    /// whose dimensions are at least `minSize.width × minSize.height`, avoiding redundant display creation
    /// while never intruding on physical external monitors (such as Dell/LG/Studio Display).
    public static func findReusableExternalStage(
        displays: [DisplayInfo],
        minSize: StageSize
    ) -> DisplayInfo? {
        let candidates = displays.filter { display in
            guard !display.isMain, !display.isBuiltin else { return false }
            guard display.frame.width >= minSize.width, display.frame.height >= minSize.height else {
                return false
            }
            return isReusableVirtualStageDisplay(display)
        }
        // Prefer an existing GDD stage display first, then largest virtual stage by area.
        return candidates.sorted { lhs, rhs in
            let lhsIsGDD = (lhs.vendorNumber == StageDisplayConstants.gddVendorID)
            let rhsIsGDD = (rhs.vendorNumber == StageDisplayConstants.gddVendorID)
            if lhsIsGDD != rhsIsGDD {
                return lhsIsGDD
            }
            let lhsArea = lhs.frame.width * lhs.frame.height
            let rhsArea = rhs.frame.width * rhs.frame.height
            if lhsArea != rhsArea {
                return lhsArea > rhsArea
            }
            return lhs.id < rhs.id
        }.first
    }

    /// Returns `true` if `display` carries GDD or third-party virtual display identifiers (`Crisp`, etc.).
    public static func isReusableVirtualStageDisplay(_ display: DisplayInfo) -> Bool {
        if display.isBuiltin {
            return false
        }
        if display.vendorNumber == StageDisplayConstants.gddVendorID
            || display.vendorNumber == StageDisplayConstants.crispVendorID {
            return true
        }
        guard let rawName = display.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawName.isEmpty else {
            return false
        }
        return reusableVirtualDisplayNameMarkers.contains { rawName.contains($0) }
    }

    /// Produces a deterministic `StageTopologyAction` from current display snapshots and window dimensions.
    public static func planTopology(
        displays: [DisplayInfo],
        windowSize: StageSize = StageDisplayConstants.defaultWindowSize,
        preferReuseExternal: Bool = true,
        virtualDisplayAvailable: Bool
    ) -> StageTopologyAction {
        let requiredStageSize = computeStageSize(windowSize: windowSize)

        if isHeadlessEnvironment(displays: displays) {
            guard virtualDisplayAvailable else {
                return .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable)
            }
            let primarySize = StageDisplayConstants.defaultPrimarySize
            let primaryRect = StageRect(x: 0, y: 0, width: primarySize.width, height: primarySize.height)
            let stageOrigin = computeDiagonalStageOrigin(mainFrame: primaryRect)
            return .createHeadlessPair(
                primarySize: primarySize,
                stageSize: requiredStageSize,
                stageOrigin: stageOrigin
            )
        }

        guard let mainDisplay = displays.first(where: \.isMain) ?? displays.first else {
            return .fallbackKeepBehind(reason: .primaryDisplayMissing)
        }

        if preferReuseExternal,
           let reusable = findReusableExternalStage(
               displays: displays,
               minSize: minimumReusableStageSize(windowSize: windowSize)
           ) {
            let parkOrigin = computeParkWindowOrigin(stageFrame: reusable.frame, windowSize: windowSize)
            return .reuseExistingStage(display: reusable, parkOrigin: parkOrigin)
        }

        guard virtualDisplayAvailable else {
            return .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable)
        }

        let stageOrigin = computeDiagonalStageOrigin(avoiding: displays, fallbackMain: mainDisplay.frame)
        return .createSingleStage(
            mainDisplay: mainDisplay,
            stageSize: requiredStageSize,
            stageOrigin: stageOrigin
        )
    }

    // MARK: - Stage 2.0 Visible Frame Clamping, 2D Visible Ratio & Summon Hotzones

    /// Safely clamps `frame`'s dimensions and top-left coordinates inside `visibleMain`
    /// so a restored window never overflows the menu bar, Dock, or reduced screen resolution.
    public static func clampFrame(_ frame: StageRect, toVisibleMain visibleMain: StageRect) -> StageRect {
        guard visibleMain.width > 0, visibleMain.height > 0,
              visibleMain.width.isFinite, visibleMain.height.isFinite else {
            return frame
        }
        let rawW = (frame.width.isFinite && frame.width > 0)
            ? frame.width
            : StageDisplayConstants.defaultWindowSize.width
        let rawH = (frame.height.isFinite && frame.height > 0)
            ? frame.height
            : StageDisplayConstants.defaultWindowSize.height
        let clampedW = min(rawW, visibleMain.width)
        let clampedH = min(rawH, visibleMain.height)

        let rawX = frame.x.isFinite ? frame.x : visibleMain.minX
        let rawY = frame.y.isFinite ? frame.y : visibleMain.minY
        let maxAllowedX = max(visibleMain.minX, visibleMain.maxX - clampedW)
        let maxAllowedY = max(visibleMain.minY, visibleMain.maxY - clampedH)
        let clampedX = min(max(rawX, visibleMain.minX), maxAllowedX)
        let clampedY = min(max(rawY, visibleMain.minY), maxAllowedY)
        return StageRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }

    /// Computes the exact unoccluded fraction (`0.0...1.0`) of `target` visible inside `bounds`
    /// after subtracting the union of `occludersAbove` via 2D coordinate compression.
    public static func computeVisibleAreaRatio(
        target: StageRect,
        occludersAbove: [StageRect],
        within bounds: StageRect
    ) -> Double {
        guard target.width > 0, target.height > 0,
              target.width.isFinite, target.height.isFinite,
              bounds.width > 0, bounds.height > 0,
              bounds.width.isFinite, bounds.height.isFinite else {
            return 0.0
        }
        let targetArea = target.width * target.height
        guard targetArea > 0, let base = intersectRect(target, bounds) else {
            return 0.0
        }
        let clippedOccluders = occludersAbove.compactMap { intersectRect($0, base) }
        if clippedOccluders.isEmpty {
            return min(1.0, max(0.0, (base.width * base.height) / targetArea))
        }

        var xs: [Double] = [base.minX, base.maxX]
        var ys: [Double] = [base.minY, base.maxY]
        xs.reserveCapacity(2 + clippedOccluders.count * 2)
        ys.reserveCapacity(2 + clippedOccluders.count * 2)
        for occ in clippedOccluders {
            xs.append(occ.minX)
            xs.append(occ.maxX)
            ys.append(occ.minY)
            ys.append(occ.maxY)
        }
        xs.sort()
        ys.sort()

        var visibleArea = 0.0
        for ix in 0..<(xs.count - 1) {
            let x0 = xs[ix]
            let x1 = xs[ix + 1]
            let cellW = x1 - x0
            guard cellW > 0 else { continue }
            let midX = (x0 + x1) * 0.5
            let activeX = clippedOccluders.filter { midX >= $0.minX && midX < $0.maxX }
            if activeX.isEmpty {
                visibleArea += cellW * base.height
                continue
            }
            for iy in 0..<(ys.count - 1) {
                let y0 = ys[iy]
                let y1 = ys[iy + 1]
                let cellH = y1 - y0
                guard cellH > 0 else { continue }
                let midY = (y0 + y1) * 0.5
                if !activeX.contains(where: { midY >= $0.minY && midY < $0.maxY }) {
                    visibleArea += cellW * cellH
                }
            }
        }
        return min(1.0, max(0.0, visibleArea / targetArea))
    }

    /// Recognizes human click coordinates inside the primary screen's Dock strip (bottom, left, or right
    /// delta between `mainFrame` and `mainVisibleFrame`, falling back to 64pt bottom/left/right edge strips
    /// when Dock auto-hide leaves `~0pt` delta) as well as the top-right `360×140` notification banner zone.
    public static func isPointInSummonHotzone(
        _ point: StagePoint,
        mainFrame: StageRect,
        mainVisibleFrame: StageRect
    ) -> Bool {
        guard mainFrame.contains(point) else { return false }

        // 1. Top-right 360x140 macOS notification banner zone.
        let bannerW = min(360.0, mainFrame.width)
        let bannerH = min(140.0, mainFrame.height)
        let bannerRect = StageRect(
            x: mainFrame.maxX - bannerW,
            y: mainFrame.minY,
            width: bannerW,
            height: bannerH
        )
        if bannerRect.contains(point) {
            return true
        }

        // 2. Visible Dock strip derived from `mainFrame` minus `mainVisibleFrame` (excluding top menu bar).
        let usableTopY = max(mainFrame.minY, min(mainFrame.maxY, mainVisibleFrame.minY))
        let leftDock = max(0.0, mainVisibleFrame.minX - mainFrame.minX)
        let rightDock = max(0.0, mainFrame.maxX - mainVisibleFrame.maxX)
        let bottomDock = max(0.0, mainFrame.maxY - mainVisibleFrame.maxY)

        let autoHideSliverThreshold = 4.0
        let hasVisibleDock = leftDock > autoHideSliverThreshold
            || rightDock > autoHideSliverThreshold
            || bottomDock > autoHideSliverThreshold

        if hasVisibleDock {
            if bottomDock > autoHideSliverThreshold && point.y >= mainFrame.maxY - bottomDock {
                return true
            }
            if leftDock > autoHideSliverThreshold && point.y >= usableTopY && point.x < mainFrame.minX + leftDock {
                return true
            }
            if rightDock > autoHideSliverThreshold && point.y >= usableTopY && point.x >= mainFrame.maxX - rightDock {
                return true
            }
            return false
        }

        // 3. Auto-hidden Dock fallback: bottom/left/right 64pt strips (below menu bar for left/right edges).
        let autoHideBand = 64.0
        if point.y >= mainFrame.maxY - min(autoHideBand, mainFrame.height) {
            return true
        }
        if point.y >= usableTopY {
            if point.x < mainFrame.minX + min(autoHideBand, mainFrame.width) {
                return true
            }
            if point.x >= mainFrame.maxX - min(autoHideBand, mainFrame.width) {
                return true
            }
        }
        return false
    }

    private static func intersectRect(_ a: StageRect, _ b: StageRect) -> StageRect? {
        let x0 = max(a.minX, b.minX)
        let y0 = max(a.minY, b.minY)
        let x1 = min(a.maxX, b.maxX)
        let y1 = min(a.maxY, b.maxY)
        guard x1 > x0, y1 > y0 else { return nil }
        return StageRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}
