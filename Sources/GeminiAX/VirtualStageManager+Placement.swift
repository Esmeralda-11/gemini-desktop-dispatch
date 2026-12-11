@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CVirtualDisplayBridge
import Foundation
import GDDCore
import os

extension VirtualStageManager {
    public func parkGeminiWindow(respectRecallHold: Bool = false, visibleAreaRatio: Double? = nil) async -> StageOutcome
    {
        let prefs = reloadStagePrefsIfStored()
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame { _ = recordMainScreenWindowFrameIfValid(initialFrame) }
        if prefs.backend == .none {
            return outcome(
                ok: respectRecallHold,
                respectRecallHold
                    ? "Skipped automatic park because virtual stage is persistently disabled (backend=none)."
                    : "Virtual stage is persistently disabled (backend=none); run `gdd stage on` to re-enable.",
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
            if windowPositioner.isGeminiFrontmost() {
                return outcome(
                    "Skipped automatic park because Gemini.app is currently frontmost.",
                    state: Self.isParked(initialFrame, on: isolatedStage(in: displayController.onlineDisplays()))
                        ? .cloakedOnStage : .foregroundMain)
            }
            if let ratio = visibleAreaRatio, ratio >= Self.sideBySideVisibleRatioThreshold, let cur = initialFrame,
                primaryOrRecallMain(in: displayController.onlineDisplays())?.frame.contains(cur.center) == true
            {
                return outcome(
                    String(
                        format: "Skipped automatic park for side-by-side reference (visibleAreaRatio=%.2f >= %.2f).",
                        ratio, Self.sideBySideVisibleRatioThreshold), state: .backgroundMain)
            }
        }
        recallHoldReason = nil
        let ensureResp = await ensureStage(requestedWindowSize: initialFrame?.size)
        guard ensureResp.ok else { return ensureResp }
        guard let winFrame = windowPositioner.readGeminiWindowFrame() ?? initialFrame else {
            return outcome(
                ok: false, "Gemini.app has no accessible main window to park.", code: "GEMINI_WINDOW_UNAVAILABLE")
        }
        let liveDisplays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: liveDisplays)
        let liveMain = mainDisplay(in: liveDisplays)
        guard let stageDisplay = isolatedStage(in: liveDisplays), !stageDisplay.isMain, stageDisplay.id != liveMain?.id,
            liveDisplays.count >= 2
        else {
            return setStage(
                mainID: liveMain?.id ?? expectedMainDisplayID, degraded: .stageBecameMainDisplay,
                msg: "Virtual stage display collided with main display; degraded to keep_behind.")
        }
        if Self.isParked(winFrame, on: stageDisplay) {
            return outcome("Gemini.app window is already parked on virtual stage.", state: .cloakedOnStage)
        }
        let parked = await relocateWindow(initialFrame: winFrame, stageFrame: stageDisplay.frame)
        degradedReason = parked ? nil : StageFallbackReason.windowParkVerificationFailed.rawValue
        return outcome(
            ok: parked,
            parked
                ? "Parked and verified Gemini.app window on virtual stage."
                : "WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.",
            code: degradedReason, state: parked ? .cloakedOnStage : .degradedKeepBehind)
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
            !isWindowTransactionInFlight,
            automationState.probeState() == .idle,
            windowPositioner.isGeminiFrontmost()
        else { return nil }
        let displays = displayController.onlineDisplays()
        guard let stageDisp = isolatedStage(in: displays),
            let winFrame = windowPositioner.readGeminiWindowFrame()
        else { return nil }
        let onStage = Self.isParked(winFrame, on: stageDisp) || stageDisp.frame.contains(winFrame.center)
        guard onStage else { return nil }
        if let existingHold = recallHoldReason {
            return await recallGeminiWindow(reason: existingHold)
        }
        return await summonToMainDisplay(source: source)
    }

    public func releaseRecallHold(reason: String? = nil) -> StageOutcome {
        if let f = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty, let h = recallHoldReason, h != f
        {
            return outcome("Recall hold '\(h)' did not match '\(f)', hold retained.")
        }
        recallHoldReason = nil
        return outcome(
            "Released primary-display recall hold.",
            state: statusSnapshot(daemonRunning: daemonPID != nil).isGeminiParked
                ? .cloakedOnStage : resolvedUnparkedState())
    }

    @discardableResult public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageOutcome {
        setSleepPaused(false)
        var actions: [String] = []
        var displays = displayController.onlineDisplays()
        if activeStageDisplayID != nil, activeStage(in: displays) == nil {
            if let ownedPrimary = ownedPrimaryAllocation, !hasUsableNonOwnedDisplay(in: displays),
                let pDisp = displays.first(where: { $0.id == ownedPrimary.displayID })
            {
                if let staleStage = ownedStageAllocation {
                    displayController.destroyVirtualDisplay(token: staleStage.token)
                }
                ownedStageAllocation = nil
                setStage(mainID: pDisp.id, degraded: .stageBecameMainDisplay)
            } else {
                await teardownOwned(
                    mainID: expectedMainDisplayID,
                    preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil)
            }
            actions = ["invalidated_offline_stage"]
            displays = displayController.onlineDisplays()
        }
        if let stageDisp = activeStage(in: displays), isolatedStage(in: displays) == nil {
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let wasParked = shouldTreatWindowAsParked(winFrame: winBefore, on: stageDisp)
            let resolved = await resolveStageMainCollision(
                stageDisp: stageDisp, displays: displays,
                targetSize: winBefore?.size ?? StageDisplayConstants.defaultWindowSize, wasParked: wasParked,
                winBefore: winBefore)
            actions.append(resolved.action)
            displays = displayController.onlineDisplays()
        }
        if let ownedPrimary = ownedPrimaryAllocation {
            let physicalOthers = displays.filter {
                $0.id != ownedPrimary.displayID && $0.id != activeStageDisplayID
                    && $0.id != ownedStageAllocation?.displayID
                    && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
            }
            if let preferredPhysical = physicalOthers.first(where: \.isMain) ?? physicalOthers.first(where: \.isBuiltin)
                ?? physicalOthers.first
            {
                let pDispBefore = displays.first(where: { $0.id == ownedPrimary.displayID })
                let stageBefore = isolatedStage(in: displays)
                let winBeforePromote = windowPositioner.readGeminiWindowFrame()
                let wasOnOwnedPrimary =
                    winBeforePromote.map { w in
                        (pDispBefore.map { Self.isWindowOnDisplay(w, $0) } ?? false)
                            && !(stageBefore.map { Self.isWindowOnDisplay(w, $0) } ?? false)
                    } ?? false
                if pDispBefore?.isMain == true || displayController.mainDisplayID() == ownedPrimary.displayID {
                    let origins =
                        [(preferredPhysical.id, StagePoint(x: 0, y: 0))]
                        + (pDispBefore != nil
                            ? [
                                (
                                    ownedPrimary.displayID,
                                    StagePoint(x: max(1920.0, preferredPhysical.frame.width), y: 0)
                                )
                            ] : [])
                    try? displayController.configureDisplayOrigins(origins)
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                    for _ in 0..<maxMainDisplayCorrections
                    where displayController.mainDisplayID() == ownedPrimary.displayID {
                        try? displayController.configureDisplayOrigins(origins)
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                    }
                }
                let liveMainID = displayController.mainDisplayID()
                if liveMainID != ownedPrimary.displayID {
                    let postDisplays = displayController.onlineDisplays()
                    let refreshedPhysical = postDisplays.filter {
                        $0.id != ownedPrimary.displayID && $0.id != activeStageDisplayID
                            && $0.id != ownedStageAllocation?.displayID
                            && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
                    }
                    if let curWin = windowPositioner.readGeminiWindowFrame() ?? winBeforePromote,
                        (wasOnOwnedPrimary
                            || (postDisplays.first(where: { $0.id == ownedPrimary.displayID }).map {
                                Self.isWindowOnDisplay(curWin, $0)
                            } ?? false)), !refreshedPhysical.isEmpty
                    {
                        _ = await rescueToMainIfPossible(curWin, from: refreshedPhysical, excludingOwned: true)
                    }
                    displayController.destroyVirtualDisplay(token: ownedPrimary.token)
                    let newMainID =
                        refreshedPhysical.first(where: { $0.id == liveMainID })?.id ?? refreshedPhysical.first(
                            where: \.isMain)?.id ?? refreshedPhysical.first?.id ?? preferredPhysical.id
                    ownedPrimaryAllocation = nil
                    expectedMainDisplayID = newMainID
                    cursorFenceSync.withLock {
                        $0.generation = $0.generation &+ 1
                        $0.ownedPrimaryDisplayID = nil
                        $0.expectedMainDisplayID = newMainID
                    }
                    if degradedReason != nil, degradedReason != "manual_stage_off" {
                        degradedReason = nil
                        if windowState == .degradedKeepBehind { windowState = resolvedUnparkedState() }
                    }
                    actions.append("retired_promoted_primary_after_physical_reconnect")
                    displays = displayController.onlineDisplays()
                }
            }
        }
        if let stageDisp = isolatedStage(in: displays) {
            let stageID = stageDisp.id
            let others = displays.filter { $0.id != stageID }
            let isOverlapping = others.contains(where: { $0.frame.intersects(stageDisp.frame) })
            let winBefore = windowPositioner.readGeminiWindowFrame()
            let onStage = winBefore.map { Self.isWindowOnDisplay($0, stageDisp) } ?? false
            let wasParked = shouldTreatWindowAsParked(winFrame: winBefore, on: stageDisp) && onStage

            if let ownedStage = ownedStageAllocation, ownedStage.displayID == stageID {
                let targetWinSize = winBefore?.size ?? StageDisplayConstants.defaultWindowSize
                let nonOwned = displays.filter {
                    $0.id != stageID && $0.id != ownedPrimaryAllocation?.displayID
                }
                let placementHosts: [DisplayInfo] =
                    if hasUsableNonOwnedDisplay(in: nonOwned) {
                        nonOwned
                    } else if let primaryAlloc = ownedPrimaryAllocation,
                        let primaryDisp = displays.first(where: { $0.id == primaryAlloc.displayID })
                    {
                        [primaryDisp]
                    } else {
                        nonOwned
                    }
                let desiredPlacement = StageTopologyPlanner.resolvePlacement(
                    displays: placementHosts, windowSize: targetWinSize, preferReuseExternal: false,
                    virtualDisplayAvailable: true,
                    context: currentPlacementContext(for: placementHosts))
                let migrationTarget: (mainID: UInt32, mainOrigin: StagePoint, size: StageSize, origin: StagePoint)? =
                    switch desiredPlacement.action {
                    case .createSingleStage(let mainDisp, let sz, let orig):
                        (mainDisp.id, mainDisp.frame.origin, sz, orig)
                    case .createHeadlessPair(_, let sz, let orig):
                        (ownedPrimaryAllocation?.displayID ?? expectedMainDisplayID ?? others.first?.id).map {
                            ($0, StagePoint(x: 0, y: 0), sz, orig)
                        }
                    default: nil
                    }
                if let mt = migrationTarget {
                    let sizeChanged =
                        abs(stageDisp.frame.width - mt.size.width) > 1.0
                        || abs(stageDisp.frame.height - mt.size.height) > 1.0
                    let originChanged =
                        abs(stageDisp.frame.x - mt.origin.x) > 1.0 || abs(stageDisp.frame.y - mt.origin.y) > 1.0
                    if isOverlapping || sizeChanged || originChanged {
                        if sizeChanged {
                            try? displayController.reconfigureVirtualDisplay(
                                token: ownedStage.token, width: Int(mt.size.width),
                                height: Int(mt.size.height), refreshRate: 60.0, hiDPI: false)
                            await sleepIfNeeded(topologySettleDelayNanoseconds)
                        }
                        if let fail = await configureAndProtectMain(
                            [(mt.mainID, mt.mainOrigin), (stageID, mt.origin)],
                            mainID: mt.mainID, mainOrigin: mt.mainOrigin,
                            stageID: stageID, stageOrigin: mt.origin)
                        {
                            if isOverlapping || fail.0 == .usurpedMainDisplayRollback {
                                await teardownOwned(
                                    mainID: expectedMainDisplayID, degraded: fail.0,
                                    rescue: (onStage, winBefore, others), settle: true,
                                    preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays)
                                        && ownedPrimaryAllocation != nil)
                                actions.append(
                                    fail.0 == .usurpedMainDisplayRollback
                                        ? "destroyed_usurping_stage" : "destroyed_unrelocatable_stage")
                            }
                        } else {
                            lastAttachedEdge = desiredPlacement.attachedEdge
                            lastHostDisplayID = desiredPlacement.hostDisplay?.id ?? mt.mainID
                            lastCornerMargins = desiredPlacement.cornerMargins
                            let syncedEdge = lastAttachedEdge
                            let syncedHost = lastHostDisplayID
                            cursorFenceSync.withLock {
                                $0.generation = $0.generation &+ 1
                                $0.attachedEdge = syncedEdge
                                $0.hostDisplayID = syncedHost
                            }
                            actions.append(isOverlapping ? "relocated_overlapping_stage" : "migrated_stage_in_place")
                            if wasParked, let rel = activeStage(in: displayController.onlineDisplays()),
                                let w = windowPositioner.readGeminiWindowFrame() ?? winBefore
                            {
                                let moved = await relocateWindow(initialFrame: w, stageFrame: rel.frame)
                                if moved {
                                    windowState = .cloakedOnStage
                                } else {
                                    degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
                                    windowState = .degradedKeepBehind
                                }
                            }
                        }
                    } else {
                        lastAttachedEdge = desiredPlacement.attachedEdge
                        lastHostDisplayID = desiredPlacement.hostDisplay?.id ?? mt.mainID
                        lastCornerMargins = desiredPlacement.cornerMargins
                    }
                } else if isOverlapping {
                    await teardownOwned(
                        mainID: expectedMainDisplayID, degraded: .displayConfigurationFailed,
                        rescue: (onStage, winBefore, others), settle: true,
                        preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil)
                    actions.append("destroyed_unrelocatable_stage")
                }
            } else if isOverlapping {
                if ownedStageAllocation?.displayID == stageID,
                    let mainDisp = others.first(where: \.isMain) ?? others.first
                {
                    let newOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
                        avoiding: others, fallbackMain: mainDisp.frame)
                    if let fail = await configureAndProtectMain(
                        [(mainDisp.id, mainDisp.frame.origin), (stageID, newOrigin)], mainID: mainDisp.id,
                        mainOrigin: mainDisp.frame.origin, stageID: stageID, stageOrigin: newOrigin)
                    {
                        await teardownOwned(
                            mainID: expectedMainDisplayID, degraded: fail.0, rescue: (onStage, winBefore, others),
                            settle: true,
                            preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays)
                                && ownedPrimaryAllocation != nil)
                        actions.append(
                            fail.0 == .usurpedMainDisplayRollback
                                ? "destroyed_usurping_stage" : "destroyed_unrelocatable_stage")
                    } else {
                        actions.append("relocated_overlapping_stage")
                        if wasParked, let rel = activeStage(in: displayController.onlineDisplays()),
                            let w = windowPositioner.readGeminiWindowFrame()
                        {
                            let moved = await relocateWindow(initialFrame: w, stageFrame: rel.frame)
                            if moved {
                                windowState = .cloakedOnStage
                            } else {
                                degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
                                windowState = .degradedKeepBehind
                            }
                        }
                    }
                } else {
                    setStage(mainID: expectedMainDisplayID)
                    actions.append("detached_overlapping_external_stage")
                    if onStage, await rescueToMainIfPossible(winBefore, from: others, excludingOwned: false) != nil {
                        actions.append("rescued_from_overlapping_external_stage")
                    }
                }
            }
            displays = displayController.onlineDisplays()
        }
        let onlineFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        if let w = windowPositioner.readGeminiWindowFrame(), !onlineFrames.isEmpty,
            StageTopologyPlanner.isWindowOffscreen(windowFrame: w, onlineDisplayFrames: onlineFrames),
            let ok = await rescueToMainIfPossible(w, from: displays, excludingOwned: false)
        {
            actions.append(ok ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
        }
        refreshCursorFenceGeometry()
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        return outcome(
            "Reconciled stage topology after '\(reason)' (\(actions.isEmpty ? "no_change" : actions.joined(separator: ",")))."
        )
    }

    internal func resolvedUnparkedState() -> StageWindowState {
        (recallHoldReason != nil)
            ? .pinnedForHuman
            : (windowPositioner.isGeminiFrontmost()
                ? .foregroundMain : ((degradedReason != nil) ? .degradedKeepBehind : .backgroundMain))
    }

    internal func bringWindowToMain(summonSource: String?, reason: String?) async -> StageOutcome {
        let isSummon = (summonSource != nil)
        if isSummon {
            automationState.recordHumanSummon()
        } else {
            automationState.preemptBackgroundCleanup()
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
            let targetMain = selectRecallTargetDisplay(
                from: displayController.onlineDisplays(), excludingOwnedForTeardown: false)
        else {
            return outcome(
                ok: false, "No online primary display available.",
                code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        if isSummon, currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }
        guard let winFrame = currentFrame else {
            return outcome("Summoned Gemini.app (\(tag)), no open window frame reported yet.", state: .foregroundMain)
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)
        if StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) {
            if isSummon { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            return outcome(
                isSummon
                    ? "Gemini.app window is already on primary display (\(tag))."
                    : "Recalled and verified Gemini.app window on primary display.", state: endState)
        }
        guard
            await relocateWindow(
                initialFrame: winFrame, targetMain: targetMain, revealFirst: isSummon, persistIfUnset: isSummon)
        else {
            return outcome(
                ok: false, "Failed to verify Gemini.app window move onto primary display (\(tag)).",
                code: isSummon ? "WINDOW_SUMMON_VERIFICATION_FAILED" : "WINDOW_RECALL_VERIFICATION_FAILED")
        }
        return outcome(
            isSummon
                ? "Summoned Gemini.app window to primary display (\(tag))."
                : "Recalled and verified Gemini.app window on primary display.", state: endState)
    }

    internal func relocateWindow(
        initialFrame: StageRect, stageFrame: StageRect? = nil, targetMain: DisplayInfo? = nil,
        revealFirst: Bool = false, syncUnparked: Bool = false, persistIfUnset: Bool = false
    ) async -> Bool {
        let bounds = targetMain?.frame ?? stageFrame!
        let inset = (targetMain == nil) ? StageTopologyPlanner.safeWindowInset : 0.0
        let desired: StageRect? = targetMain.map { main in
            let vis =
                windowPositioner.visibleMainDisplayFrame().flatMap {
                    ($0.width > 0 && $0.height > 0 && $0.intersects(main.frame)) ? $0 : nil
                } ?? fallbackVisibleMainFrame(main.frame)
            let sz = StageSize(width: min(initialFrame.width, vis.width), height: min(initialFrame.height, vis.height))
            return StageTopologyPlanner.clampFrame(
                lastMainScreenFrame
                    ?? (main.frame.contains(initialFrame.center)
                        ? initialFrame
                        : StageRect(
                            origin: StageTopologyPlanner.computeRecallWindowOrigin(
                                mainFrame: main.frame, windowSize: sz), size: sz)),
                toVisibleMain: vis)
        }
        if let desired {
            transientClampedMainFrame =
                (lastMainScreenFrame != nil && !Self.approximatelyEqual(desired, lastMainScreenFrame!, tolerance: 2.0))
                ? desired : nil
        }
        let resizeMain =
            desired.map { abs($0.width - initialFrame.width) > 0.5 || abs($0.height - initialFrame.height) > 0.5 }
            ?? false
        var topClearance = (desired == nil && bounds.height > 440.0) ? max(inset, 38.0) : inset
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = DispatchTime.now().uptimeNanoseconds
        }
        var verified = false
        var curSize = initialFrame.size
        if let d = desired, abs(d.x - initialFrame.x) <= 1.0, abs(d.y - initialFrame.y) <= 1.0,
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
            } else if desired == nil, curSize.width > maxSafe.width || curSize.height > maxSafe.height,
                windowPositioner.setGeminiWindowSize(
                    StageSize(width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height)))
            {
                curSize = StageSize(
                    width: min(curSize.width, maxSafe.width), height: min(curSize.height, maxSafe.height))
            }
            let targetOrigin: StagePoint
            if let d = desired {
                targetOrigin = d.origin
            } else {
                var parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(stageFrame: bounds, windowSize: curSize)
                let minStageY = bounds.minY + topClearance
                let maxStageY = max(bounds.minY + inset, bounds.maxY - inset - curSize.height)
                if parkOrigin.y < minStageY {
                    parkOrigin.y = min(minStageY, maxStageY)
                }
                targetOrigin = parkOrigin
            }
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if revealFirst && attempt == 0 { _ = windowPositioner.revealAndRaiseGeminiWindow() }
            await sleepIfNeeded(moveVerifyDelayNanoseconds)
            if let actual = windowPositioner.readGeminiWindowFrame() {
                curSize = actual.size
                verified = StageTopologyPlanner.isWindowFullyContained(actual, within: bounds, inset: inset)
                if !verified, desired == nil {
                    let onStageHorizontally = actual.midX >= bounds.minX && actual.midX <= bounds.maxX
                    let observedTop = actual.minY - bounds.minY
                    if onStageHorizontally, observedTop > topClearance, observedTop <= 96.0,
                        observedTop < bounds.height - StageWindowPrefsStore.minimumValidHeight - inset
                    {
                        topClearance = ceil(observedTop)
                    }
                }
            }
        }
        if verified, syncUnparked { windowState = resolvedUnparkedState() }
        if verified, persistIfUnset, let desired, lastMainScreenFrame == nil,
            StageWindowPrefsStore.isValidMainScreenFrame(desired)
        {
            saveMainFrame(desired)
        }
        return verified
    }

    internal func rescueToMainIfPossible(_ win: StageRect?, from displays: [DisplayInfo], excludingOwned: Bool) async
        -> Bool?
    {
        guard let win,
            let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: excludingOwned)
        else { return nil }
        return await relocateWindow(initialFrame: win, targetMain: targetMain, syncUnparked: true)
    }

    internal func selectRecallTargetDisplay(from displays: [DisplayInfo], excludingOwnedForTeardown: Bool)
        -> DisplayInfo?
    {
        let excluded = Set(
            [
                activeStageDisplayID, ownedStageAllocation?.displayID,
                excludingOwnedForTeardown ? ownedPrimaryAllocation?.displayID : nil,
            ].compactMap { $0 })
        if let expectedMain = expectedMainDisplayID, !excluded.contains(expectedMain),
            let hit = displays.first(where: { $0.id == expectedMain })
        {
            return hit
        }
        return displays.first(where: { $0.isMain && !excluded.contains($0.id) }) ?? displays.first(where: {
            !excluded.contains($0.id) && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
        }) ?? (excludingOwnedForTeardown ? nil : displays.first(where: \.isMain))
    }

    internal func sleepIfNeeded(_ nanoseconds: UInt64) async {
        if nanoseconds > 0 { try? await Task.sleep(nanoseconds: nanoseconds) }
    }

    internal static func approximatelyEqual(_ a: StageRect, _ b: StageRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}
