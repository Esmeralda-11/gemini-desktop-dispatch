@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import os

public struct FocusSnapshot: Sendable, Equatable {
    public let previousAppPID: pid_t?
    public let previousBundleIdentifier: String?
    public let previousWindow: AXElementHandle?
    public let geminiWasHidden: Bool
    public let capturedAtMs: Int64

    public init(
        previousAppPID: pid_t?,
        previousBundleIdentifier: String?,
        previousWindow: AXElementHandle?,
        geminiWasHidden: Bool,
        capturedAtMs: Int64 = StageAutomationState.currentEpochMs()
    ) {
        self.previousAppPID = previousAppPID
        self.previousBundleIdentifier = previousBundleIdentifier
        self.previousWindow = previousWindow
        self.geminiWasHidden = geminiWasHidden
        self.capturedAtMs = capturedAtMs
    }
}

/// Zero-bounce, task-isolated keep-behind Accessibility focus restorer for `gdd daemon`.
/// - Eliminates global static `batchLock` cross-talk via `@TaskLocal` scoped `FocusBatchLease`.
/// - Eliminates delayed 80ms `isBounceCheck` timer so switching to a new app is never yanked backward.
/// - Restores `previousAppPID` ONLY when current frontmost app is still `Gemini.app` and no human summon occurred.
public enum FocusGuard {
    public static let defaultVerifyDelayNanoseconds: UInt64 = 80_000_000

    internal struct AppIdentity: Sendable, Equatable {
        let pid: pid_t
        let bundleIdentifier: String?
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

    private final class FocusBatchLease: Sendable {
        private struct LeaseState: Sendable {
            var depth: Int
            let rootSnapshot: FocusSnapshot
        }

        private let lock: OSAllocatedUnfairLock<LeaseState>

        init(rootSnapshot: FocusSnapshot) {
            self.lock = OSAllocatedUnfairLock(
                initialState: LeaseState(depth: 1, rootSnapshot: rootSnapshot)
            )
        }

        var isActive: Bool {
            lock.withLock { $0.depth > 0 }
        }

        var rootSnapshot: FocusSnapshot {
            lock.withLock { $0.rootSnapshot }
        }

        func enterNested() {
            lock.withLock { $0.depth += 1 }
        }

        func exitScope() -> FocusSnapshot? {
            lock.withLock { s in
                s.depth = max(0, s.depth - 1)
                return s.depth == 0 ? s.rootSnapshot : nil
            }
        }
    }

    @TaskLocal internal static var testHooks: RuntimeHooks?
    @TaskLocal private static var activeBatchLease: FocusBatchLease?

    public static var isBatchScopeActive: Bool {
        activeBatchLease?.isActive ?? false
    }

    private static func asAXElement(_ ref: CFTypeRef) -> AXUIElement {
        ref as! AXUIElement
    }

    internal static func extractWindowFrame(from rawBounds: Any?) -> CGRect? {
        guard let rawBounds else { return nil }
        if let dict = rawBounds as? [String: Any],
            let w = (dict["Width"] as? NSNumber)?.doubleValue,
            let h = (dict["Height"] as? NSNumber)?.doubleValue
        {
            return CGRect(
                x: (dict["X"] as? NSNumber)?.doubleValue ?? 0.0,
                y: (dict["Y"] as? NSNumber)?.doubleValue ?? 0.0,
                width: w,
                height: h)
        }
        let cfRef = rawBounds as AnyObject
        return CFGetTypeID(cfRef) == CFDictionaryGetTypeID()
            ? CGRect(dictionaryRepresentation: cfRef as! CFDictionary)
            : nil
    }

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
        if AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &focusedRef)
            == .success,
            let focusedRef,
            CFGetTypeID(focusedRef) == AXUIElementGetTypeID()
        {
            var axPID: pid_t = 0
            if AXUIElementGetPid(asAXElement(focusedRef), &axPID) == .success,
                axPID > 0,
                let app = NSRunningApplication(processIdentifier: axPID),
                !app.isTerminated
            {
                return app
            }
        }
        return NSWorkspace.shared.frontmostApplication
    }

    private static func currentFrontmostIdentity() -> AppIdentity? {
        if let hooks = testHooks {
            return hooks.frontmostApp()
        }
        return liveFrontmostApp().map {
            AppIdentity(pid: $0.processIdentifier, bundleIdentifier: $0.bundleIdentifier)
        }
    }

    private static func copyFocusedOrMainWindow(for pid: pid_t) -> AXElementHandle? {
        guard pid > 0 else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var win: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, attr as CFString, &win) == .success,
                let win,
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
            if let hooks = testHooks {
                return hooks.captureFocusedWindow(pid)
            }
            return copyFocusedOrMainWindow(for: pid)
        }
        return FocusSnapshot(
            previousAppPID: prevPID,
            previousBundleIdentifier: isFrontGemini ? nil : front?.bundleIdentifier,
            previousWindow: prevWindow,
            geminiWasHidden: isAppHidden(geminiApp))
    }

    private static func liveRunningGeminiApp() -> NSRunningApplication? {
        guard testHooks == nil else { return nil }
        return
            NSRunningApplication
            .runningApplications(withBundleIdentifier: AXClient.geminiBundleIdentifier)
            .first { !$0.isTerminated }
    }

    public static func capture(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        if let lease = activeBatchLease, lease.isActive {
            return lease.rootSnapshot
        }
        return captureFreshSnapshot(geminiApp: geminiApp)
    }

    public static func withBatchScope<T>(
        geminiApp: NSRunningApplication? = nil,
        verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        _ = verifyDelayNanoseconds
        if let existingLease = activeBatchLease, existingLease.isActive {
            existingLease.enterNested()
            defer { _ = existingLease.exitScope() }
            return try await operation()
        }

        let rootSnap = captureFreshSnapshot(geminiApp: geminiApp ?? liveRunningGeminiApp())
        let lease = FocusBatchLease(rootSnapshot: rootSnap)
        do {
            let value = try await $activeBatchLease.withValue(lease) {
                try await operation()
            }
            if let finalSnap = lease.exitScope() {
                performImmediateRestore(
                    snapshot: finalSnap,
                    geminiApp: geminiApp ?? liveRunningGeminiApp(),
                    rehideIfWasHidden: true)
            }
            return value
        } catch {
            if let finalSnap = lease.exitScope() {
                performImmediateRestore(
                    snapshot: finalSnap,
                    geminiApp: geminiApp ?? liveRunningGeminiApp(),
                    rehideIfWasHidden: true)
            }
            throw error
        }
    }

    internal static func restorationPlan(
        snapshot: FocusSnapshot,
        currentFrontmostBundleID: String?,
        currentFrontmostPID: pid_t? = nil,
        geminiPID: pid_t? = nil,
        rehideIfWasHidden: Bool
    ) -> (shouldRestoreFrontmost: Bool, shouldRaisePreviousWindow: Bool, shouldHideGemini: Bool) {
        guard snapshot.previousAppPID != nil else { return (false, false, false) }
        let stoleFocus =
            (currentFrontmostBundleID == AXClient.geminiBundleIdentifier)
            || (geminiPID != nil && currentFrontmostPID == geminiPID)
        return (stoleFocus, stoleFocus, rehideIfWasHidden && snapshot.geminiWasHidden)
    }

    public static func restoreIfStolen(
        _ snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool = false
    ) {
        performImmediateRestore(
            snapshot: snapshot,
            geminiApp: geminiApp,
            rehideIfWasHidden: rehideIfWasHidden && !isBatchScopeActive,
            verifyHiddenUnhideAtZeroMs: false)
    }

    public static func restoreIfStolenAsync(
        _ snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool = true,
        verifyDelayNanoseconds: UInt64 = defaultVerifyDelayNanoseconds
    ) async {
        let effectiveRehide = rehideIfWasHidden && !isBatchScopeActive
        performImmediateRestore(
            snapshot: snapshot,
            geminiApp: geminiApp,
            rehideIfWasHidden: effectiveRehide,
            verifyHiddenUnhideAtZeroMs: effectiveRehide
                && snapshot.geminiWasHidden
                && verifyDelayNanoseconds > 0)
    }

    private static func performImmediateRestore(
        snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool,
        verifyHiddenUnhideAtZeroMs: Bool = false
    ) {
        let maxPasses = verifyHiddenUnhideAtZeroMs ? 2 : 1
        for pass in 0..<maxPasses {
            let summonMs =
                if let hooks = testHooks {
                    hooks.latestHumanSummonMs?()
                } else {
                    StageAutomationState.shared.latestHumanSummonMs()
                }
            if snapshot.capturedAtMs > 0, let summonMs, summonMs >= snapshot.capturedAtMs {
                return
            }
            let front = currentFrontmostIdentity()
            let geminiPID = geminiApp?.processIdentifier ?? testHooks?.geminiPIDOverride?()
            let plan = restorationPlan(
                snapshot: snapshot,
                currentFrontmostBundleID: front?.bundleIdentifier,
                currentFrontmostPID: front?.pid,
                geminiPID: geminiPID,
                rehideIfWasHidden: rehideIfWasHidden)

            if pass > 0 && (!plan.shouldRestoreFrontmost || isAppHidden(geminiApp)) {
                return
            }

            let needsHide =
                plan.shouldHideGemini && (!isAppHidden(geminiApp) || plan.shouldRestoreFrontmost)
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

            // If current frontmost app is already another third-party app (`!plan.shouldRestoreFrontmost`),
            // NEVER activate or pull focus back to `previousAppPID`.
            guard let prevPID = snapshot.previousAppPID, plan.shouldRestoreFrontmost else {
                return
            }

            if let hooks = testHooks {
                hooks.restorePreviousApp(
                    prevPID, snapshot.previousWindow, true, plan.shouldRaisePreviousWindow)
            } else if let prevApp = NSRunningApplication(processIdentifier: prevPID),
                !prevApp.isTerminated
            {
                let prevEl = AXUIElementCreateApplication(prevPID)
                AXUIElementSetMessagingTimeout(prevEl, 0.5)
                _ = AXUIElementSetAttributeValue(prevEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                _ = prevApp.activate()
                if let targetWin = snapshot.previousWindow ?? copyFocusedOrMainWindow(for: prevPID) {
                    AXUIElementSetMessagingTimeout(targetWin.element, 0.5)
                    _ = AXUIElementPerformAction(targetWin.element, kAXRaiseAction as CFString)
                }
            }

            let postFront = currentFrontmostIdentity()
            let stillGemini =
                (postFront?.bundleIdentifier == AXClient.geminiBundleIdentifier)
                || (geminiPID != nil && postFront?.pid == geminiPID)
            if !stillGemini || isAppHidden(geminiApp) {
                return
            }
        }
    }
}
