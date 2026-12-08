import Darwin
import Foundation
import GDDCore

// MARK: - Virtual Stage State Machine Actor

/// Stateful coordinator managing virtual stage topology, five-state window lifecycle,
/// primary-screen preference memory, anti-usurpation rollback, 30ms post-move verification,
/// side-by-side visible-area protection, and recall-before-destroy shutdown safety.
public actor VirtualStageManager {
    /// Minimum primary-screen unoccluded ratio (`0.40` = 40%) triggering side-by-side park protection.
    public static let sideBySideVisibleRatioThreshold: Double = 0.40

    private let displayController: any SystemDisplayControlling
    private let windowPositioner: any GeminiWindowPositioning
    private let prefsStore: StageWindowPrefsStore?
    private let moveVerifyDelayNanoseconds: UInt64
    private let topologySettleDelayNanoseconds: UInt64
    private let maxMainDisplayCorrections: Int
    private let maxWindowMoveAttempts: Int
    private let daemonPID: Int32?

    private var ownedPrimaryAllocation: VirtualDisplayAllocation?
    private var ownedStageAllocation: VirtualDisplayAllocation?
    private var activeStageDisplayID: UInt32?
    private var expectedMainDisplayID: UInt32?
    private var reusedExternalDisplay: Bool = false
    private var activeMode: StageMode = .keepBehind
    private var windowState: StageWindowState = .backgroundMain
    private var lastMainScreenFrame: StageRect?
    private var transientClampedMainFrame: StageRect?
    private var isWindowTransactionInFlight: Bool = false
    private var lastWindowTransactionEndedAtUptimeNs: UInt64?
    private var recallHoldReason: String?
    private var degradedReason: String?

    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        prefsStore: StageWindowPrefsStore? = nil,
        moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000,
        maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3,
        daemonPID: Int32? = nil
    ) {
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.prefsStore = prefsStore
        self.lastMainScreenFrame = prefsStore?.loadLastMainScreenFrame()
        self.moveVerifyDelayNanoseconds = moveVerifyDelayNanoseconds
        self.topologySettleDelayNanoseconds = topologySettleDelayNanoseconds
        self.maxMainDisplayCorrections = max(0, maxMainDisplayCorrections)
        self.maxWindowMoveAttempts = max(1, maxWindowMoveAttempts)
        self.daemonPID = daemonPID
    }

    /// Routes an incoming `StageIPCRequest` to the corresponding stage state-machine operation.
    public func handle(_ request: StageIPCRequest) async -> StageIPCResponse {
        switch request.action {
        case .status:
            return StageIPCResponse(ok: true, status: statusSnapshot(daemonRunning: daemonPID != nil))
        case .ensure:
            return await ensureStage(requestedWindowSize: request.windowSize)
        case .park:
            return await parkGeminiWindow(
                respectRecallHold: request.respectRecallHold ?? false,
                visibleAreaRatio: request.visibleAreaRatio
            )
        case .recall:
            return await recallGeminiWindow(reason: request.reason)
        case .releaseHold:
            return releaseRecallHold(reason: request.reason)
        case .summon:
            return await summonToMainDisplay(source: request.source ?? request.reason ?? "ipc_summon")
        case .stop:
            return await shutdown(reason: request.reason ?? "ipc_stop")
        }
    }

    /// Builds a live `StageStatusSnapshot` reflecting current displays, five-state window lifecycle, and remembered frame.
    public func statusSnapshot(daemonRunning: Bool = true) -> StageStatusSnapshot {
        let displays = displayController.onlineDisplays()
        let mainDisp = displays.first(where: \.isMain) ?? displays.first
        let stageDisp = activeStageDisplayID.flatMap { stageID in
            displays.first(where: { $0.id == stageID })
        }
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let parked: Bool
        if let stageDisp, let winFrame {
            parked = stageDisp.frame.contains(winFrame.center)
        } else {
            parked = false
        }
        let effectiveMode: StageMode = (stageDisp != nil) ? .virtualStage : activeMode
        return StageStatusSnapshot(
            daemonRunning: daemonRunning,
            daemonPID: daemonRunning ? (daemonPID ?? Darwin.getpid()) : nil,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            activeMode: effectiveMode,
            isHeadless: StageTopologyPlanner.isHeadlessEnvironment(displays: displays),
            reusedExternalDisplay: reusedExternalDisplay && stageDisp != nil,
            mainDisplay: mainDisp,
            stageDisplay: stageDisp,
            geminiWindowFrame: winFrame,
            isGeminiParked: parked,
            recallHoldReason: recallHoldReason,
            degradedReason: degradedReason,
            onlineDisplayCount: displays.count,
            windowState: windowState,
            lastMainScreenFrame: lastMainScreenFrame
        )
    }

    /// Records `frame` as `lastMainScreenFrame` (and persists to `StageWindowPrefsStore` if configured)
    /// ONLY when no window move transaction is in flight, dimensions are `>= 480×360`, and the window's
    /// geometric center sits on the primary display (never on the virtual stage).
    @discardableResult
    public func recordMainScreenWindowFrameIfValid(_ frame: StageRect) -> Bool {
        guard !isWindowTransactionInFlight,
              StageWindowPrefsStore.isValidMainScreenFrame(frame) else {
            return false
        }
        let displays = displayController.onlineDisplays()
        guard let mainDisp = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false)
            ?? displays.first(where: \.isMain) else {
            return false
        }
        if let stageID = activeStageDisplayID,
           let stageDisp = displays.first(where: { $0.id == stageID }),
           stageDisp.frame.contains(frame.center) {
            return false
        }
        guard mainDisp.frame.contains(frame.center) else {
            return false
        }
        // Preserve the user's un-clamped preference across temporary compact-display clamps
        // (with 2pt WindowServer rounding tolerance) unless the user actively moved/resized the window.
        if let clamped = transientClampedMainFrame,
           Self.approximatelyEqual(clamped, frame, tolerance: 2.0),
           lastMainScreenFrame != nil {
            return false
        }
        if let lastTxnEnd = lastWindowTransactionEndedAtUptimeNs,
           DispatchTime.now().uptimeNanoseconds &- lastTxnEnd < 600_000_000,
           lastMainScreenFrame != nil {
            return false
        }
        transientClampedMainFrame = nil
        lastMainScreenFrame = frame
        _ = prefsStore?.saveLastMainScreenFrame(frame)
        return true
    }

    private static func approximatelyEqual(_ a: StageRect, _ b: StageRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance
            && abs(a.y - b.y) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }

    /// Transitions `.foregroundMain` -> `.backgroundMain` when the user switches focus away from `Gemini.app`.
    public func noteGeminiDeactivated() {
        guard windowState == .foregroundMain, recallHoldReason == nil else { return }
        windowState = (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
    }

    /// Establishes or reuses the virtual stage display sized for `requestedWindowSize` (or live `Gemini.app` window),
    /// enforcing atomic anti-usurpation checks with up to 2 corrective transactions and immediate rollback on failure.
    public func ensureStage(requestedWindowSize: StageSize? = nil) async -> StageIPCResponse {
        let liveWindowSize = windowPositioner.readGeminiWindowFrame()?.size
        let targetWindowSize = requestedWindowSize ?? liveWindowSize ?? StageDisplayConstants.defaultWindowSize
        let requiredStageSize = StageTopologyPlanner.computeStageSize(windowSize: targetWindowSize)
        let displays = displayController.onlineDisplays()

        // Fast path: active stage display is still online.
        if let activeID = activeStageDisplayID,
           let existingStage = displays.first(where: { $0.id == activeID }) {
            let minAcceptable = reusedExternalDisplay
                ? StageTopologyPlanner.minimumReusableStageSize(windowSize: targetWindowSize)
                : requiredStageSize
            if existingStage.frame.width >= minAcceptable.width,
               existingStage.frame.height >= minAcceptable.height {
                activeMode = .virtualStage
                degradedReason = nil
                if windowState == .degradedKeepBehind {
                    windowState = .backgroundMain
                }
                return StageIPCResponse(
                    ok: true,
                    status: statusSnapshot(daemonRunning: daemonPID != nil),
                    message: "Virtual stage already active."
                )
            }
            // Owned stage exists but window grew (e.g. 1286px wide): dynamically resize stage in place.
            if let ownedStage = ownedStageAllocation, ownedStage.displayID == activeID {
                do {
                    try displayController.reconfigureVirtualDisplay(
                        token: ownedStage.token,
                        width: Int(requiredStageSize.width),
                        height: Int(requiredStageSize.height),
                        refreshRate: 60.0,
                        hiDPI: false
                    )
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                    activeMode = .virtualStage
                    degradedReason = nil
                    if windowState == .degradedKeepBehind {
                        windowState = .backgroundMain
                    }
                    return StageIPCResponse(
                        ok: true,
                        status: statusSnapshot(daemonRunning: daemonPID != nil),
                        message: "Reconfigured virtual stage to \(Int(requiredStageSize.width))x\(Int(requiredStageSize.height))."
                    )
                } catch {
                    destroyOwnedDisplays()
                }
            }
        } else if ownedStageAllocation != nil || ownedPrimaryAllocation != nil {
            destroyOwnedDisplays()
        }

        let refreshedDisplays = displayController.onlineDisplays()
        let plan = StageTopologyPlanner.planTopology(
            displays: refreshedDisplays,
            windowSize: targetWindowSize,
            preferReuseExternal: true,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable
        )

        switch plan {
        case .reuseExistingStage(let reusable, _):
            activeStageDisplayID = reusable.id
            expectedMainDisplayID = refreshedDisplays.first(where: \.isMain)?.id
            reusedExternalDisplay = true
            activeMode = .virtualStage
            degradedReason = nil
            if windowState == .degradedKeepBehind {
                windowState = .backgroundMain
            }
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Reused existing external virtual display '\(reusable.name ?? String(reusable.id))'."
            )

        case .createSingleStage(let mainDisplay, let stageSize, let stageOrigin):
            return await executeCreateSingleStage(
                mainDisplay: mainDisplay,
                stageSize: stageSize,
                stageOrigin: stageOrigin
            )

        case .createHeadlessPair(let primarySize, let stageSize, let stageOrigin):
            return await executeCreateHeadlessPair(
                primarySize: primarySize,
                stageSize: stageSize,
                stageOrigin: stageOrigin
            )

        case .fallbackKeepBehind(let reason):
            degradeToKeepBehind(reason: reason.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Virtual stage unavailable (\(reason.rawValue)); degraded to keep_behind.",
                errorCode: reason.rawValue
            )
        }
    }

    /// Moves `Gemini.app`'s main window onto the virtual stage with primary-screen preference snapshot,
    /// frontmost human protection, `>= 0.40` side-by-side visible-area protection, and 30ms post-move verification.
    public func parkGeminiWindow(
        respectRecallHold: Bool = false,
        visibleAreaRatio: Double? = nil
    ) async -> StageIPCResponse {
        let initialWindowFrame = windowPositioner.readGeminiWindowFrame()
        if let initialWindowFrame {
            _ = recordMainScreenWindowFrameIfValid(initialWindowFrame)
        }

        if respectRecallHold, let hold = recallHoldReason {
            windowState = .pinnedForHuman
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Skipped automatic park while primary-display recall hold is active (\(hold))."
            )
        }

        if respectRecallHold, windowPositioner.isGeminiFrontmost() {
            windowState = .foregroundMain
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Skipped automatic park because Gemini.app is currently frontmost."
            )
        }

        if respectRecallHold,
           let ratio = visibleAreaRatio,
           ratio >= Self.sideBySideVisibleRatioThreshold,
           let currentFrame = initialWindowFrame {
            let preDisplays = displayController.onlineDisplays()
            let preMain = selectRecallTargetDisplay(from: preDisplays, excludingOwnedForTeardown: false)
                ?? preDisplays.first(where: \.isMain)
            if let preMain, preMain.frame.contains(currentFrame.center) {
                windowState = .backgroundMain
                return StageIPCResponse(
                    ok: true,
                    status: statusSnapshot(daemonRunning: daemonPID != nil),
                    message: String(
                        format: "Skipped automatic park for side-by-side reference (visibleAreaRatio=%.2f >= %.2f).",
                        ratio,
                        Self.sideBySideVisibleRatioThreshold
                    )
                )
            }
        }

        recallHoldReason = nil

        let ensureResp = await ensureStage(requestedWindowSize: initialWindowFrame?.size)
        guard ensureResp.ok else {
            return ensureResp
        }

        guard let winFrame = windowPositioner.readGeminiWindowFrame() ?? initialWindowFrame else {
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Gemini.app has no accessible main window to park.",
                errorCode: "GEMINI_WINDOW_UNAVAILABLE"
            )
        }

        let displays = displayController.onlineDisplays()
        guard let stageID = activeStageDisplayID,
              let stageDisplay = displays.first(where: { $0.id == stageID }) else {
            degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Virtual stage display is not online.",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        if stageDisplay.frame.contains(winFrame.center) {
            windowState = .cloakedOnStage
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Gemini.app window is already parked on virtual stage."
            )
        }

        let targetOrigin = StageTopologyPlanner.computeParkWindowOrigin(
            stageFrame: stageDisplay.frame,
            windowSize: winFrame.size
        )

        isWindowTransactionInFlight = true
        defer { isWindowTransactionInFlight = false }

        for _ in 0..<maxWindowMoveAttempts {
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let verifiedFrame = windowPositioner.readGeminiWindowFrame(),
               stageDisplay.frame.contains(verifiedFrame.center) {
                degradedReason = nil
                windowState = .cloakedOnStage
                return StageIPCResponse(
                    ok: true,
                    status: statusSnapshot(daemonRunning: daemonPID != nil),
                    message: "Parked and verified Gemini.app window on virtual stage."
                )
            }
        }

        degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
        windowState = .degradedKeepBehind
        return StageIPCResponse(
            ok: false,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            errorCode: StageFallbackReason.windowParkVerificationFailed.rawValue
        )
    }

    /// Recalls `Gemini.app`'s window back to the primary screen with a sticky `recallHoldReason` (`.pinnedForHuman`).
    public func recallGeminiWindow(reason: String? = nil) async -> StageIPCResponse {
        let normalizedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        recallHoldReason = (normalizedReason?.isEmpty == false) ? normalizedReason : "manual"

        guard let winFrame = windowPositioner.readGeminiWindowFrame() else {
            windowState = .pinnedForHuman
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "No open Gemini.app window requires recall."
            )
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)

        let displays = displayController.onlineDisplays()
        guard let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) else {
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "No online primary display available to recall Gemini.app window.",
                errorCode: StageFallbackReason.primaryDisplayMissing.rawValue
            )
        }

        let verified = await moveAndVerifyWindow(winFrame: winFrame, onto: targetMain)
        let reasonSuffix = reason.map { " (\($0))" } ?? ""
        if verified {
            windowState = .pinnedForHuman
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Recalled and verified Gemini.app window on primary display\(reasonSuffix)."
            )
        }
        return StageIPCResponse(
            ok: false,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Failed to verify Gemini.app window recall onto primary display\(reasonSuffix).",
            errorCode: "WINDOW_RECALL_VERIFICATION_FAILED"
        )
    }

    /// Clears `recallHoldReason` when `reason` matches (or when `reason` is omitted/empty) and transitions
    /// primary-display windows cleanly to `.backgroundMain` WITHOUT pulling the window off the user's screen.
    public func releaseRecallHold(reason: String? = nil) -> StageIPCResponse {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filter = (trimmed?.isEmpty == false) ? trimmed : nil

        if let filter, let activeHold = recallHoldReason, activeHold != filter {
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Recall hold '\(activeHold)' did not match '\(filter)'; hold retained."
            )
        }

        recallHoldReason = nil
        let snapBefore = statusSnapshot(daemonRunning: daemonPID != nil)
        if snapBefore.isGeminiParked {
            windowState = .cloakedOnStage
        } else if degradedReason != nil {
            windowState = .degradedKeepBehind
        } else if windowPositioner.isGeminiFrontmost() {
            windowState = .foregroundMain
        } else {
            windowState = .backgroundMain
        }
        return StageIPCResponse(
            ok: true,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Released primary-display recall hold."
        )
    }

    /// Summons `Gemini.app` to the user's primary display at its remembered `lastMainScreenFrame`
    /// (clamped safely to `visibleMainDisplayFrame`, or centered if no memory exists), unhides/unminimizes,
    /// raises and activates the window, clears `recallHoldReason`, and updates `windowState` to `.foregroundMain`.
    public func summonToMainDisplay(source: String = "summon") async -> StageIPCResponse {
        recallHoldReason = nil

        let displays = displayController.onlineDisplays()
        guard let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) else {
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "No online primary display available to summon Gemini.app window.",
                errorCode: StageFallbackReason.primaryDisplayMissing.rawValue
            )
        }

        var currentFrame = windowPositioner.readGeminiWindowFrame()
        if currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }

        guard let winFrame = currentFrame else {
            windowState = .foregroundMain
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Summoned Gemini.app (\(source)); no open window frame reported yet."
            )
        }

        if targetMain.frame.contains(winFrame.center) {
            // Already cleanly on the user's primary display: reveal/raise in place without nudging
            // the user's window position or fighting their manual placement.
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            windowState = .foregroundMain
            _ = recordMainScreenWindowFrameIfValid(winFrame)
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Gemini.app window is already on primary display (\(source))."
            )
        }

        if lastMainScreenFrame == nil {
            _ = recordMainScreenWindowFrameIfValid(winFrame)
        }

        let visibleMain = resolvedVisibleMainFrame(for: targetMain)
        let desiredRect = computeTargetMainWindowRect(
            currentWindowFrame: winFrame,
            targetMain: targetMain,
            visibleMain: visibleMain
        )

        // P0-4: Fast-path <20ms human summon — position, reveal, and raise IMMEDIATELY BEFORE
        // the 30ms post-move verification loop so clicking the Dock icon feels instant.
        let verified = await applyClampedMainWindowFrame(
            currentWindowFrame: winFrame,
            desiredRect: desiredRect,
            targetMain: targetMain,
            revealImmediatelyBeforeVerify: true
        )

        if verified {
            windowState = .foregroundMain
            if lastMainScreenFrame == nil, StageWindowPrefsStore.isValidMainScreenFrame(desiredRect) {
                lastMainScreenFrame = desiredRect
                _ = prefsStore?.saveLastMainScreenFrame(desiredRect)
            }
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Summoned Gemini.app window to primary display (\(source))."
            )
        }
        return StageIPCResponse(
            ok: false,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Failed to verify Gemini.app window summon onto primary display (\(source)).",
            errorCode: "WINDOW_SUMMON_VERIFICATION_FAILED"
        )
    }

    /// Reconciles display topology and window safety after system sleep-wake or monitor hotplug:
    /// 1. Cleans up invalidated virtual stage handles if the stage display went offline.
    /// 2. Relocates (or drops) the virtual stage if a newly attached physical monitor overlaps it.
    /// 3. Rescues `Gemini.app` back to `lastMainScreenFrame` (clamped) if its window center became offscreen.
    @discardableResult
    public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageIPCResponse {
        var actions: [String] = []
        var displays = displayController.onlineDisplays()

        // 1. Check whether the active virtual stage display disappeared across sleep/wake or unplug.
        if let stageID = activeStageDisplayID,
           !displays.contains(where: { $0.id == stageID }) {
            destroyOwnedDisplays()
            activeStageDisplayID = nil
            reusedExternalDisplay = false
            activeMode = .keepBehind
            actions.append("invalidated_offline_stage")
            displays = displayController.onlineDisplays()
        }

        // 2. Check whether a newly attached physical display overlaps the active virtual stage.
        if let stageID = activeStageDisplayID,
           let stageDisp = displays.first(where: { $0.id == stageID }) {
            let otherDisplays = displays.filter { $0.id != stageID }
            let overlapsOther = otherDisplays.contains { $0.frame.intersects(stageDisp.frame) }
            if overlapsOther {
                let winBeforeRelocate = windowPositioner.readGeminiWindowFrame()
                let wasParkedOnStage = winBeforeRelocate.map { stageDisp.frame.contains($0.center) } ?? false

                if let ownedStage = ownedStageAllocation,
                   ownedStage.displayID == stageID,
                   let mainDisp = otherDisplays.first(where: \.isMain) ?? otherDisplays.first {
                    let newOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
                        avoiding: otherDisplays,
                        fallbackMain: mainDisp.frame
                    )
                    do {
                        try displayController.configureDisplayOrigins([
                            (displayID: mainDisp.id, origin: mainDisp.frame.origin),
                            (displayID: stageID, origin: newOrigin),
                        ])
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                        let protected = await verifyAndProtectMainDisplay(
                            expectedMainID: mainDisp.id,
                            expectedMainOrigin: mainDisp.frame.origin,
                            stageID: stageID,
                            stageOrigin: newOrigin
                        )
                        if protected {
                            actions.append("relocated_overlapping_stage")
                            displays = displayController.onlineDisplays()
                            if wasParkedOnStage,
                               let relocatedStage = displays.first(where: { $0.id == stageID }),
                               let liveWin = windowPositioner.readGeminiWindowFrame() {
                                let parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(
                                    stageFrame: relocatedStage.frame,
                                    windowSize: liveWin.size
                                )
                                isWindowTransactionInFlight = true
                                defer {
                                    isWindowTransactionInFlight = false
                                    lastWindowTransactionEndedAtUptimeNs = DispatchTime.now().uptimeNanoseconds
                                }
                                _ = windowPositioner.setGeminiWindowOrigin(parkOrigin)
                                await sleepIfNeeded(moveVerifyDelayNanoseconds)
                                windowState = .cloakedOnStage
                            }
                        } else {
                            destroyOwnedDisplays()
                            degradeToKeepBehind(reason: StageFallbackReason.usurpedMainDisplayRollback.rawValue)
                            actions.append("destroyed_usurping_stage")
                            displays = displayController.onlineDisplays()
                        }
                    } catch {
                        destroyOwnedDisplays()
                        degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
                        actions.append("destroyed_unrelocatable_stage")
                        displays = displayController.onlineDisplays()
                    }
                } else {
                    activeStageDisplayID = nil
                    reusedExternalDisplay = false
                    activeMode = .keepBehind
                    actions.append("detached_overlapping_external_stage")
                    if wasParkedOnStage,
                       let liveWin = winBeforeRelocate,
                       let targetMain = selectRecallTargetDisplay(from: otherDisplays, excludingOwnedForTeardown: false) {
                        _ = await rescueWindowToRememberedMainFrame(winFrame: liveWin, targetMain: targetMain)
                        actions.append("rescued_from_overlapping_external_stage")
                    }
                    displays = displayController.onlineDisplays()
                }
            }
        }

        // 3. Rescue Gemini.app window immediately if it is stranded offscreen outside all online displays.
        if let winFrame = windowPositioner.readGeminiWindowFrame() {
            let onlineFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
            if !onlineFrames.isEmpty,
               StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: onlineFrames),
               let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) {
                let rescued = await rescueWindowToRememberedMainFrame(winFrame: winFrame, targetMain: targetMain)
                actions.append(rescued ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
            }
        }

        let summary = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
        return StageIPCResponse(
            ok: true,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Reconciled stage topology after '\(reason)' (\(summary))."
        )
    }

    /// Safe teardown sequence invoked on `stop` IPC or `SIGTERM`/`SIGINT`:
    /// **1.** Moves and verifies `Gemini.app` onto the surviving primary display FIRST.
    /// **2.** Destroys owned virtual display handles ONLY AFTER recall finishes.
    public func shutdown(reason: String = "daemon_shutdown") async -> StageIPCResponse {
        var recalledCleanly = true
        if let winFrame = windowPositioner.readGeminiWindowFrame() {
            let displays = displayController.onlineDisplays()
            let ownedStageID = ownedStageAllocation?.displayID
            let activeOrOwnedStageID = activeStageDisplayID ?? ownedStageID
            let isOnActiveStage: Bool = {
                if let stageID = activeOrOwnedStageID,
                   let stageDisp = displays.first(where: { $0.id == stageID }) {
                    return stageDisp.frame.contains(winFrame.center)
                }
                return false
            }()
            let survivingFrames = displays
                .filter { $0.id != ownedStageID && $0.id != ownedPrimaryAllocation?.displayID }
                .map(\.frame)
            let wouldBecomeOffscreen = !survivingFrames.isEmpty
                && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: survivingFrames)

            if isOnActiveStage || wouldBecomeOffscreen,
               let survivingMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true) {
                recalledCleanly = await rescueWindowToRememberedMainFrame(winFrame: winFrame, targetMain: survivingMain)
            }
        }

        // Destroy virtual displays strictly AFTER recalling Gemini.app back to the primary display.
        destroyOwnedDisplays()
        activeStageDisplayID = nil
        expectedMainDisplayID = nil
        reusedExternalDisplay = false
        recallHoldReason = nil
        activeMode = .keepBehind
        degradedReason = nil
        windowState = .backgroundMain

        let msg = recalledCleanly
            ? "Recalled Gemini.app window to primary display and stopped virtual stage (\(reason))."
            : "Stopped virtual stage (\(reason)); Gemini.app window recall could not be verified."
        return StageIPCResponse(
            ok: recalledCleanly,
            status: statusSnapshot(daemonRunning: false),
            message: msg,
            errorCode: recalledCleanly ? nil : "WINDOW_RECALL_VERIFICATION_FAILED"
        )
    }

    // MARK: - Internal Creation, Clamping, Anti-Usurpation & Verification Helpers

    private func resolvedVisibleMainFrame(for targetMain: DisplayInfo) -> StageRect {
        if let reported = windowPositioner.visibleMainDisplayFrame(),
           reported.width > 0,
           reported.height > 0,
           reported.intersects(targetMain.frame) {
            return reported
        }
        let menuBarInset = (targetMain.frame.height > 440.0) ? 38.0 : 0.0
        return StageRect(
            x: targetMain.frame.minX,
            y: targetMain.frame.minY + menuBarInset,
            width: targetMain.frame.width,
            height: max(1.0, targetMain.frame.height - menuBarInset)
        )
    }

    private func computeTargetMainWindowRect(
        currentWindowFrame: StageRect,
        targetMain: DisplayInfo,
        visibleMain: StageRect
    ) -> StageRect {
        if let remembered = lastMainScreenFrame {
            return StageTopologyPlanner.clampFrame(remembered, toVisibleMain: visibleMain)
        }
        if targetMain.frame.contains(currentWindowFrame.center) {
            return StageTopologyPlanner.clampFrame(currentWindowFrame, toVisibleMain: visibleMain)
        }
        let clampedSize = StageSize(
            width: min(currentWindowFrame.width, visibleMain.width),
            height: min(currentWindowFrame.height, visibleMain.height)
        )
        let centeredOrigin = StageTopologyPlanner.computeRecallWindowOrigin(
            mainFrame: targetMain.frame,
            windowSize: clampedSize
        )
        return StageTopologyPlanner.clampFrame(
            StageRect(origin: centeredOrigin, size: clampedSize),
            toVisibleMain: visibleMain
        )
    }

    private func applyClampedMainWindowFrame(
        currentWindowFrame: StageRect,
        desiredRect: StageRect,
        targetMain: DisplayInfo,
        revealImmediatelyBeforeVerify: Bool = false
    ) async -> Bool {
        if let remembered = lastMainScreenFrame,
           !Self.approximatelyEqual(desiredRect, remembered, tolerance: 2.0) {
            transientClampedMainFrame = desiredRect
        } else {
            transientClampedMainFrame = nil
        }
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = DispatchTime.now().uptimeNanoseconds
        }

        let sizeChanged = abs(desiredRect.width - currentWindowFrame.width) > 0.5
            || abs(desiredRect.height - currentWindowFrame.height) > 0.5
        if sizeChanged {
            _ = windowPositioner.setGeminiWindowSize(desiredRect.size)
        }

        let originChanged = abs(desiredRect.x - currentWindowFrame.x) > 1.0
            || abs(desiredRect.y - currentWindowFrame.y) > 1.0
        if !originChanged && targetMain.frame.contains(currentWindowFrame.center) {
            if revealImmediatelyBeforeVerify {
                _ = windowPositioner.revealAndRaiseGeminiWindow()
            }
            return true
        }

        for attempt in 0..<maxWindowMoveAttempts {
            if sizeChanged {
                _ = windowPositioner.setGeminiWindowSize(desiredRect.size)
            }
            _ = windowPositioner.setGeminiWindowOrigin(desiredRect.origin)
            if revealImmediatelyBeforeVerify && attempt == 0 {
                _ = windowPositioner.revealAndRaiseGeminiWindow()
            }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame(),
               targetMain.frame.contains(actual.center) {
                return true
            }
        }
        return false
    }

    private func rescueWindowToRememberedMainFrame(
        winFrame: StageRect,
        targetMain: DisplayInfo
    ) async -> Bool {
        let visibleMain = resolvedVisibleMainFrame(for: targetMain)
        let desiredRect = computeTargetMainWindowRect(
            currentWindowFrame: winFrame,
            targetMain: targetMain,
            visibleMain: visibleMain
        )
        let verified = await applyClampedMainWindowFrame(
            currentWindowFrame: winFrame,
            desiredRect: desiredRect,
            targetMain: targetMain
        )
        if verified {
            if recallHoldReason != nil {
                windowState = .pinnedForHuman
            } else if windowPositioner.isGeminiFrontmost() {
                windowState = .foregroundMain
            } else if degradedReason != nil {
                windowState = .degradedKeepBehind
            } else {
                windowState = .backgroundMain
            }
        }
        return verified
    }

    private func executeCreateSingleStage(
        mainDisplay: DisplayInfo,
        stageSize: StageSize,
        stageOrigin: StagePoint
    ) async -> StageIPCResponse {
        let stageSpec = VirtualDisplaySpec(
            name: StageDisplayConstants.stageDisplayName,
            width: Int(stageSize.width),
            height: Int(stageSize.height),
            refreshRate: 60.0,
            hiDPI: false,
            productID: StageDisplayConstants.gddStageProductID,
            vendorID: StageDisplayConstants.gddVendorID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber
        )

        let stageAlloc: VirtualDisplayAllocation
        do {
            stageAlloc = try displayController.createVirtualDisplay(stageSpec)
        } catch {
            degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Virtual stage creation failed: \(error.localizedDescription)",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        let mainOrigin = mainDisplay.frame.origin
        do {
            try displayController.configureDisplayOrigins([
                (displayID: mainDisplay.id, origin: mainOrigin),
                (displayID: stageAlloc.displayID, origin: stageOrigin),
            ])
        } catch {
            displayController.destroyVirtualDisplay(token: stageAlloc.token)
            degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Display origin configuration failed; destroyed virtual stage: \(error.localizedDescription)",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        await sleepIfNeeded(topologySettleDelayNanoseconds)

        let mainProtected = await verifyAndProtectMainDisplay(
            expectedMainID: mainDisplay.id,
            expectedMainOrigin: mainOrigin,
            stageID: stageAlloc.displayID,
            stageOrigin: stageOrigin
        )
        guard mainProtected else {
            displayController.destroyVirtualDisplay(token: stageAlloc.token)
            ownedStageAllocation = nil
            degradeToKeepBehind(reason: StageFallbackReason.usurpedMainDisplayRollback.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Virtual stage usurped main display after \(maxMainDisplayCorrections) correction attempts; rolled back immediately.",
                errorCode: StageFallbackReason.usurpedMainDisplayRollback.rawValue
            )
        }

        ownedStageAllocation = stageAlloc
        activeStageDisplayID = stageAlloc.displayID
        expectedMainDisplayID = mainDisplay.id
        reusedExternalDisplay = false
        activeMode = .virtualStage
        degradedReason = nil
        if windowState == .degradedKeepBehind {
            windowState = .backgroundMain
        }
        return StageIPCResponse(
            ok: true,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Created diagonal virtual stage display (\(Int(stageSize.width))x\(Int(stageSize.height))) at (\(Int(stageOrigin.x)), \(Int(stageOrigin.y)))."
        )
    }

    private func executeCreateHeadlessPair(
        primarySize: StageSize,
        stageSize: StageSize,
        stageOrigin: StagePoint
    ) async -> StageIPCResponse {
        let preExistingPlaceholderIDs = Set(
            displayController.onlineDisplays()
                .filter(StageTopologyPlanner.isHeadlessPlaceholderDisplay)
                .map(\.id)
        )
        let primarySpec = VirtualDisplaySpec(
            name: StageDisplayConstants.primaryDisplayName,
            width: Int(primarySize.width),
            height: Int(primarySize.height),
            refreshRate: 60.0,
            hiDPI: false,
            productID: StageDisplayConstants.gddPrimaryProductID,
            vendorID: StageDisplayConstants.gddVendorID,
            serialNumber: StageDisplayConstants.gddPrimarySerialNumber
        )
        let stageSpec = VirtualDisplaySpec(
            name: StageDisplayConstants.stageDisplayName,
            width: Int(stageSize.width),
            height: Int(stageSize.height),
            refreshRate: 60.0,
            hiDPI: false,
            productID: StageDisplayConstants.gddStageProductID,
            vendorID: StageDisplayConstants.gddVendorID,
            serialNumber: StageDisplayConstants.gddStageSerialNumber
        )

        let primaryAlloc: VirtualDisplayAllocation
        let stageAlloc: VirtualDisplayAllocation
        do {
            primaryAlloc = try displayController.createVirtualDisplay(primarySpec)
        } catch {
            degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Headless primary virtual display creation failed: \(error.localizedDescription)",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        do {
            stageAlloc = try displayController.createVirtualDisplay(stageSpec)
        } catch {
            displayController.destroyVirtualDisplay(token: primaryAlloc.token)
            degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Headless secondary stage creation failed; rolled back primary: \(error.localizedDescription)",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        let zeroOrigin = StagePoint(x: 0, y: 0)
        var originUpdates: [(displayID: UInt32, origin: StagePoint)] = [
            (displayID: primaryAlloc.displayID, origin: zeroOrigin),
            (displayID: stageAlloc.displayID, origin: stageOrigin),
        ]
        if !preExistingPlaceholderIDs.isEmpty {
            let stillOnlinePlaceholders = displayController.onlineDisplays()
                .filter { preExistingPlaceholderIDs.contains($0.id) && $0.id != primaryAlloc.displayID && $0.id != stageAlloc.displayID }
            for (idx, placeholder) in stillOnlinePlaceholders.enumerated() {
                let parkedX = -(placeholder.frame.width > 0 ? placeholder.frame.width : 1920) * Double(idx + 1)
                originUpdates.append((displayID: placeholder.id, origin: StagePoint(x: parkedX, y: 0)))
            }
        }
        do {
            try displayController.configureDisplayOrigins(originUpdates)
        } catch {
            displayController.destroyVirtualDisplay(token: stageAlloc.token)
            displayController.destroyVirtualDisplay(token: primaryAlloc.token)
            degradeToKeepBehind(reason: StageFallbackReason.displayConfigurationFailed.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Headless pair origin configuration failed; rolled back both displays: \(error.localizedDescription)",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        await sleepIfNeeded(topologySettleDelayNanoseconds)

        let mainProtected = await verifyAndProtectMainDisplay(
            expectedMainID: primaryAlloc.displayID,
            expectedMainOrigin: zeroOrigin,
            stageID: stageAlloc.displayID,
            stageOrigin: stageOrigin
        )
        guard mainProtected else {
            displayController.destroyVirtualDisplay(token: stageAlloc.token)
            displayController.destroyVirtualDisplay(token: primaryAlloc.token)
            degradeToKeepBehind(reason: StageFallbackReason.usurpedMainDisplayRollback.rawValue)
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Headless stage usurped primary display; rolled back virtual display pair.",
                errorCode: StageFallbackReason.usurpedMainDisplayRollback.rawValue
            )
        }

        ownedPrimaryAllocation = primaryAlloc
        ownedStageAllocation = stageAlloc
        activeStageDisplayID = stageAlloc.displayID
        expectedMainDisplayID = primaryAlloc.displayID
        reusedExternalDisplay = false
        activeMode = .virtualStage
        degradedReason = nil
        if windowState == .degradedKeepBehind {
            windowState = .backgroundMain
        }
        return StageIPCResponse(
            ok: true,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Created headless primary + diagonal stage virtual display pair."
        )
    }

    private func verifyAndProtectMainDisplay(
        expectedMainID: UInt32,
        expectedMainOrigin: StagePoint,
        stageID: UInt32,
        stageOrigin: StagePoint
    ) async -> Bool {
        if displayController.mainDisplayID() == expectedMainID {
            return true
        }
        guard maxMainDisplayCorrections > 0 else {
            return false
        }
        let pinnedMainOrigin = StagePoint(x: 0, y: 0)
        let adjustedStageOrigin = StagePoint(
            x: stageOrigin.x - expectedMainOrigin.x,
            y: stageOrigin.y - expectedMainOrigin.y
        )
        for _ in 0..<maxMainDisplayCorrections {
            try? displayController.configureDisplayOrigins([
                (displayID: expectedMainID, origin: pinnedMainOrigin),
                (displayID: stageID, origin: adjustedStageOrigin),
            ])
            await sleepIfNeeded(topologySettleDelayNanoseconds)
            if displayController.mainDisplayID() == expectedMainID {
                return true
            }
        }
        return displayController.mainDisplayID() == expectedMainID
    }

    private func selectRecallTargetDisplay(
        from displays: [DisplayInfo],
        excludingOwnedForTeardown: Bool
    ) -> DisplayInfo? {
        var excluded: Set<UInt32> = []
        if let activeStageDisplayID {
            excluded.insert(activeStageDisplayID)
        }
        if let ownedStageID = ownedStageAllocation?.displayID {
            excluded.insert(ownedStageID)
        }
        if excludingOwnedForTeardown, let ownedPrimaryID = ownedPrimaryAllocation?.displayID {
            excluded.insert(ownedPrimaryID)
        }

        if let expectedMain = expectedMainDisplayID,
           !excluded.contains(expectedMain),
           let hit = displays.first(where: { $0.id == expectedMain }) {
            return hit
        }
        if let nonExcludedMain = displays.first(where: { $0.isMain && !excluded.contains($0.id) }) {
            return nonExcludedMain
        }
        if let anySurviving = displays.first(where: { !excluded.contains($0.id) && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0) }) {
            return anySurviving
        }
        return excludingOwnedForTeardown ? nil : displays.first(where: \.isMain)
    }

    private func moveAndVerifyWindow(winFrame: StageRect, onto targetDisplay: DisplayInfo) async -> Bool {
        if targetDisplay.frame.contains(winFrame.center) {
            return true
        }
        let visibleMain = resolvedVisibleMainFrame(for: targetDisplay)
        let desiredRect = computeTargetMainWindowRect(
            currentWindowFrame: winFrame,
            targetMain: targetDisplay,
            visibleMain: visibleMain
        )
        return await applyClampedMainWindowFrame(
            currentWindowFrame: winFrame,
            desiredRect: desiredRect,
            targetMain: targetDisplay
        )
    }

    private func degradeToKeepBehind(reason: String) {
        activeStageDisplayID = nil
        reusedExternalDisplay = false
        activeMode = .keepBehind
        degradedReason = reason
        windowState = .degradedKeepBehind
    }

    private func destroyOwnedDisplays() {
        if let stage = ownedStageAllocation {
            ownedStageAllocation = nil
            displayController.destroyVirtualDisplay(token: stage.token)
        }
        if let primary = ownedPrimaryAllocation {
            ownedPrimaryAllocation = nil
            displayController.destroyVirtualDisplay(token: primary.token)
        }
    }

    private func sleepIfNeeded(_ nanoseconds: UInt64) async {
        guard nanoseconds > 0 else { return }
        try? await Task.sleep(nanoseconds: nanoseconds)
    }
}
