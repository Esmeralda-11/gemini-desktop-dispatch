@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import os

/// Captures the user's active application and focused window prior to a `Gemini.app` AX interaction
/// so focus and window z-order can be restored immediately if AppKit (`NSMenu` / `NSPopover` / `unhide`)
/// pulls `Gemini.app` to the foreground.
public struct FocusSnapshot: Sendable, Equatable {
    public let previousAppPID: pid_t?
    public let previousBundleIdentifier: String?
    public let previousWindow: AXElementHandle?
    public let geminiWasHidden: Bool

    public init(
        previousAppPID: pid_t?,
        previousBundleIdentifier: String?,
        previousWindow: AXElementHandle?,
        geminiWasHidden: Bool
    ) {
        self.previousAppPID = previousAppPID
        self.previousBundleIdentifier = previousBundleIdentifier
        self.previousWindow = previousWindow
        self.geminiWasHidden = geminiWasHidden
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
    /// Default on macOS 27+: keep `Gemini.app` resident behind the user's active window without
    /// calling `hide()`, eliminating `hide() -> unhide() -> hide()` window-jump cycles.
    case keepBehind = "keep_behind"
    /// Legacy opt-in (`GDD_BACKGROUND_HIDE=1` / `GDD_AUTO_HIDE=1`): hide `Gemini.app` after dispatch.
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

    /// Lightweight representation of a live running application for deterministic testing and live routing.
    internal struct AppIdentity: Sendable, Equatable {
        let pid: pid_t
        let bundleIdentifier: String?
    }

    /// Injectable backend so unit tests can simulate live window stacks, delayed menu bounces,
    /// third-app switches, and batch ignitions deterministically without touching the user's desktop.
    internal struct RuntimeHooks: Sendable {
        var frontmostApp: @Sendable () -> AppIdentity?
        var captureFocusedWindow: @Sendable (pid_t) -> AXElementHandle?
        var isGeminiHidden: @Sendable (NSRunningApplication?) -> Bool
        var hideGemini: @Sendable (NSRunningApplication?) -> Void
        var restorePreviousApp: @Sendable (pid_t, AXElementHandle?, Bool, Bool) -> Void
        var autoHideEnabled: (@Sendable () -> Bool)? = nil
        var layerZeroWindowPIDs: (@Sendable () -> [pid_t])? = nil
        var geminiPIDOverride: (@Sendable () -> pid_t?)? = nil
    }

    @TaskLocal internal static var testHooks: RuntimeHooks?

    private struct BatchState {
        var activeTokens: [UUID] = []
        var rootSnapshot: FocusSnapshot? = nil
    }

    private static let batchLock = OSAllocatedUnfairLock<BatchState>(initialState: BatchState())

    /// Resolves the active background window strategy from environment variables.
    /// Defaults to `.keepBehind` (`autoHide == false`) so `Gemini.app` stays quietly occluded behind
    /// the user's windows without triggering `hide() -> unhide() -> hide()` bounce cycles.
    /// Set `GDD_BACKGROUND_HIDE=1/true/yes` or `GDD_AUTO_HIDE=1/true/yes` to explicitly opt into `.autoHide`.
    public static func backgroundWindowStrategy(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> BackgroundWindowStrategy {
        for key in ["GDD_BACKGROUND_HIDE", "GDD_AUTO_HIDE"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !raw.isEmpty {
                if raw == "1" || raw == "true" || raw == "yes" {
                    return .autoHide
                }
                if raw == "0" || raw == "false" || raw == "no" {
                    return .keepBehind
                }
            }
        }
        return .keepBehind
    }

    /// Auto-hide is disabled by default (`false`, i.e. `keepBehind` mode) so background dispatches
    /// keep `Gemini.app` resident behind user windows without `hide() -> unhide() -> hide()` flashes.
    /// Set `GDD_BACKGROUND_HIDE=1` / `true` / `yes` (or `GDD_AUTO_HIDE`) to explicitly enable auto-hide.
    public static func isAutoHideEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        backgroundWindowStrategy(environment: environment) == .autoHide
    }

    /// Returns `true` while inside an active `beginBatchScope` / `withBatchScope` context.
    public static var isBatchScopeActive: Bool {
        batchLock.withLock { !$0.activeTokens.isEmpty }
    }

    // MARK: - Live WindowServer & AX Frontmost Detection

    /// Extracts front-to-back `kCGWindowOwnerPID` values for visible normal-layer (`kCGWindowLayer == 0`)
    /// windows (`alpha > 0.01`, `width > 10`, `height > 10`).
    internal static func extractLayerZeroWindowPIDs(from windowInfoList: [[String: Any]]) -> [pid_t] {
        var pids: [pid_t] = []
        pids.reserveCapacity(min(windowInfoList.count, 16))

        for entry in windowInfoList {
            guard let layerNum = entry[kCGWindowLayer as String] as? NSNumber,
                  layerNum.intValue == 0 else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else {
                continue
            }
            guard let bounds = extractWindowSize(from: entry[kCGWindowBounds as String]),
                  bounds.width > 10,
                  bounds.height > 10 else {
                continue
            }
            guard let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }
            let pid = pid_t(pidNum.int32Value)
            guard pid > 0 else {
                continue
            }
            if pids.last != pid {
                pids.append(pid)
            }
        }
        return pids
    }

    private static func extractWindowSize(from rawBounds: Any?) -> CGSize? {
        guard let rawBounds else { return nil }
        if let dict = rawBounds as? [String: Any],
           let w = (dict["Width"] as? NSNumber)?.doubleValue,
           let h = (dict["Height"] as? NSNumber)?.doubleValue {
            return CGSize(width: w, height: h)
        }
        let cfRef = rawBounds as AnyObject
        if CFGetTypeID(cfRef) == CFDictionaryGetTypeID(),
           let rect = CGRect(dictionaryRepresentation: cfRef as! CFDictionary) {
            return rect.size
        }
        return nil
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
    ///
    /// Priority:
    /// 1. `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)`
    ///    topmost `kCGWindowLayer == 0` non-transparent window (`width > 10`, `height > 10`).
    /// 2. Cross-checked with `AXUIElementCreateSystemWide()` `kAXFocusedApplicationAttribute`
    ///    (catches modal `NSMenu` / `NSPopover` focus at non-zero window layers and windowless active apps).
    /// 3. Falls back to `NSWorkspace.shared.frontmostApplication` only when both live queries are unavailable.
    public static func liveFrontmostApp() -> NSRunningApplication? {
        liveFrontmostWithLayerZeroPIDs().app
    }

    private static func liveFrontmostWithLayerZeroPIDs() -> (app: NSRunningApplication?, layerZeroPIDs: [pid_t]) {
        let windowInfoList = (CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]]) ?? []

        let layerZeroPIDs = extractLayerZeroWindowPIDs(from: windowInfoList)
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
                    return (axApp, layerZeroPIDs)
                }
                // User focused an app with zero on-screen layer-0 windows (e.g. Finder on Desktop).
                if axApp.activationPolicy == .regular
                    && !layerZeroPIDs.contains(axApp.processIdentifier)
                    && isApplicationAXFrontmost(axApp.processIdentifier)
                    && !isApplicationAXFrontmost(cgApp.processIdentifier) {
                    return (axApp, layerZeroPIDs)
                }
            }
            return (cgApp, layerZeroPIDs)
        }

        if let axApp {
            return (axApp, layerZeroPIDs)
        }

        return (NSWorkspace.shared.frontmostApplication, layerZeroPIDs)
    }

    private static func currentFrontmostAndLayerZeroPIDs() -> (frontmost: AppIdentity?, layerZeroPIDs: [pid_t]) {
        if let hooks = testHooks {
            return (hooks.frontmostApp(), hooks.layerZeroWindowPIDs?() ?? [])
        }
        let live = liveFrontmostWithLayerZeroPIDs()
        let identity = live.app.map { AppIdentity(pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier) }
        return (identity, live.layerZeroPIDs)
    }

    private static func currentFrontmostIdentity() -> AppIdentity? {
        if let hooks = testHooks {
            return hooks.frontmostApp()
        }
        guard let app = liveFrontmostApp() else { return nil }
        return AppIdentity(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
    }

    // MARK: - Capture & Batch Scope

    private static func captureFreshSnapshot(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        let front = currentFrontmostIdentity()
        let geminiPID = geminiApp?.processIdentifier
        let isFrontGemini = (front?.bundleIdentifier == AXClient.geminiBundleIdentifier)
            || (geminiPID != nil && front?.pid == geminiPID)
        let prevPID: pid_t? = isFrontGemini ? nil : front?.pid
        let prevBundle: String? = isFrontGemini ? nil : front?.bundleIdentifier

        var prevWinHandle: AXElementHandle? = nil
        if let pid = prevPID {
            if let hooks = testHooks {
                prevWinHandle = hooks.captureFocusedWindow(pid)
            } else {
                prevWinHandle = copyFocusedOrMainWindow(for: pid)
            }
        }

        return FocusSnapshot(
            previousAppPID: prevPID,
            previousBundleIdentifier: prevBundle,
            previousWindow: prevWinHandle,
            geminiWasHidden: isAppHidden(geminiApp)
        )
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

    // MARK: - Focus & Hide Decision Engine

    /// Pure Z-order helper: returns `true` iff a normal-layer (`kCGWindowLayer == 0`) window belonging
    /// to `geminiPID` currently sits above `previousPID` in the front-to-back window list.
    ///
    /// Note (public-API scope): compares the frontmost layer-0 window index per PID (`firstIndex(of:)`),
    /// since mapping an arbitrary `AXUIElement` to a specific `CGWindowID` requires private APIs.
    /// Under the default `keepBehind` strategy, `rehideIfWasHidden` is ignored unless `autoHide` is
    /// explicitly enabled via `GDD_BACKGROUND_HIDE=1` / `GDD_AUTO_HIDE=1`.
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

    private static func currentAutoHideEnabled() -> Bool {
        if let hooked = testHooks?.autoHideEnabled {
            return hooked()
        }
        return isAutoHideEnabled()
    }

    /// Pure decision helper exposed internally for deterministic unit testing.
    ///
    /// Rules:
    /// 1. Spectator guard (`snapshot.previousAppPID == nil`): user was operating `Gemini.app` prior to
    ///    dispatch -> never hide `Gemini.app` and never touch focus `(false, false, false)`.
    /// 2. `Gemini.app` stole focus -> restore frontmost to `previousAppPID` and raise previous window.
    /// 3. User is still in `previousApp` AND `Gemini.app` did not steal focus: raise `previousWindow`
    ///    ONLY when `geminiAbovePreviousWindow == true` (never redundantly call `kAXRaiseAction` when
    ///    `Gemini.app` stayed occluded behind the user's window!).
    /// 4. Auto-hide (`shouldHideGemini`): enabled ONLY when `rehideIfWasHidden && autoHideEnabled`
    ///    (default `keepBehind` mode has `autoHideEnabled == false`, severing the `hide -> unhide -> hide` loop).
    /// 5. Third-app guard (current frontmost is neither `Gemini.app` nor `previousApp`): never pull
    ///    the user back to `previousApp`; only silently hide `Gemini.app` if `shouldHide`.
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
    /// stole focus or floated above the user's window, and hides `Gemini.app` only when explicit
    /// auto-hide is enabled (suppressing mid-batch hiding until the outermost batch scope exits).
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
    /// then re-checks the live window stack after ~80ms (`verifyDelayNanoseconds`). If `Gemini.app`
    /// bounced back to the foreground or above the user's window due to `NSMenu` / `NSPopover`
    /// dismissal animation (and the user did not switch to a third app), immediately restores again.
    ///
    /// When called inside an active batch scope (`withBatchScope` / `beginBatchScope`), restores
    /// focus without hiding or sleeping mid-batch so unified final restoration runs once at batch end.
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
        // Single WindowServer snapshot yields BOTH frontmost identity and layer-0 Z-order (50% less IPC).
        let (currentFront, layerZeroPIDs) = currentFrontmostAndLayerZeroPIDs()
        let effectiveGeminiPID = geminiApp?.processIdentifier ?? testHooks?.geminiPIDOverride?()
        let geminiAbovePrevious: Bool
        if let prevPID = snapshot.previousAppPID, let gemPID = effectiveGeminiPID {
            geminiAbovePrevious = isGeminiAbovePreviousWindow(
                layerZeroPIDs: layerZeroPIDs,
                previousPID: prevPID,
                geminiPID: gemPID
            )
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
            autoHideEnabled: currentAutoHideEnabled()
        )

        let geminiCurrentlyHidden = isAppHidden(geminiApp)
        let needsHideAction = plan.shouldHideGemini && (!geminiCurrentlyHidden || plan.shouldRestoreFrontmost)

        // On the +80ms anti-bounce check, return with zero AX overhead when neither focus restore,
        // Z-order window raise, nor hiding is needed.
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

        // If user switched to a third app (or Gemini stayed quietly behind), both flags are false -> zero AX raise/activate!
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
            // Fallback when neither captured nor queried AX window is available (e.g. custom/Electron windows):
            // re-check live frontmost first so we never pull the user back if they switched to a third app
            // while AX raise timed out.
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
