@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import Foundation

/// Captures the user's active application and focused window prior to a `Gemini.app` AX interaction
/// so focus and window z-order can be restored immediately if AppKit (`NSMenu` / `NSPopover` / `unhide`)
/// pulls `Gemini.app` to the foreground.
public struct FocusSnapshot: Sendable {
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

/// WindowServer-level Accessibility focus preservation guard for background `Gemini.app` automation.
///
/// macOS AppKit / HIToolbox automatically activates the target app when certain native surfaces
/// (`ConnectedFolderNSMenu` / `NSPopover` / `unhide`) are presented. `FocusGuard` uses Accessibility
/// (`kAXFrontmostAttribute` + `kAXRaiseAction`) and optional re-hiding (`kAXHiddenAttribute`) to return
/// focus to the user's app immediately without ever hijacking focus if the user switched to a third app.
public enum FocusGuard {
    /// Set `GDD_BACKGROUND_HIDE=1` (or `GDD_AUTO_HIDE=1`) to automatically hide `Gemini.app` after
    /// background dispatch completes whenever the user was working in a different application.
    public static func isAutoHideEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        for key in ["GDD_BACKGROUND_HIDE", "GDD_AUTO_HIDE"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !raw.isEmpty {
                return raw == "1" || raw == "true" || raw == "yes"
            }
        }
        return false
    }

    public static func capture(geminiApp: NSRunningApplication?) -> FocusSnapshot {
        let front = NSWorkspace.shared.frontmostApplication
        let isFrontGemini = front?.bundleIdentifier == AXClient.geminiBundleIdentifier
        let prevPID: pid_t? = isFrontGemini ? nil : front?.processIdentifier
        let prevBundle: String? = isFrontGemini ? nil : front?.bundleIdentifier

        var prevWinHandle: AXElementHandle? = nil
        if let pid = prevPID {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.5)
            var focusedWin: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedWin) == .success,
               let winRef = focusedWin,
               CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                prevWinHandle = AXElementHandle(winRef as! AXUIElement)
            } else {
                var mainWin: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute as CFString, &mainWin) == .success,
                   let winRef = mainWin,
                   CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                    prevWinHandle = AXElementHandle(winRef as! AXUIElement)
                }
            }
        }

        return FocusSnapshot(
            previousAppPID: prevPID,
            previousBundleIdentifier: prevBundle,
            previousWindow: prevWinHandle,
            geminiWasHidden: geminiApp?.isHidden ?? false
        )
    }

    /// Decision helper exposed internally for deterministic unit testing without touching live windows.
    internal static func restorationPlan(
        snapshot: FocusSnapshot,
        currentFrontmostBundleID: String?,
        rehideIfWasHidden: Bool,
        autoHideEnabled: Bool
    ) -> (shouldRestoreFrontmost: Bool, shouldRaisePreviousWindow: Bool, shouldHideGemini: Bool) {
        guard snapshot.previousAppPID != nil else {
            return (false, false, false)
        }
        let geminiStoleFocus = currentFrontmostBundleID == AXClient.geminiBundleIdentifier
        let stillInPreviousApp = (snapshot.previousBundleIdentifier != nil)
            && (currentFrontmostBundleID == snapshot.previousBundleIdentifier)
        let shouldHide = rehideIfWasHidden && (snapshot.geminiWasHidden || autoHideEnabled)
        return (
            shouldRestoreFrontmost: geminiStoleFocus,
            shouldRaisePreviousWindow: geminiStoleFocus || stillInPreviousApp,
            shouldHideGemini: shouldHide
        )
    }

    /// Immediately hands focus and window order back to `snapshot.previousAppPID` if `Gemini.app`
    /// stole focus or raised its window, and optionally re-hides `Gemini.app`.
    public static func restoreIfStolen(
        _ snapshot: FocusSnapshot,
        geminiApp: NSRunningApplication?,
        rehideIfWasHidden: Bool = false
    ) {
        let currentFrontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let plan = restorationPlan(
            snapshot: snapshot,
            currentFrontmostBundleID: currentFrontBundle,
            rehideIfWasHidden: rehideIfWasHidden,
            autoHideEnabled: isAutoHideEnabled()
        )

        if plan.shouldHideGemini, let geminiApp, !geminiApp.isTerminated {
            let gemEl = AXUIElementCreateApplication(geminiApp.processIdentifier)
            AXUIElementSetMessagingTimeout(gemEl, 0.5)
            _ = AXUIElementSetAttributeValue(gemEl, kAXHiddenAttribute as CFString, kCFBooleanTrue)
            _ = geminiApp.hide()
        }

        guard let prevPID = snapshot.previousAppPID,
              let prevApp = NSRunningApplication(processIdentifier: prevPID),
              !prevApp.isTerminated else {
            return
        }

        if plan.shouldRestoreFrontmost {
            // AX kAXFrontmostAttribute sets WindowServer activation synchronously even from a background CLI/MCP process.
            let prevEl = AXUIElementCreateApplication(prevPID)
            AXUIElementSetMessagingTimeout(prevEl, 0.5)
            _ = AXUIElementSetAttributeValue(prevEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            _ = prevApp.activate()
        }

        if plan.shouldRaisePreviousWindow, let prevWin = snapshot.previousWindow {
            AXUIElementSetMessagingTimeout(prevWin.element, 0.5)
            _ = AXUIElementPerformAction(prevWin.element, kAXRaiseAction as CFString)
        }
    }
}
