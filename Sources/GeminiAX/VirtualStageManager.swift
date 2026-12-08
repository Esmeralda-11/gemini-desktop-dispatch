import Darwin
import Foundation
import GDDCore

// MARK: - Virtual Stage State Machine Actor

/// Stateful coordinator managing virtual stage topology, anti-usurpation rollback, 30ms post-move
/// coordinate verification, and recall-before-destroy shutdown safety.
public actor VirtualStageManager {
    private let displayController: any SystemDisplayControlling
    private let windowPositioner: any GeminiWindowPositioning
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
    private var degradedReason: String?

    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000,
        maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3,
        daemonPID: Int32? = nil
    ) {
        self.displayController = displayController
        self.windowPositioner = windowPositioner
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
            return await parkGeminiWindow()
        case .recall:
            return await recallGeminiWindow(reason: request.reason)
        case .stop:
            return await shutdown(reason: request.reason ?? "ipc_stop")
        }
    }

    /// Builds a live `StageStatusSnapshot` reflecting current displays and `Gemini.app` window location.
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
            degradedReason: degradedReason,
            onlineDisplayCount: displays.count
        )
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
            // Stale handles lost from online display list: clean up before re-planning.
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
            activeMode = .keepBehind
            degradedReason = reason.rawValue
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Virtual stage unavailable (\(reason.rawValue)); degraded to keep_behind.",
                errorCode: reason.rawValue
            )
        }
    }

    /// Moves `Gemini.app`'s main window onto the virtual stage and verifies after 30ms via live read-back
    /// that the window's geometric center landed inside the stage display (never trusting `AXError.success`).
    public func parkGeminiWindow() async -> StageIPCResponse {
        let initialWindowFrame = windowPositioner.readGeminiWindowFrame()
        let ensureResp = await ensureStage(requestedWindowSize: initialWindowFrame?.size)
        guard ensureResp.ok else {
            return ensureResp
        }

        guard let winFrame = initialWindowFrame ?? windowPositioner.readGeminiWindowFrame() else {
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
            degradedReason = StageFallbackReason.displayConfigurationFailed.rawValue
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Virtual stage display is not online.",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        if stageDisplay.frame.contains(winFrame.center) {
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

        for _ in 0..<maxWindowMoveAttempts {
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let verifiedFrame = windowPositioner.readGeminiWindowFrame(),
               stageDisplay.frame.contains(verifiedFrame.center) {
                degradedReason = nil
                return StageIPCResponse(
                    ok: true,
                    status: statusSnapshot(daemonRunning: daemonPID != nil),
                    message: "Parked and verified Gemini.app window on virtual stage."
                )
            }
        }

        degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
        return StageIPCResponse(
            ok: false,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            errorCode: StageFallbackReason.windowParkVerificationFailed.rawValue
        )
    }

    /// Recalls `Gemini.app`'s window back to the visible primary screen and verifies its center landed inside `mainFrame`.
    public func recallGeminiWindow(reason: String? = nil) async -> StageIPCResponse {
        guard let winFrame = windowPositioner.readGeminiWindowFrame() else {
            return StageIPCResponse(
                ok: true,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "No open Gemini.app window requires recall."
            )
        }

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

    /// Safe teardown sequence invoked on `stop` IPC or `SIGTERM`/`SIGINT`:
    /// **1.** Moves and verifies `Gemini.app` onto the surviving primary display FIRST.
    /// **2.** Destroys owned virtual display handles ONLY AFTER recall finishes.
    public func shutdown(reason: String = "daemon_shutdown") async -> StageIPCResponse {
        var recalledCleanly = true
        if let winFrame = windowPositioner.readGeminiWindowFrame() {
            let displays = displayController.onlineDisplays()
            let ownedStageID = ownedStageAllocation?.displayID
            let isOnOwnedStage: Bool = {
                if let ownedStageID,
                   let stageDisp = displays.first(where: { $0.id == ownedStageID }) {
                    return stageDisp.frame.contains(winFrame.center)
                }
                return false
            }()
            let survivingFrames = displays
                .filter { $0.id != ownedStageID && $0.id != ownedPrimaryAllocation?.displayID }
                .map(\.frame)
            let wouldBecomeOffscreen = !survivingFrames.isEmpty
                && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: survivingFrames)

            if isOnOwnedStage || wouldBecomeOffscreen,
               let survivingMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true) {
                recalledCleanly = await moveAndVerifyWindow(winFrame: winFrame, onto: survivingMain)
            }
        }

        // Destroy virtual displays strictly AFTER recalling Gemini.app back to the primary display.
        destroyOwnedDisplays()
        activeStageDisplayID = nil
        expectedMainDisplayID = nil
        reusedExternalDisplay = false
        activeMode = .keepBehind
        degradedReason = nil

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

    // MARK: - Internal Creation, Anti-Usurpation & Verification Helpers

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
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.displayConfigurationFailed.rawValue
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
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.displayConfigurationFailed.rawValue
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
            activeStageDisplayID = nil
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.usurpedMainDisplayRollback.rawValue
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
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.displayConfigurationFailed.rawValue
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
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.displayConfigurationFailed.rawValue
            return StageIPCResponse(
                ok: false,
                status: statusSnapshot(daemonRunning: daemonPID != nil),
                message: "Headless secondary stage creation failed; rolled back primary: \(error.localizedDescription)",
                errorCode: StageFallbackReason.displayConfigurationFailed.rawValue
            )
        }

        let zeroOrigin = StagePoint(x: 0, y: 0)
        do {
            try displayController.configureDisplayOrigins([
                (displayID: primaryAlloc.displayID, origin: zeroOrigin),
                (displayID: stageAlloc.displayID, origin: stageOrigin),
            ])
        } catch {
            displayController.destroyVirtualDisplay(token: stageAlloc.token)
            displayController.destroyVirtualDisplay(token: primaryAlloc.token)
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.displayConfigurationFailed.rawValue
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
            activeMode = .keepBehind
            degradedReason = StageFallbackReason.usurpedMainDisplayRollback.rawValue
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
        return StageIPCResponse(
            ok: true,
            status: statusSnapshot(daemonRunning: daemonPID != nil),
            message: "Created headless primary + diagonal stage virtual display pair."
        )
    }

    /// Checks `mainDisplayID() == expectedMainID`; if the new virtual stage usurped main display status,
    /// attempts up to `maxMainDisplayCorrections` (2) atomic origin corrections before triggering rollback.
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
        // CoreGraphics assigns `CGMainDisplayID()` to whichever screen is anchored at (0, 0).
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
        let targetOrigin = StageTopologyPlanner.computeRecallWindowOrigin(
            mainFrame: targetDisplay.frame,
            windowSize: winFrame.size
        )
        for _ in 0..<maxWindowMoveAttempts {
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame(),
               targetDisplay.frame.contains(actual.center) {
                return true
            }
        }
        return false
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
