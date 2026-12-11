@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CVirtualDisplayBridge
import Foundation
import GDDCore
import os

extension VirtualStageManager {
    internal func maybeHotUpgradeCursorWallIfTrusted(displays: [DisplayInfo]) {
        guard stagePrefs.cursorWall else { return }
        let (diag, upgrader) = cursorFenceSync.withLock { ($0.wallDiagnostics, $0.upgradeWallIfNeeded) }
        guard diag.backend == .nseventFallback, !diag.isTripped, let upgrader else { return }
        guard readEnvironment(for: displays).axTrusted else { return }
        upgrader()
    }

    nonisolated internal func unregisterFenceSubscriber(
        _ id: UUID, clearingSink: Bool = false
    ) {
        cursorFenceSync.withLock { s in
            _ = s.subscribers.remove(id)
            if clearingSink && s.subscribers.isEmpty {
                s.fastSnapshotSink = nil
                s.upgradeWallIfNeeded = nil
                s.wallDiagnostics = CursorWallDiagnosticState()
            }
        }
    }

    nonisolated internal func registerWallBindings(
        subscriberID: UUID?,
        sink: (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?,
        upgradeIfNeeded: (@Sendable () -> Void)? = nil
    ) {
        cursorFenceSync.withLock { s in
            if let subscriberID { s.subscribers.insert(subscriberID) }
            s.fastSnapshotSink = sink
            s.upgradeWallIfNeeded = upgradeIfNeeded
        }
        refreshCursorFenceGeometry()
    }

    nonisolated internal func updateWallDiagnostics(_ diag: CursorWallDiagnosticState) {
        cursorFenceSync.withLock { $0.wallDiagnostics = diag }
    }

    nonisolated internal func setSleepPaused(_ paused: Bool) {
        cursorFenceSync.withLock { $0.sleepPaused = paused }
        refreshCursorFenceGeometry()
    }

    nonisolated internal var currentFenceGeometry: CursorFenceGeometry? { cursorFenceSync.withLock { $0.geometry } }
    nonisolated internal var currentFastSnapshot: CursorWallFastSnapshot {
        let s = cursorFenceSync.withLock { ($0.geometry, $0.stagePrefs, $0.sleepPaused) }
        return CursorWallFastSnapshot(
            geometry: s.2 ? nil : s.0,
            cursorWallEnabled: s.1.cursorWall && !s.2,
            passthroughHotkey: s.1.passthroughHotkey)
    }
    nonisolated internal var cursorFenceObserverCountForTesting: Int {
        cursorFenceSync.withLock { $0.subscribers.count }
    }

    nonisolated internal func refreshCursorFenceGeometry(adding: UUID? = nil, resetCircuitBreaker: Bool = false) {
        let snap = cursorFenceSync.withLock {
            (
                $0.activeMode, $0.reusedExternalDisplay, $0.stageDisplayID, $0.ownedPrimaryDisplayID,
                $0.expectedMainDisplayID, $0.attachedEdge, $0.hostDisplayID, $0.stagePrefs, $0.sleepPaused,
                $0.generation
            )
        }
        let fresh = computeCursorFenceGeometry(
            activeMode: snap.0, reused: snap.1, stageID: snap.2, ownedPrimaryID: snap.3,
            expectedMainID: snap.4, attachedEdgeHint: snap.5, hostIDHint: snap.6)
        let sinkAndFast = cursorFenceSync.withLock { s -> ((@Sendable (CursorWallFastSnapshot, Bool) -> Void)?, CursorWallFastSnapshot) in
            if let adding { s.subscribers.insert(adding) }
            if s.generation == snap.9 { s.geometry = fresh }
            let fast = CursorWallFastSnapshot(
                geometry: s.sleepPaused ? nil : s.geometry,
                cursorWallEnabled: s.stagePrefs.cursorWall && !s.sleepPaused,
                passthroughHotkey: s.stagePrefs.passthroughHotkey)
            return (s.fastSnapshotSink, fast)
        }
        sinkAndFast.0?(sinkAndFast.1, resetCircuitBreaker)
    }

    private nonisolated func computeCursorFenceGeometry(
        activeMode: StageMode, reused: Bool, stageID: UInt32?, ownedPrimaryID: UInt32?,
        expectedMainID: UInt32?, attachedEdgeHint: StageAttachedEdge?, hostIDHint: UInt32?
    ) -> CursorFenceGeometry? {
        guard activeMode == .virtualStage, !reused, let stageID else { return nil }
        let displays = displayController.onlineDisplays()
        // Pause cursor air-wall when zero real physical displays are online (e.g. headless pair or clamshell transition).
        let physicalDisplays = StageTopologyPlanner.extractPhysicalDisplays(
            from: displays, excludingIDs: Set([stageID, ownedPrimaryID].compactMap { $0 }))
        guard !physicalDisplays.isEmpty,
            let stageDisp = displays.first(where: { $0.id == stageID && !$0.isMain }),
            let mainDisp = physicalDisplays.first(where: \.isMain)
                ?? expectedMainID.flatMap({ id in physicalDisplays.first(where: { $0.id == id }) })
                ?? physicalDisplays.first,
            stageDisp.frame.width > 0, stageDisp.frame.height > 0,
            mainDisp.frame.width > 0, mainDisp.frame.height > 0
        else { return nil }

        let otherPhysFrames = physicalDisplays.compactMap {
            ($0.id != mainDisp.id && $0.frame.width > 0 && $0.frame.height > 0) ? $0.frame : nil
        }
        let allPhysFrames = [mainDisp.frame] + otherPhysFrames
        let inferred = StageTopologyPlanner.inferAttachedEdge(stageFrame: stageDisp.frame, hostFrames: allPhysFrames)
        let hostFrame =
            inferred?.hostFrame
            ?? hostIDHint.flatMap({ hid in physicalDisplays.first(where: { $0.id == hid })?.frame })
            ?? mainDisp.frame
        let edge = inferred?.edge ?? attachedEdgeHint ?? .diagonalCorner
        return CursorFenceGeometry(
            stageFrame: stageDisp.frame, mainFrame: mainDisp.frame,
            otherPhysicalFrames: otherPhysFrames, attachedEdge: edge, hostFrame: hostFrame)
    }

    internal func mainDisplay(in displays: [DisplayInfo]) -> DisplayInfo? {
        displays.first(where: \.isMain) ?? displays.first
    }

    internal func activeStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        activeStageDisplayID.flatMap { id in displays.first(where: { $0.id == id }) }
    }

    internal func isolatedStage(in displays: [DisplayInfo]) -> DisplayInfo? {
        guard displays.count >= 2, let stage = activeStage(in: displays), !stage.isMain,
            stage.id != mainDisplay(in: displays)?.id
        else { return nil }
        return stage
    }

    internal func createStageOnPromotedPrimary(
        _ primaryDisp: DisplayInfo, targetSize: StageSize, wasParked: Bool, winBefore: StageRect?
    ) async -> (created: Bool, outcome: StageOutcome) {
        guard displayController.isVirtualDisplayAvailable else {
            return (
                false,
                setStage(
                    mainID: primaryDisp.id, degraded: .stageBecameMainDisplay,
                    msg:
                        "Virtual stage became sole main display and virtual display API is unavailable; preserved main display and degraded to keep_behind."
                )
            )
        }
        let resolved = StageTopologyPlanner.resolvePlacement(
            displays: [primaryDisp], windowSize: targetSize, preferReuseExternal: false,
            virtualDisplayAvailable: true, context: currentPlacementContext(for: [primaryDisp]))
        let stageSize: StageSize
        let stageOrigin: StagePoint
        let attachedEdge: StageAttachedEdge
        let cornerMargins: StageCornerMargins
        switch resolved.action {
        case .createSingleStage(_, let sz, let orig):
            (stageSize, stageOrigin) = (sz, orig)
            attachedEdge = resolved.attachedEdge ?? .diagonalCorner
            cornerMargins = resolved.cornerMargins ?? StageCornerMargins()
        case .createHeadlessPair(_, let sz, let orig):
            (stageSize, stageOrigin) = (sz, orig)
            attachedEdge = resolved.attachedEdge ?? .diagonalCorner
            cornerMargins = resolved.cornerMargins ?? StageCornerMargins()
        default:
            stageSize = StageTopologyPlanner.computeStageSize(windowSize: targetSize)
            stageOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(
                avoiding: [primaryDisp], fallbackMain: primaryDisp.frame)
            attachedEdge = .diagonalCorner
            cornerMargins = StageCornerMargins()
        }
        let stageSerial =
            (primaryDisp.serialNumber == StageDisplayConstants.gddStageSerialNumber)
            ? (StageDisplayConstants.gddStageSerialNumber &+ 1) : StageDisplayConstants.gddStageSerialNumber
        var createdAlloc: VirtualDisplayAllocation?
        do {
            let alloc = try displayController.createVirtualDisplay(
                VirtualDisplaySpec(
                    name: StageDisplayConstants.stageDisplayName, width: Int(stageSize.width),
                    height: Int(stageSize.height), hiDPI: false, serialNumber: stageSerial))
            createdAlloc = alloc
            if let fail = await configureAndProtectMain(
                [(primaryDisp.id, primaryDisp.frame.origin), (alloc.displayID, stageOrigin)], mainID: primaryDisp.id,
                mainOrigin: primaryDisp.frame.origin, stageID: alloc.displayID, stageOrigin: stageOrigin)
            {
                displayController.destroyVirtualDisplay(token: alloc.token)
                await sleepIfNeeded(topologySettleDelayNanoseconds)
                return (
                    false,
                    setStage(
                        mainID: primaryDisp.id,
                        degraded: fail.0 == .usurpedMainDisplayRollback
                            ? .usurpedMainDisplayRollback : .stageBecameMainDisplay,
                        msg: "Preserved sole main display after 2nd stage creation failed: \(fail.1)")
                )
            }
            ownedStageAllocation = alloc
            lastAttachedEdge = attachedEdge
            lastHostDisplayID = resolved.hostDisplay?.id ?? primaryDisp.id
            lastCornerMargins = cornerMargins
            let res = setStage(
                id: alloc.displayID, mainID: primaryDisp.id,
                msg: "Promoted sole display to primary and created isolated 2nd virtual stage display.")
            if wasParked, let newStage = isolatedStage(in: displayController.onlineDisplays()),
                let curWin = windowPositioner.readGeminiWindowFrame() ?? winBefore
            {
                let moved = await relocateWindow(initialFrame: curWin, stageFrame: newStage.frame)
                if moved {
                    windowState = .cloakedOnStage
                } else {
                    degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
                    windowState = .degradedKeepBehind
                }
                return (
                    true,
                    outcome(
                        ok: moved,
                        moved
                            ? "Promoted sole display to primary and migrated Gemini window to new virtual stage."
                            : "Promoted sole display to primary, but Gemini window migration to virtual stage failed verification.",
                        code: moved ? nil : degradedReason)
                )
            }
            return (true, res)
        } catch {
            if let createdAlloc { displayController.destroyVirtualDisplay(token: createdAlloc.token) }
            return (
                false,
                setStage(
                    mainID: primaryDisp.id, degraded: .stageBecameMainDisplay,
                    msg:
                        "Preserved sole main display after 2nd virtual stage creation failed: \(error.localizedDescription)"
                )
            )
        }
    }

    /// Resolves the remote/headless single-display collision where macOS promotes `GDD Virtual Stage`
    /// into the sole main display (e.g. ToDesk with physical monitor offline): never destroys the sole
    /// online display (which would black-screen remote desktop); instead promotes it in-place to
    /// `ownedPrimaryAllocation` and creates a second isolated diagonal stage, or degrades cleanly to `.keepBehind`.
    internal func resolveStageMainCollision(
        stageDisp: DisplayInfo, displays: [DisplayInfo], targetSize: StageSize, wasParked: Bool, winBefore: StageRect?
    ) async -> (action: String, outcome: StageOutcome) {
        let others = displays.filter { $0.id != stageDisp.id }
        let hasSeparateOwnedPrimary =
            ownedPrimaryAllocation.map { p in others.contains(where: { $0.id == p.displayID }) } ?? false
        if !hasUsableNonOwnedDisplay(in: others), !hasSeparateOwnedPrimary {
            if let owned = ownedStageAllocation, owned.displayID == stageDisp.id {
                if let oldPrimary = ownedPrimaryAllocation, oldPrimary.displayID != owned.displayID {
                    displayController.destroyVirtualDisplay(token: oldPrimary.token)
                }
                ownedPrimaryAllocation = owned
                ownedStageAllocation = nil
            }
            setStage(mainID: stageDisp.id)
            let built = await createStageOnPromotedPrimary(
                stageDisp, targetSize: targetSize, wasParked: wasParked, winBefore: winBefore)
            return (
                built.created
                    ? "promoted_stage_to_primary_and_created_stage" : "preserved_sole_main_degraded_keep_behind",
                built.outcome
            )
        }
        let targetMain =
            expectedMainDisplayID.flatMap { id in
                others.first(where: { $0.id == id && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0) })
            } ?? others.first(where: { !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0) }) ?? others.first!
        var restoredOthers = others
        if let idx = restoredOthers.firstIndex(where: { $0.id == targetMain.id }) {
            restoredOthers[idx].frame.x = 0
            restoredOthers[idx].frame.y = 0
            restoredOthers[idx].isMain = true
        }
        let placement = StageTopologyPlanner.resolvePlacement(
            displays: restoredOthers, windowSize: targetSize, preferReuseExternal: false,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            context: currentPlacementContext(for: restoredOthers))
        let stageOrigin: StagePoint =
            switch placement.action {
            case .createSingleStage(_, let desiredSize, let desiredOrigin):
                {
                    if let ownedStage = ownedStageAllocation, ownedStage.displayID == stageDisp.id,
                        ownedPrimaryAllocation == nil,
                        abs(stageDisp.frame.width - desiredSize.width) > 1.0
                            || abs(stageDisp.frame.height - desiredSize.height) > 1.0
                    {
                        try? displayController.reconfigureVirtualDisplay(
                            token: ownedStage.token, width: Int(desiredSize.width), height: Int(desiredSize.height),
                            refreshRate: 60.0, hiDPI: false)
                    }
                    return desiredOrigin
                }()
            default:
                StageTopologyPlanner.computeDiagonalStageOrigin(
                    avoiding: restoredOthers,
                    fallbackMain: StageRect(origin: StagePoint(x: 0, y: 0), size: targetMain.frame.size))
            }
        if await configureAndProtectMain(
            [(targetMain.id, StagePoint(x: 0, y: 0)), (stageDisp.id, stageOrigin)], mainID: targetMain.id,
            mainOrigin: StagePoint(x: 0, y: 0), stageID: stageDisp.id, stageOrigin: stageOrigin) == nil
        {
            lastAttachedEdge = placement.attachedEdge
            lastHostDisplayID = placement.hostDisplay?.id ?? targetMain.id
            lastCornerMargins = placement.cornerMargins
            var res = setStage(
                id: stageDisp.id, mainID: targetMain.id, reused: reusedExternalDisplay,
                msg: "Restored primary display and kept virtual stage isolated.")
            if wasParked, let newStage = isolatedStage(in: displayController.onlineDisplays()),
                let curWin = windowPositioner.readGeminiWindowFrame() ?? winBefore
            {
                let moved = await relocateWindow(initialFrame: curWin, stageFrame: newStage.frame)
                if !moved { degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue }
                res = outcome(
                    ok: moved,
                    moved
                        ? "Restored primary display and kept Gemini window parked on virtual stage."
                        : "Restored primary display, but Gemini window move onto virtual stage failed verification.",
                    code: moved ? nil : degradedReason, state: moved ? .cloakedOnStage : .degradedKeepBehind)
            }
            return ("restored_non_stage_main_display", res)
        }
        if ownedStageAllocation?.displayID == stageDisp.id {
            let out = await teardownOwned(
                mainID: targetMain.id, degraded: .usurpedMainDisplayRollback, rescue: (wasParked, winBefore, others),
                settle: true,
                preserveOwnedPrimary: !hasUsableNonOwnedDisplay(in: displays) && ownedPrimaryAllocation != nil,
                msg: "Stage usurped main display and could not restore primary; rolled back owned stage.")
            return ("destroyed_usurping_stage", out)
        }
        if wasParked { _ = await rescueToMainIfPossible(winBefore, from: others, excludingOwned: false) }
        return (
            "detached_main_colliding_external_stage",
            setStage(
                mainID: targetMain.id, degraded: .stageBecameMainDisplay,
                msg: "External stage became main display; detached and degraded to keep_behind.")
        )
    }

    internal func primaryOrRecallMain(in displays: [DisplayInfo]) -> DisplayInfo? {
        selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) ?? displays.first(where: \.isMain)
    }

    internal static func isParked(_ win: StageRect?, on stage: DisplayInfo?) -> Bool {
        (win != nil && stage != nil)
            && StageTopologyPlanner.isWindowFullyContained(
                win!, within: stage!.frame, inset: StageTopologyPlanner.safeWindowInset)
    }

    internal static func isWindowOnDisplay(_ win: StageRect, _ disp: DisplayInfo) -> Bool {
        StageTopologyPlanner.isWindowFullyContained(
            win, within: disp.frame, inset: StageTopologyPlanner.safeWindowInset) || disp.frame.intersects(win)
    }

    @discardableResult internal func saveMainFrame(_ frame: StageRect) -> Bool {
        transientClampedMainFrame = nil
        lastMainScreenFrame = frame
        _ = prefsStore?.saveLastMainScreenFrame(frame)
        return true
    }

    internal func outcome(
        ok: Bool = true, _ message: String? = nil, code: String? = nil, state: StageWindowState? = nil,
        running: Bool? = nil
    ) -> StageOutcome {
        if let state { windowState = state }
        return StageOutcome(
            ok: ok, status: statusSnapshot(daemonRunning: running ?? (daemonPID != nil)), message: message,
            errorCode: code)
    }

    @discardableResult internal func setStage(
        id: UInt32? = nil, mainID: UInt32?, reused: Bool = false, degraded: StageFallbackReason? = nil,
        clearHold: Bool = false, msg: String? = nil
    ) -> StageOutcome {
        let mode: StageMode = (id != nil) ? .virtualStage : .keepBehind
        let isReused = (id != nil && reused)
        activeStageDisplayID = id
        expectedMainDisplayID = mainID
        reusedExternalDisplay = isReused
        activeMode = mode
        if id != nil {
            degradedReason = nil
            windowState = windowState == .degradedKeepBehind ? .backgroundMain : windowState
        } else {
            lastAttachedEdge = nil
            lastHostDisplayID = nil
            lastCornerMargins = nil
            if let degraded {
                recallHoldReason = clearHold ? nil : recallHoldReason
                degradedReason = degraded.rawValue
                windowState = .degradedKeepBehind
            } else if clearHold {
                recallHoldReason = nil
                degradedReason = nil
            }
            if windowState == .cloakedOnStage {
                windowState = (degraded != nil) ? .degradedKeepBehind : resolvedUnparkedState()
            }
        }
        let ownedPrimaryID = ownedPrimaryAllocation?.displayID
        let edgeHint = lastAttachedEdge
        let hostHint = lastHostDisplayID
        let marginsHint = lastCornerMargins
        let curPrefs = stagePrefs
        cursorFenceSync.withLock {
            $0.generation = $0.generation &+ 1
            $0.activeMode = mode
            $0.reusedExternalDisplay = isReused
            $0.stageDisplayID = id
            $0.ownedPrimaryDisplayID = ownedPrimaryID
            $0.expectedMainDisplayID = mainID
            $0.attachedEdge = edgeHint
            $0.hostDisplayID = hostHint
            $0.cornerMargins = marginsHint
            $0.stagePrefs = curPrefs
        }
        refreshCursorFenceGeometry()
        return (msg != nil)
            ? outcome(ok: degraded == nil, msg, code: degraded?.rawValue) : StageOutcome(ok: degraded == nil)
    }

    internal func configureAndProtectMain(
        _ origins: [(displayID: UInt32, origin: StagePoint)], mainID: UInt32, mainOrigin: StagePoint, stageID: UInt32,
        stageOrigin: StagePoint
    ) async -> (StageFallbackReason, String)? {
        do { try displayController.configureDisplayOrigins(origins) } catch {
            return (.displayConfigurationFailed, "Display origin configuration failed: \(error.localizedDescription)")
        }
        await sleepIfNeeded(topologySettleDelayNanoseconds)
        for _ in 0..<maxMainDisplayCorrections where displayController.mainDisplayID() != mainID {
            try? displayController.configureDisplayOrigins([
                (mainID, StagePoint(x: 0, y: 0)),
                (stageID, StagePoint(x: stageOrigin.x - mainOrigin.x, y: stageOrigin.y - mainOrigin.y)),
            ])
            await sleepIfNeeded(topologySettleDelayNanoseconds)
        }
        return displayController.mainDisplayID() == mainID
            ? nil : (.usurpedMainDisplayRollback, "Virtual stage usurped main display, rolled back immediately.")
    }

    @discardableResult internal func teardownOwned(
        mainID: UInt32?, degraded: StageFallbackReason? = nil, clearHold: Bool = false,
        rescue: (wasParked: Bool, fallback: StageRect?, candidates: [DisplayInfo])? = nil,
        restorePlaceholders: [DisplayInfo] = [], settle: Bool = false, preserveOwnedPrimary: Bool = false,
        msg: String? = nil
    ) async -> StageOutcome {
        let preservedID = preserveOwnedPrimary ? ownedPrimaryAllocation?.displayID : nil
        if let r = rescue, r.wasParked {
            let preferred =
                preservedID.flatMap { id in r.candidates.first(where: { $0.id == id }).map { [$0] } } ?? r.candidates
            _ = await rescueToMainIfPossible(
                windowPositioner.readGeminiWindowFrame() ?? r.fallback, from: preferred,
                excludingOwned: !preserveOwnedPrimary)
        }
        if preserveOwnedPrimary {
            if let stageToken = ownedStageAllocation?.token {
                displayController.destroyVirtualDisplay(token: stageToken)
            }
            ownedStageAllocation = nil
            if let preservedID, displayController.mainDisplayID() != preservedID {
                try? displayController.configureDisplayOrigins([(preservedID, StagePoint(x: 0, y: 0))])
            }
        } else {
            [ownedStageAllocation?.token, ownedPrimaryAllocation?.token].compactMap { $0 }.forEach {
                displayController.destroyVirtualDisplay(token: $0)
            }
            ownedStageAllocation = nil
            ownedPrimaryAllocation = nil
            if !restorePlaceholders.isEmpty {
                try? displayController.configureDisplayOrigins(restorePlaceholders.map { ($0.id, $0.frame.origin) })
            }
        }
        if settle { await sleepIfNeeded(topologySettleDelayNanoseconds) }
        return setStage(mainID: preservedID ?? mainID, degraded: degraded, clearHold: clearHold, msg: msg)
    }
}
