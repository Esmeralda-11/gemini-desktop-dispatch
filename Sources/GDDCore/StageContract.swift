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
    public init(x: Double, y: Double, width: Double, height: Double) { (self.x, self.y, self.width, self.height) = (x, y, width, height) }
    public init(origin: StagePoint, size: StageSize) { self.init(x: origin.x, y: origin.y, width: size.width, height: size.height) }

    public var origin: StagePoint { StagePoint(x: x, y: y) }
    public var size: StageSize { StageSize(width: width, height: height) }
    public var minX: Double { min(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxX: Double { max(x, x + width) }
    public var maxY: Double { max(y, y + height) }
    public var midX: Double { (minX + maxX) / 2.0 }
    public var midY: Double { (minY + maxY) / 2.0 }
    public var center: StagePoint { StagePoint(x: midX, y: midY) }

    public func contains(_ point: StagePoint) -> Bool {
        width > 0 && height > 0 && point.x >= minX && point.x < maxX && point.y >= minY && point.y < maxY
    }
    public func intersects(_ other: StageRect) -> Bool {
        width > 0 && height > 0 && other.width > 0 && other.height > 0
            && max(minX, other.minX) < min(maxX, other.maxX) && max(minY, other.minY) < min(maxY, other.maxY)
    }
}

public enum AutomationGateState: String, Codable, Sendable, Equatable {
    case active = "active", tailDebounce = "tail_debounce", idle = "idle"
}

/// Lightweight in-process shared automation state coordinating active AX work and stage tail debounce.
public final class StageAutomationState: Sendable {
    public static let shared = StageAutomationState()
    public static let defaultTailDebounceMs: Int64 = 350

    private struct Inner: Sendable {
        var activeDepth: Int = 0
        var lastReleasedMs: Int64?
        var latestHumanSummonMs: Int64?
    }

    private let lock = OSAllocatedUnfairLock<Inner>(initialState: Inner())
    public init() {}

    public static func currentEpochMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1_000.0).rounded()) }

    public func begin(nowMs: Int64 = StageAutomationState.currentEpochMs()) {
        _ = nowMs
        lock.withLock { $0.activeDepth += 1 }
    }

    public func end(nowMs: Int64 = StageAutomationState.currentEpochMs()) {
        lock.withLock {
            $0.activeDepth = max(0, $0.activeDepth - 1)
            $0.lastReleasedMs = nowMs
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
            if s.activeDepth > 0 { return .active }
            guard tailDebounceMs > 0, let released = s.lastReleasedMs else { return .idle }
            let elapsed = nowMs - released
            return (elapsed >= -1_000 && elapsed <= tailDebounceMs) ? .tailDebounce : .idle
        }
    }

    public func recordHumanSummon(atMs: Int64 = StageAutomationState.currentEpochMs()) {
        lock.withLock { $0.latestHumanSummonMs = atMs }
    }

    public func latestHumanSummonMs() -> Int64? {
        lock.withLock { $0.latestHumanSummonMs }
    }
}

/// Shared POSIX `AF_UNIX` framing helpers used by `DaemonClient` and `GDDDaemon` (`gdd.sock`).
public enum UnixSocketIO {
    public static func makeSockAddr(path: String) -> sockaddr_un? {
        let utf8 = Array(path.utf8)
        var addr = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard !utf8.isEmpty, !utf8.contains(0), utf8.count < capacity else { return nil }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<capacity { buf[i] = 0 }
            for (i, b) in utf8.enumerated() { buf[i] = b }
        }
        return addr
    }

    public static func configureNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func setNonBlocking(_ fd: Int32) {
        configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }

    public static func waitForReady(fd: Int32, events: Int16, deadlineNs: UInt64) -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineNs else { return false }
            let remainMs = Int32(min(UInt64(Int32.max), max(1, (deadlineNs - now) / 1_000_000)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, remainMs)
            if rc > 0 { return (pfd.revents & (events | Int16(POLLHUP | POLLERR))) != 0 }
            if rc == 0 { return false }
            if errno != EINTR { return false }
        }
    }

    @discardableResult
    public static func writeLineFrame(_ data: Data, to fd: Int32, deadlineNs: UInt64) -> Bool {
        var payload = data
        if payload.last != 0x0A { payload.append(0x0A) }
        var offset = 0
        while offset < payload.count {
            let written = payload.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                guard waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs) else { return false }
            } else {
                return false
            }
        }
        return true
    }

    public enum FrameReadOutcome: Sendable {
        case frame(Data), timedOut, eofEmpty, malformedOrOversized, ioError(Int32)
    }

    public static func readLineFrame(from fd: Int32, maxBytes: Int, deadlineNs: UInt64) -> FrameReadOutcome {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
        while buffer.count <= maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
                    if buffer.count + nl > maxBytes { return .malformedOrOversized }
                    if nl > 0 { buffer.append(chunk, count: nl) }
                    return .frame(buffer)
                }
                if buffer.count + n > maxBytes { return .malformedOrOversized }
                buffer.append(chunk, count: n)
            } else if n == 0 {
                return buffer.isEmpty ? .eofEmpty : .malformedOrOversized
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                guard waitForReady(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs) else { return .timedOut }
            } else {
                return .ioError(errno)
            }
        }
        return .malformedOrOversized
    }
}

public struct StageWindowPrefs: Codable, Sendable, Equatable {
    public var lastMainScreenFrame: StageRect
    public var updatedAtMs: Int64
    public init(lastMainScreenFrame: StageRect, updatedAtMs: Int64) { (self.lastMainScreenFrame, self.updatedAtMs) = (lastMainScreenFrame, updatedAtMs) }
}

public struct StageWindowPrefsStore: Sendable {
    public static let minimumValidWidth: Double = 480.0, minimumValidHeight: Double = 360.0
    public let fileURL: URL
    public init(stateDir: URL? = nil, filePath: String? = nil) {
        self.fileURL = URL(fileURLWithPath: filePath ?? GDDPaths.stageWindowPrefsPath(stateDir: stateDir))
    }
    public static func isValidMainScreenFrame(_ frame: StageRect) -> Bool {
        frame.x.isFinite && frame.y.isFinite && frame.width.isFinite && frame.height.isFinite
            && frame.width >= minimumValidWidth && frame.height >= minimumValidHeight
    }
    @discardableResult
    public func saveLastMainScreenFrame(_ frame: StageRect, updatedAtMs: Int64 = StageAutomationState.currentEpochMs()) -> Bool {
        guard Self.isValidMainScreenFrame(frame),
              let data = try? JSONEncoder().encode(StageWindowPrefs(lastMainScreenFrame: frame, updatedAtMs: updatedAtMs)),
              (try? GDDPaths.atomicWritePrivate(data, to: fileURL)) != nil else { return false }
        return true
    }
    public func loadLastMainScreenFrame() -> StageRect? { loadPrefs()?.lastMainScreenFrame }
    public func loadPrefs() -> StageWindowPrefs? {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(StageWindowPrefs.self, from: data),
              Self.isValidMainScreenFrame(decoded.lastMainScreenFrame) else { return nil }
        return decoded
    }
}

public enum StageMode: String, Codable, Sendable, Equatable, CaseIterable {
    case auto = "auto", virtualStage = "virtual_stage", keepBehind = "keep_behind", autoHide = "auto_hide"
    public static func parse(_ raw: String) -> StageMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto": return .auto
        case "virtual_stage", "virtualstage", "stage": return .virtualStage
        case "keep_behind", "keepbehind": return .keepBehind
        case "auto_hide", "autohide": return .autoHide
        default: return nil
        }
    }
}

public enum StageDisplayConstants {
    public static let gddVendorID: UInt32 = 0x4744, crispVendorID: UInt32 = 0xEEEE
    public static let gddPrimaryProductID: UInt32 = 0x4401, gddStageProductID: UInt32 = 0x4402
    public static let gddPrimarySerialNumber: UInt32 = 0x4744_0001, gddStageSerialNumber: UInt32 = 0x4744_0002
    public static let unknownEDIDVendorID: UInt32 = 0x756E_6B6E
    public static let defaultPrimarySize = StageSize(width: 1920, height: 1080)
    public static let minimumStageSize = StageSize(width: 1440, height: 900)
    public static let defaultWindowSize = StageSize(width: 1280, height: 840)
    public static let primaryDisplayName = "GDD Headless Primary", stageDisplayName = "GDD Virtual Stage"
}

public struct DisplayInfo: Codable, Sendable, Equatable {
    public var id: UInt32
    public var frame: StageRect
    public var isMain, isBuiltin: Bool
    public var vendorNumber, modelNumber, serialNumber: UInt32
    public var name: String?

    public init(id: UInt32, frame: StageRect, isMain: Bool, isBuiltin: Bool, vendorNumber: UInt32 = 0, modelNumber: UInt32 = 0, serialNumber: UInt32 = 0, name: String? = nil) {
        (self.id, self.frame, self.isMain, self.isBuiltin) = (id, frame, isMain, isBuiltin)
        (self.vendorNumber, self.modelNumber, self.serialNumber, self.name) = (vendorNumber, modelNumber, serialNumber, name)
    }
}

public enum StageFallbackReason: String, Codable, Sendable, Equatable {
    case virtualDisplayAPIUnavailable = "virtual_display_api_unavailable"
    case primaryDisplayMissing = "primary_display_missing"
    case usurpedMainDisplayRollback = "usurped_main_display_rollback"
    case displayConfigurationFailed = "display_configuration_failed"
    case windowParkVerificationFailed = "window_park_verification_failed"
}

public enum StageTopologyAction: Codable, Sendable, Equatable {
    case reuseExistingStage(display: DisplayInfo, parkOrigin: StagePoint)
    case createSingleStage(mainDisplay: DisplayInfo, stageSize: StageSize, stageOrigin: StagePoint)
    case createHeadlessPair(primarySize: StageSize, stageSize: StageSize, stageOrigin: StagePoint)
    case fallbackKeepBehind(reason: StageFallbackReason)
}

public enum StageWindowState: String, Codable, Sendable, Equatable, CaseIterable {
    case foregroundMain = "foreground_main", backgroundMain = "background_main", pinnedForHuman = "pinned_for_human"
    case cloakedOnStage = "cloaked_on_stage", degradedKeepBehind = "degraded_keep_behind"
}

public struct StageStatusSnapshot: Codable, Sendable, Equatable {
    public var daemonRunning: Bool
    public var daemonPID: Int32?
    public var virtualDisplayAvailable: Bool
    public var activeMode: StageMode
    public var isHeadless, reusedExternalDisplay: Bool
    public var mainDisplay, stageDisplay: DisplayInfo?
    public var geminiWindowFrame: StageRect?
    public var isGeminiParked: Bool
    public var recallHoldReason, degradedReason: String?
    public var onlineDisplayCount: Int
    public var windowState: StageWindowState?
    public var lastMainScreenFrame: StageRect?

    public init(
        daemonRunning: Bool, daemonPID: Int32? = nil, virtualDisplayAvailable: Bool, activeMode: StageMode,
        isHeadless: Bool, reusedExternalDisplay: Bool = false, mainDisplay: DisplayInfo? = nil, stageDisplay: DisplayInfo? = nil,
        geminiWindowFrame: StageRect? = nil, isGeminiParked: Bool = false, recallHoldReason: String? = nil,
        degradedReason: String? = nil, onlineDisplayCount: Int = 0, windowState: StageWindowState? = nil, lastMainScreenFrame: StageRect? = nil
    ) {
        (self.daemonRunning, self.daemonPID, self.virtualDisplayAvailable) = (daemonRunning, daemonPID, virtualDisplayAvailable)
        (self.activeMode, self.isHeadless, self.reusedExternalDisplay) = (activeMode, isHeadless, reusedExternalDisplay)
        (self.mainDisplay, self.stageDisplay, self.geminiWindowFrame) = (mainDisplay, stageDisplay, geminiWindowFrame)
        (self.isGeminiParked, self.recallHoldReason, self.degradedReason) = (isGeminiParked, recallHoldReason, degradedReason)
        (self.onlineDisplayCount, self.windowState, self.lastMainScreenFrame) = (onlineDisplayCount, windowState, lastMainScreenFrame)
    }
}

public enum StageAction: String, Codable, Sendable, Equatable {
    case status, ensure, park, recall, summon, stop, releaseHold = "release_hold"
}

public struct StageDirective: Codable, Sendable, Equatable {
    public var action: StageAction
    public var windowSize: StageSize?
    public var reason: String?
    public var respectRecallHold: Bool?
    public var visibleAreaRatio: Double?
    public var source: String?

    public init(action: StageAction, windowSize: StageSize? = nil, reason: String? = nil, respectRecallHold: Bool? = nil, visibleAreaRatio: Double? = nil, source: String? = nil) {
        (self.action, self.windowSize, self.reason) = (action, windowSize, reason)
        (self.respectRecallHold, self.visibleAreaRatio, self.source) = (respectRecallHold, visibleAreaRatio, source)
    }

    public static let status = StageDirective(action: .status), park = StageDirective(action: .park), stop = StageDirective(action: .stop)
    public static func ensure(windowSize: StageSize? = nil) -> StageDirective { StageDirective(action: .ensure, windowSize: windowSize) }
    public static func park(respectRecallHold: Bool, visibleAreaRatio: Double? = nil) -> StageDirective { StageDirective(action: .park, respectRecallHold: respectRecallHold, visibleAreaRatio: visibleAreaRatio) }
    public static func park(visibleAreaRatio: Double?) -> StageDirective { StageDirective(action: .park, visibleAreaRatio: visibleAreaRatio) }
    public static func recall(reason: String? = nil) -> StageDirective { StageDirective(action: .recall, reason: reason) }
    public static func releaseHold(reason: String? = nil) -> StageDirective { StageDirective(action: .releaseHold, reason: reason) }
    public static func summon(source: String? = nil) -> StageDirective { StageDirective(action: .summon, reason: source, source: source) }
}

public struct StageOutcome: Codable, Sendable, Equatable {
    public var ok: Bool
    public var status: StageStatusSnapshot?
    public var message, errorCode: String?
    public init(ok: Bool, status: StageStatusSnapshot? = nil, message: String? = nil, errorCode: String? = nil) {
        (self.ok, self.status, self.message, self.errorCode) = (ok, status, message, errorCode)
    }
}

/// Pure AppKit-free protocol abstracting virtual stage lifecycle and window parking/recall in memory.
public protocol StageControlling: Sendable {
    func handle(_ directive: StageDirective) async -> StageOutcome
    func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot
}

public enum StageTopologyPlanner {
    public static let safeWindowInset: Double = 24.0
    private static let headlessNameMarkers = ["headless", "dummy", "placeholder", "offline", "unplugged", "virtual framebuffer", "none"]
    private static let reusableVirtualDisplayNameMarkers = ["crisp", "geministage", "gdd virtual stage", "virtual stage", "virtual display", "virtual", "deskpad", "fluffydisplay", "betterdisplay virtual"]
    private static func finite(_ v: Double, fallback: Double = 0.0, min minV: Double = 0.0) -> Double { v.isFinite ? max(minV, v) : fallback }

    public static func isWindowFullyContained(_ windowFrame: StageRect, within displayFrame: StageRect, inset: Double = 0.0, tolerance: Double = 2.0) -> Bool {
        guard windowFrame.x.isFinite, windowFrame.y.isFinite, windowFrame.width.isFinite, windowFrame.height.isFinite,
              windowFrame.width > 0, windowFrame.height > 0,
              displayFrame.x.isFinite, displayFrame.y.isFinite, displayFrame.width.isFinite, displayFrame.height.isFinite,
              displayFrame.width > 0, displayFrame.height > 0 else { return false }
        let cleanInset = (inset.isFinite && inset > 0) ? inset : 0.0
        let cleanTol = (tolerance.isFinite && tolerance >= 0) ? tolerance : 0.0

        func axisContained(wMin: Double, wMax: Double, wLen: Double, dMin: Double, dMax: Double, dLen: Double) -> Bool {
            if wLen <= dLen {
                let effInset = (dLen >= wLen + cleanInset * 2.0) ? cleanInset : max(0.0, floor((dLen - wLen) / 2.0))
                return wMin >= dMin + effInset - cleanTol && wMax <= dMax - effInset + cleanTol
            }
            let maxAllowedMin = max(dMin, dMax - wLen)
            return wMin >= dMin - cleanTol && wMin <= maxAllowedMin + cleanTol
        }
        return axisContained(wMin: windowFrame.minX, wMax: windowFrame.maxX, wLen: windowFrame.width, dMin: displayFrame.minX, dMax: displayFrame.maxX, dLen: displayFrame.width)
            && axisContained(wMin: windowFrame.minY, wMax: windowFrame.maxY, wLen: windowFrame.height, dMin: displayFrame.minY, dMax: displayFrame.maxY, dLen: displayFrame.height)
    }

    public static func clampWindowOrigin(_ windowSize: StageSize, within displayFrame: StageRect, preferredOrigin: StagePoint? = nil, inset: Double = safeWindowInset) -> StagePoint {
        let w = finite(windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        guard displayFrame.x.isFinite, displayFrame.y.isFinite, displayFrame.width.isFinite, displayFrame.height.isFinite,
              displayFrame.width > 0, displayFrame.height > 0 else {
            return (preferredOrigin?.x.isFinite == true && preferredOrigin?.y.isFinite == true) ? preferredOrigin! : StagePoint(x: 0.0, y: 0.0)
        }
        let cleanInset = (inset.isFinite && inset > 0) ? inset : 0.0
        let effInsetX = (w <= displayFrame.width) ? ((displayFrame.width >= w + cleanInset * 2.0) ? cleanInset : max(0.0, floor((displayFrame.width - w) / 2.0))) : 0.0
        let effInsetY = (h <= displayFrame.height) ? ((displayFrame.height >= h + cleanInset * 2.0) ? cleanInset : max(0.0, floor((displayFrame.height - h) / 2.0))) : 0.0
        let minAllowedX = displayFrame.minX + effInsetX, maxAllowedX = max(minAllowedX, displayFrame.maxX - effInsetX - w)
        let minAllowedY = displayFrame.minY + effInsetY, maxAllowedY = max(minAllowedY, displayFrame.maxY - effInsetY - h)
        let desiredX = (preferredOrigin?.x.isFinite == true) ? preferredOrigin!.x : (displayFrame.minX + max(0.0, floor((displayFrame.width - w) / 2.0)))
        let desiredY = (preferredOrigin?.y.isFinite == true) ? preferredOrigin!.y : (displayFrame.minY + max(0.0, floor((displayFrame.height - h) / 2.0)))
        return StagePoint(x: min(max(desiredX, minAllowedX), maxAllowedX), y: min(max(desiredY, minAllowedY), maxAllowedY))
    }

    public static func isHeadlessEnvironment(displays: [DisplayInfo]) -> Bool {
        displays.isEmpty || (displays.count == 1 && isHeadlessPlaceholderDisplay(displays[0]))
    }

    public static func isHeadlessPlaceholderDisplay(_ display: DisplayInfo) -> Bool {
        if display.isBuiltin || display.vendorNumber == StageDisplayConstants.gddVendorID || display.vendorNumber == StageDisplayConstants.crispVendorID { return false }
        if display.id == 0 || display.frame.width <= 0 || display.frame.height <= 0 || (display.frame.width <= 640 && display.frame.height <= 480) { return true }
        if let name = display.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
            if headlessNameMarkers.contains(where: { name.contains($0) }) { return true }
            if reusableVirtualDisplayNameMarkers.contains(where: { name.contains($0) }) { return false }
        }
        return display.vendorNumber == 0 || display.vendorNumber == StageDisplayConstants.unknownEDIDVendorID || display.vendorNumber == 0xFFFF_FFFF
    }

    public static func minimumReusableStageSize(windowSize: StageSize) -> StageSize {
        StageSize(width: max(StageDisplayConstants.minimumStageSize.width, ceil(finite(windowSize.width) + 64.0)), height: max(StageDisplayConstants.minimumStageSize.height, ceil(finite(windowSize.height) + 48.0)))
    }

    public static func computeStageSize(windowSize: StageSize) -> StageSize {
        StageSize(width: max(StageDisplayConstants.minimumStageSize.width, ceil((finite(windowSize.width) + 160.0) / 16.0) * 16.0), height: max(StageDisplayConstants.minimumStageSize.height, ceil((finite(windowSize.height) + 120.0) / 16.0) * 16.0))
    }

    public static func computeDiagonalStageOrigin(mainFrame: StageRect) -> StagePoint { StagePoint(x: mainFrame.maxX, y: mainFrame.maxY) }

    public static func computeDiagonalStageOrigin(avoiding displays: [DisplayInfo], fallbackMain: StageRect) -> StagePoint {
        let valid = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        guard let maxX = valid.map(\.maxX).max(), let maxY = valid.map(\.maxY).max() else { return computeDiagonalStageOrigin(mainFrame: fallbackMain) }
        return StagePoint(x: maxX, y: maxY)
    }

    public static func computeParkWindowOrigin(stageFrame: StageRect, windowSize: StageSize) -> StagePoint {
        clampWindowOrigin(windowSize, within: stageFrame, preferredOrigin: nil, inset: safeWindowInset)
    }

    public static func computeRecallWindowOrigin(mainFrame: StageRect, windowSize: StageSize) -> StagePoint {
        let w = finite(windowSize.width, fallback: StageDisplayConstants.defaultWindowSize.width, min: 1.0)
        let h = finite(windowSize.height, fallback: StageDisplayConstants.defaultWindowSize.height, min: 1.0)
        let inset = (mainFrame.height > h + 80.0) ? 38.0 : 0.0, usableH = max(1.0, mainFrame.height - inset)
        return StagePoint(x: mainFrame.minX + max(0.0, floor((mainFrame.width - min(w, mainFrame.width)) / 2.0)), y: mainFrame.minY + inset + max(0.0, floor((usableH - min(h, usableH)) / 2.0)))
    }

    public static func isWindowOffscreen(windowFrame: StageRect, onlineDisplayFrames: [StageRect]) -> Bool {
        guard windowFrame.x.isFinite, windowFrame.y.isFinite, windowFrame.width.isFinite, windowFrame.height.isFinite,
              windowFrame.width > 0, windowFrame.height > 0, !onlineDisplayFrames.isEmpty else { return true }
        return !onlineDisplayFrames.contains { isWindowFullyContained(windowFrame, within: $0, inset: 0.0, tolerance: 2.0) }
    }

    public static func findReusableExternalStage(displays: [DisplayInfo], minSize: StageSize) -> DisplayInfo? {
        displays.filter { !$0.isMain && !$0.isBuiltin && $0.frame.width >= minSize.width && $0.frame.height >= minSize.height && isReusableVirtualStageDisplay($0) }
            .sorted { lhs, rhs in
                let lGDD = lhs.vendorNumber == StageDisplayConstants.gddVendorID, rGDD = rhs.vendorNumber == StageDisplayConstants.gddVendorID
                if lGDD != rGDD { return lGDD }
                let lArea = lhs.frame.width * lhs.frame.height, rArea = rhs.frame.width * rhs.frame.height
                return lArea != rArea ? (lArea > rArea) : (lhs.id < rhs.id)
            }.first
    }

    public static func isReusableVirtualStageDisplay(_ display: DisplayInfo) -> Bool {
        if display.isBuiltin { return false }
        if display.vendorNumber == StageDisplayConstants.gddVendorID || display.vendorNumber == StageDisplayConstants.crispVendorID { return true }
        guard let name = display.name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty else { return false }
        return reusableVirtualDisplayNameMarkers.contains { name.contains($0) }
    }

    public static func planTopology(displays: [DisplayInfo], windowSize: StageSize = StageDisplayConstants.defaultWindowSize, preferReuseExternal: Bool = true, virtualDisplayAvailable: Bool) -> StageTopologyAction {
        let stageSize = computeStageSize(windowSize: windowSize)
        if isHeadlessEnvironment(displays: displays) {
            guard virtualDisplayAvailable else { return .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable) }
            let primary = StageDisplayConstants.defaultPrimarySize
            return .createHeadlessPair(primarySize: primary, stageSize: stageSize, stageOrigin: StagePoint(x: primary.width, y: primary.height))
        }
        guard let mainDisplay = displays.first(where: \.isMain) ?? displays.first else { return .fallbackKeepBehind(reason: .primaryDisplayMissing) }
        if preferReuseExternal, let reusable = findReusableExternalStage(displays: displays, minSize: minimumReusableStageSize(windowSize: windowSize)) {
            return .reuseExistingStage(display: reusable, parkOrigin: computeParkWindowOrigin(stageFrame: reusable.frame, windowSize: windowSize))
        }
        guard virtualDisplayAvailable else { return .fallbackKeepBehind(reason: .virtualDisplayAPIUnavailable) }
        return .createSingleStage(mainDisplay: mainDisplay, stageSize: stageSize, stageOrigin: computeDiagonalStageOrigin(avoiding: displays, fallbackMain: mainDisplay.frame))
    }

    public static func clampFrame(_ frame: StageRect, toVisibleMain visibleMain: StageRect) -> StageRect {
        guard visibleMain.width > 0, visibleMain.height > 0, visibleMain.width.isFinite, visibleMain.height.isFinite else { return frame }
        let w = min((frame.width.isFinite && frame.width > 0) ? frame.width : StageDisplayConstants.defaultWindowSize.width, visibleMain.width)
        let h = min((frame.height.isFinite && frame.height > 0) ? frame.height : StageDisplayConstants.defaultWindowSize.height, visibleMain.height)
        let x = frame.x.isFinite ? frame.x : visibleMain.minX, y = frame.y.isFinite ? frame.y : visibleMain.minY
        return StageRect(x: min(max(x, visibleMain.minX), max(visibleMain.minX, visibleMain.maxX - w)), y: min(max(y, visibleMain.minY), max(visibleMain.minY, visibleMain.maxY - h)), width: w, height: h)
    }

    public static func computeVisibleAreaRatio(target: StageRect, occludersAbove: [StageRect], within bounds: StageRect) -> Double {
        guard target.width > 0, target.height > 0, target.width.isFinite, target.height.isFinite,
              bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite else { return 0.0 }
        let targetArea = target.width * target.height
        guard targetArea > 0, let base = intersectRect(target, bounds) else { return 0.0 }
        let clipped = occludersAbove.compactMap { intersectRect($0, base) }
        if clipped.isEmpty { return min(1.0, max(0.0, (base.width * base.height) / targetArea)) }
        let xs = ([base.minX, base.maxX] + clipped.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = ([base.minY, base.maxY] + clipped.flatMap { [$0.minY, $0.maxY] }).sorted()
        var visibleArea = 0.0
        for ix in 0..<(xs.count - 1) where xs[ix + 1] > xs[ix] {
            let cellW = xs[ix + 1] - xs[ix], midX = (xs[ix] + xs[ix + 1]) * 0.5
            let activeX = clipped.filter { midX >= $0.minX && midX < $0.maxX }
            if activeX.isEmpty { visibleArea += cellW * base.height; continue }
            for iy in 0..<(ys.count - 1) where ys[iy + 1] > ys[iy] {
                let midY = (ys[iy] + ys[iy + 1]) * 0.5
                if !activeX.contains(where: { midY >= $0.minY && midY < $0.maxY }) { visibleArea += cellW * (ys[iy + 1] - ys[iy]) }
            }
        }
        return min(1.0, max(0.0, visibleArea / targetArea))
    }

    public static func isPointInSummonHotzone(_ point: StagePoint, mainFrame: StageRect, mainVisibleFrame: StageRect) -> Bool {
        guard mainFrame.contains(point) else { return false }
        let bannerW = min(360.0, mainFrame.width), bannerH = min(140.0, mainFrame.height)
        if StageRect(x: mainFrame.maxX - bannerW, y: mainFrame.minY, width: bannerW, height: bannerH).contains(point) { return true }
        let usableTopY = max(mainFrame.minY, min(mainFrame.maxY, mainVisibleFrame.minY))
        let leftDock = max(0.0, mainVisibleFrame.minX - mainFrame.minX), rightDock = max(0.0, mainFrame.maxX - mainVisibleFrame.maxX), bottomDock = max(0.0, mainFrame.maxY - mainVisibleFrame.maxY)
        if leftDock > 4.0 || rightDock > 4.0 || bottomDock > 4.0 {
            return (bottomDock > 4.0 && point.y >= mainFrame.maxY - bottomDock)
                || (leftDock > 4.0 && point.y >= usableTopY && point.x < mainFrame.minX + leftDock)
                || (rightDock > 4.0 && point.y >= usableTopY && point.x >= mainFrame.maxX - rightDock)
        }
        let bandX = min(64.0, mainFrame.width)
        return point.y >= mainFrame.maxY - min(64.0, mainFrame.height)
            || (point.y >= usableTopY && (point.x < mainFrame.minX + bandX || point.x >= mainFrame.maxX - bandX))
    }

    public static func clampCursorOutOfVirtualStage(
        cursor: StagePoint, stageFrame: StageRect, mainFrame: StageRect, otherPhysicalFrames: [StageRect] = []
    ) -> StagePoint? {
        guard cursor.x.isFinite, cursor.y.isFinite,
              stageFrame.x.isFinite, stageFrame.y.isFinite, stageFrame.width.isFinite, stageFrame.height.isFinite,
              stageFrame.width > 0, stageFrame.height > 0, stageFrame.maxX.isFinite, stageFrame.maxY.isFinite,
              mainFrame.x.isFinite, mainFrame.y.isFinite, mainFrame.width.isFinite, mainFrame.height.isFinite,
              mainFrame.width > 0, mainFrame.height > 0, mainFrame.maxX.isFinite, mainFrame.maxY.isFinite,
              stageFrame.contains(cursor), !mainFrame.contains(cursor),
              !otherPhysicalFrames.contains(where: { $0.x.isFinite && $0.y.isFinite && $0.width.isFinite && $0.height.isFinite && $0.contains(cursor) }) else { return nil }
        return StagePoint(x: min(max(cursor.x, mainFrame.minX), max(mainFrame.minX, mainFrame.maxX - 1.0)), y: min(max(cursor.y, mainFrame.minY), max(mainFrame.minY, mainFrame.maxY - 1.0)))
    }

    private static func intersectRect(_ a: StageRect, _ b: StageRect) -> StageRect? {
        let x0 = max(a.minX, b.minX), y0 = max(a.minY, b.minY), x1 = min(a.maxX, b.maxX), y1 = min(a.maxY, b.maxY)
        return (x1 > x0 && y1 > y0) ? StageRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0) : nil
    }
}
