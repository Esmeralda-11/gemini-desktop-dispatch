@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import os

/// Captures the user's active application and focused window prior to a `Gemini.app` AX interaction
/// so focus and window z-order can be restored immediately if AppKit (`NSMenu` / `NSPopover` / `unhide`)
/// pulls `Gemini.app` to the foreground.
public struct FocusSnapshot: Sendable, Equatable {
    public let previousAppPID: pid_t?
    public let previousBundleIdentifier: String?
    public let previousWindow: AXElementHandle?
    public let geminiWasHidden: Bool
    public let previousWindowFrame: CGRect?
    public let previousWindowDisplayID: CGDirectDisplayID?
    public let capturedAtMs: Int64

    public init(
        previousAppPID: pid_t?,
        previousBundleIdentifier: String?,
        previousWindow: AXElementHandle?,
        geminiWasHidden: Bool,
        previousWindowFrame: CGRect? = nil,
        previousWindowDisplayID: CGDirectDisplayID? = nil,
        capturedAtMs: Int64 = StageAutomationGate.currentEpochMs()
    ) {
        self.previousAppPID = previousAppPID
        self.previousBundleIdentifier = previousBundleIdentifier
        self.previousWindow = previousWindow
        self.geminiWasHidden = geminiWasHidden
        self.previousWindowFrame = previousWindowFrame
        self.previousWindowDisplayID = previousWindowDisplayID
        self.capturedAtMs = capturedAtMs
    }
}

/// Front-to-back normal-layer (`kCGWindowLayer == 0`) window geometry snapshot used for multi-display
/// Z-order and spatial overlap detection.
public struct LayerZeroWindowEntry: Sendable, Equatable {
    public let pid: pid_t
    public let frame: CGRect
    public let displayID: CGDirectDisplayID?

    public init(pid: pid_t, frame: CGRect, displayID: CGDirectDisplayID? = nil) {
        self.pid = pid
        self.frame = frame
        self.displayID = displayID
    }
}

/// Token returned by `FocusGuard.beginBatchScope(geminiApp:)` for reentrant batch focus preservation.
public struct BatchScopeToken: Sendable, Equatable {
    public let id: UUID
    public let snapshot: FocusSnapshot

    public init(id: UUID = UUID(), snapshot: FocusSnapshot) {
        self.id = id
        self.snapshot = snapshot
    }
}

/// Background window management strategy after a `Gemini.app` Accessibility interaction completes.
public enum BackgroundWindowStrategy: String, Sendable, Equatable {
    /// Native off-corner virtual display stage (`GDD_STAGE_MODE=virtual_stage`, or `auto` when active):
    /// `Gemini.app` runs unobstructed on the diagonal secondary stage with zero primary-screen occlusion.
    case virtualStage = "virtual_stage"
    /// Default on macOS 27+ when virtual stage is inactive: keep `Gemini.app` resident behind the user's
    /// active window without calling `hide()`, eliminating `hide() -> unhide() -> hide()` window-jump cycles.
    case keepBehind = "keep_behind"
    /// Legacy opt-in (`GDD_STAGE_MODE=auto_hide` or `GDD_BACKGROUND_HIDE=1` / `GDD_AUTO_HIDE=1`): hide after dispatch.
    case autoHide = "auto_hide"
}

/// WindowServer-level Accessibility focus preservation guard for background `Gemini.app` automation.
///
/// Long-running headless daemons (`gdd mcp`) do not run an `NSApplication` main `CFRunLoop`, causing
/// `NSWorkspace.shared.frontmostApplication` and `NSRunningApplication.isHidden` to go stale.
/// `FocusGuard` queries `CGWindowListCopyWindowInfo` and `AXUIElementCreateSystemWide()` directly
/// on every capture and restoration check so background automation stays silent and never hijacks focus.
public enum FocusGuard {
    /// Default anti-bounce verification delay (~80ms) after menu/popover teardown animations.
    public static let defaultVerifyDelayNanoseconds: UInt64 = 80_000_000
    /// Short TTL (1.5s) for lightweight virtual-stage active probing so hot Accessibility paths never block.
    public static let defaultStageProbeTTLNanoseconds: UInt64 = 1_500_000_000

    /// Lightweight representation of a live running application for deterministic testing and live routing.
    internal struct AppIdentity: Sendable, Equatable {
        let pid: pid_t
        let bundleIdentifier: String?
    }

    /// Injectable backend so unit tests can simulate live window stacks, multi-display geometry,
    /// delayed menu bounces, third-app switches, and batch ignitions deterministically.
    internal struct RuntimeHooks: Sendable {
        var frontmostApp: @Sendable () -> AppIdentity?
        var captureFocusedWindow: @Sendable (pid_t) -> AXElementHandle?
        var isGeminiHidden: @Sendable (NSRunningApplication?) -> Bool
        var hideGemini: @Sendable (NSRunningApplication?) -> Void
        var restorePreviousApp: @Sendable (pid_t, AXElementHandle?, Bool, Bool) -> Void
        var autoHideEnabled: (@Sendable () -> Bool)? = nil
        var virtualStageActive: (@Sendable () -> Bool)? = nil
        var environmentOverride: (@Sendable () -> [String: String])? = nil
        var layerZeroWindowPIDs: (@Sendable () -> [pid_t])? = nil
        var layerZeroWindowEntries: (@Sendable () -> [LayerZeroWindowEntry])? = nil
        var captureFocusedWindowFrame: (@Sendable (pid_t) -> (frame: CGRect?, displayID: CGDirectDisplayID?))? = nil
        var geminiPIDOverride: (@Sendable () -> pid_t?)? = nil
        var latestHumanSummonMs: (@Sendable () -> Int64?)? = nil
    }

    @TaskLocal internal static var testHooks: RuntimeHooks?

    private struct BatchState {
        var activeTokens: [UUID] = []
        var rootSnapshot: FocusSnapshot? = nil
    }

    private struct StageProbeCache {
        var active: Bool = false
        var expiresAtUptimeNs: UInt64 = 0
        var generation: UInt64 = 0
    }

    private static let batchLock = OSAllocatedUnfairLock<BatchState>(initialState: BatchState())
    private static let stageProbeLock = OSAllocatedUnfairLock<StageProbeCache>(initialState: StageProbeCache())

    /// Lightweight, short-TTL cached probe checking whether `VirtualStageDaemon` currently has an active virtual stage.
    /// When `stage.sock` is absent, `StageClient` exits via `lstat` in <0.05ms and caches `false` for `ttlNanoseconds`.
    public static func isVirtualStageCurrentlyActive(
        ttlNanoseconds: UInt64 = defaultStageProbeTTLNanoseconds,
        stateDir: URL? = nil,
        probeOverride: (() -> Bool)? = nil
    ) -> Bool {
        if probeOverride == nil, stateDir == nil, let hooks = testHooks {
            return hooks.virtualStageActive?() ?? false
        }
        let useSharedCache = (stateDir == nil && probeOverride == nil)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let snapshot: (cached: Bool?, generation: UInt64) = useSharedCache
            ? stageProbeLock.withLock {
                let hit: Bool? = $0.expiresAtUptimeNs > nowNs ? $0.active : nil
                return (hit, $0.generation)
            }
            : (nil, 0)
        if let cached = snapshot.cached {
            return cached
        }
        let active: Bool
        if let probeOverride {
            active = probeOverride()
        } else {
            let status = StageClient(stateDir: stateDir, timeoutMilliseconds: 60).status().ipcResponse?.status
            active = (status?.daemonRunning == true && status?.activeMode == .virtualStage)
        }
        if useSharedCache && ttlNanoseconds > 0 {
            let expiry = DispatchTime.now().uptimeNanoseconds &+ ttlNanoseconds
            stageProbeLock.withLock {
                // Only commit if no newer explicit update arrived while the off-lock probe was in flight.
                if $0.generation == snapshot.generation {
                    $0.active = active
                    $0.expiresAtUptimeNs = expiry
                }
            }
        }
        return active
    }

    internal static func updateVirtualStageActiveCache(
        _ active: Bool,
        ttlNanoseconds: UInt64 = defaultStageProbeTTLNanoseconds
    ) {
        let expiry = DispatchTime.now().uptimeNanoseconds &+ ttlNanoseconds
        stageProbeLock.withLock {
            $0.generation &+= 1
            $0.active = active
            $0.expiresAtUptimeNs = expiry
        }
    }

    internal static func clearVirtualStageActiveCache() {
        stageProbeLock.withLock {
            $0.generation &+= 1
            $0.active = false
            $0.expiresAtUptimeNs = 0
        }
    }

    /// Resolves the active background window strategy from `GDD_STAGE_MODE` (`auto` / `virtual_stage` /
    /// `keep_behind` / `auto_hide`) while maintaining full backward compatibility with `GDD_BACKGROUND_HIDE`
    /// and `GDD_AUTO_HIDE`.
    public static func backgroundWindowStrategy(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        virtualStageActive: Bool = false
    ) -> BackgroundWindowStrategy {
        if let rawStageMode = environment["GDD_STAGE_MODE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawStageMode.isEmpty,
           let parsedMode = StageMode.parse(rawStageMode) {
            switch parsedMode {
            case .virtualStage:
                return .virtualStage
            case .keepBehind:
                return .keepBehind
            case .autoHide:
                return .autoHide
            case .auto:
                if virtualStageActive {
                    return .virtualStage
                }
            }
        }

        for key in ["GDD_BACKGROUND_HIDE", "GDD_AUTO_HIDE"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !raw.isEmpty {
                if raw == "1" || raw == "true" || raw == "yes" {
                    return .autoHide
                }
                if raw == "0" || raw == "false" || raw == "no" {
                    return virtualStageActive ? .virtualStage : .keepBehind
                }
            }
        }
        return virtualStageActive ? .virtualStage : .keepBehind
    }

    /// Resolves the live background window strategy by combining environment configuration with the short-TTL stage probe.
    public static func liveBackgroundWindowStrategy(
        environment: [String: String]? = nil
    ) -> BackgroundWindowStrategy {
        let env = environment ?? testHooks?.environmentOverride?() ?? (testHooks != nil ? [:] : ProcessInfo.processInfo.environment)
        if let rawStageMode = env["GDD_STAGE_MODE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawStageMode.isEmpty,
           let parsedMode = StageMode.parse(rawStageMode),
           parsedMode != .auto {
            return backgroundWindowStrategy(environment: env, virtualStageActive: false)
        }
        for key in ["GDD_BACKGROUND_HIDE", "GDD_AUTO_HIDE"] {
            if let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               raw == "1" || raw == "true" || raw == "yes" {
                return .autoHide
            }
        }
        let stageActive = isVirtualStageCurrentlyActive()
        return backgroundWindowStrategy(environment: env, virtualStageActive: stageActive)
    }

    /// Auto-hide is disabled by default (`false`, i.e. `keepBehind` / `virtualStage` mode) so background
    /// dispatches never trigger `hide() -> unhide() -> hide()` flashes unless explicitly enabled via
    /// `GDD_STAGE_MODE=auto_hide`, `GDD_BACKGROUND_HIDE=1`, or `GDD_AUTO_HIDE=1`.
    public static func isAutoHideEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        backgroundWindowStrategy(environment: environment) == .autoHide
    }

    /// Returns `true` while inside an active `beginBatchScope` / `withBatchScope` context.
    public static var isBatchScopeActive: Bool {
        batchLock.withLock { !$0.activeTokens.isEmpty }
    }

    // MARK: - Live WindowServer & Multi-Display Layer-0 Extraction

    /// Extracts full `CGRect` (`X, Y, Width, Height`) from a `CGWindowListCopyWindowInfo` `kCGWindowBounds` dictionary.
    internal static func extractWindowFrame(from rawBounds: Any?) -> CGRect? {
        guard let rawBounds else { return nil }
        if let dict = rawBounds as? [String: Any],
           let w = (dict["Width"] as? NSNumber)?.doubleValue,
           let h = (dict["Height"] as? NSNumber)?.doubleValue {
            let x = (dict["X"] as? NSNumber)?.doubleValue ?? 0.0
            let y = (dict["Y"] as? NSNumber)?.doubleValue ?? 0.0
            return CGRect(x: x, y: y, width: w, height: h)
        }
        let cfRef = rawBounds as AnyObject
        if CFGetTypeID(cfRef) == CFDictionaryGetTypeID(),
           let rect = CGRect(dictionaryRepresentation: cfRef as! CFDictionary) {
            return rect
        }
        return nil
    }

    /// Resolves the online `CGDirectDisplayID` containing `frame`'s center point (if any).
    internal static func resolveDisplayID(for frame: CGRect) -> CGDirectDisplayID? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        var matchedID: CGDirectDisplayID = kCGNullDirectDisplay
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(center, 1, &matchedID, &count) == .success,
           count > 0,
           matchedID != kCGNullDirectDisplay {
            return matchedID
        }
        return nil
    }

    /// Extracts front-to-back normal-layer (`kCGWindowLayer == 0`) window entries (`alpha > 0.01`,
    /// `width > 10`, `height > 10`) including full global frame and owning display ID.
    internal static func extractLayerZeroWindowEntries(
        from windowInfoList: [[String: Any]],
        displayResolver: (CGRect) -> CGDirectDisplayID? = resolveDisplayID(for:)
    ) -> [LayerZeroWindowEntry] {
        var entries: [LayerZeroWindowEntry] = []
        entries.reserveCapacity(min(windowInfoList.count, 16))

        for entry in windowInfoList {
            guard let layerNum = entry[kCGWindowLayer as String] as? NSNumber,
                  layerNum.intValue == 0 else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else {
                continue
            }
            guard let frame = extractWindowFrame(from: entry[kCGWindowBounds as String]),
                  frame.width > 10,
                  frame.height > 10 else {
                continue
            }
            guard let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }
            let pid = pid_t(pidNum.int32Value)
            guard pid > 0 else {
                continue
            }
            entries.append(
                LayerZeroWindowEntry(
                    pid: pid,
                    frame: frame,
                    displayID: displayResolver(frame)
                )
            )
        }
        return entries
    }

    /// Backward-compatible helper extracting consecutive-deduplicated front-to-back `kCGWindowOwnerPID`
    /// values for visible normal-layer (`kCGWindowLayer == 0`) windows.
    internal static func extractLayerZeroWindowPIDs(from windowInfoList: [[String: Any]]) -> [pid_t] {
        let entries = extractLayerZeroWindowEntries(from: windowInfoList, displayResolver: { _ in nil })
        var pids: [pid_t] = []
        pids.reserveCapacity(entries.count)
        for item in entries where pids.last != item.pid {
            pids.append(item.pid)
        }
        return pids
    }

    private static func queryAXFocusedApplication() -> NSRunningApplication? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.5)
        var focusedAppRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            sys,
            kAXFocusedApplicationAttribute as CFString,
            &focusedAppRef
        ) == .success,
        let focusedAppRef,
        CFGetTypeID(focusedAppRef) == AXUIElementGetTypeID() else {
            return nil
        }
        var axPID: pid_t = 0
        guard AXUIElementGetPid(focusedAppRef as! AXUIElement, &axPID) == .success,
              axPID > 0,
              let app = NSRunningApplication(processIdentifier: axPID),
              !app.isTerminated else {
            return nil
        }
        return app
    }

    private static func isApplicationAXFrontmost(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFrontmostAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == CFBooleanGetTypeID() else {
            return false
        }
        return CFBooleanGetValue((raw as! CFBoolean))
    }

    /// Queries real-time hidden state via Accessibility `kAXHiddenAttribute` first (immune to stale
    /// `NSRunningApplication.isHidden` KVO caches in RunLoop-less MCP daemons), falling back to `app.isHidden`.
    public static func isAppHidden(_ app: NSRunningApplication?) -> Bool {
        if let hooks = testHooks {
            return hooks.isGeminiHidden(app)
        }
        guard let app, !app.isTerminated else { return false }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXHiddenAttribute as CFString, &raw) == .success,
           let raw,
           CFGetTypeID(raw) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((raw as! CFBoolean))
        }
        return app.isHidden
    }

    /// Real-time frontmost application detector for RunLoop-less CLI / `gdd mcp` processes.
    public static func liveFrontmostApp() -> NSRunningApplication? {
        liveFrontmostWithLayerZeroState().app
    }

    private static func liveFrontmostWithLayerZeroState() -> (
        app: NSRunningApplication?,
        layerZeroPIDs: [pid_t],
        layerZeroEntries: [LayerZeroWindowEntry]
    ) {
        let windowInfoList = (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]]) ?? []

        let entries = extractLayerZeroWindowEntries(from: windowInfoList)
        var layerZeroPIDs: [pid_t] = []
        layerZeroPIDs.reserveCapacity(entries.count)
        for item in entries where layerZeroPIDs.last != item.pid {
            layerZeroPIDs.append(item.pid)
        }

        var cgRegularApp: NSRunningApplication? = nil
        var cgFallbackApp: NSRunningApplication? = nil
        for pid in layerZeroPIDs {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.activationPolicy != .prohibited else {
                continue
            }
            if cgFallbackApp == nil {
                cgFallbackApp = app
            }
            if app.activationPolicy == .regular {
                cgRegularApp = app
                break
            }
        }

        let cgApp = cgRegularApp ?? cgFallbackApp
        let axApp = queryAXFocusedApplication()

        if let cgApp {
            if let axApp, axApp.processIdentifier != cgApp.processIdentifier {
                // Modal menu/popover on Gemini.app sits above layer 0 while taking AX keyboard focus.
                if axApp.bundleIdentifier == AXClient.geminiBundleIdentifier
                    && isApplicationAXFrontmost(axApp.processIdentifier) {
                    return (axApp, layerZeroPIDs, entries)
                }
                // Trust the AX focused regular app whenever it confirms AX-frontmost while the global
                // layer-0 top window owner (e.g. Gemini.app parked on a virtual stage display) is NOT
                // AX-frontmost, preventing spectator-guard false positives across multi-display stacks.
                if axApp.activationPolicy == .regular
                    && isApplicationAXFrontmost(axApp.processIdentifier)
                    && !isApplicationAXFrontmost(cgApp.processIdentifier) {
                    return (axApp, layerZeroPIDs, entries)
                }
            }
            return (cgApp, layerZeroPIDs, entries)
        }

        if let axApp {
            return (axApp, layerZeroPIDs, entries)
        }

        return (NSWorkspace.shared.frontmostApplication, layerZeroPIDs, entries)
    }

    private static func currentFrontmostAndLayerZeroState() -> (
        frontmost: AppIdentity?,
        layerZeroPIDs: [pid_t],
        layerZeroEntries: [LayerZeroWindowEntry]?
    ) {
        if let hooks = testHooks {
            return (
                hooks.frontmostApp(),
                hooks.layerZeroWindowPIDs?() ?? [],
                hooks.layerZeroWindowEntries?()
            )
        }
        let live = liveFrontmostWithLayerZeroState()
        let identity = live.app.map { AppIdentity(pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier) }
        return (identity, live.layerZeroPIDs, live.layerZeroEntries)
    }

    private static func currentFrontmostIdentity() -> AppIdentity? {
        if let hooks = testHooks {
            return hooks.frontmostApp()
        }
        guard let app = liveFrontmostApp() else { return nil }
        return AppIdentity(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
    }

    private static func currentLatestHumanSummonMs() -> Int64? {
        if let hooks = testHooks {
            return hooks.latestHumanSummonMs?()
        }
        return StageAutomationGate().latestHumanSummonMs()
    }

    internal static func currentLayerZeroWindowEntries() -> [LayerZeroWindowEntry] {
        if let hooks = testHooks {
            return hooks.layerZeroWindowEntries?() ?? []
        }
        let windowInfoList = (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]]) ?? []
        return extractLayerZeroWindowEntries(from: windowInfoList)
    }

    internal static func currentGeminiPIDFromHooks() -> pid_t? {
        testHooks?.geminiPIDOverride?()
    }

    // MARK: - Capture & Batch Scope

    private static func captureFreshSnapshot(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        let (front, _, layerZeroEntries) = currentFrontmostAndLayerZeroState()
        let geminiPID = geminiApp?.processIdentifier
        let isFrontGemini = (front?.bundleIdentifier == AXClient.geminiBundleIdentifier)
            || (geminiPID != nil && front?.pid == geminiPID)
        let prevPID: pid_t? = isFrontGemini ? nil : front?.pid
        let prevBundle: String? = isFrontGemini ? nil : front?.bundleIdentifier

        var prevWinHandle: AXElementHandle? = nil
        var prevWinFrame: CGRect? = nil
        var prevWinDisplayID: CGDirectDisplayID? = nil

        if let pid = prevPID {
            if let hooks = testHooks {
                prevWinHandle = hooks.captureFocusedWindow(pid)
                if let hookedGeo = hooks.captureFocusedWindowFrame?(pid) {
                    prevWinFrame = hookedGeo.frame
                    prevWinDisplayID = hookedGeo.displayID
                } else if let topEntry = layerZeroEntries?.first(where: { $0.pid == pid }) {
                    prevWinFrame = topEntry.frame
                    prevWinDisplayID = topEntry.displayID
                }
            } else {
                prevWinHandle = copyFocusedOrMainWindow(for: pid)
                if let winEl = prevWinHandle?.element, let axFrame = copyAXWindowFrame(winEl) {
                    prevWinFrame = axFrame
                    prevWinDisplayID = resolveDisplayID(for: axFrame)
                } else if let topEntry = layerZeroEntries?.first(where: { $0.pid == pid }) {
                    prevWinFrame = topEntry.frame
                    prevWinDisplayID = topEntry.displayID
                }
            }
        }

        return FocusSnapshot(
            previousAppPID: prevPID,
            previousBundleIdentifier: prevBundle,
            previousWindow: prevWinHandle,
            geminiWasHidden: isAppHidden(geminiApp),
            previousWindowFrame: prevWinFrame,
            previousWindowDisplayID: prevWinDisplayID,
            capturedAtMs: StageAutomationGate.currentEpochMs()
        )
    }

    private static func copyAXWindowFrame(_ window: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(window, 0.3)
        var rawPos: CFTypeRef?
        var rawSize: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &rawPos) == .success,
              let rawPos,
              CFGetTypeID(rawPos) == AXValueGetTypeID(),
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &rawSize) == .success,
              let rawSize,
              CFGetTypeID(rawSize) == AXValueGetTypeID() else {
            return nil
        }
        let posVal = rawPos as! AXValue
        let sizeVal = rawSize as! AXValue
        guard AXValueGetType(posVal) == .cgPoint, AXValueGetType(sizeVal) == .cgSize else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(posVal, .cgPoint, &pt)
        AXValueGetValue(sizeVal, .cgSize, &sz)
        guard sz.width > 0, sz.height > 0 else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private static func copyFocusedOrMainWindow(for pid: pid_t) -> AXElementHandle? {
        guard pid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        var focusedWin: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedWin) == .success,
           let winRef = focusedWin,
           CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            return AXElementHandle(winRef as! AXUIElement)
        }
        var mainWin: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &mainWin) == .success,
           let winRef = mainWin,
           CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            return AXElementHandle(winRef as! AXUIElement)
        }
        return nil
    }

    /// Captures the user's live active app and focused window before touching `Gemini.app`.
    /// When inside a batch scope (`beginBatchScope` / `withBatchScope`), reuses the outermost
    /// batch snapshot so subsequent slots never mistake a transient `Gemini.app` flash for user focus.
    public static func capture(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        if let existing = batchLock.withLock({ $0.activeTokens.isEmpty ? nil : $0.rootSnapshot }) {
            return existing
        }
        return captureFreshSnapshot(geminiApp: geminiApp)
    }

    /// Enters a thread-safe, reentrant batch focus scope. Nested calls reuse the outermost `FocusSnapshot`.
    public static func beginBatchScope(geminiApp: NSRunningApplication? = nil) -> BatchScopeToken {
        if let existing = batchLock.withLock({ state -> BatchScopeToken? in
            guard !state.activeTokens.isEmpty, let root = state.rootSnapshot else {
                return nil
            }
            let id = UUID()
            state.activeTokens.append(id)
            return BatchScopeToken(id: id, snapshot: root)
        }) {
            return existing
        }

        let resolvedApp = geminiApp ?? liveRunningGeminiAppIfUnhooked()
        let fresh = captureFreshSnapshot(geminiApp: resolvedApp)
        return batchLock.withLock { state in
            let id = UUID()
            if !state.activeTokens.isEmpty, let existingRoot = state.rootSnapshot {
                state.activeTokens.append(id)
                return BatchScopeToken(id: id, snapshot: existingRoot)
            }
            state.rootSnapshot = fresh
            state.activeTokens = [id]
            return BatchScopeToken(id: id, snapshot: fresh)
        }
    }

    /// Exits a batch focus scope acquired via `beginBatchScope(geminiApp:)`.
    /// Only when the outermost scope closes does `FocusGuard` perform unified hiding + anti-bounce restoration.
    public static func endBatchScope(
        token: BatchScopeToken,
        geminiApp: NSRunningApplication? = nil,
        verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds
    ) {
        let poppedRoot = popBatchToken(token)
        guard let finalSnapshot = poppedRoot else {
            return
        }
        let resolvedApp = geminiApp ?? liveRunningGeminiAppIfUnhooked()
        performRestorePass(
            snapshot: finalSnapshot,
            geminiApp: resolvedApp,
            rehideIfWasHidden: true,
            isVerificationBounceCheck: false
        )
        if verifyDelayNanoseconds > 0 {
            scheduleDelayedBounceCheck(
                snapshot: finalSnapshot,
                geminiApp: geminiApp,
                rehideIfWasHidden: true,
                verifyDelayNanoseconds: verifyDelayNanoseconds
            )
        }
    }

    /// Runs `operation` inside a reentrant batch focus scope, reusing the initial `FocusSnapshot`
    /// across all inner `submit()` calls and performing unified anti-bounce hide + focus restoration on exit.
    public static func withBatchScope<T>(
        geminiApp: NSRunningApplication? = nil,
        verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        let token = beginBatchScope(geminiApp: geminiApp)
        do {
            let value = try await operation()
            await finishBatchScopeAsync(
                token: token,
                geminiApp: geminiApp,
                verifyDelayNanoseconds: verifyDelayNanoseconds
            )
            return value
        } catch {
            await finishBatchScopeAsync(
                token: token,
                geminiApp: geminiApp,
                verifyDelayNanoseconds: verifyDelayNanoseconds
            )
            throw error
        }
    }

    private static func finishBatchScopeAsync(
        token: BatchScopeToken,
        geminiApp: NSRunningApplication?,
        verifyDelayNanoseconds: UInt64
    ) async {
        guard let finalSnapshot = popBatchToken(token) else {
            return
        }
        let resolvedApp = geminiApp ?? liveRunningGeminiAppIfUnhooked()
        await executeRestoreWithBounceCheck(
            finalSnapshot,
            geminiApp: resolvedApp,
            rehideIfWasHidden: true,
            verifyDelayNanoseconds: verifyDelayNanoseconds
        )
    }

    private static func popBatchToken(_ token: BatchScopeToken) -> FocusSnapshot? {
        batchLock.withLock { state in
            if let idx = state.activeTokens.lastIndex(of: token.id) {
                state.activeTokens.remove(at: idx)
            }
            guard state.activeTokens.isEmpty else {
                return nil
            }
            let finalRoot = state.rootSnapshot
            state.rootSnapshot = nil
            return finalRoot
        }
    }

    private static func liveRunningGeminiAppIfUnhooked() -> NSRunningApplication? {
        guard testHooks == nil else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: AXClient.geminiBundleIdentifier)
            .first(where: { !$0.isTerminated })
    }

    // MARK: - Focus, Multi-Display Overlap & Hide Decision Engine

    /// Pure single-display Z-order helper preserved for backward compatibility: returns `true` iff
    /// `geminiPID` appears before `previousPID` in `layerZeroPIDs`.
    internal static func isGeminiAbovePreviousWindow(
        layerZeroPIDs: [pid_t],
        previousPID: pid_t?,
        geminiPID: pid_t?
    ) -> Bool {
        guard let prevPID = previousPID,
              let gemPID = geminiPID,
              prevPID > 0,
              gemPID > 0,
              prevPID != gemPID else {
            return false
        }
        guard let gemIdx = layerZeroPIDs.firstIndex(of: gemPID) else {
            return false
        }
        if let prevIdx = layerZeroPIDs.firstIndex(of: prevPID) {
            return gemIdx < prevIdx
        }
        return false
    }

    /// Multi-display spatial Z-order check: returns `true` ONLY when a `Gemini.app` normal-layer window
    /// sits above `previousPID`'s topmost window in Z-order AND either shares the same display or
    /// geometrically intersects its rectangle.
    ///
    /// When `Gemini.app` coexists on a separate display (such as the diagonal virtual stage) without
    /// overlapping the user's primary-screen window, returns `false` so zero redundant `kAXRaiseAction`
    /// calls are dispatched to the user's active window.
    public static func isGeminiOverlappingAbovePreviousWindow(
        entries: [LayerZeroWindowEntry],
        previousPID: pid_t?,
        geminiPID: pid_t?
    ) -> Bool {
        guard let prevPID = previousPID,
              let gemPID = geminiPID,
              prevPID > 0,
              gemPID > 0,
              prevPID != gemPID else {
            return false
        }
        guard let prevIdx = entries.firstIndex(where: { $0.pid == prevPID }),
              prevIdx > 0 else {
            return false
        }
        let prevEntry = entries[prevIdx]

        for idx in 0..<prevIdx {
            let candidate = entries[idx]
            guard candidate.pid == gemPID else { continue }

            let sameDisplay: Bool
            if let gemDisp = candidate.displayID,
               let prevDisp = prevEntry.displayID,
               gemDisp != kCGNullDirectDisplay,
               prevDisp != kCGNullDirectDisplay {
                sameDisplay = (gemDisp == prevDisp)
            } else {
                sameDisplay = false
            }

            let intersection = candidate.frame.intersection(prevEntry.frame)
            let framesOverlap = !intersection.isNull
                && intersection.width > 0
                && intersection.height > 0

            if sameDisplay || framesOverlap {
                return true
            }
        }
        return false
    }

    /// Computes the unoccluded visible fraction (`0.0...1.0`) of `targetPID`'s primary window on `mainFrame`
    /// by delegating directly to `StageTopologyPlanner.computeVisibleAreaRatio(target:occludersAbove:within:)`.
    public static func visibleAreaRatioOnMainDisplay(
        forPID targetPID: pid_t,
        in entries: [LayerZeroWindowEntry],
        mainFrame: CGRect
    ) -> Double {
        guard targetPID > 0, mainFrame.width > 0, mainFrame.height > 0 else {
            return 0.0
        }
        let mainRect = StageRect(mainFrame)
        let matchingIndices = entries.indices.filter { idx in
            entries[idx].pid == targetPID && StageRect(entries[idx].frame).intersects(mainRect)
        }
        guard let targetIdx = matchingIndices.first(where: {
            entries[$0].frame.width >= 300 && entries[$0].frame.height >= 200
        }) ?? matchingIndices.first else {
            return 0.0
        }
        let occluders = entries[0..<targetIdx]
            .filter { $0.pid != targetPID }
            .map { StageRect($0.frame) }
        return StageTopologyPlanner.computeVisibleAreaRatio(
            target: StageRect(entries[targetIdx].frame),
            occludersAbove: occluders,
            within: mainRect
        )
    }

    private static func currentBackgroundWindowStrategy() -> BackgroundWindowStrategy {
        if let hookedAutoHide = testHooks?.autoHideEnabled {
            if hookedAutoHide() {
                return .autoHide
            }
            let env = testHooks?.environmentOverride?() ?? [:]
            return backgroundWindowStrategy(
                environment: env,
                virtualStageActive: isVirtualStageCurrentlyActive()
            ) == .virtualStage ? .virtualStage : .keepBehind
        }
        return liveBackgroundWindowStrategy()
    }

    private static func currentAutoHideEnabled() -> Bool {
        currentBackgroundWindowStrategy() == .autoHide
    }

    /// Pure decision helper exposed internally for deterministic unit testing.
    internal static func restorationPlan(
        snapshot: FocusSnapshot,
        currentFrontmostBundleID: String?,
        currentFrontmostPID: pid_t? = nil,
        geminiPID: pid_t? = nil,
        geminiAbovePreviousWindow: Bool = false,
        rehideIfWasHidden: Bool,
        autoHideEnabled: Bool
    ) -> (shouldRestoreFrontmost: Bool, shouldRaisePreviousWindow: Bool, shouldHideGemini: Bool) {
        guard let prevPID = snapshot.previousAppPID else {
            return (false, false, false)
        }
        let geminiStoleFocus = (currentFrontmostBundleID == AXClient.geminiBundleIdentifier)
            || (geminiPID != nil && currentFrontmostPID == geminiPID)

        let stillInPreviousApp: Bool
        if let curPID = currentFrontmostPID {
            stillInPreviousApp = (curPID == prevPID)
        } else if let prevBundle = snapshot.previousBundleIdentifier {
            stillInPreviousApp = (currentFrontmostBundleID == prevBundle)
        } else {
            stillInPreviousApp = false
        }

        let shouldHide = rehideIfWasHidden && autoHideEnabled
        return (
            shouldRestoreFrontmost: geminiStoleFocus,
            shouldRaisePreviousWindow: geminiStoleFocus || (stillInPreviousApp && geminiAbovePreviousWindow),
            shouldHideGemini: shouldHide
        )
    }

    /// Immediately hands focus and window order back to `snapshot.previousAppPID` if `Gemini.app`
    /// stole focus or floated above the user's window on the same display, and hides `Gemini.app` only
    /// when explicit auto-hide is enabled (suppressing mid-batch hiding until outermost batch exit).
    public static func restoreIfStolen(
        _ snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool = false
    ) {
        let effectiveRehide = rehideIfWasHidden && !isBatchScopeActive
        performRestorePass(
            snapshot: snapshot,
            geminiApp: geminiApp,
            rehideIfWasHidden: effectiveRehide,
            isVerificationBounceCheck: false
        )
    }

    /// Restores focus/Z-order (+ hides `Gemini.app` if explicit auto-hide is enabled) immediately,
    /// then re-checks the live window stack after ~80ms (`verifyDelayNanoseconds`).
    public static func restoreIfStolenAsync(
        _ snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool = true,
        verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds
    ) async {
        if isBatchScopeActive {
            performRestorePass(
                snapshot: snapshot,
                geminiApp: geminiApp,
                rehideIfWasHidden: false,
                isVerificationBounceCheck: false
            )
            return
        }
        await executeRestoreWithBounceCheck(
            snapshot,
            geminiApp: geminiApp,
            rehideIfWasHidden: rehideIfWasHidden,
            verifyDelayNanoseconds: verifyDelayNanoseconds
        )
    }

    private static func executeRestoreWithBounceCheck(
        _ snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool,
        verifyDelayNanoseconds: UInt64
    ) async {
        performRestorePass(
            snapshot: snapshot,
            geminiApp: geminiApp,
            rehideIfWasHidden: rehideIfWasHidden,
            isVerificationBounceCheck: false
        )

        guard snapshot.previousAppPID != nil, verifyDelayNanoseconds > 0 else {
            return
        }

        if Task.isCancelled {
            scheduleDelayedBounceCheck(
                snapshot: snapshot,
                geminiApp: geminiApp,
                rehideIfWasHidden: rehideIfWasHidden,
                verifyDelayNanoseconds: verifyDelayNanoseconds
            )
            return
        }

        try? await Task.sleep(nanoseconds: verifyDelayNanoseconds)
        let refreshedGemini = geminiApp ?? liveRunningGeminiAppIfUnhooked()
        performRestorePass(
            snapshot: snapshot,
            geminiApp: refreshedGemini,
            rehideIfWasHidden: rehideIfWasHidden,
            isVerificationBounceCheck: true
        )
    }

    private static func scheduleDelayedBounceCheck(
        snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool,
        verifyDelayNanoseconds: UInt64
    ) {
        let capturedHooks = testHooks
        let delayInterval = DispatchTimeInterval.nanoseconds(
            Int(min(verifyDelayNanoseconds, UInt64(Int.max)))
        )
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delayInterval) {
            Self.$testHooks.withValue(capturedHooks) {
                let refreshedGemini = geminiApp ?? liveRunningGeminiAppIfUnhooked()
                performRestorePass(
                    snapshot: snapshot,
                    geminiApp: refreshedGemini,
                    rehideIfWasHidden: rehideIfWasHidden,
                    isVerificationBounceCheck: true
                )
            }
        }
    }

    private static func performRestorePass(
        snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool,
        isVerificationBounceCheck: Bool
    ) {
        if snapshot.capturedAtMs > 0,
           let summonMs = currentLatestHumanSummonMs(),
           summonMs >= snapshot.capturedAtMs {
            return
        }
        let activeStrategy = currentBackgroundWindowStrategy()
        let (currentFront, layerZeroPIDs, layerZeroEntries) = currentFrontmostAndLayerZeroState()
        let effectiveGeminiPID = geminiApp?.processIdentifier ?? testHooks?.geminiPIDOverride?()
        let geminiAbovePrevious: Bool
        if let prevPID = snapshot.previousAppPID, let gemPID = effectiveGeminiPID {
            if let entries = layerZeroEntries {
                geminiAbovePrevious = isGeminiOverlappingAbovePreviousWindow(
                    entries: entries,
                    previousPID: prevPID,
                    geminiPID: gemPID
                )
            } else if activeStrategy == .virtualStage {
                // In active virtualStage mode, flat PID order without display frames must not trigger cross-screen raises.
                geminiAbovePrevious = false
            } else {
                geminiAbovePrevious = isGeminiAbovePreviousWindow(
                    layerZeroPIDs: layerZeroPIDs,
                    previousPID: prevPID,
                    geminiPID: gemPID
                )
            }
        } else {
            geminiAbovePrevious = false
        }

        let plan = restorationPlan(
            snapshot: snapshot,
            currentFrontmostBundleID: currentFront?.bundleIdentifier,
            currentFrontmostPID: currentFront?.pid,
            geminiPID: effectiveGeminiPID,
            geminiAbovePreviousWindow: geminiAbovePrevious,
            rehideIfWasHidden: rehideIfWasHidden,
            autoHideEnabled: activeStrategy == .autoHide
        )

        let geminiCurrentlyHidden = isAppHidden(geminiApp)
        let needsHideAction = plan.shouldHideGemini && (!geminiCurrentlyHidden || plan.shouldRestoreFrontmost)

        if isVerificationBounceCheck
            && !plan.shouldRestoreFrontmost
            && !plan.shouldRaisePreviousWindow
            && !needsHideAction {
            return
        }

        if needsHideAction {
            if let hooks = testHooks {
                hooks.hideGemini(geminiApp)
            } else if let geminiApp, !geminiApp.isTerminated {
                let gemEl = AXUIElementCreateApplication(geminiApp.processIdentifier)
                AXUIElementSetMessagingTimeout(gemEl, 0.5)
                _ = AXUIElementSetAttributeValue(gemEl, kAXHiddenAttribute as CFString, kCFBooleanTrue)
                _ = geminiApp.hide()
            }
        }

        guard let prevPID = snapshot.previousAppPID else {
            return
        }

        guard plan.shouldRestoreFrontmost || plan.shouldRaisePreviousWindow else {
            return
        }

        if let hooks = testHooks {
            hooks.restorePreviousApp(
                prevPID,
                snapshot.previousWindow,
                plan.shouldRestoreFrontmost,
                plan.shouldRaisePreviousWindow
            )
            return
        }

        guard let prevApp = NSRunningApplication(processIdentifier: prevPID),
              !prevApp.isTerminated else {
            return
        }

        let prevEl = AXUIElementCreateApplication(prevPID)
        AXUIElementSetMessagingTimeout(prevEl, 0.5)

        if plan.shouldRestoreFrontmost {
            _ = AXUIElementSetAttributeValue(prevEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            _ = prevApp.activate()
        }

        if plan.shouldRaisePreviousWindow {
            var raisedWindow = false
            if let prevWin = snapshot.previousWindow {
                AXUIElementSetMessagingTimeout(prevWin.element, 0.5)
                raisedWindow = (AXUIElementPerformAction(prevWin.element, kAXRaiseAction as CFString) == .success)
            }
            if !raisedWindow, let fallbackWin = copyFocusedOrMainWindow(for: prevPID) {
                AXUIElementSetMessagingTimeout(fallbackWin.element, 0.5)
                raisedWindow = (AXUIElementPerformAction(fallbackWin.element, kAXRaiseAction as CFString) == .success)
            }
            if !raisedWindow && !plan.shouldRestoreFrontmost {
                let recheckFront = currentFrontmostIdentity()
                let safeToActivatePrev = recheckFront == nil
                    || recheckFront?.pid == prevPID
                    || recheckFront?.bundleIdentifier == AXClient.geminiBundleIdentifier
                    || (effectiveGeminiPID != nil && recheckFront?.pid == effectiveGeminiPID)
                if safeToActivatePrev {
                    _ = AXUIElementSetAttributeValue(prevEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    _ = prevApp.activate()
                }
            }
        }
    }
}
