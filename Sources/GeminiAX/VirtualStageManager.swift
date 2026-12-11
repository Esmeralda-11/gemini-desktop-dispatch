@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import CVirtualDisplayBridge
import Foundation
import GDDCore
import os

/// Manages the adaptive corner-avoiding virtual stage display (`GDD Virtual Stage`), headless primary display pair,
/// anti-usurpation main-display protection, 30ms verified window parking, and `CGEventTap` cursor air-wall.
public actor VirtualStageManager: StageControlling {
    internal struct CursorFenceSyncState: Sendable {
        var activeMode: StageMode = .keepBehind, reusedExternalDisplay = false, stageDisplayID: UInt32?,
            ownedPrimaryDisplayID: UInt32?, expectedMainDisplayID: UInt32?, generation: UInt64 = 0,
            geometry: CursorFenceGeometry?, subscribers: Set<UUID> = []
        var attachedEdge: StageAttachedEdge?, hostDisplayID: UInt32?, cornerMargins: StageCornerMargins?
        var stagePrefs = StageUserPrefs(updatedAtMs: 0), sleepPaused = false
        var wallDiagnostics = CursorWallDiagnosticState()
        var fastSnapshotSink: (@Sendable (CursorWallFastSnapshot, Bool) -> Void)?
        var upgradeWallIfNeeded: (@Sendable () -> Void)?
    }

    internal let displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning,
        prefsStore: StageWindowPrefsStore?, stagePrefsStore: StageUserPrefsStore?,
        systemEnvironmentReader: StageSystemEnvironmentReader, automationState: StageAutomationState, daemonPID: Int32?
    internal let moveVerifyDelayNanoseconds, topologySettleDelayNanoseconds: UInt64, maxMainDisplayCorrections,
        maxWindowMoveAttempts: Int
    internal nonisolated let cursorFenceSync = OSAllocatedUnfairLock<CursorFenceSyncState>(
        initialState: CursorFenceSyncState())
    internal var ownedPrimaryAllocation, ownedStageAllocation: VirtualDisplayAllocation?, activeStageDisplayID,
        expectedMainDisplayID: UInt32?
    internal var reusedExternalDisplay = false, isWindowTransactionInFlight = false, activeMode: StageMode = .keepBehind,
        windowState: StageWindowState = .backgroundMain
    internal var lastMainScreenFrame, transientClampedMainFrame: StageRect?,
        lastWindowTransactionEndedAtUptimeNs: UInt64?, recallHoldReason, degradedReason: String?
    internal var stagePrefs: StageUserPrefs
    internal var lastAttachedEdge: StageAttachedEdge?, lastHostDisplayID: UInt32?,
        lastCornerMargins: StageCornerMargins?

    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        prefsStore: StageWindowPrefsStore? = nil,
        stagePrefsStore: StageUserPrefsStore? = nil,
        systemEnvironmentReader: StageSystemEnvironmentReader? = nil,
        automationState: StageAutomationState = .shared,
        moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000,
        maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3,
        daemonPID: Int32? = nil
    ) {
        self.displayController = displayController
        self.windowPositioner = windowPositioner
        self.prefsStore = prefsStore
        self.stagePrefsStore = stagePrefsStore
        self.automationState = automationState
        let loadedPrefs = stagePrefsStore?.loadPrefs() ?? StageUserPrefs(updatedAtMs: 0)
        self.stagePrefs = loadedPrefs
        self.systemEnvironmentReader =
            systemEnvironmentReader
            ?? ((displayController is LiveSystemDisplayController)
                ? StageSystemEnvironmentResolver.liveRead
                : StageSystemEnvironmentResolver.deterministicDefault)
        self.lastMainScreenFrame = prefsStore?.loadLastMainScreenFrame()
        self.moveVerifyDelayNanoseconds = moveVerifyDelayNanoseconds
        self.topologySettleDelayNanoseconds = topologySettleDelayNanoseconds
        self.maxMainDisplayCorrections = max(0, maxMainDisplayCorrections)
        self.maxWindowMoveAttempts = max(1, maxWindowMoveAttempts)
        self.daemonPID = daemonPID
        if loadedPrefs.backend == .none {
            self.degradedReason = "manual_stage_off"
        }
        self.cursorFenceSync.withLock { $0.stagePrefs = loadedPrefs }
    }

    public func isBackendDisabledByPrefs() -> Bool {
        reloadStagePrefsIfStored().backend == .none
    }

    @discardableResult
    internal func reloadStagePrefsIfStored() -> StageUserPrefs {
        if let saved = stagePrefsStore?.loadSavedPrefs() {
            stagePrefs = saved
            cursorFenceSync.withLock { $0.stagePrefs = saved }
        }
        return stagePrefs
    }

    internal func persistStagePrefs() {
        let cur = stagePrefs
        cursorFenceSync.withLock { $0.stagePrefs = cur }
        _ = stagePrefsStore?.savePrefs(cur)
    }

    internal func resolvePlacementHosts(in displays: [DisplayInfo], excludingStageID stageID: UInt32) -> [DisplayInfo] {
        let nonOwned = displays.filter { $0.id != stageID && $0.id != ownedPrimaryAllocation?.displayID }
        if hasUsableNonOwnedDisplay(in: nonOwned) { return nonOwned }
        if let primaryAlloc = ownedPrimaryAllocation,
            let primaryDisp = displays.first(where: { $0.id == primaryAlloc.displayID })
        {
            return [primaryDisp]
        }
        return nonOwned
    }

    internal func relocateParkedWindow(from initialFrame: StageRect, toStageFrame stageFrame: StageRect) async -> Bool {
        let moved = await relocateWindow(initialFrame: initialFrame, stageFrame: stageFrame)
        if moved {
            windowState = .cloakedOnStage
        } else {
            degradedReason = StageFallbackReason.windowParkVerificationFailed.rawValue
            windowState = .degradedKeepBehind
        }
        return moved
    }

    internal func readEnvironment(for displays: [DisplayInfo]) -> StageSystemEnvironment {
        let mFrame = mainDisplay(in: displays)?.frame
        return systemEnvironmentReader(mFrame, windowPositioner.visibleMainDisplayFrame())
    }

    internal func currentPlacementContext(for displays: [DisplayInfo]) -> StagePlacementContext {
        let env = readEnvironment(for: displays)
        let prefs = reloadStagePrefsIfStored()
        return StagePlacementContext(
            dockOrientation: env.dockOrientation,
            hotCorners: env.hotCorners,
            edgePreference: prefs.edge)
    }

    public func handle(_ directive: StageDirective) async -> StageOutcome {
        switch directive.action {
        case .status: return outcome()
        case .ensure: return await ensureStage(requestedWindowSize: directive.windowSize)
        case .park:
            return await parkGeminiWindow(respectRecallHold: directive.respectRecallHold ?? false)
        case .recall: return await recallGeminiWindow(reason: directive.reason)
        case .releaseHold: return releaseRecallHold(reason: directive.reason)
        case .summon: return await summonToMainDisplay(source: directive.source ?? directive.reason ?? "ipc_summon")
        case .configure: return await configureStage(directive)
        case .stop:
            let reason = directive.reason ?? "ipc_stop"
            let isDaemonShutdown =
                reason == "daemon_shutdown" || reason == "daemon_exit" || reason == "draining_for_upgrade"
                || reason.hasPrefix("signal_")
            if !isDaemonShutdown {
                stagePrefs.backend = .none
                stagePrefs.updatedAtMs = StageAutomationState.currentEpochMs()
                persistStagePrefs()
            }
            return await shutdown(reason: reason, manualStageOff: !isDaemonShutdown)
        }
    }

    internal func configureStage(_ directive: StageDirective) async -> StageOutcome {
        _ = reloadStagePrefsIfStored()
        var resetCircuit = false
        if let backend = directive.backendPreference {
            stagePrefs.backend = backend
            if backend == .auto { resetCircuit = true }
        }
        if let edge = directive.edgePreference {
            stagePrefs.edge = edge
        }
        if let wall = directive.cursorWallEnabled {
            stagePrefs.cursorWall = wall
            if wall { resetCircuit = true }
        }
        if let hk = directive.passthroughHotkey {
            stagePrefs.passthroughHotkey = hk
        }
        stagePrefs.updatedAtMs = StageAutomationState.currentEpochMs()
        persistStagePrefs()

        if directive.backendPreference == StageBackendPreference.none {
            return await shutdown(reason: directive.reason ?? "configure_backend_none", manualStageOff: true)
        }

        if directive.backendPreference == .auto {
            if degradedReason == "manual_stage_off" { degradedReason = nil }
            let ensured = await ensureStage(requestedWindowSize: directive.windowSize)
            if directive.edgePreference != nil, ensured.ok,
                isolatedStage(in: displayController.onlineDisplays()) != nil
            {
                _ = await reconcileTopologyAfterSystemEvent(reason: directive.reason ?? "configure_edge")
            }
            refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
            return outcome(ensured.message ?? "Enabled virtual stage (backend=auto).")
        }

        if directive.edgePreference != nil {
            if stagePrefs.backend == .none {
                refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
                return outcome("Saved virtual stage edge preference '\(stagePrefs.edge.rawValue)' (stage is off).")
            }
            if activeStage(in: displayController.onlineDisplays()) != nil {
                let migrated = await reconcileTopologyAfterSystemEvent(reason: directive.reason ?? "configure_edge")
                refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
                return migrated
            }
            let ensured = await ensureStage(requestedWindowSize: directive.windowSize)
            refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
            return ensured
        }

        refreshCursorFenceGeometry(resetCircuitBreaker: resetCircuit)
        return outcome(
            "Updated virtual stage preferences (backend=\(stagePrefs.backend.rawValue), edge=\(stagePrefs.edge.rawValue), wall=\(stagePrefs.cursorWall ? "on" : "off"), hotkey=\(stagePrefs.passthroughHotkey.rawValue))."
        )
    }

    public func statusSnapshot(daemonRunning: Bool = true) -> StageStatusSnapshot {
        let prefs = reloadStagePrefsIfStored()
        let displays = displayController.onlineDisplays()
        let mainDisp = mainDisplay(in: displays)
        let stageDisp = isolatedStage(in: displays)
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let effectiveMode: StageMode = (stageDisp != nil) ? .virtualStage : .keepBehind
        let effectiveWindowState: StageWindowState =
            (stageDisp == nil && windowState == .cloakedOnStage) ? .degradedKeepBehind : windowState
        let env = readEnvironment(for: displays)
        let physHosts = StageTopologyPlanner.extractPhysicalDisplays(
            from: displays,
            excludingIDs: Set([stageDisp?.id, ownedPrimaryAllocation?.displayID].compactMap { $0 }))
        let inferred = stageDisp.flatMap { st in
            StageTopologyPlanner.inferAttachedEdge(
                stageFrame: st.frame,
                hostFrames: (physHosts.isEmpty ? [mainDisp].compactMap { $0 } : physHosts).map(\.frame))
        }
        let resolvedEdge: StageAttachedEdge? = (stageDisp != nil) ? (inferred?.edge ?? lastAttachedEdge) : nil
        let resolvedMargins: StageCornerMargins? = (stageDisp != nil) ? (inferred?.margins ?? lastCornerMargins) : nil
        let resolvedHostID: UInt32? =
            (stageDisp != nil)
            ? (physHosts.first(where: { $0.frame == inferred?.hostFrame })?.id ?? lastHostDisplayID ?? mainDisp?.id)
            : nil
        let wallDiag = cursorFenceSync.withLock { $0.wallDiagnostics }
        let effectiveWallBackend: CursorWallBackend =
            (!prefs.cursorWall || wallDiag.backend == .disabled) ? .disabled : wallDiag.backend

        return StageStatusSnapshot(
            daemonRunning: daemonRunning, daemonPID: daemonRunning ? (daemonPID ?? Darwin.getpid()) : nil,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable, activeMode: effectiveMode,
            isHeadless: StageTopologyPlanner.isHeadlessEnvironment(displays: displays),
            reusedExternalDisplay: reusedExternalDisplay && stageDisp != nil, mainDisplay: mainDisp,
            stageDisplay: stageDisp, geminiWindowFrame: winFrame,
            isGeminiParked: Self.isParked(winFrame, on: stageDisp), recallHoldReason: recallHoldReason,
            degradedReason: degradedReason, onlineDisplayCount: displays.count, windowState: effectiveWindowState,
            lastMainScreenFrame: lastMainScreenFrame,
            attachedEdge: resolvedEdge, hostDisplayID: resolvedHostID, cornerMargins: resolvedMargins,
            cursorWallBackend: effectiveWallBackend,
            cursorWallActive: effectiveMode == .virtualStage && prefs.cursorWall && wallDiag.isActive,
            cursorWallTripped: wallDiag.isTripped,
            dockOrientation: env.dockOrientation, hotCorners: env.hotCorners, stagePrefs: prefs,
            axTrusted: env.axTrusted)
    }

    @discardableResult public func recordMainScreenWindowFrameIfValid(_ frame: StageRect) -> Bool {
        guard !isWindowTransactionInFlight, StageWindowPrefsStore.isValidMainScreenFrame(frame) else { return false }
        let displays = displayController.onlineDisplays()
        guard let mainDisp = primaryOrRecallMain(in: displays),
            StageTopologyPlanner.isWindowFullyContained(frame, within: mainDisp.frame, inset: 0.0),
            !(isolatedStage(in: displays).map { $0.frame.contains(frame.center) || $0.frame.intersects(frame) } ?? false),
            !(lastMainScreenFrame != nil
                && ((transientClampedMainFrame.map { Self.approximatelyEqual($0, frame, tolerance: 2.0) } ?? false)
                    || (lastWindowTransactionEndedAtUptimeNs.map {
                        DispatchTime.now().uptimeNanoseconds &- $0 < 600_000_000
                    } ?? false)))
        else { return false }
        return saveMainFrame(frame)
    }

    public func noteGeminiDeactivated() {
        if windowState == .foregroundMain, recallHoldReason == nil {
            windowState = (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
        }
    }

    internal func shouldPreserveOwnedPrimary(in displays: [DisplayInfo]) -> Bool {
        ownedPrimaryAllocation != nil && !hasUsableNonOwnedDisplay(in: displays)
    }

    internal func recordPlacementMetadata(
        _ placement: StageResolvedPlacement, fallbackHostID: UInt32? = nil, keepExistingIfNil: Bool = false
    ) {
        lastAttachedEdge = keepExistingIfNil ? (placement.attachedEdge ?? lastAttachedEdge) : placement.attachedEdge
        let resolvedHost = placement.hostDisplay?.id ?? fallbackHostID
        lastHostDisplayID = keepExistingIfNil ? (resolvedHost ?? lastHostDisplayID) : resolvedHost
        lastCornerMargins = keepExistingIfNil ? (placement.cornerMargins ?? lastCornerMargins) : placement.cornerMargins
    }

    internal func hasUsableNonOwnedDisplay(in displays: [DisplayInfo]) -> Bool {
        displays.contains {
            $0.id != ownedStageAllocation?.displayID && $0.id != ownedPrimaryAllocation?.displayID
                && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
        }
    }

    internal func shouldTreatWindowAsParked(winFrame: StageRect?, on stageDisp: DisplayInfo) -> Bool {
        (recallHoldReason == nil && windowState != .pinnedForHuman && windowState != .foregroundMain
            && !windowPositioner.isGeminiFrontmost())
            && (windowState == .cloakedOnStage || (winFrame.map { Self.isWindowOnDisplay($0, stageDisp) } ?? false))
    }

    public func ensureStage(requestedWindowSize: StageSize? = nil) async -> StageOutcome {
        _ = reloadStagePrefsIfStored()
        if stagePrefs.backend == .none {
            stagePrefs.backend = .auto
            stagePrefs.updatedAtMs = StageAutomationState.currentEpochMs()
            persistStagePrefs()
        }
        if degradedReason == "manual_stage_off" {
            degradedReason = nil
        }

        let targetSize =
            requestedWindowSize ?? windowPositioner.readGeminiWindowFrame()?.size
            ?? StageDisplayConstants.defaultWindowSize
        let displays = displayController.onlineDisplays()
        maybeHotUpgradeCursorWallIfTrusted(displays: displays)
        if let existing = activeStage(in: displays) {
            if isolatedStage(in: displays) == nil {
                let win = windowPositioner.readGeminiWindowFrame()
                let wasParked = shouldTreatWindowAsParked(winFrame: win, on: existing)
                return await resolveStageMainCollision(
                    stageDisp: existing, displays: displays, targetSize: targetSize, wasParked: wasParked,
                    winBefore: win
                ).outcome
            }
            if reusedExternalDisplay {
                let minSize = StageTopologyPlanner.minimumReusableStageSize(windowSize: targetSize)
                if existing.frame.width >= minSize.width, existing.frame.height >= minSize.height {
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID, reused: true,
                        msg: "Virtual stage already active.")
                }
            } else if let ownedStage = ownedStageAllocation, ownedStage.displayID == existing.id {
                let placementHosts = resolvePlacementHosts(in: displays, excludingStageID: existing.id)
                let desiredPlacement = StageTopologyPlanner.resolvePlacement(
                    displays: placementHosts, windowSize: targetSize, preferReuseExternal: false,
                    virtualDisplayAvailable: true,
                    context: currentPlacementContext(for: placementHosts))
                let (desiredSize, desiredOriginOpt): (StageSize, StagePoint?) =
                    switch desiredPlacement.action {
                    case .createSingleStage(_, let sz, let orig), .createHeadlessPair(_, let sz, let orig): (sz, orig)
                    default: (existing.frame.size, nil)
                    }
                let originAligned =
                    desiredOriginOpt.map {
                        abs(existing.frame.x - $0.x) <= 1.0 && abs(existing.frame.y - $0.y) <= 1.0
                    } ?? true
                let heightNeedsShrinkForCornerMargin =
                    (desiredPlacement.attachedEdge != .diagonalCorner)
                    && (existing.frame.height > desiredSize.height + 1.0)
                if originAligned && existing.frame.width >= desiredSize.width
                    && existing.frame.height >= desiredSize.height && !heightNeedsShrinkForCornerMargin
                {
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID, reused: false,
                        msg: "Virtual stage already active.")
                }
                let winBeforeEnsure = windowPositioner.readGeminiWindowFrame()
                let wasParkedBeforeEnsure =
                    shouldTreatWindowAsParked(winFrame: winBeforeEnsure, on: existing)
                    && (winBeforeEnsure.map { Self.isWindowOnDisplay($0, existing) } ?? false)
                let needsResize =
                    existing.frame.width < desiredSize.width || existing.frame.height < desiredSize.height
                    || heightNeedsShrinkForCornerMargin
                let resizedOK: Bool
                if needsResize {
                    resizedOK =
                        (try? displayController.reconfigureVirtualDisplay(
                            token: ownedStage.token, width: Int(desiredSize.width), height: Int(desiredSize.height),
                            refreshRate: 60.0, hiDPI: false)) != nil
                    if resizedOK { await sleepIfNeeded(topologySettleDelayNanoseconds) }
                } else {
                    resizedOK = true
                }
                if resizedOK {
                    let mainPair: (id: UInt32, origin: StagePoint)? =
                        switch desiredPlacement.action {
                        case .createSingleStage(let mainDisp, _, _): (mainDisp.id, mainDisp.frame.origin)
                        case .createHeadlessPair:
                            ownedPrimaryAllocation.map { ($0.displayID, StagePoint(x: 0, y: 0)) }
                                ?? expectedMainDisplayID.map { ($0, StagePoint(x: 0, y: 0)) }
                        default: nil
                        }
                    let liveStageFrame =
                        needsResize
                        ? (displayController.onlineDisplays().first(where: { $0.id == existing.id })?.frame
                            ?? existing.frame)
                        : existing.frame
                    let originChanged = desiredOriginOpt.map {
                        abs(liveStageFrame.x - $0.x) > 1.0 || abs(liveStageFrame.y - $0.y) > 1.0
                    } ?? false
                    if let desiredOrigin = desiredOriginOpt, let mainPair, needsResize || originChanged {
                        _ = await configureAndProtectMain(
                            [(mainPair.id, mainPair.origin), (existing.id, desiredOrigin)],
                            mainID: mainPair.id, mainOrigin: mainPair.origin,
                            stageID: existing.id, stageOrigin: desiredOrigin)
                    } else if !needsResize {
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                    }
                    recordPlacementMetadata(desiredPlacement, fallbackHostID: mainPair?.id, keepExistingIfNil: true)
                    if wasParkedBeforeEnsure && (needsResize || originChanged),
                        let rel = activeStage(in: displayController.onlineDisplays()),
                        let w = windowPositioner.readGeminiWindowFrame() ?? winBeforeEnsure
                    {
                        _ = await relocateWindow(initialFrame: w, stageFrame: rel.frame)
                    }
                    return setStage(
                        id: existing.id, mainID: expectedMainDisplayID,
                        msg: "Reconfigured virtual stage to \(Int(desiredSize.width))x\(Int(desiredSize.height)).")
                }
                let win = windowPositioner.readGeminiWindowFrame()
                await teardownOwned(
                    mainID: expectedMainDisplayID,
                    rescue: (win.map { Self.isWindowOnDisplay($0, existing) } ?? false, win, displays), settle: true,
                    preserveOwnedPrimary: shouldPreserveOwnedPrimary(in: displays))
            }
        } else if let ownedPrimary = ownedPrimaryAllocation, !hasUsableNonOwnedDisplay(in: displays),
            let primaryDisp = displays.first(where: { $0.id == ownedPrimary.displayID })
        {
            if let staleStage = ownedStageAllocation {
                displayController.destroyVirtualDisplay(token: staleStage.token)
            }
            ownedStageAllocation = nil
            return await createStageOnPromotedPrimary(
                primaryDisp, targetSize: targetSize, wasParked: false, winBefore: nil
            ).outcome
        } else if ownedStageAllocation != nil || ownedPrimaryAllocation != nil {
            await teardownOwned(
                mainID: expectedMainDisplayID, preserveOwnedPrimary: shouldPreserveOwnedPrimary(in: displays))
        }
        let refreshed = displayController.onlineDisplays()
        let placement = StageTopologyPlanner.resolvePlacement(
            displays: refreshed, windowSize: targetSize, preferReuseExternal: true,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable,
            context: currentPlacementContext(for: refreshed))
        let existingMain: DisplayInfo?
        let primarySize: StageSize?
        let stageSize: StageSize
        let stageOrigin: StagePoint
        switch placement.action {
        case .reuseExistingStage(let reusable, _):
            recordPlacementMetadata(placement)
            return setStage(
                id: reusable.id, mainID: refreshed.first(where: \.isMain)?.id, reused: true,
                msg: "Reused existing external virtual display '\(reusable.name ?? String(reusable.id))'.")
        case .fallbackKeepBehind(let reason):
            return setStage(
                mainID: expectedMainDisplayID, degraded: reason,
                msg: "Virtual stage unavailable (\(reason.rawValue)), degraded to keep_behind.")
        case .createSingleStage(let main, let size, let origin):
            existingMain = main
            primarySize = nil
            stageSize = size
            stageOrigin = origin
        case .createHeadlessPair(let pSize, let size, let origin):
            existingMain = nil
            primarySize = pSize
            stageSize = size
            stageOrigin = origin
        }
        let placeholders =
            (existingMain == nil) ? refreshed.filter(StageTopologyPlanner.isHeadlessPlaceholderDisplay) : []
        let placeholderIDs = Set(placeholders.map(\.id))
        var fail: (StageFallbackReason, String)?
        do {
            if let primarySize {
                ownedPrimaryAllocation = try displayController.createVirtualDisplay(
                    VirtualDisplaySpec(
                        name: StageDisplayConstants.primaryDisplayName, width: Int(primarySize.width),
                        height: Int(primarySize.height), productID: StageDisplayConstants.gddPrimaryProductID,
                        vendorID: StageDisplayConstants.gddVendorID,
                        serialNumber: StageDisplayConstants.gddPrimarySerialNumber))
            }
            let stageSerial =
                (existingMain?.serialNumber == StageDisplayConstants.gddStageSerialNumber)
                ? (StageDisplayConstants.gddStageSerialNumber &+ 1) : StageDisplayConstants.gddStageSerialNumber
            ownedStageAllocation = try displayController.createVirtualDisplay(
                VirtualDisplaySpec(
                    name: StageDisplayConstants.stageDisplayName, width: Int(stageSize.width),
                    height: Int(stageSize.height), hiDPI: false, serialNumber: stageSerial))
            let mainID = existingMain?.id ?? ownedPrimaryAllocation!.displayID
            let mainOrigin = existingMain?.frame.origin ?? StagePoint(x: 0, y: 0)
            let stageID = ownedStageAllocation!.displayID
            let origins =
                [(mainID, mainOrigin), (stageID, stageOrigin)]
                + displayController.onlineDisplays().filter {
                    placeholderIDs.contains($0.id) && $0.id != mainID && $0.id != stageID
                }.enumerated().map {
                    ($1.id, StagePoint(x: -($1.frame.width > 0 ? $1.frame.width : 1920) * Double($0 + 1), y: 0))
                }
            fail = await configureAndProtectMain(
                origins, mainID: mainID, mainOrigin: mainOrigin, stageID: stageID, stageOrigin: stageOrigin)
            if fail == nil {
                recordPlacementMetadata(placement, fallbackHostID: mainID)
                let edgeDesc = placement.attachedEdge?.rawValue ?? "diagonal_corner"
                return setStage(
                    id: stageID, mainID: mainID,
                    msg: ownedPrimaryAllocation != nil
                        ? "Created headless primary + virtual stage display pair."
                        : "Created adaptive virtual stage display (\(Int(stageSize.width))x\(Int(stageSize.height)), edge=\(edgeDesc)) at (\(Int(stageOrigin.x)), \(Int(stageOrigin.y)))."
                )
            }
        } catch {
            fail = (.displayConfigurationFailed, "Virtual display creation failed: \(error.localizedDescription)")
        }
        return await teardownOwned(
            mainID: expectedMainDisplayID, degraded: fail!.0, restorePlaceholders: placeholders, settle: true,
            preserveOwnedPrimary: (primarySize == nil) && shouldPreserveOwnedPrimary(in: refreshed), msg: fail!.1)
    }

    public func shutdown(reason: String = "daemon_shutdown", manualStageOff: Bool = false) async -> StageOutcome {
        let displays = displayController.onlineDisplays()
        let ownedStageID = ownedStageAllocation?.displayID
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let preservePrimary = manualStageOff && shouldPreserveOwnedPrimary(in: displays)
        let isOnStage =
            winFrame.flatMap { w in
                (activeStageDisplayID ?? ownedStageID).flatMap { id in displays.first(where: { $0.id == id }) }.map {
                    Self.isWindowOnDisplay(w, $0)
                }
            } ?? false
        let surviving = displays.filter {
            $0.id != ownedStageID && (preservePrimary || $0.id != ownedPrimaryAllocation?.displayID)
                && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0)
        }.map(\.frame)
        var recalled = true
        if isOnStage
            || (winFrame != nil && !surviving.isEmpty
                && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame!, onlineDisplayFrames: surviving)),
            let ok = await rescueToMainIfPossible(winFrame, from: displays, excludingOwned: !preservePrimary)
        {
            recalled = ok
        }
        await teardownOwned(
            mainID: preservePrimary ? ownedPrimaryAllocation?.displayID : nil, clearHold: true,
            preserveOwnedPrimary: preservePrimary)
        degradedReason = manualStageOff ? "manual_stage_off" : nil
        windowState = .backgroundMain
        return outcome(
            ok: recalled,
            recalled
                ? "Recalled Gemini.app window to primary display and stopped virtual stage (\(reason))."
                : "Stopped virtual stage (\(reason)), Gemini.app window recall could not be verified.",
            code: recalled ? nil : "WINDOW_RECALL_VERIFICATION_FAILED", running: manualStageOff ? nil : false)
    }
}
