@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import os

public struct FocusSnapshot: Sendable, Equatable {
    public let previousAppPID: pid_t?, previousBundleIdentifier: String?, previousWindow: AXElementHandle?
    public let geminiWasHidden: Bool, capturedAtMs: Int64

    public init(
        previousAppPID: pid_t?, previousBundleIdentifier: String?, previousWindow: AXElementHandle?,
        geminiWasHidden: Bool, capturedAtMs: Int64 = StageAutomationState.currentEpochMs()
    ) {
        self.previousAppPID = previousAppPID
        self.previousBundleIdentifier = previousBundleIdentifier
        self.previousWindow = previousWindow
        self.geminiWasHidden = geminiWasHidden
        self.capturedAtMs = capturedAtMs
    }
}

/// Lean pure-fallback keep-behind Accessibility focus restorer for `gdd daemon`.
public enum FocusGuard {
    public static let defaultVerifyDelayNanoseconds: UInt64 = 80_000_000

    internal struct AppIdentity: Sendable, Equatable {
        let pid: pid_t, bundleIdentifier: String?
    }

    internal struct RuntimeHooks: Sendable {
        var frontmostApp: @Sendable () -> AppIdentity?
        var captureFocusedWindow: @Sendable (pid_t) -> AXElementHandle?
        var isGeminiHidden: @Sendable (NSRunningApplication?) -> Bool
        var hideGemini: @Sendable (NSRunningApplication?) -> Void
        var restorePreviousApp: @Sendable (pid_t, AXElementHandle?, Bool, Bool) -> Void
        var geminiPIDOverride: (@Sendable () -> pid_t?)? = nil
        var latestHumanSummonMs: (@Sendable () -> Int64?)? = nil
    }

    @TaskLocal internal static var testHooks: RuntimeHooks?
    private struct BatchState { var depth = 0, rootSnapshot: FocusSnapshot? }
    private static let batchLock = OSAllocatedUnfairLock<BatchState>(initialState: BatchState())

    private static let virtualStageActiveLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    public static var isBatchScopeActive: Bool { batchLock.withLock { $0.depth > 0 } }

    public static func isVirtualStageCurrentlyActive() -> Bool { virtualStageActiveLock.withLock { $0 } }

    internal static func updateVirtualStageActiveCache(_ active: Bool) {
        virtualStageActiveLock.withLock { $0 = active }
    }

    private static func asAXElement(_ ref: CFTypeRef) -> AXUIElement { ref as! AXUIElement }

    internal static func extractWindowFrame(from rawBounds: Any?) -> CGRect? {
        guard let rawBounds else { return nil }
        if let dict = rawBounds as? [String: Any], let w = (dict["Width"] as? NSNumber)?.doubleValue,
            let h = (dict["Height"] as? NSNumber)?.doubleValue
        {
            return CGRect(
                x: (dict["X"] as? NSNumber)?.doubleValue ?? 0.0, y: (dict["Y"] as? NSNumber)?.doubleValue ?? 0.0,
                width: w, height: h)
        }
        let cfRef = rawBounds as AnyObject
        return CFGetTypeID(cfRef) == CFDictionaryGetTypeID()
            ? CGRect(dictionaryRepresentation: cfRef as! CFDictionary) : nil
    }

    public static func isAppHidden(_ app: NSRunningApplication?) -> Bool {
        if let hooks = testHooks { return hooks.isGeminiHidden(app) }
        guard let app, !app.isTerminated else { return false }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.3)
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXHiddenAttribute as CFString, &raw) == .success, let raw,
            CFGetTypeID(raw) == CFBooleanGetTypeID()
        {
            return CFBooleanGetValue((raw as! CFBoolean))
        }
        return app.isHidden
    }

    public static func liveFrontmostApp() -> NSRunningApplication? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.4)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &focusedRef) == .success,
            let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID()
        {
            var axPID: pid_t = 0
            if AXUIElementGetPid(asAXElement(focusedRef), &axPID) == .success, axPID > 0,
                let app = NSRunningApplication(processIdentifier: axPID), !app.isTerminated
            {
                return app
            }
        }
        return NSWorkspace.shared.frontmostApplication
    }

    private static func currentFrontmostIdentity() -> AppIdentity? {
        testHooks != nil
            ? testHooks?.frontmostApp()
            : liveFrontmostApp().map { AppIdentity(pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier) }
    }

    private static func copyFocusedOrMainWindow(for pid: pid_t) -> AXElementHandle? {
        guard pid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var win: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, attr as CFString, &win) == .success, let win,
                CFGetTypeID(win) == AXUIElementGetTypeID()
            {
                return AXElementHandle(asAXElement(win))
            }
        }
        return nil
    }

    private static func captureFreshSnapshot(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        let front = currentFrontmostIdentity()
        let geminiPID = geminiApp?.processIdentifier ?? testHooks?.geminiPIDOverride?()
        let isFrontGemini =
            (front?.bundleIdentifier == AXClient.geminiBundleIdentifier)
            || (geminiPID != nil && front?.pid == geminiPID)
        let prevPID = isFrontGemini ? nil : front?.pid
        let prevWindow = prevPID.flatMap { pid in
            testHooks != nil ? testHooks?.captureFocusedWindow(pid) : copyFocusedOrMainWindow(for: pid)
        }
        return FocusSnapshot(
            previousAppPID: prevPID, previousBundleIdentifier: isFrontGemini ? nil : front?.bundleIdentifier,
            previousWindow: prevWindow, geminiWasHidden: isAppHidden(geminiApp))
    }

    private static func liveRunningGeminiApp() -> NSRunningApplication? {
        testHooks == nil
            ? NSRunningApplication.runningApplications(withBundleIdentifier: AXClient.geminiBundleIdentifier).first(
                where: { !$0.isTerminated }) : nil
    }

    public static func capture(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        batchLock.withLock({ $0.depth > 0 ? $0.rootSnapshot : nil }) ?? captureFreshSnapshot(geminiApp: geminiApp)
    }

    public static func withBatchScope<T>(
        geminiApp: NSRunningApplication? = nil, verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        let candidate = isBatchScopeActive ? nil : captureFreshSnapshot(geminiApp: geminiApp ?? liveRunningGeminiApp())
        batchLock.withLock { state in
            if state.depth == 0 {
                state.rootSnapshot = candidate ?? captureFreshSnapshot(geminiApp: geminiApp ?? liveRunningGeminiApp())
            }
            state.depth += 1
        }
        do {
            let value = try await operation()
            await exitBatchScope(geminiApp: geminiApp, verifyDelayNanoseconds: verifyDelayNanoseconds)
            return value
        } catch {
            await exitBatchScope(geminiApp: geminiApp, verifyDelayNanoseconds: verifyDelayNanoseconds)
            throw error
        }
    }

    private static func exitBatchScope(geminiApp: NSRunningApplication?, verifyDelayNanoseconds: UInt64) async {
        let finalSnapshot = batchLock.withLock { state -> FocusSnapshot? in
            state.depth = max(0, state.depth - 1)
            guard state.depth == 0 else { return nil }
            defer { state.rootSnapshot = nil }
            return state.rootSnapshot
        }
        if let finalSnapshot {
            await restoreIfStolenAsync(
                finalSnapshot, geminiApp: geminiApp ?? liveRunningGeminiApp(), rehideIfWasHidden: true,
                verifyDelayNanoseconds: verifyDelayNanoseconds)
        }
    }

    internal static func restorationPlan(
        snapshot: FocusSnapshot, currentFrontmostBundleID: String?, currentFrontmostPID: pid_t? = nil,
        geminiPID: pid_t? = nil, rehideIfWasHidden: Bool
    ) -> (shouldRestoreFrontmost: Bool, shouldRaisePreviousWindow: Bool, shouldHideGemini: Bool) {
        guard snapshot.previousAppPID != nil else { return (false, false, false) }
        let stoleFocus =
            (currentFrontmostBundleID == AXClient.geminiBundleIdentifier)
            || (geminiPID != nil && currentFrontmostPID == geminiPID)
        return (stoleFocus, stoleFocus, rehideIfWasHidden && snapshot.geminiWasHidden)
    }

    public static func restoreIfStolen(
        _ snapshot: FocusSnapshot, geminiApp: NSRunningApplication?, rehideIfWasHidden: Bool = false
    ) {
        performRestorePass(
            snapshot: snapshot, geminiApp: geminiApp, rehideIfWasHidden: rehideIfWasHidden && !isBatchScopeActive,
            isBounceCheck: false)
    }

    public static func restoreIfStolenAsync(
        _ snapshot: FocusSnapshot, geminiApp: NSRunningApplication?, rehideIfWasHidden: Bool = true,
        verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds
    ) async {
        performRestorePass(
            snapshot: snapshot, geminiApp: geminiApp, rehideIfWasHidden: rehideIfWasHidden && !isBatchScopeActive,
            isBounceCheck: false)
        guard !isBatchScopeActive, snapshot.previousAppPID != nil, verifyDelayNanoseconds > 0 else { return }
        try? await Task.sleep(nanoseconds: verifyDelayNanoseconds)
        performRestorePass(
            snapshot: snapshot, geminiApp: geminiApp ?? liveRunningGeminiApp(),
            rehideIfWasHidden: rehideIfWasHidden && !isBatchScopeActive, isBounceCheck: true)
    }

    private static func performRestorePass(
        snapshot: FocusSnapshot, geminiApp: NSRunningApplication?, rehideIfWasHidden: Bool, isBounceCheck: Bool
    ) {
        let summonMs =
            testHooks != nil ? testHooks?.latestHumanSummonMs?() : StageAutomationState.shared.latestHumanSummonMs()
        if snapshot.capturedAtMs > 0, let summonMs, summonMs >= snapshot.capturedAtMs { return }
        let front = currentFrontmostIdentity()
        let geminiPID = geminiApp?.processIdentifier ?? testHooks?.geminiPIDOverride?()
        let plan = restorationPlan(
            snapshot: snapshot, currentFrontmostBundleID: front?.bundleIdentifier, currentFrontmostPID: front?.pid,
            geminiPID: geminiPID, rehideIfWasHidden: rehideIfWasHidden)
        let needsHide = plan.shouldHideGemini && (!isAppHidden(geminiApp) || plan.shouldRestoreFrontmost)
        if isBounceCheck && !plan.shouldRestoreFrontmost && !needsHide { return }
        if needsHide {
            if let hooks = testHooks {
                hooks.hideGemini(geminiApp)
            } else if let geminiApp, !geminiApp.isTerminated {
                let gemEl = AXUIElementCreateApplication(geminiApp.processIdentifier)
                AXUIElementSetMessagingTimeout(gemEl, 0.5)
                _ = AXUIElementSetAttributeValue(gemEl, kAXHiddenAttribute as CFString, kCFBooleanTrue)
                _ = geminiApp.hide()
            }
        }
        guard let prevPID = snapshot.previousAppPID, plan.shouldRestoreFrontmost else { return }
        if let hooks = testHooks {
            return hooks.restorePreviousApp(prevPID, snapshot.previousWindow, true, plan.shouldRaisePreviousWindow)
        }
        guard let prevApp = NSRunningApplication(processIdentifier: prevPID), !prevApp.isTerminated else { return }
        let prevEl = AXUIElementCreateApplication(prevPID)
        AXUIElementSetMessagingTimeout(prevEl, 0.5)
        _ = AXUIElementSetAttributeValue(prevEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = prevApp.activate()
        if let targetWin = snapshot.previousWindow ?? copyFocusedOrMainWindow(for: prevPID) {
            AXUIElementSetMessagingTimeout(targetWin.element, 0.5)
            _ = AXUIElementPerformAction(targetWin.element, kAXRaiseAction as CFString)
        }
    }
}
