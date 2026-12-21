import CoreGraphics
import Foundation
import ImageIO
import Testing
import os

@testable import GDDCore
@testable import GeminiAX

private final class Batch3StageHarness: SystemDisplayControlling, GeminiWindowPositioning,
    @unchecked Sendable
{
    struct Mutable {
        var virtualDisplayAvailable = true
        var displays: [DisplayInfo]
        var mainID: UInt32
        var windowFrame: StageRect?
        var visibleMainFrame: StageRect?
        var frontmost = false
        var nextCreatedDisplayID: UInt32 = 950
        var allocations: [UUID: UInt32] = [:]
        var createCalls = 0
        var reconfigureCalls = 0
        var destroyCalls = 0
        var configureTopologyCalls = 0
        var configureOriginsCalls = 0
        var windowOriginWrites = 0
    }

    let state: OSAllocatedUnfairLock<Mutable>

    init(
        displays: [DisplayInfo],
        mainID: UInt32,
        windowFrame: StageRect? = StageRect(x: 120, y: 80, width: 1280, height: 800)
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: Mutable(
                displays: displays,
                mainID: mainID,
                windowFrame: windowFrame,
                visibleMainFrame: displays.first(where: { $0.id == mainID }).map {
                    StageRect(x: $0.frame.x, y: $0.frame.y + 38, width: $0.frame.width, height: $0.frame.height - 98)
                }
            ))
    }

    func resetMutationCounters() {
        state.withLock {
            $0.createCalls = 0
            $0.reconfigureCalls = 0
            $0.destroyCalls = 0
            $0.configureTopologyCalls = 0
            $0.configureOriginsCalls = 0
            $0.windowOriginWrites = 0
        }
    }

    var totalTopologyMutations: Int {
        state.withLock {
            $0.createCalls + $0.reconfigureCalls + $0.destroyCalls
                + $0.configureTopologyCalls + $0.configureOriginsCalls
        }
    }

    var isVirtualDisplayAvailable: Bool { state.withLock { $0.virtualDisplayAvailable } }
    func onlineDisplays() -> [DisplayInfo] { state.withLock { $0.displays } }
    func mainDisplayID() -> UInt32 { state.withLock { $0.mainID } }

    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        state.withLock { s in
            s.createCalls += 1
            let dispID = s.nextCreatedDisplayID
            s.nextCreatedDisplayID += 1
            let alloc = VirtualDisplayAllocation(displayID: dispID)
            s.allocations[alloc.token] = dispID
            if s.displays.isEmpty { s.mainID = dispID }
            let disp = DisplayInfo(
                id: dispID,
                frame: StageRect(x: 0, y: 0, width: Double(spec.width), height: Double(spec.height)),
                isMain: s.mainID == dispID,
                isBuiltin: false,
                vendorNumber: spec.vendorID,
                modelNumber: spec.productID,
                serialNumber: spec.serialNumber,
                name: spec.name,
                hasPhysicalFramebuffer: false,
                ownedStageIDs: Set(s.allocations.values)
            )
            s.displays.append(disp)
            return alloc
        }
    }

    func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool
    ) throws {
        _ = (refreshRate, hiDPI)
        try state.withLock { s in
            s.reconfigureCalls += 1
            guard let id = s.allocations[token],
                let idx = s.displays.firstIndex(where: { $0.id == id })
            else {
                throw VirtualStageError.virtualDisplayReconfigureFailed("Missing token")
            }
            s.displays[idx].frame.width = Double(width)
            s.displays[idx].frame.height = Double(height)
        }
    }

    func destroyVirtualDisplay(token: UUID) {
        state.withLock { s in
            s.destroyCalls += 1
            guard let id = s.allocations.removeValue(forKey: token) else { return }
            s.displays.removeAll { $0.id == id }
            if s.mainID == id {
                s.mainID = s.displays.first?.id ?? 0
            }
            for i in s.displays.indices {
                s.displays[i].isMain = (s.displays[i].id == s.mainID)
            }
        }
    }

    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        state.withLock { s in
            s.configureOriginsCalls += 1
            applyOrigins(&s, origins: origins, unmirrorIDs: [])
        }
    }

    func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorDisplayIDs: [UInt32]
    ) throws {
        state.withLock { s in
            s.configureTopologyCalls += 1
            applyOrigins(&s, origins: origins, unmirrorIDs: Set(unmirrorDisplayIDs))
        }
    }

    private func applyOrigins(
        _ s: inout Mutable,
        origins: [(displayID: UInt32, origin: StagePoint)],
        unmirrorIDs: Set<UInt32>
    ) {
        for uid in unmirrorIDs {
            for i in s.displays.indices
            where s.displays[i].id == uid || s.displays[i].mirrorsDisplayID == uid {
                s.displays[i].isInMirrorSet = false
                s.displays[i].mirrorsDisplayID = 0
            }
        }
        for (dispID, pt) in origins {
            if let idx = s.displays.firstIndex(where: { $0.id == dispID }) {
                s.displays[idx].frame.x = pt.x
                s.displays[idx].frame.y = pt.y
            }
        }
        if let zeroIdx = s.displays.firstIndex(where: {
            abs($0.frame.x) < 0.5 && abs($0.frame.y) < 0.5
        }) {
            s.mainID = s.displays[zeroIdx].id
        }
        for i in s.displays.indices {
            s.displays[i].isMain = (s.displays[i].id == s.mainID)
        }
    }

    func readGeminiWindowFrame() -> StageRect? { state.withLock { $0.windowFrame } }

    @discardableResult
    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            s.windowOriginWrites += 1
            guard var f = s.windowFrame else { return false }
            f.x = origin.x
            f.y = origin.y
            s.windowFrame = f
            return true
        }
    }

    @discardableResult
    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.width = size.width
            f.height = size.height
            s.windowFrame = f
            return true
        }
    }

    func visibleMainDisplayFrame() -> StageRect? { state.withLock { $0.visibleMainFrame } }
    func isGeminiFrontmost() -> Bool { state.withLock { $0.frontmost } }
    @discardableResult func revealAndRaiseGeminiWindow() -> Bool { true }
}

@Suite("v5.8.2 Batch 3 AX & Stage Regressions: Session Probe, DP HPD Freeze, Unlock Self-Heal & Live Smoke")
struct V582Batch3AXTests {
    @Test(
        "SystemSessionProbe classifies CGSession lock dictionary, off-console switch, asleep monitors,..."
    )
    func systemSessionProbeTriStateResolution() {
        #expect(SystemSessionProbe.isScreenLocked(in: nil) == false)
        #expect(
            SystemSessionProbe.isScreenLocked(in: [
                SystemSessionProbe.screenIsLockedKey: NSNumber(value: true)
            ]) == true)
        #expect(
            SystemSessionProbe.isScreenLocked(in: [
                SystemSessionProbe.onConsoleKey: NSNumber(value: false)
            ]) == true)
        #expect(
            SystemSessionProbe.isScreenLocked(in: [
                SystemSessionProbe.screenIsLockedKey: NSNumber(value: false),
                SystemSessionProbe.onConsoleKey: NSNumber(value: true),
            ]) == false)

        let awakeMonitor = DisplayInfo(
            id: 1, frame: StageRect(x: 0, y: 0, width: 2560, height: 1440),
            isMain: true, isBuiltin: false, vendorNumber: 0x10AC, isActive: true, isAsleep: false
        )
        var sleepingMonitor = awakeMonitor
        sleepingMonitor.isActive = false
        sleepingMonitor.isAsleep = true

        // 1. Screen locked takes highest precedence:
        #expect(
            SystemSessionProbe.resolveInteractiveState(
                isScreenLocked: true, displays: [awakeMonitor]
            ) == .screenLocked)

        // 2. Unlocked + all online human monitors asleep -> .displayAsleepUnlocked:
        #expect(
            SystemSessionProbe.resolveInteractiveState(
                isScreenLocked: false, displays: [sleepingMonitor]
            ) == .displayAsleepUnlocked)

        // 3. Unlocked + external DP HPD dropped (`displays: []`) with `displaySleepLatched: true` ->
        // .displayAsleepUnlocked:
        #expect(
            SystemSessionProbe.resolveInteractiveState(
                isScreenLocked: false, displaySleepLatched: true, displays: []
            ) == .displayAsleepUnlocked)

        // 4. Pure headless Mac Studio (unlocked, unlatched, 0 human displays) -> .active:
        #expect(
            SystemSessionProbe.resolveInteractiveState(
                isScreenLocked: false, displays: []
            ) == .active)
    }

    @Test(
        "VirtualStageManager freezes topology across screen lock & screensDidSleep + external DP HPD d..."
    )
    func virtualStageTopologyFreezeAcrossLockAndDPHPDDisconnect() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-b3-stage-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dpMonitor = DisplayInfo(
            id: 77,
            frame: StageRect(x: 0, y: 0, width: 2560, height: 1440),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B3,
            name: "DELL 4K DP"
        )
        let savedMainFrame = StageRect(x: 200, y: 120, width: 1280, height: 800)
        let harness = Batch3StageHarness(
            displays: [dpMonitor], mainID: 77, windowFrame: savedMainFrame)
        let lockedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)

        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: StageWindowPrefsStore(stateDir: tempDir),
            stagePrefsStore: StageUserPrefsStore(stateDir: tempDir),
            screenLockReader: { lockedFlag.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            uptimeNanosecondsProvider: { clockNs.withLock { $0 } },
            daemonPID: 999
        )

        // Park initially while active:
        let initialPark = await manager.parkGeminiWindow(respectRecallHold: true)
        #expect(initialPark.ok == true)
        #expect(initialPark.status?.isGeminiParked == true)
        #expect(initialPark.status?.lastMainScreenFrame == savedMainFrame)
        let stageID = try #require(initialPark.status?.stageDisplay?.id)

        // 1. Simulate `screensDidSleep` followed 2s later by external DP monitor dropping HPD (`dpMonitor`
        // vanishes, stage becomes sole display):
        manager.setDisplaySleepLatched(true)
        #expect(await manager.sessionInteractiveState() == .displayAsleepUnlocked)
        harness.state.withLock { s in
            s.displays.removeAll { $0.id == 77 }
            s.mainID = stageID
            for i in s.displays.indices { s.displays[i].isMain = (s.displays[i].id == stageID) }
        }
        harness.resetMutationCounters()

        // Arbitrary `cg_display_reconfigured` and `screen_parameters_changed` MUST NOT clear sleep latch or destroy
        // stage!
        _ = await manager.reconcileTopologyAfterSystemEvent(reason: "cg_display_reconfigured")
        _ = await manager.reconcileTopologyAfterSystemEvent(reason: "screen_parameters_changed")
        _ = await manager.ensureStage()
        _ = await manager.parkGeminiWindow(respectRecallHold: true)
        _ = await manager.reclaimHeadlessCanvasIfIdle(force: true)
        #expect(
            await manager.recordMainScreenWindowFrameIfValid(
                StageRect(x: 10, y: 40, width: 900, height: 700)) == false)

        #expect(harness.totalTopologyMutations == 0)
        #expect(harness.state.withLock { $0.windowOriginWrites } == 0)
        let asleepSnap = await manager.statusSnapshot()
        #expect(asleepSnap.degradedReason == nil)
        #expect(asleepSnap.lastMainScreenFrame == savedMainFrame)

        // 2. Screen locks while asleep (`screens_wake` onto macOS Lock Screen): MUST remain `.screenLocked` and frozen!
        lockedFlag.withLock { $0 = true }
        manager.setScreenLockLatched(true)
        harness.state.withLock { s in
            s.displays.insert(dpMonitor, at: 0)
            s.mainID = 77
            for i in s.displays.indices { s.displays[i].isMain = (s.displays[i].id == 77) }
        }
        _ = await manager.healStageAfterWakeOrUnlock(reason: "screens_wake")
        #expect(await manager.sessionInteractiveState() == .screenLocked)
        #expect(harness.totalTopologyMutations == 0)
        #expect(await manager.statusSnapshot().degradedReason == nil)

        // Verify DoctorReport.notes surfaces read-only session state while StageStatusSnapshot keeps exact 25 keys
        // & nil degradedReason:
        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: manager,
            stagePrefsStore: StageUserPrefsStore(stateDir: tempDir),
            screenLockReader: { lockedFlag.withLock { $0 } }
        )
        let docLocked = await driver.doctor(includeModels: false, includeFolders: false)
        #expect(docLocked.notes.contains { $0.contains("screen_locked") })
        #expect(await manager.statusSnapshot().degradedReason == nil)

        // 3. Simulate stage lost during deep sleep, then unlock while Gemini is frontmost (`!isGeminiFrontmost()`
        // guard):
        harness.state.withLock { s in
            s.allocations.removeAll()
            s.displays = [dpMonitor]
            s.mainID = 77
            s.windowFrame = savedMainFrame
            s.frontmost = true
        }
        lockedFlag.withLock { $0 = false }
        let healFrontmost = await manager.healStageAfterWakeOrUnlock(reason: "screen_unlocked")
        #expect(await manager.sessionInteractiveState() == .active)
        // Missing stage was rebuilt, AND foreground user window was NOT stolen/parked!
        #expect(healFrontmost.status?.stageDisplay != nil)
        #expect(healFrontmost.status?.isGeminiParked == false)
        #expect(harness.state.withLock { $0.windowFrame } == savedMainFrame)

        // 4. Also verify `recallHoldReason != nil` blocks auto-repark on unlock self-heal:
        harness.state.withLock { $0.frontmost = false }
        _ = await manager.recallGeminiWindow(reason: "needs_approval")
        let healHeld = await manager.healStageAfterWakeOrUnlock(reason: "screen_unlocked")
        #expect(healHeld.status?.recallHoldReason == "needs_approval")
        #expect(healHeld.status?.isGeminiParked == false)

        // 5. Once recall hold is released and Gemini is in background, wake/unlock self-heal &
        // `parkWindowOnStageIfEnabled` recover from transient degradedReason:
        _ = await manager.releaseRecallHold(reason: "needs_approval")
        let healBackground = await manager.healStageAfterWakeOrUnlock(reason: "screen_unlocked")
        #expect(healBackground.status?.isGeminiParked == true)

        // Verify `GeminiDriver.parkWindowOnStageIfEnabled` breaks non-manual degraded deadlock:
        final class TransientDegradedStageStub: StageControlling, @unchecked Sendable {
            let parkedCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
            var degraded: String? = StageFallbackReason.displayConfigurationFailed.rawValue
            func handle(_ directive: StageDirective) async -> StageOutcome {
                if directive.action == .park {
                    parkedCalls.withLock { $0 += 1 }
                    degraded = nil
                }
                return StageOutcome(ok: true, status: await statusSnapshot(daemonRunning: true))
            }
            func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot {
                StageStatusSnapshot(
                    daemonRunning: daemonRunning,
                    virtualDisplayAvailable: true,
                    activeMode: .keepBehind,
                    isHeadless: false,
                    isGeminiParked: false,
                    degradedReason: degraded,
                    onlineDisplayCount: 1
                )
            }
        }
        let stub = TransientDegradedStageStub()
        let healingDriver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: stub,
            stagePrefsStore: StageUserPrefsStore(stateDir: tempDir),
            screenLockReader: { false }
        )
        await healingDriver.parkWindowOnStageIfEnabled()
        #expect(stub.parkedCalls.withLock { $0 } == 1)

        // Manual `manual_stage_off` is still respected and NOT overridden:
        stub.degraded = "manual_stage_off"
        await healingDriver.parkWindowOnStageIfEnabled()
        #expect(stub.parkedCalls.withLock { $0 } == 1)
    }

    @Test(
        "StageEventMonitor registers & removes distributed lock observers cleanly, triggers immediate..."
    )
    @MainActor
    func stageEventMonitorObserverLifecycleImmediateWakeAndLateDPHeal() async throws {
        let dpMonitor = DisplayInfo(
            id: 88,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: false,
            vendorNumber: 0x10AC,
            name: "DP Display"
        )
        let harness = Batch3StageHarness(
            displays: [],
            mainID: 0,
            windowFrame: StageRect(x: 100, y: 80, width: 1200, height: 760)
        )
        let lockedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 5_000_000_000)
        let wakeEvents = OSAllocatedUnfairLock<[String]>(initialState: [])

        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            screenLockReader: { lockedFlag.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            uptimeNanosecondsProvider: { clockNs.withLock { $0 } },
            daemonPID: 321
        )
        let monitor = StageEventMonitor(
            manager: manager,
            displayController: harness,
            windowPositioner: harness,
            cursorFenceEnabled: false,
            uptimeNanosecondsProvider: { clockNs.withLock { $0 } },
            topologyDebounceNanoseconds: 10_000_000,
            onSessionWakeOrUnlock: { reason in
                wakeEvents.withLock { $0.append(reason) }
            },
            allowLiveSessionEventTap: false
        )
        monitor.start()
        #expect(monitor.registeredDistributedObserverCountForTesting == 2)
        #expect(monitor.registeredWorkspaceObserverCountForTesting == 12)

        // 1. Sleep + lock latches engage immediately:
        monitor.handleSessionSleepOrLockEvent(reason: "screens_sleep")
        monitor.handleSessionSleepOrLockEvent(reason: "screen_locked")
        #expect(await manager.sessionInteractiveState() == .screenLocked)

        // 2. Unlock arrives BEFORE slow DP monitor HPD (`displays` still empty at t=0):
        //    onSessionWakeOrUnlock fires immediately (`wakeKeeperImmediately`), and late DP heal window arms!
        monitor.handleSessionWakeOrUnlockEvent(reason: "screen_unlocked")
        #expect(wakeEvents.withLock { $0 }.contains("screen_unlocked"))
        #expect(manager.hasPendingWakeHealWindow == true)
        try await Task.sleep(nanoseconds: 35_000_000)
        // Still pure 0-display while waiting for DP HPD:
        #expect(await manager.statusSnapshot().stageDisplay == nil)

        // 3. 500ms later, external DP monitor finishes HPD link training and fires `cg_display_reconfigured`:
        clockNs.withLock { $0 += 500_000_000 }
        harness.state.withLock {
            $0.displays = [dpMonitor]
            $0.mainID = 88
        }
        monitor.handleDisplayReconfiguration(flags: [])
        try await Task.sleep(nanoseconds: 45_000_000)

        let healedSnap = await manager.statusSnapshot()
        #expect(healedSnap.activeMode == .virtualStage)
        #expect(healedSnap.stageDisplay != nil)
        #expect(healedSnap.isGeminiParked == true)
        #expect(manager.hasPendingWakeHealWindow == false)

        // 4. `stop()` removes 100% of workspace and distributed notification observers:
        monitor.stop()
        #expect(monitor.registeredDistributedObserverCountForTesting == 0)
        #expect(monitor.registeredWorkspaceObserverCountForTesting == 0)
    }

    @Test(
        "Live smoke 4-step executor & 64x64 smoke PNG verify zero focus steal, zero send click, clipbo..."
    )
    func liveSmokeFourStepOrchestratorAndSmokePNGVerification() async throws {
        // 1. Verify 64x64 transparent smoke PNG payload:
        let pngData = try ImageTranscoder.makeSmokeTestPNGData(width: 64, height: 64)
        let src = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(cg.width == 64)
        #expect(cg.height == 64)
        #expect(ImageTranscoder.hasNonOpaqueAlpha(cg) == true)

        // 2. Verify 4-step idle pass with zero send and intact frontmost PID:
        let stepCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let passHooks = GeminiDriver.LiveSmokeExecutionHooks(
            sessionState: { .active },
            isGeminiFrontmost: { false },
            frontmostPID: { 5150 },
            geminiPID: { 9090 },
            step1PasteAndRestore: {
                stepCounter.withLock { $0 += 1 }
                return (true, "64x64 PNG mounted & clipboard restored")
            },
            step2ImageToolAndAspectRatio: {
                stepCounter.withLock { $0 += 1 }
                return "16:9 verified, 0 open menus"
            },
            step3BlankDraftAndSidebarScan: {
                stepCounter.withLock { $0 += 1 }
                return "draft clean, sidebar scanned"
            },
            step4StageAndSessionHealth: {
                stepCounter.withLock { $0 += 1 }
                let snap = StageStatusSnapshot(
                    daemonRunning: true, virtualDisplayAvailable: true,
                    activeMode: .virtualStage, isHeadless: false, isGeminiParked: true,
                    onlineDisplayCount: 2)
                return (snap, "parked on virtual_stage")
            }
        )
        let passReport = await GeminiDriver.executeLiveSmokeSteps(hooks: passHooks)
        #expect(passReport.ok == true)
        #expect(passReport.skipped == false)
        #expect(passReport.exitCode == 0)
        #expect(passReport.focusStolen == false)
        #expect(passReport.clipboardRestored == true)
        #expect(passReport.sendClicked == false)
        #expect(passReport.steps.count == 4)
        #expect(stepCounter.withLock { $0 } == 4)

        // 3. Verify focus-steal mid-smoke immediately flags `focusStolen == true` and fails (`exitCode == 1`):
        let livePID = OSAllocatedUnfairLock<Int32>(initialState: 5150)
        let stealHooks = GeminiDriver.LiveSmokeExecutionHooks(
            sessionState: { .active },
            isGeminiFrontmost: { livePID.withLock { $0 == 9090 } },
            frontmostPID: { livePID.withLock { $0 } },
            geminiPID: { 9090 },
            step1PasteAndRestore: { (true, "ok") },
            step2ImageToolAndAspectRatio: {
                livePID.withLock { $0 = 9090 }
                return "stole focus"
            },
            step3BlankDraftAndSidebarScan: { "clean" },
            step4StageAndSessionHealth: { (nil, "ok") }
        )
        let stealReport = await GeminiDriver.executeLiveSmokeSteps(hooks: stealHooks)
        #expect(stealReport.ok == false)
        #expect(stealReport.focusStolen == true)
        #expect(stealReport.exitCode == 1)
    }
}
