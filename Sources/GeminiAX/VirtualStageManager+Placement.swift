@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CVirtualDisplayBridge
@preconcurrency import CoreFoundation
import Foundation
import GDDCore
import os

extension VirtualStageManager {
    public func parkGeminiWindow(respectRecallHold: Bool = false) async -> StageOutcome {
        let prefs = reloadStagePrefsIfStored()
        let initialDisplays = displayController.onlineDisplays()
        let initialIsHeadless = viewerDisplays(in: initialDisplays).isEmpty
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame, !initialIsHeadless {
            _ = recordMainScreenWindowFrameIfValid(initialFrame)
        }
        if prefs.backend == .none {
            return outcome(
                ok: respectRecallHold,
                respectRecallHold
                    ? "Skipped automatic park because virtual stage is persistently disabled (backend=none)."
                    : "Virtual stage is persistently disabled (backend=none), run `gdd stage on` to re-enable.",
                code: respectRecallHold ? nil : "STAGE_DISABLED_BY_PREFS",
                state: .backgroundMain)
        }
        if respectRecallHold {
            if degradedReason == "manual_stage_off" {
                return outcome(
                    "Skipped automatic park because virtual stage was manually stopped (stage-off).",
                    state: .backgroundMain)
            }
            if let hold = recallHoldReason {
                return outcome(
                    "Skipped automatic park while primary-display recall hold is active (\(hold)).",
                    state: .pinnedForHuman)
            }
            if !initialIsHeadless && windowPositioner.isGeminiFrontmost() {
                return outcome(
                    "Skipped automatic park because Gemini.app is currently frontmost.",
                    state: Self.isParked(initialFrame, on: effectiveStageDisplay(in: initialDisplays))
                        ? .cloakedOnStage : .foregroundMain)
            }
        }
        recallHoldReason = nil
        let ensureResp = await ensureStage(requestedWindowSize: initialFrame?.size)
        guard ensureResp.ok else { return ensureResp }
        guard let winFrame = windowPositioner.readGeminiWindowFrame() ?? initialFrame else {
            return outcome(
                ok: false,
                "Gemini.app has no accessible main window to park.",
                code: "GEMINI_WINDOW_UNAVAILABLE")
        }
        let liveDisplays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: liveDisplays)
        let liveViewers = viewerDisplays(in: liveDisplays)
        guard let stageDisplay = effectiveStageDisplay(in: liveDisplays) else {
            let fallbackMainID =
                liveViewers.first?.id ?? mainDisplay(in: liveDisplays)?.id ?? expectedMainDisplayID
            return setStage(
                mainID: fallbackMainID,
                lease: .none,
                degraded: .stageBecameMainDisplay,
                msg: "Virtual stage display collided with main display, degraded to keep_behind.")
        }
        if leaseMode == .headlessCanvas {
            noteHeadlessCanvasActivity()
        }
        if Self.isParked(winFrame, on: stageDisplay) {
            return outcome(
                "Gemini.app window is already parked on virtual stage.", state: .cloakedOnStage)
        }
        let parked = await relocateWindow(initialFrame: winFrame, stageFrame: stageDisplay.frame)
        degradedReason = parked ? nil : StageFallbackReason.windowParkVerificationFailed.rawValue
        return outcome(
            ok: parked,
            parked
                ? "Parked and verified Gemini.app window on virtual stage."
                : "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            code: degradedReason,
            state: parked ? .cloakedOnStage : .degradedKeepBehind)
    }

    public func recallGeminiWindow(reason: String? = nil) async -> StageOutcome {
        await bringWindowToMain(summonSource: nil, reason: reason)
    }

    public func summonToMainDisplay(source: String = "summon") async -> StageOutcome {
        await bringWindowToMain(summonSource: source, reason: nil)
    }

    @discardableResult
    public func summonToMainDisplayPreservingRecallHold(source: String) async -> StageOutcome {
        if let existingHold = recallHoldReason {
            return await recallGeminiWindow(reason: existingHold)
        }
        return await summonToMainDisplay(source: source)
    }

    @discardableResult
    public func summonIfFrontmostAndParkedWhileIdle(
        source: String = "foreground_parked_fallback"
    ) async -> StageOutcome? {
        guard activeMode == .virtualStage,
            leaseMode == .isolatedStage,
            !isWindowTransactionInFlight,
            automationState.probeState() == .idle,
            windowPositioner.isGeminiFrontmost()
        else {
            return nil
        }
        let displays = displayController.onlineDisplays()
        guard !viewerDisplays(in: displays).isEmpty,
            let stageDisp = isolatedStage(in: displays),
            let winFrame = windowPositioner.readGeminiWindowFrame()
        else {
            return nil
        }
        let onStage =
            Self.isParked(winFrame, on: stageDisp) || stageDisp.frame.contains(winFrame.center)
        guard onStage else { return nil }
        return await summonToMainDisplayPreservingRecallHold(source: source)
    }

    public func releaseRecallHold(reason: String? = nil) -> StageOutcome {
        if let f = reason?.trimmingCharacters(in: .whitespacesAndNewlines),
            !f.isEmpty,
            let h = recallHoldReason,
            h != f
        {
            return outcome("Recall hold '\(h)' did not match '\(f)', hold retained.")
        }
        recallHoldReason = nil
        return outcome(
            "Released primary-display recall hold.",
            state: statusSnapshot(daemonRunning: daemonPID != nil).isGeminiParked
                ? .cloakedOnStage : resolvedUnparkedState())
    }

    @discardableResult
    public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageOutcome {
        setSleepPaused(false)
        let entryFreezeGeneration = currentTopologyReconfigurationFreezeGeneration
        defer {
            if entryFreezeGeneration != 0 {
                endTopologyReconfigurationFreeze(generation: entryFreezeGeneration)
            }
        }

        var actions: [String] = []
        var displays = displayController.onlineDisplays()
        var viewers = viewerDisplays(in: displays)

        // 1. Handle stage display disappearing externally (e.g. sleep/wake or terminated handle).
        if activeStageDisplayID != nil, activeStage(in: displays) == nil {
            await teardownOwned(mainID: viewers.first?.id)
            actions.append("invalidated_offline_stage")
            displays = displayController.onlineDisplays()
            viewers = viewerDisplays(in: displays)
        }

        // 2. Pure headless (`viewers.isEmpty`): NEVER promote or create a 2nd virtual display!
        //    - No active render demand -> destroy virtual display immediately to 0 displays.
        //    - Active render demand -> keep single display in-place as `1920x1080` `HeadlessCanvas` at `(0, 0)`.
        if viewers.isEmpty {
            if let owned = ownedStageAllocation,
                let stageDisp = displays.first(where: { $0.id == owned.displayID })
            {
                if isLiveRenderDemandActive() {
                    noteHeadlessCanvasActivity()
                    let preWin = windowPositioner.readGeminiWindowFrame()
                    let canvasSize = StageDisplayConstants.headlessCanvasSize
                    let needsResize =
                        abs(stageDisp.frame.width - canvasSize.width) > 1.0
                        || abs(stageDisp.frame.height - canvasSize.height) > 1.0
                    var activeCanvasID: UInt32? = stageDisp.id
                    var didRecreateCanvas = false
                    if needsResize {
                        let resizedOK =
                            (try? displayController.reconfigureVirtualDisplay(
                                token: owned.token,
                                width: Int(canvasSize.width),
                                height: Int(canvasSize.height),
                                refreshRate: 60.0,
                                hiDPI: false)) != nil
                        if resizedOK {
                            await sleepIfNeeded(topologySettleDelayNanoseconds)
                        } else {
                            await teardownOwned(mainID: nil, settle: true)
                            do {
                                let alloc = try displayController.createVirtualDisplay(
                                    VirtualDisplaySpec(
                                        name: StageDisplayConstants.stageDisplayName,
                                        width: Int(canvasSize.width),
                                        height: Int(canvasSize.height),
                                        hiDPI: false,
                                        productID: StageDisplayConstants.gddStageProductID,
                                        vendorID: StageDisplayConstants.gddVendorID,
                                        serialNumber: StageDisplayConstants.gddStageSerialNumber
                                    )
                                )
                                ownedStageAllocation = alloc
                                activeCanvasID = alloc.displayID
                                didRecreateCanvas = true
                            } catch {
                                activeCanvasID = nil
                                _ = await teardownOwned(
                                    mainID: nil,
                                    degraded: .displayConfigurationFailed,
                                    settle: true,
                                    msg: "Headless virtual canvas recreation failed: "
                                        + error.localizedDescription
                                )
                                actions.append("destroyed_unreconfigurable_headless_canvas")
                            }
                        }
                    }
                    if let canvasID = activeCanvasID {
                        try? displayController.configureDisplayTopology(
                            origins: [(canvasID, StagePoint(x: 0, y: 0))],
                            unmirrorDisplayIDs: [canvasID]
                        )
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                        lastAttachedEdge = nil
                        lastHostDisplayID = nil
                        lastCornerMargins = nil
                        _ = setStage(id: canvasID, mainID: nil, lease: .headlessCanvas)
                        if let curWin = windowPositioner.readGeminiWindowFrame() ?? preWin,
                            let liveCanvas = activeStage(in: displayController.onlineDisplays()),
                            !Self.isParked(curWin, on: liveCanvas)
                        {
                            _ = await relocateParkedWindow(from: curWin, toStageFrame: liveCanvas.frame)
                        }
                        actions.append(
                            didRecreateCanvas
                                ? "recreated_headless_canvas" : "transitioned_stage_to_headless_canvas")
                    }
                } else {
                    await teardownOwned(mainID: nil, settle: true)
                    actions.append("destroyed_stage_on_headless_idle")
                }
            } else if activeStageDisplayID != nil {
                _ = setStage(id: nil, mainID: nil, lease: .none, degraded: .stageBecameMainDisplay)
                actions.append("detached_unowned_headless_stage")
            }
            refreshCursorFenceGeometry()
            let joined = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
            return outcome("Reconciled stage topology after '\(reason)' (\(joined)).")
        }

        // 3. External human viewer(s) online (`.physicalViewer` or `.externalVirtualViewer` such as UU Remote):
        if let stageDisp = activeStage(in: displays) {
            let stageID = stageDisp.id
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let onStage = winBefore.map { Self.isWindowOnDisplay($0, stageDisp) } ?? false
            let wasHumanVisible =
                recallHoldReason != nil || windowState == .pinnedForHuman || windowState == .foregroundMain
                || windowPositioner.isGeminiFrontmost()
            let wasParked = !wasHumanVisible && (windowState == .cloakedOnStage || onStage)

            if let owned = ownedStageAllocation, owned.displayID == stageID {
                let targetWinSize = winBefore?.size ?? StageDisplayConstants.defaultWindowSize
                let desiredPlacement = StageTopologyPlanner.resolvePlacement(
                    displays: displays,
                    windowSize: targetWinSize,
                    virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
                    context: currentPlacementContext(for: viewers),
                    ownedStageIDs: ownedDisplayIDSet(),
                    hasActiveRenderDemand: true
                )
                if case .createSingleStage(let targetMain, let desiredSize, let desiredOrigin) =
                    desiredPlacement.action
                {
                    let wasHeadlessCanvas = (leaseMode == .headlessCanvas)
                    let wasMainCollision = stageDisp.isMain || displayController.mainDisplayID() == stageID
                    let wasMirrored =
                        stageDisp.isInMirrorSet
                        || stageDisp.mirrorsDisplayID != 0
                        || viewers.contains(where: { $0.mirrorsDisplayID == stageID || $0.isInMirrorSet })
                    let isOverlapping = viewers.contains(where: { $0.frame.intersects(stageDisp.frame) })
                    let sizeChanged =
                        abs(stageDisp.frame.width - desiredSize.width) > 1.0
                        || abs(stageDisp.frame.height - desiredSize.height) > 1.0
                    let originChanged =
                        abs(stageDisp.frame.x - desiredOrigin.x) > 1.0
                        || abs(stageDisp.frame.y - desiredOrigin.y) > 1.0

                    if wasHeadlessCanvas || wasMainCollision || wasMirrored || isOverlapping
                        || sizeChanged || originChanged
                    {
                        var activeStageID = stageID
                        var didRecreateStage = false
                        var recreateFailure: (StageFallbackReason, String)?
                        if sizeChanged {
                            let resizedOK =
                                (try? displayController.reconfigureVirtualDisplay(
                                    token: owned.token,
                                    width: Int(desiredSize.width),
                                    height: Int(desiredSize.height),
                                    refreshRate: 60.0,
                                    hiDPI: false)) != nil
                            if resizedOK {
                                await sleepIfNeeded(topologySettleDelayNanoseconds)
                            } else {
                                await teardownOwned(
                                    mainID: targetMain.id,
                                    rescue: (onStage, winBefore, viewers),
                                    settle: true
                                )
                                do {
                                    let alloc = try displayController.createVirtualDisplay(
                                        VirtualDisplaySpec(
                                            name: StageDisplayConstants.stageDisplayName,
                                            width: Int(desiredSize.width),
                                            height: Int(desiredSize.height),
                                            hiDPI: false,
                                            productID: StageDisplayConstants.gddStageProductID,
                                            vendorID: StageDisplayConstants.gddVendorID,
                                            serialNumber: StageDisplayConstants.gddStageSerialNumber
                                        )
                                    )
                                    ownedStageAllocation = alloc
                                    activeStageID = alloc.displayID
                                    didRecreateStage = true
                                } catch {
                                    recreateFailure = (
                                        .displayConfigurationFailed,
                                        "Virtual display recreation failed: \(error.localizedDescription)"
                                    )
                                }
                            }
                        }

                        if let fail = recreateFailure {
                            await teardownOwned(
                                mainID: targetMain.id,
                                degraded: fail.0,
                                rescue: (onStage, winBefore, viewers),
                                settle: true,
                                msg: fail.1
                            )
                            actions.append("destroyed_unrelocatable_stage")
                        } else {
                            let normalizeMainToZero = wasHeadlessCanvas || wasMainCollision
                            let effectiveMainOrigin =
                                normalizeMainToZero ? StagePoint(x: 0, y: 0) : targetMain.frame.origin
                            let effectiveStageOrigin =
                                normalizeMainToZero
                                ? StagePoint(
                                    x: desiredOrigin.x - targetMain.frame.origin.x,
                                    y: desiredOrigin.y - targetMain.frame.origin.y)
                                : desiredOrigin

                            if let fail = await configureAndProtectMain(
                                [
                                    (targetMain.id, effectiveMainOrigin),
                                    (activeStageID, effectiveStageOrigin),
                                ],
                                mainID: targetMain.id,
                                mainOrigin: effectiveMainOrigin,
                                stageID: activeStageID,
                                stageOrigin: effectiveStageOrigin
                            ) {
                                await teardownOwned(
                                    mainID: targetMain.id,
                                    degraded: fail.0,
                                    rescue: (onStage, winBefore, viewers),
                                    settle: true,
                                    msg: fail.1
                                )
                                if fail.0 == .usurpedMainDisplayRollback {
                                    actions.append("destroyed_usurping_stage")
                                } else if wasMirrored {
                                    actions.append("destroyed_mirrored_stage")
                                } else {
                                    actions.append("destroyed_unrelocatable_stage")
                                }
                            } else {
                                recordPlacementMetadata(desiredPlacement, fallbackHostID: targetMain.id)
                                _ = setStage(id: activeStageID, mainID: targetMain.id, lease: .isolatedStage)
                                if didRecreateStage {
                                    actions.append("recreated_and_isolated_stage")
                                } else if wasMirrored {
                                    actions.append("unmirrored_and_isolated_stage")
                                } else if wasHeadlessCanvas || wasMainCollision {
                                    actions.append("restored_non_stage_main_display")
                                } else if isOverlapping {
                                    actions.append("relocated_overlapping_stage")
                                } else {
                                    actions.append("migrated_stage_in_place")
                                }
                                let postDisplays = displayController.onlineDisplays()
                                if wasParked,
                                    let rel = isolatedStage(in: postDisplays),
                                    let w = windowPositioner.readGeminiWindowFrame() ?? winBefore
                                {
                                    _ = await relocateParkedWindow(from: w, toStageFrame: rel.frame)
                                } else if onStage && wasHumanVisible {
                                    _ = await rescueToMainIfPossible(
                                        windowPositioner.readGeminiWindowFrame() ?? winBefore,
                                        from: viewerDisplays(in: postDisplays),
                                        excludingOwned: true)
                                }
                            }
                        }
                    } else {
                        recordPlacementMetadata(desiredPlacement, fallbackHostID: targetMain.id)
                        if degradedReason != nil && degradedReason != "manual_stage_off" {
                            degradedReason = nil
                        }
                        _ = setStage(id: stageID, mainID: targetMain.id, lease: .isolatedStage)
                    }
                } else {
                    await teardownOwned(
                        mainID: viewers.first?.id,
                        degraded: .displayConfigurationFailed,
                        rescue: (onStage, winBefore, viewers),
                        settle: true
                    )
                    actions.append("destroyed_unrelocatable_stage")
                }
            } else {
                let overlappedOrMain =
                    stageDisp.isMain
                    || stageDisp.isInMirrorSet
                    || viewers.contains(where: { $0.frame.intersects(stageDisp.frame) })
                if overlappedOrMain {
                    _ = setStage(
                        id: nil,
                        mainID: viewers.first?.id,
                        lease: .none,
                        degraded: stageDisp.isMain ? .stageBecameMainDisplay : nil
                    )
                    actions.append("detached_overlapping_external_stage")
                    if onStage,
                        await rescueToMainIfPossible(winBefore, from: viewers, excludingOwned: true) != nil
                    {
                        actions.append("rescued_from_overlapping_external_stage")
                    }
                }
            }
            displays = displayController.onlineDisplays()
            viewers = viewerDisplays(in: displays)
        } else if degradedReason != nil && degradedReason != "manual_stage_off" && !viewers.isEmpty {
            degradedReason = nil
            if windowState == .degradedKeepBehind {
                windowState = resolvedUnparkedState()
            }
        }

        let onlineFrames = displays.filter {
            let role = $0.reclassified(ownedStageIDs: ownedDisplayIDSet()).role
            return role.isHumanViewer
                || ($0.id == activeStageDisplayID && effectiveStageDisplay(in: displays) != nil)
        }.map(\.frame).filter(\.isValidPositive)

        if let w = windowPositioner.readGeminiWindowFrame(),
            !onlineFrames.isEmpty,
            StageTopologyPlanner.isWindowOffscreen(windowFrame: w, onlineDisplayFrames: onlineFrames),
            let ok = await rescueToMainIfPossible(w, from: viewers, excludingOwned: true)
        {
            actions.append(ok ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
        }
        refreshCursorFenceGeometry()
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        let summary = actions.isEmpty ? "no_change" : actions.joined(separator: ",")
        return outcome("Reconciled stage topology after '\(reason)' (\(summary)).")
    }

    internal func resolvedUnparkedState() -> StageWindowState {
        if recallHoldReason != nil {
            return .pinnedForHuman
        }
        if windowPositioner.isGeminiFrontmost() {
            return .foregroundMain
        }
        return (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
    }

    internal func bringWindowToMain(summonSource: String?, reason: String?) async -> StageOutcome {
        let isSummon = (summonSource != nil)
        let displays = displayController.onlineDisplays()
        let viewers = viewerDisplays(in: displays)
        let isHeadless = viewers.isEmpty

        // Never raise or pop `Gemini.app` to frontmost when pure headless (`viewers.isEmpty`).
        if isHeadless {
            let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
            if !isSummon {
                recallHoldReason = (trimmed?.isEmpty == false) ? trimmed : "manual"
            }
            if let canvas = effectiveStageDisplay(in: displays),
                let curFrame = windowPositioner.readGeminiWindowFrame()
            {
                if !StageTopologyPlanner.isWindowFullyContained(curFrame, within: canvas.frame, inset: 0.0) {
                    _ = await relocateWindow(
                        initialFrame: curFrame,
                        stageFrame: canvas.frame,
                        revealFirst: false)
                }
                return outcome(
                    "Headless environment active, kept Gemini.app window on headless canvas without raising.",
                    state: isSummon ? .backgroundMain : .pinnedForHuman)
            }
            return outcome(
                ok: false,
                "No online human viewer display available in headless environment.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }

        if isSummon {
            automationState.recordHumanSummon()
        }
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = summonSource ?? reason ?? "manual"
        let endState: StageWindowState = isSummon ? .foregroundMain : .pinnedForHuman
        recallHoldReason = isSummon ? nil : ((trimmed?.isEmpty == false) ? trimmed : "manual")
        var currentFrame = windowPositioner.readGeminiWindowFrame()
        if !isSummon, currentFrame == nil {
            return outcome("No open Gemini.app window requires recall.", state: .pinnedForHuman)
        }
        guard
            let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true)
        else {
            return outcome(
                ok: false,
                "No online primary display available.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        if isSummon, currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }
        guard let winFrame = currentFrame else {
            return outcome(
                "Summoned Gemini.app (\(tag)), no open window frame reported yet.", state: .foregroundMain)
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)
        if StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) {
            if isSummon {
                _ = windowPositioner.revealAndRaiseGeminiWindow()
            }
            return outcome(
                isSummon
                    ? "Gemini.app window is already on primary display (\(tag))."
                    : "Recalled and verified Gemini.app window on primary display.",
                state: endState)
        }
        guard
            await relocateWindow(
                initialFrame: winFrame,
                targetMain: targetMain,
                revealFirst: isSummon,
                persistIfUnset: isSummon)
        else {
            return outcome(
                ok: false,
                "Failed to verify Gemini.app window move onto primary display (\(tag)).",
                code: isSummon ? "WINDOW_SUMMON_VERIFICATION_FAILED" : "WINDOW_RECALL_VERIFICATION_FAILED")
        }
        return outcome(
            isSummon
                ? "Summoned Gemini.app window to primary display (\(tag))."
                : "Recalled and verified Gemini.app window on primary display.",
            state: endState)
    }

    internal func relocateWindow(
        initialFrame: StageRect,
        stageFrame: StageRect? = nil,
        targetMain: DisplayInfo? = nil,
        revealFirst: Bool = false,
        syncUnparked: Bool = false,
        persistIfUnset: Bool = false
    ) async -> Bool {
        let bounds = targetMain?.frame ?? stageFrame!
        let inset = (targetMain == nil) ? StageTopologyPlanner.safeWindowInset : 0.0
        let desired: StageRect? = targetMain.map { main in
            let vis =
                windowPositioner.visibleMainDisplayFrame().flatMap {
                    ($0.width > 0 && $0.height > 0 && $0.intersects(main.frame)) ? $0 : nil
                } ?? fallbackVisibleMainFrame(main.frame)
            let sz = StageSize(
                width: min(initialFrame.width, vis.width), height: min(initialFrame.height, vis.height))
            return StageTopologyPlanner.clampFrame(
                lastMainScreenFrame
                    ?? (main.frame.contains(initialFrame.center)
                        ? initialFrame
                        : StageRect(
                            origin: StageTopologyPlanner.computeRecallWindowOrigin(
                                mainFrame: main.frame,
                                windowSize: sz),
                            size: sz)),
                toVisibleMain: vis)
        }
        if let desired {
            transientClampedMainFrame =
                (lastMainScreenFrame != nil
                    && !Self.approximatelyEqual(desired, lastMainScreenFrame!, tolerance: 2.0))
                ? desired : nil
        }
        let resizeMain =
            desired.map {
                abs($0.width - initialFrame.width) > 0.5 || abs($0.height - initialFrame.height) > 0.5
            }
            ?? false
        var topClearance = (desired == nil && bounds.height > 440.0) ? max(inset, 38.0) : inset
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = uptimeNanosecondsProvider()
        }
        var verified = false
        var curSize = initialFrame.size
        if let d = desired,
            abs(d.x - initialFrame.x) <= 1.0,
            abs(d.y - initialFrame.y) <= 1.0,
            StageTopologyPlanner.isWindowFullyContained(initialFrame, within: bounds, inset: 0.0)
        {
            if resizeMain { _ = windowPositioner.setGeminiWindowSize(d.size) }
            if revealFirst { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            verified = true
        }
        for attempt in 0..<maxWindowMoveAttempts where !verified {
            let maxSafe = StageSize(
                width: max(StageWindowPrefsStore.minimumValidWidth, bounds.width - inset * 2.0),
                height: max(StageWindowPrefsStore.minimumValidHeight, bounds.height - topClearance - inset))
            if let d = desired, resizeMain {
                _ = windowPositioner.setGeminiWindowSize(d.size)
            } else if desired == nil,
                curSize.width > maxSafe.width || curSize.height > maxSafe.height,
                windowPositioner.setGeminiWindowSize(
                    StageSize(
                        width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height)))
            {
                curSize = StageSize(
                    width: min(curSize.width, maxSafe.width),
                    height: min(curSize.height, maxSafe.height))
            }
            let targetOrigin: StagePoint
            if let d = desired {
                targetOrigin = d.origin
            } else {
                var parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(
                    stageFrame: bounds, windowSize: curSize)
                let minStageY = bounds.minY + topClearance
                let maxStageY = max(bounds.minY + inset, bounds.maxY - inset - curSize.height)
                if parkOrigin.y < minStageY {
                    parkOrigin.y = min(minStageY, maxStageY)
                }
                targetOrigin = parkOrigin
            }
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if revealFirst && attempt == 0 {
                _ = windowPositioner.revealAndRaiseGeminiWindow()
            }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame() {
                curSize = actual.size
                verified = StageTopologyPlanner.isWindowFullyContained(actual, within: bounds, inset: inset)
                if !verified, desired == nil {
                    let onStageHorizontally = actual.midX >= bounds.minX && actual.midX <= bounds.maxX
                    let observedTop = actual.minY - bounds.minY
                    if onStageHorizontally,
                        observedTop > topClearance,
                        observedTop <= 96.0,
                        observedTop < bounds.height - StageWindowPrefsStore.minimumValidHeight - inset
                    {
                        topClearance = ceil(observedTop)
                    }
                }
            }
        }
        if verified, syncUnparked {
            windowState = resolvedUnparkedState()
        }
        if verified,
            persistIfUnset,
            let desired,
            lastMainScreenFrame == nil,
            StageWindowPrefsStore.isValidMainScreenFrame(desired)
        {
            saveMainFrame(desired)
        }
        return verified
    }

    internal func rescueToMainIfPossible(
        _ win: StageRect?,
        from displays: [DisplayInfo],
        excludingOwned: Bool
    ) async -> Bool? {
        guard let win,
            let targetMain = selectRecallTargetDisplay(
                from: displays, excludingOwnedForTeardown: excludingOwned)
        else {
            return nil
        }
        return await relocateWindow(initialFrame: win, targetMain: targetMain, syncUnparked: true)
    }

    internal func selectRecallTargetDisplay(
        from displays: [DisplayInfo],
        excludingOwnedForTeardown: Bool
    ) -> DisplayInfo? {
        let excluded: Set<UInt32> =
            excludingOwnedForTeardown
            ? ownedDisplayIDSet()
            : []
        let viewers = StageTopologyPlanner.extractViewerDisplays(from: displays, excludingIDs: excluded)
        if let expectedMain = expectedMainDisplayID,
            !excluded.contains(expectedMain),
            let hit = viewers.first(where: { $0.id == expectedMain })
        {
            return hit
        }
        return viewers.first(where: \.isMain) ?? viewers.first
    }

    internal func sleepIfNeeded(_ nanoseconds: UInt64) async {
        if nanoseconds > 0 {
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    }

    internal static func approximatelyEqual(_ a: StageRect, _ b: StageRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance
            && abs(a.y - b.y) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}
