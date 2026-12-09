import Darwin
import Foundation
import GDDCore
import os

public struct CursorFenceGeometry: Sendable, Equatable {
    public let stageFrame, mainFrame: StageRect
    public let otherPhysicalFrames: [StageRect]
    public init(stageFrame: StageRect, mainFrame: StageRect, otherPhysicalFrames: [StageRect] = []) {
        (self.stageFrame, self.mainFrame, self.otherPhysicalFrames) = (stageFrame, mainFrame, otherPhysicalFrames)
    }
}

public actor VirtualStageManager: StageControlling {
    public static let sideBySideVisibleRatioThreshold: Double = 0.40

    private struct CursorFenceSyncState: Sendable {
        var activeMode: StageMode = .keepBehind, reusedExternalDisplay = false
        var stageDisplayID, expectedMainDisplayID: UInt32?
        var generation: UInt64 = 0
        var geometry: CursorFenceGeometry?
        var observers: [UUID: @Sendable (CursorFenceGeometry?) -> Void] = [:]
    }

    private let displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning
    private let prefsStore: StageWindowPrefsStore?, daemonPID: Int32?
    private let moveVerifyDelayNanoseconds, topologySettleDelayNanoseconds: UInt64
    private let maxMainDisplayCorrections, maxWindowMoveAttempts: Int
    private nonisolated let cursorFenceSync = OSAllocatedUnfairLock<CursorFenceSyncState>(initialState: CursorFenceSyncState())

    private var ownedPrimaryAllocation, ownedStageAllocation: VirtualDisplayAllocation?
    private var activeStageDisplayID, expectedMainDisplayID: UInt32?
    private var reusedExternalDisplay = false, isWindowTransactionInFlight = false
    private var activeMode: StageMode = .keepBehind, windowState: StageWindowState = .backgroundMain
    private var lastMainScreenFrame, transientClampedMainFrame: StageRect?
    private var lastWindowTransactionEndedAtUptimeNs: UInt64?
    private var recallHoldReason, degradedReason: String?

    public init(
        displayController: any SystemDisplayControlling = LiveSystemDisplayController(),
        windowPositioner: any GeminiWindowPositioning = LiveGeminiWindowPositioner(),
        prefsStore: StageWindowPrefsStore? = nil, moveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        topologySettleDelayNanoseconds: UInt64 = 30_000_000, maxMainDisplayCorrections: Int = 2,
        maxWindowMoveAttempts: Int = 3, daemonPID: Int32? = nil
    ) {
        (self.displayController, self.windowPositioner, self.prefsStore) = (displayController, windowPositioner, prefsStore)
        self.lastMainScreenFrame = prefsStore?.loadLastMainScreenFrame()
        (self.moveVerifyDelayNanoseconds, self.topologySettleDelayNanoseconds) = (moveVerifyDelayNanoseconds, topologySettleDelayNanoseconds)
        (self.maxMainDisplayCorrections, self.maxWindowMoveAttempts, self.daemonPID) = (max(0, maxMainDisplayCorrections), max(1, maxWindowMoveAttempts), daemonPID)
    }
    public func handle(_ request: StageIPCRequest) async -> StageIPCResponse {
        switch request.action {
        case .status: return okResp()
        case .ensure: return await ensureStage(requestedWindowSize: request.windowSize)
        case .park: return await parkGeminiWindow(respectRecallHold: request.respectRecallHold ?? false, visibleAreaRatio: request.visibleAreaRatio)
        case .recall: return await recallGeminiWindow(reason: request.reason)
        case .releaseHold: return releaseRecallHold(reason: request.reason)
        case .summon: return await summonToMainDisplay(source: request.source ?? request.reason ?? "ipc_summon")
        case .stop: return await shutdown(reason: request.reason ?? "ipc_stop")
        }
    }
    public func statusSnapshot(daemonRunning: Bool = true) -> StageStatusSnapshot {
        let displays = displayController.onlineDisplays(), mainDisp = displays.first(where: \.isMain) ?? displays.first
        let stageDisp = activeStageDisplayID.flatMap { id in displays.first(where: { $0.id == id }) }
        let winFrame = windowPositioner.readGeminiWindowFrame()
        let parked = (stageDisp != nil && winFrame != nil)
            ? StageTopologyPlanner.isWindowFullyContained(winFrame!, within: stageDisp!.frame, inset: StageTopologyPlanner.safeWindowInset)
            : false
        return StageStatusSnapshot(
            daemonRunning: daemonRunning, daemonPID: daemonRunning ? (daemonPID ?? Darwin.getpid()) : nil,
            virtualDisplayAvailable: displayController.isVirtualDisplayAvailable, activeMode: (stageDisp != nil) ? .virtualStage : activeMode,
            isHeadless: StageTopologyPlanner.isHeadlessEnvironment(displays: displays), reusedExternalDisplay: reusedExternalDisplay && stageDisp != nil,
            mainDisplay: mainDisp, stageDisplay: stageDisp, geminiWindowFrame: winFrame, isGeminiParked: parked,
            recallHoldReason: recallHoldReason, degradedReason: degradedReason, onlineDisplayCount: displays.count,
            windowState: windowState, lastMainScreenFrame: lastMainScreenFrame
        )
    }
    @discardableResult
    public func recordMainScreenWindowFrameIfValid(_ frame: StageRect) -> Bool {
        guard !isWindowTransactionInFlight, StageWindowPrefsStore.isValidMainScreenFrame(frame) else { return false }
        let displays = displayController.onlineDisplays()
        guard let mainDisp = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) ?? displays.first(where: \.isMain),
              StageTopologyPlanner.isWindowFullyContained(frame, within: mainDisp.frame, inset: 0.0) else { return false }
        if let stageID = activeStageDisplayID,
           let stageFrame = displays.first(where: { $0.id == stageID })?.frame,
           (stageFrame.contains(frame.center) || stageFrame.intersects(frame)) { return false }
        if let clamped = transientClampedMainFrame, Self.approximatelyEqual(clamped, frame, tolerance: 2.0), lastMainScreenFrame != nil { return false }
        if let end = lastWindowTransactionEndedAtUptimeNs, DispatchTime.now().uptimeNanoseconds &- end < 600_000_000, lastMainScreenFrame != nil { return false }
        (transientClampedMainFrame, lastMainScreenFrame) = (nil, frame)
        _ = prefsStore?.saveLastMainScreenFrame(frame)
        return true
    }
    public func noteGeminiDeactivated() {
        if windowState == .foregroundMain, recallHoldReason == nil {
            windowState = (degradedReason != nil) ? .degradedKeepBehind : .backgroundMain
        }
    }
    public func ensureStage(requestedWindowSize: StageSize? = nil) async -> StageIPCResponse {
        let targetSize = requestedWindowSize ?? windowPositioner.readGeminiWindowFrame()?.size ?? StageDisplayConstants.defaultWindowSize
        let requiredSize = StageTopologyPlanner.computeStageSize(windowSize: targetSize), displays = displayController.onlineDisplays()
        if let activeID = activeStageDisplayID, let existing = displays.first(where: { $0.id == activeID }) {
            let minSize = reusedExternalDisplay ? StageTopologyPlanner.minimumReusableStageSize(windowSize: targetSize) : requiredSize
            if existing.frame.width >= minSize.width, existing.frame.height >= minSize.height {
                activateStageState(stageID: activeID, mainID: expectedMainDisplayID, reused: reusedExternalDisplay)
                return okResp("Virtual stage already active.")
            }
            if let ownedStage = ownedStageAllocation, ownedStage.displayID == activeID {
                do {
                    try displayController.reconfigureVirtualDisplay(token: ownedStage.token, width: Int(requiredSize.width), height: Int(requiredSize.height), refreshRate: 60.0, hiDPI: false)
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                    activateStageState(stageID: activeID, mainID: expectedMainDisplayID, reused: false)
                    return okResp("Reconfigured virtual stage to \(Int(requiredSize.width))x\(Int(requiredSize.height)).")
                } catch {
                    if let winFrame = windowPositioner.readGeminiWindowFrame(),
                       (StageTopologyPlanner.isWindowFullyContained(winFrame, within: existing.frame, inset: StageTopologyPlanner.safeWindowInset) || existing.frame.intersects(winFrame)),
                       let survivingMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true) {
                        _ = await rescueWindowToMain(winFrame: winFrame, targetMain: survivingMain)
                    }
                    destroyOwnedDisplays()
                    resetStageState()
                    await sleepIfNeeded(topologySettleDelayNanoseconds)
                }
            }
        } else if ownedStageAllocation != nil || ownedPrimaryAllocation != nil {
            destroyOwnedDisplays()
        }
        let refreshed = displayController.onlineDisplays()
        switch StageTopologyPlanner.planTopology(displays: refreshed, windowSize: targetSize, preferReuseExternal: true, virtualDisplayAvailable: displayController.isVirtualDisplayAvailable) {
        case .reuseExistingStage(let reusable, _):
            activateStageState(stageID: reusable.id, mainID: refreshed.first(where: \.isMain)?.id, reused: true)
            return okResp("Reused existing external virtual display '\(reusable.name ?? String(reusable.id))'.")
        case .createSingleStage(let mainDisplay, let stageSize, let stageOrigin):
            return await createAndActivateDisplays(existingMain: mainDisplay, primarySize: nil, stageSize: stageSize, stageOrigin: stageOrigin)
        case .createHeadlessPair(let primarySize, let stageSize, let stageOrigin):
            return await createAndActivateDisplays(existingMain: nil, primarySize: primarySize, stageSize: stageSize, stageOrigin: stageOrigin)
        case .fallbackKeepBehind(let reason):
            resetStageState(degraded: reason.rawValue)
            return errResp("Virtual stage unavailable (\(reason.rawValue)); degraded to keep_behind.", code: reason.rawValue)
        }
    }
    public func parkGeminiWindow(respectRecallHold: Bool = false, visibleAreaRatio: Double? = nil) async -> StageIPCResponse {
        let initialFrame = windowPositioner.readGeminiWindowFrame()
        if let initialFrame { _ = recordMainScreenWindowFrameIfValid(initialFrame) }
        if respectRecallHold {
            if let hold = recallHoldReason {
                windowState = .pinnedForHuman
                return okResp("Skipped automatic park while primary-display recall hold is active (\(hold)).")
            }
            if windowPositioner.isGeminiFrontmost() {
                let alreadyParked = activeStageDisplayID.flatMap { id in displayController.onlineDisplays().first(where: { $0.id == id }) }
                    .map { disp in
                        initialFrame.map {
                            StageTopologyPlanner.isWindowFullyContained($0, within: disp.frame, inset: StageTopologyPlanner.safeWindowInset)
                        } ?? false
                    } ?? false
                windowState = alreadyParked ? .cloakedOnStage : .foregroundMain
                return okResp("Skipped automatic park because Gemini.app is currently frontmost.")
            }
            if let ratio = visibleAreaRatio, ratio >= Self.sideBySideVisibleRatioThreshold, let current = initialFrame {
                let pre = displayController.onlineDisplays()
                if (selectRecallTargetDisplay(from: pre, excludingOwnedForTeardown: false) ?? pre.first(where: \.isMain))?.frame.contains(current.center) == true {
                    windowState = .backgroundMain
                    return okResp(String(format: "Skipped automatic park for side-by-side reference (visibleAreaRatio=%.2f >= %.2f).", ratio, Self.sideBySideVisibleRatioThreshold))
                }
            }
        }
        recallHoldReason = nil
        let ensureResp = await ensureStage(requestedWindowSize: initialFrame?.size)
        guard ensureResp.ok else { return ensureResp }
        guard let winFrame = windowPositioner.readGeminiWindowFrame() ?? initialFrame else {
            return errResp("Gemini.app has no accessible main window to park.", code: "GEMINI_WINDOW_UNAVAILABLE")
        }
        guard let stageID = activeStageDisplayID, let stageDisplay = displayController.onlineDisplays().first(where: { $0.id == stageID }) else {
            resetStageState(degraded: StageFallbackReason.displayConfigurationFailed.rawValue)
            return errResp("Virtual stage display is not online.", code: StageFallbackReason.displayConfigurationFailed.rawValue)
        }
        if StageTopologyPlanner.isWindowFullyContained(winFrame, within: stageDisplay.frame, inset: StageTopologyPlanner.safeWindowInset) {
            windowState = .cloakedOnStage
            return okResp("Gemini.app window is already parked on virtual stage.")
        }
        let maxSafeSize = StageSize(
            width: max(StageWindowPrefsStore.minimumValidWidth, stageDisplay.frame.width - StageTopologyPlanner.safeWindowInset * 2.0),
            height: max(StageWindowPrefsStore.minimumValidHeight, stageDisplay.frame.height - StageTopologyPlanner.safeWindowInset * 2.0)
        )
        let parked = await withWindowTransaction { _ in
            var currentSize = winFrame.size
            for _ in 0..<maxWindowMoveAttempts {
                if currentSize.width > maxSafeSize.width || currentSize.height > maxSafeSize.height {
                    let fitted = StageSize(
                        width: min(currentSize.width, maxSafeSize.width),
                        height: min(currentSize.height, maxSafeSize.height)
                    )
                    if windowPositioner.setGeminiWindowSize(fitted) {
                        currentSize = fitted
                    }
                }
                let targetOrigin = StageTopologyPlanner.computeParkWindowOrigin(stageFrame: stageDisplay.frame, windowSize: currentSize)
                _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
                await sleepIfNeeded(moveVerifyDelayNanoseconds)
                if let verified = windowPositioner.readGeminiWindowFrame() {
                    currentSize = verified.size
                    if StageTopologyPlanner.isWindowFullyContained(
                        verified,
                        within: stageDisplay.frame,
                        inset: StageTopologyPlanner.safeWindowInset
                    ) {
                        return true
                    }
                }
            }
            return false
        }
        if parked {
            (degradedReason, windowState) = (nil, .cloakedOnStage)
            return okResp("Parked and verified Gemini.app window on virtual stage.")
        }
        (degradedReason, windowState) = (StageFallbackReason.windowParkVerificationFailed.rawValue, .degradedKeepBehind)
        return errResp("WindowServer silently rejected or clamped Gemini.app window move onto virtual stage.", code: StageFallbackReason.windowParkVerificationFailed.rawValue)
    }
    public func recallGeminiWindow(reason: String? = nil) async -> StageIPCResponse {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        recallHoldReason = (trimmed?.isEmpty == false) ? trimmed : "manual"
        guard let winFrame = windowPositioner.readGeminiWindowFrame() else {
            windowState = .pinnedForHuman
            return okResp("No open Gemini.app window requires recall.")
        }
        _ = recordMainScreenWindowFrameIfValid(winFrame)
        guard let targetMain = selectRecallTargetDisplay(from: displayController.onlineDisplays(), excludingOwnedForTeardown: false) else {
            return errResp("No online primary display available to recall Gemini.app window.", code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        let suffix = reason.map { " (\($0))" } ?? ""
        if await applyMainWindowFrame(winFrame: winFrame, targetMain: targetMain, skipIfAlreadyOnMain: true) {
            windowState = .pinnedForHuman
            return okResp("Recalled and verified Gemini.app window on primary display\(suffix).")
        }
        return errResp("Failed to verify Gemini.app window recall onto primary display\(suffix).", code: "WINDOW_RECALL_VERIFICATION_FAILED")
    }
    public func releaseRecallHold(reason: String? = nil) -> StageIPCResponse {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let filter = (trimmed?.isEmpty == false) ? trimmed : nil, let activeHold = recallHoldReason, activeHold != filter {
            return okResp("Recall hold '\(activeHold)' did not match '\(filter)'; hold retained.")
        }
        recallHoldReason = nil
        if statusSnapshot(daemonRunning: daemonPID != nil).isGeminiParked { windowState = .cloakedOnStage } else { syncUnparkedWindowState() }
        return okResp("Released primary-display recall hold.")
    }
    public func summonToMainDisplay(source: String = "summon") async -> StageIPCResponse {
        recallHoldReason = nil
        guard let targetMain = selectRecallTargetDisplay(from: displayController.onlineDisplays(), excludingOwnedForTeardown: false) else {
            return errResp("No online primary display available to summon Gemini.app window.", code: StageFallbackReason.primaryDisplayMissing.rawValue)
        }
        var currentFrame = windowPositioner.readGeminiWindowFrame()
        if currentFrame == nil {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            currentFrame = windowPositioner.readGeminiWindowFrame()
        }
        guard let winFrame = currentFrame else {
            windowState = .foregroundMain
            return okResp("Summoned Gemini.app (\(source)); no open window frame reported yet.")
        }
        if StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) {
            _ = windowPositioner.revealAndRaiseGeminiWindow()
            windowState = .foregroundMain
            _ = recordMainScreenWindowFrameIfValid(winFrame)
            return okResp("Gemini.app window is already on primary display (\(source)).")
        }
        if lastMainScreenFrame == nil { _ = recordMainScreenWindowFrameIfValid(winFrame) }
        let desiredRect = computeTargetMainWindowRect(currentWindowFrame: winFrame, targetMain: targetMain)
        if await applyMainWindowFrame(winFrame: winFrame, targetMain: targetMain, precomputedDesired: desiredRect, revealFirst: true) {
            windowState = .foregroundMain
            if lastMainScreenFrame == nil, StageWindowPrefsStore.isValidMainScreenFrame(desiredRect) {
                lastMainScreenFrame = desiredRect
                _ = prefsStore?.saveLastMainScreenFrame(desiredRect)
            }
            return okResp("Summoned Gemini.app window to primary display (\(source)).")
        }
        return errResp("Failed to verify Gemini.app window summon onto primary display (\(source)).", code: "WINDOW_SUMMON_VERIFICATION_FAILED")
    }
    @discardableResult
    public func reconcileTopologyAfterSystemEvent(reason: String) async -> StageIPCResponse {
        var actions: [String] = [], displays = displayController.onlineDisplays()
        if let stageID = activeStageDisplayID, !displays.contains(where: { $0.id == stageID }) {
            destroyOwnedDisplays()
            resetStageState()
            actions.append("invalidated_offline_stage")
            displays = displayController.onlineDisplays()
        }
        if let stageID = activeStageDisplayID, let stageDisp = displays.first(where: { $0.id == stageID }) {
            let others = displays.filter { $0.id != stageID }
            if others.contains(where: { $0.frame.intersects(stageDisp.frame) }) {
                let winBefore = windowPositioner.readGeminiWindowFrame()
                let wasParked = winBefore.map {
                    StageTopologyPlanner.isWindowFullyContained($0, within: stageDisp.frame, inset: StageTopologyPlanner.safeWindowInset)
                        || stageDisp.frame.intersects($0)
                } ?? false
                if let ownedStage = ownedStageAllocation, ownedStage.displayID == stageID, let mainDisp = others.first(where: \.isMain) ?? others.first {
                    let newOrigin = StageTopologyPlanner.computeDiagonalStageOrigin(avoiding: others, fallbackMain: mainDisp.frame)
                    if (try? displayController.configureDisplayOrigins([(mainDisp.id, mainDisp.frame.origin), (stageID, newOrigin)])) != nil {
                        await sleepIfNeeded(topologySettleDelayNanoseconds)
                        if await verifyAndProtectMainDisplay(expectedMainID: mainDisp.id, expectedMainOrigin: mainDisp.frame.origin, stageID: stageID, stageOrigin: newOrigin) {
                            actions.append("relocated_overlapping_stage")
                            displays = displayController.onlineDisplays()
                            if wasParked, let relocated = displays.first(where: { $0.id == stageID }), let liveWin = windowPositioner.readGeminiWindowFrame() {
                                let parkOrigin = StageTopologyPlanner.computeParkWindowOrigin(stageFrame: relocated.frame, windowSize: liveWin.size)
                                await withWindowTransaction { _ in
                                    _ = windowPositioner.setGeminiWindowOrigin(parkOrigin)
                                    await sleepIfNeeded(moveVerifyDelayNanoseconds)
                                }
                                windowState = .cloakedOnStage
                            }
                        } else {
                            await teardownOwnedStageWithRescue(wasParked: wasParked, fallbackWin: winBefore, candidates: others, reason: .usurpedMainDisplayRollback)
                            actions.append("destroyed_usurping_stage")
                        }
                    } else {
                        await teardownOwnedStageWithRescue(wasParked: wasParked, fallbackWin: winBefore, candidates: others, reason: .displayConfigurationFailed)
                        actions.append("destroyed_unrelocatable_stage")
                    }
                    displays = displayController.onlineDisplays()
                } else {
                    resetStageState()
                    actions.append("detached_overlapping_external_stage")
                    if wasParked, let liveWin = winBefore, let targetMain = selectRecallTargetDisplay(from: others, excludingOwnedForTeardown: false) {
                        _ = await rescueWindowToMain(winFrame: liveWin, targetMain: targetMain)
                        actions.append("rescued_from_overlapping_external_stage")
                    }
                    displays = displayController.onlineDisplays()
                }
            }
        }
        if let winFrame = windowPositioner.readGeminiWindowFrame() {
            let onlineFrames = displays.map(\.frame).filter { $0.width > 0 && $0.height > 0 }
            if !onlineFrames.isEmpty, StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: onlineFrames),
               let targetMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: false) {
                actions.append(await rescueWindowToMain(winFrame: winFrame, targetMain: targetMain) ? "rescued_offscreen_window" : "offscreen_rescue_unverified")
            }
        }
        refreshCursorFenceGeometry()
        return okResp("Reconciled stage topology after '\(reason)' (\(actions.isEmpty ? "no_change" : actions.joined(separator: ","))).")
    }
    public func shutdown(reason: String = "daemon_shutdown") async -> StageIPCResponse {
        var recalledCleanly = true
        if let winFrame = windowPositioner.readGeminiWindowFrame() {
            let displays = displayController.onlineDisplays(), ownedStageID = ownedStageAllocation?.displayID
            let isOnStage = (activeStageDisplayID ?? ownedStageID).flatMap { id in displays.first(where: { $0.id == id }) }.map { disp in
                StageTopologyPlanner.isWindowFullyContained(winFrame, within: disp.frame, inset: StageTopologyPlanner.safeWindowInset)
                    || disp.frame.intersects(winFrame)
            } ?? false
            let survivingFrames = displays.filter { $0.id != ownedStageID && $0.id != ownedPrimaryAllocation?.displayID }.map(\.frame)
            if isOnStage || (!survivingFrames.isEmpty && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: survivingFrames)),
               let survivingMain = selectRecallTargetDisplay(from: displays, excludingOwnedForTeardown: true) {
                recalledCleanly = await rescueWindowToMain(winFrame: winFrame, targetMain: survivingMain)
            }
        }
        destroyOwnedDisplays()
        resetStageState(clearExpectedMain: true, clearHold: true)
        windowState = .backgroundMain
        return recalledCleanly
            ? okResp("Recalled Gemini.app window to primary display and stopped virtual stage (\(reason)).", running: false)
            : errResp("Stopped virtual stage (\(reason)); Gemini.app window recall could not be verified.", code: "WINDOW_RECALL_VERIFICATION_FAILED", running: false)
    }

    nonisolated internal func addCursorFenceObserver(_ observer: @escaping @Sendable (CursorFenceGeometry?) -> Void) -> UUID {
        let id = UUID(); refreshCursorFenceGeometry(adding: (id, observer)); return id
    }
    nonisolated internal func removeCursorFenceObserver(_ id: UUID) { _ = cursorFenceSync.withLock { $0.observers.removeValue(forKey: id) } }
    nonisolated internal var cursorFenceObserverCountForTesting: Int { cursorFenceSync.withLock { $0.observers.count } }
    nonisolated internal func refreshCursorFenceGeometry(adding: (id: UUID, cb: @Sendable (CursorFenceGeometry?) -> Void)? = nil) {
        let snap = cursorFenceSync.withLock { ($0.activeMode, $0.reusedExternalDisplay, $0.stageDisplayID, $0.expectedMainDisplayID, $0.generation) }
        let fresh = computeCursorFenceGeometry(activeMode: snap.0, reused: snap.1, stageID: snap.2, expectedMainID: snap.3)
        let (effective, targets) = cursorFenceSync.withLock { s -> (CursorFenceGeometry?, [@Sendable (CursorFenceGeometry?) -> Void]) in
            if let adding { s.observers[adding.id] = adding.cb }
            guard s.generation == snap.4 else { return (s.geometry, adding.map { [$0.cb] } ?? []) }
            s.geometry = fresh
            return (fresh, adding.map { [$0.cb] } ?? Array(s.observers.values))
        }
        targets.forEach { $0(effective) }
    }
    private nonisolated func publishCursorFenceState(activeMode: StageMode, reused: Bool, stageID: UInt32?, expectedMainID: UInt32?) {
        let geom = computeCursorFenceGeometry(activeMode: activeMode, reused: reused, stageID: stageID, expectedMainID: expectedMainID)
        cursorFenceSync.withLock { s -> [@Sendable (CursorFenceGeometry?) -> Void] in
            s.generation &+= 1
            (s.activeMode, s.reusedExternalDisplay, s.stageDisplayID, s.expectedMainDisplayID, s.geometry) = (activeMode, reused, stageID, expectedMainID, geom)
            return Array(s.observers.values)
        }.forEach { $0(geom) }
    }
    private nonisolated func computeCursorFenceGeometry(activeMode: StageMode, reused: Bool, stageID: UInt32?, expectedMainID: UInt32?) -> CursorFenceGeometry? {
        guard activeMode == .virtualStage, !reused, let stageID else { return nil }
        let displays = displayController.onlineDisplays()
        guard let stageDisp = displays.first(where: { $0.id == stageID }),
              let mainDisp = displays.first(where: { $0.isMain && $0.id != stageID })
                  ?? expectedMainID.flatMap({ id in displays.first(where: { $0.id == id && $0.id != stageID }) })
                  ?? displays.first(where: { $0.id != stageID }),
              stageDisp.frame.width > 0, stageDisp.frame.height > 0, mainDisp.frame.width > 0, mainDisp.frame.height > 0 else { return nil }
        let others = displays.compactMap { d in (d.id != stageDisp.id && d.id != mainDisp.id && !StageTopologyPlanner.isHeadlessPlaceholderDisplay(d) && d.frame.width > 0 && d.frame.height > 0) ? d.frame : nil }
        return CursorFenceGeometry(stageFrame: stageDisp.frame, mainFrame: mainDisp.frame, otherPhysicalFrames: others)
    }

    private func okResp(_ message: String? = nil, running: Bool? = nil) -> StageIPCResponse {
        StageIPCResponse(ok: true, status: statusSnapshot(daemonRunning: running ?? (daemonPID != nil)), message: message)
    }
    private func errResp(_ message: String, code: String, running: Bool? = nil) -> StageIPCResponse {
        StageIPCResponse(ok: false, status: statusSnapshot(daemonRunning: running ?? (daemonPID != nil)), message: message, errorCode: code)
    }
    private func activateStageState(stageID: UInt32, mainID: UInt32?, reused: Bool) {
        (activeStageDisplayID, expectedMainDisplayID, reusedExternalDisplay, activeMode, degradedReason) = (stageID, mainID, reused, .virtualStage, nil)
        if windowState == .degradedKeepBehind { windowState = .backgroundMain }
        publishCursorFenceState(activeMode: .virtualStage, reused: reused, stageID: stageID, expectedMainID: mainID)
    }
    private func resetStageState(degraded: String? = nil, clearExpectedMain: Bool = false, clearHold: Bool = false) {
        (activeStageDisplayID, reusedExternalDisplay, activeMode) = (nil, false, .keepBehind)
        if clearExpectedMain { expectedMainDisplayID = nil }
        if clearHold { recallHoldReason = nil }
        if let degraded { (degradedReason, windowState) = (degraded, .degradedKeepBehind) } else if clearHold { degradedReason = nil }
        publishCursorFenceState(activeMode: .keepBehind, reused: false, stageID: nil, expectedMainID: expectedMainDisplayID)
    }
    private func syncUnparkedWindowState() {
        if recallHoldReason != nil { windowState = .pinnedForHuman }
        else if windowPositioner.isGeminiFrontmost() { windowState = .foregroundMain }
        else if degradedReason != nil { windowState = .degradedKeepBehind }
        else { windowState = .backgroundMain }
    }
    private func withWindowTransaction<T: Sendable>(_ body: (isolated VirtualStageManager) async -> T) async -> T {
        isWindowTransactionInFlight = true
        defer {
            isWindowTransactionInFlight = false
            lastWindowTransactionEndedAtUptimeNs = DispatchTime.now().uptimeNanoseconds
        }
        return await body(self)
    }
    private func teardownOwnedStageWithRescue(wasParked: Bool, fallbackWin: StageRect?, candidates: [DisplayInfo], reason: StageFallbackReason) async {
        if wasParked, let liveWin = windowPositioner.readGeminiWindowFrame() ?? fallbackWin,
           let survivingMain = selectRecallTargetDisplay(from: candidates, excludingOwnedForTeardown: true) {
            _ = await rescueWindowToMain(winFrame: liveWin, targetMain: survivingMain)
        }
        destroyOwnedDisplays()
        resetStageState(degraded: reason.rawValue)
        await sleepIfNeeded(topologySettleDelayNanoseconds)
    }
    private func rollbackDisplayCreation(stageAlloc: VirtualDisplayAllocation?, primaryAlloc: VirtualDisplayAllocation?, originalPlaceholders: [DisplayInfo], reason: StageFallbackReason, detail: String) async -> StageIPCResponse {
        if let s = stageAlloc { displayController.destroyVirtualDisplay(token: s.token) }
        if let p = primaryAlloc { displayController.destroyVirtualDisplay(token: p.token) }
        if !originalPlaceholders.isEmpty {
            try? displayController.configureDisplayOrigins(originalPlaceholders.map { ($0.id, $0.frame.origin) })
        }
        await sleepIfNeeded(topologySettleDelayNanoseconds)
        resetStageState(degraded: reason.rawValue)
        return errResp(detail, code: reason.rawValue)
    }
    private func createAndActivateDisplays(existingMain: DisplayInfo?, primarySize: StageSize?, stageSize: StageSize, stageOrigin: StagePoint) async -> StageIPCResponse {
        let originalPlaceholders = (existingMain == nil) ? displayController.onlineDisplays().filter(StageTopologyPlanner.isHeadlessPlaceholderDisplay) : []
        let placeholderIDs = Set(originalPlaceholders.map(\.id))
        var primaryAlloc: VirtualDisplayAllocation?, stageAlloc: VirtualDisplayAllocation?
        do {
            if let primarySize {
                primaryAlloc = try displayController.createVirtualDisplay(VirtualDisplaySpec(name: StageDisplayConstants.primaryDisplayName, width: Int(primarySize.width), height: Int(primarySize.height), productID: StageDisplayConstants.gddPrimaryProductID, vendorID: StageDisplayConstants.gddVendorID, serialNumber: StageDisplayConstants.gddPrimarySerialNumber))
            }
            stageAlloc = try displayController.createVirtualDisplay(VirtualDisplaySpec(name: StageDisplayConstants.stageDisplayName, width: Int(stageSize.width), height: Int(stageSize.height)))
        } catch {
            return await rollbackDisplayCreation(stageAlloc: stageAlloc, primaryAlloc: primaryAlloc, originalPlaceholders: originalPlaceholders, reason: .displayConfigurationFailed, detail: "Virtual display creation failed: \(error.localizedDescription)")
        }
        let mainID = existingMain?.id ?? primaryAlloc!.displayID, mainOrigin = existingMain?.frame.origin ?? StagePoint(x: 0, y: 0), createdStage = stageAlloc!
        var origins: [(displayID: UInt32, origin: StagePoint)] = [(mainID, mainOrigin), (createdStage.displayID, stageOrigin)]
        for (idx, ph) in displayController.onlineDisplays().filter({ placeholderIDs.contains($0.id) && $0.id != mainID && $0.id != createdStage.displayID }).enumerated() {
            origins.append((ph.id, StagePoint(x: -(ph.frame.width > 0 ? ph.frame.width : 1920) * Double(idx + 1), y: 0)))
        }
        do { try displayController.configureDisplayOrigins(origins) } catch {
            return await rollbackDisplayCreation(stageAlloc: stageAlloc, primaryAlloc: primaryAlloc, originalPlaceholders: originalPlaceholders, reason: .displayConfigurationFailed, detail: "Display origin configuration failed: \(error.localizedDescription)")
        }
        await sleepIfNeeded(topologySettleDelayNanoseconds)
        guard await verifyAndProtectMainDisplay(expectedMainID: mainID, expectedMainOrigin: mainOrigin, stageID: createdStage.displayID, stageOrigin: stageOrigin) else {
            return await rollbackDisplayCreation(stageAlloc: stageAlloc, primaryAlloc: primaryAlloc, originalPlaceholders: originalPlaceholders, reason: .usurpedMainDisplayRollback, detail: "Virtual stage usurped main display; rolled back immediately.")
        }
        (ownedPrimaryAllocation, ownedStageAllocation) = (primaryAlloc, createdStage)
        activateStageState(stageID: createdStage.displayID, mainID: mainID, reused: false)
        return okResp(primaryAlloc != nil ? "Created headless primary + diagonal stage virtual display pair." : "Created diagonal virtual stage display (\(Int(stageSize.width))x\(Int(stageSize.height))) at (\(Int(stageOrigin.x)), \(Int(stageOrigin.y))).")
    }
    private func verifyAndProtectMainDisplay(expectedMainID: UInt32, expectedMainOrigin: StagePoint, stageID: UInt32, stageOrigin: StagePoint) async -> Bool {
        if displayController.mainDisplayID() == expectedMainID { return true }
        guard maxMainDisplayCorrections > 0 else { return false }
        let adjustedStage = StagePoint(x: stageOrigin.x - expectedMainOrigin.x, y: stageOrigin.y - expectedMainOrigin.y)
        for _ in 0..<maxMainDisplayCorrections {
            try? displayController.configureDisplayOrigins([(expectedMainID, StagePoint(x: 0, y: 0)), (stageID, adjustedStage)])
            await sleepIfNeeded(topologySettleDelayNanoseconds)
            if displayController.mainDisplayID() == expectedMainID { return true }
        }
        return displayController.mainDisplayID() == expectedMainID
    }
    private func computeTargetMainWindowRect(currentWindowFrame: StageRect, targetMain: DisplayInfo) -> StageRect {
        let visibleMain: StageRect = {
            if let r = windowPositioner.visibleMainDisplayFrame(), r.width > 0, r.height > 0, r.intersects(targetMain.frame) { return r }
            let inset = (targetMain.frame.height > 440.0) ? 38.0 : 0.0
            return StageRect(x: targetMain.frame.minX, y: targetMain.frame.minY + inset, width: targetMain.frame.width, height: max(1.0, targetMain.frame.height - inset))
        }()
        if let remembered = lastMainScreenFrame { return StageTopologyPlanner.clampFrame(remembered, toVisibleMain: visibleMain) }
        if targetMain.frame.contains(currentWindowFrame.center) { return StageTopologyPlanner.clampFrame(currentWindowFrame, toVisibleMain: visibleMain) }
        let clampedSize = StageSize(width: min(currentWindowFrame.width, visibleMain.width), height: min(currentWindowFrame.height, visibleMain.height))
        return StageTopologyPlanner.clampFrame(StageRect(origin: StageTopologyPlanner.computeRecallWindowOrigin(mainFrame: targetMain.frame, windowSize: clampedSize), size: clampedSize), toVisibleMain: visibleMain)
    }
    private func applyMainWindowFrame(winFrame: StageRect, targetMain: DisplayInfo, precomputedDesired: StageRect? = nil, skipIfAlreadyOnMain: Bool = false, revealFirst: Bool = false) async -> Bool {
        if skipIfAlreadyOnMain, StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) { return true }
        let desiredRect = precomputedDesired ?? computeTargetMainWindowRect(currentWindowFrame: winFrame, targetMain: targetMain)
        transientClampedMainFrame = (lastMainScreenFrame != nil && !Self.approximatelyEqual(desiredRect, lastMainScreenFrame!, tolerance: 2.0)) ? desiredRect : nil
        return await withWindowTransaction { _ in
            let sizeChanged = abs(desiredRect.width - winFrame.width) > 0.5 || abs(desiredRect.height - winFrame.height) > 0.5
            if sizeChanged { _ = windowPositioner.setGeminiWindowSize(desiredRect.size) }
            if !(abs(desiredRect.x - winFrame.x) > 1.0 || abs(desiredRect.y - winFrame.y) > 1.0),
               StageTopologyPlanner.isWindowFullyContained(winFrame, within: targetMain.frame, inset: 0.0) {
                if revealFirst { _ = windowPositioner.revealAndRaiseGeminiWindow() }
                return true
            }
            for attempt in 0..<maxWindowMoveAttempts {
                if sizeChanged { _ = windowPositioner.setGeminiWindowSize(desiredRect.size) }
                _ = windowPositioner.setGeminiWindowOrigin(desiredRect.origin)
                if revealFirst && attempt == 0 { _ = windowPositioner.revealAndRaiseGeminiWindow() }
                await sleepIfNeeded(moveVerifyDelayNanoseconds)
                if let actual = windowPositioner.readGeminiWindowFrame(),
                   StageTopologyPlanner.isWindowFullyContained(actual, within: targetMain.frame, inset: 0.0) { return true }
            }
            return false
        }
    }
    private func rescueWindowToMain(winFrame: StageRect, targetMain: DisplayInfo) async -> Bool {
        let verified = await applyMainWindowFrame(winFrame: winFrame, targetMain: targetMain)
        if verified { syncUnparkedWindowState() }
        return verified
    }
    private func selectRecallTargetDisplay(from displays: [DisplayInfo], excludingOwnedForTeardown: Bool) -> DisplayInfo? {
        var excluded = Set([activeStageDisplayID, ownedStageAllocation?.displayID].compactMap { $0 })
        if excludingOwnedForTeardown, let ownedPrimaryID = ownedPrimaryAllocation?.displayID { excluded.insert(ownedPrimaryID) }
        if let expectedMain = expectedMainDisplayID, !excluded.contains(expectedMain), let hit = displays.first(where: { $0.id == expectedMain }) { return hit }
        if let main = displays.first(where: { $0.isMain && !excluded.contains($0.id) }) { return main }
        if let surviving = displays.first(where: { !excluded.contains($0.id) && !StageTopologyPlanner.isHeadlessPlaceholderDisplay($0) }) { return surviving }
        return excludingOwnedForTeardown ? nil : displays.first(where: \.isMain)
    }
    private func destroyOwnedDisplays() {
        for token in [ownedStageAllocation?.token, ownedPrimaryAllocation?.token].compactMap({ $0 }) { displayController.destroyVirtualDisplay(token: token) }
        (ownedStageAllocation, ownedPrimaryAllocation) = (nil, nil)
    }
    private func sleepIfNeeded(_ nanoseconds: UInt64) async { if nanoseconds > 0 { try? await Task.sleep(nanoseconds: nanoseconds) } }
    private static func approximatelyEqual(_ a: StageRect, _ b: StageRect, tolerance: Double) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}
