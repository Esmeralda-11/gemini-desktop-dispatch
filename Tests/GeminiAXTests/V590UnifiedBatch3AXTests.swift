import Darwin
import Foundation
import Testing
import os

@testable import GDDCore
@testable import GeminiAX

private final class Batch3StageHarness: SystemDisplayControlling, GeminiWindowPositioning, @unchecked Sendable {
    struct State {
        var displays: [DisplayInfo]
        var mainID: UInt32
        var windowFrame: StageRect?
        var nextDisplayID: UInt32 = 900
        var ownedTokenToID: [UUID: UInt32] = [:]
        var onDestroyDisplay: (@Sendable () -> Void)?
    }

    let state: OSAllocatedUnfairLock<State>
    let isVirtualDisplayAvailable = true

    init(displays: [DisplayInfo], mainID: UInt32, windowFrame: StageRect?) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(displays: displays, mainID: mainID, windowFrame: windowFrame))
    }

    func onlineDisplays() -> [DisplayInfo] { state.withLock { $0.displays } }
    func mainDisplayID() -> UInt32 { state.withLock { $0.mainID } }
    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        state.withLock { s in
            let id = s.nextDisplayID
            s.nextDisplayID += 1
            let token = UUID()
            s.ownedTokenToID[token] = id
            s.displays.append(
                DisplayInfo(
                    id: id,
                    frame: StageRect(x: 1920, y: 108, width: Double(spec.width), height: Double(spec.height)),
                    isMain: false, isBuiltin: false,
                    vendorNumber: spec.vendorID, modelNumber: spec.productID,
                    serialNumber: spec.serialNumber, name: spec.name,
                    hasPhysicalFramebuffer: false))
            return VirtualDisplayAllocation(token: token, displayID: id)
        }
    }
    func reconfigureVirtualDisplay(
        token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool
    ) throws {
        _ = (token, width, height, refreshRate, hiDPI)
        throw NSError(domain: "Batch3Harness", code: 1)
    }
    func destroyVirtualDisplay(token: UUID) {
        let hook = state.withLock { s -> (@Sendable () -> Void)? in
            if let id = s.ownedTokenToID.removeValue(forKey: token) {
                s.displays.removeAll { $0.id == id }
            }
            return s.onDestroyDisplay
        }
        hook?()
    }
    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        try configureDisplayTopology(origins: origins, unmirrorDisplayIDs: [])
    }
    func configureDisplayTopology(
        origins: [(displayID: UInt32, origin: StagePoint)], unmirrorDisplayIDs: [UInt32]
    ) throws {
        _ = unmirrorDisplayIDs
        state.withLock { s in
            for (id, origin) in origins {
                if let idx = s.displays.firstIndex(where: { $0.id == id }) {
                    s.displays[idx].frame.x = origin.x
                    s.displays[idx].frame.y = origin.y
                    if origin.x == 0 && origin.y == 0 { s.mainID = id }
                }
            }
            for idx in s.displays.indices {
                s.displays[idx].isMain = (s.displays[idx].id == s.mainID)
            }
        }
    }
    func readGeminiWindowFrame() -> StageRect? { state.withLock { $0.windowFrame } }
    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.x = origin.x
            f.y = origin.y
            s.windowFrame = f
            return true
        }
    }
    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            guard var f = s.windowFrame else { return false }
            f.width = size.width
            f.height = size.height
            s.windowFrame = f
            return true
        }
    }
    func revealAndRaiseGeminiWindow() -> Bool { true }
    func isGeminiFrontmost() -> Bool { false }
    func visibleMainDisplayFrame() -> StageRect? { StageRect(x: 0, y: 25, width: 1920, height: 1055) }
}

@Suite("v5.9.0 Unified Batch 3 AX & Daemon Tests")
struct V590UnifiedBatch3AXTests {
    private static func makeMainDisplay(id: UInt32 = 1, asleep: Bool = false) -> DisplayInfo {
        DisplayInfo(
            id: id, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true, isBuiltin: true, vendorNumber: 0x0610,
            isActive: !asleep, isAsleep: asleep)
    }

    @Test(
        "B3.1 + S3-LockPower: 2-tier monotonic wake watermark, passive reconfig pre-gate, and screenLock power freeze"
    )
    @MainActor
    func stageSessionMachineTwoTierWatermarkAndScreenLockPowerFreeze() async throws {
        let locked = OSAllocatedUnfairLock(initialState: false)
        let clockNs = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        let wakeEvents = OSAllocatedUnfairLock<[String]>(initialState: [])
        let powerFreezeEvents = OSAllocatedUnfairLock<[Bool]>(initialState: [])

        let dpMonitor = Self.makeMainDisplay(id: 77, asleep: false)
        let harness = Batch3StageHarness(
            displays: [dpMonitor], mainID: 77,
            windowFrame: StageRect(x: 100, y: 100, width: 1200, height: 780))

        let mgr = VirtualStageManager(
            displayController: harness, windowPositioner: harness,
            screenLockReader: { locked.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0, topologySettleDelayNanoseconds: 0,
            uptimeNanosecondsProvider: { clockNs.withLock { $0 } }, daemonPID: 99)
        mgr.setOnSystemSleepFrozenChanged { frozen in
            powerFreezeEvents.withLock { $0.append(frozen) }
        }
        let monitor = StageEventMonitor(
            manager: mgr, displayController: harness, windowPositioner: harness,
            cursorFenceEnabled: false,
            uptimeNanosecondsProvider: { clockNs.withLock { $0 } },
            topologyDebounceNanoseconds: 10_000_000,
            onSessionWakeOrUnlock: { reason in wakeEvents.withLock { $0.append(reason) } },
            allowLiveSessionEventTap: false)
        monitor.start()
        defer { monitor.stop() }

        // 1. Display sleep alone MUST NOT freeze power assertions, and passive DP disconnect MUST NOT fire wake!
        monitor.handleSessionSleepOrLockEvent(reason: "screens_sleep")
        #expect(mgr.isFrozenBySystemSleepOrScreenLock == false)
        #expect(powerFreezeEvents.withLock { $0 }.isEmpty)
        harness.state.withLock { $0.displays = [] }
        monitor.handleDisplayReconfiguration(flags: [])
        #expect(wakeEvents.withLock { $0 }.isEmpty)

        // 2. Screen lock MUST immediately freeze power assertions (S3-LockPower).
        locked.withLock { $0 = true }
        monitor.handleSessionSleepOrLockEvent(reason: "screen_locked")
        #expect(mgr.isFrozenBySystemSleepOrScreenLock == true)
        #expect(powerFreezeEvents.withLock { $0 } == [true])

        // 3. Mouse jiggle (`screens_wake`) while screen is still locked MUST stay Tier 0 (0 wake callbacks).
        monitor.handleSessionWakeOrUnlockEvent(reason: "screens_wake")
        #expect(wakeEvents.withLock { $0 }.isEmpty)
        #expect(mgr.isFrozenBySystemSleepOrScreenLock == true)

        // 4. Unlock while DP monitor is still dark -> unfreezes power + advances Tier 0 -> Tier 1 (1st callback).
        locked.withLock { $0 = false }
        monitor.handleSessionWakeOrUnlockEvent(reason: "screen_unlocked")
        #expect(mgr.isFrozenBySystemSleepOrScreenLock == false)
        #expect(powerFreezeEvents.withLock { $0 } == [true, false])
        #expect(wakeEvents.withLock { $0 }.count == 1)

        // 5. Slow DP monitor finishes HPD inside wake heal window -> same-lock clear + Tier 1 -> Tier 2 (2nd callback).
        clockNs.withLock { $0 += 200_000_000 }
        harness.state.withLock {
            $0.displays = [dpMonitor]
            $0.mainID = 77
        }
        monitor.handleDisplayReconfiguration(flags: [])
        #expect(wakeEvents.withLock { $0 }.count == 2)

        // 6. Repeat cg_display_reconfigured in same sleepEpoch at Tier 2 -> 100% suppressed!
        clockNs.withLock { $0 += 100_000_000 }
        monitor.handleDisplayReconfiguration(flags: [])
        #expect(wakeEvents.withLock { $0 }.count == 2)
    }

    @Test("S3-Unlock: bounded unlockRetry self-heals when screenLockReader lags behind screen_unlocked")
    @MainActor
    func unlockRetrySelfHealsTransientScreenLockLag() async throws {
        let locked = OSAllocatedUnfairLock(initialState: true)
        let wakeEvents = OSAllocatedUnfairLock<[String]>(initialState: [])
        let harness = Batch3StageHarness(
            displays: [Self.makeMainDisplay()], mainID: 1,
            windowFrame: StageRect(x: 100, y: 100, width: 1200, height: 780))

        let mgr = VirtualStageManager(
            displayController: harness, windowPositioner: harness,
            screenLockReader: { locked.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0, topologySettleDelayNanoseconds: 0, daemonPID: 101)
        let monitor = StageEventMonitor(
            manager: mgr, displayController: harness, windowPositioner: harness,
            unlockRetryScheduleMilliseconds: [15, 15, 15],
            cursorFenceEnabled: false,
            topologyDebounceNanoseconds: 5_000_000,
            onSessionWakeOrUnlock: { reason in wakeEvents.withLock { $0.append(reason) } },
            allowLiveSessionEventTap: false)
        monitor.start()
        defer { monitor.stop() }

        monitor.handleSessionSleepOrLockEvent(reason: "screen_locked")
        // Notification fires while CGSession lock flag is transiently still true:
        monitor.handleSessionWakeOrUnlockEvent(reason: "screen_unlocked")
        #expect(mgr.isFrozenBySystemSleepOrScreenLock == true)
        #expect(wakeEvents.withLock { $0 }.isEmpty)

        // 10ms later CGSession clears the lock flag -> unlockRetry automatically finishes unfreezing!
        try await Task.sleep(nanoseconds: 10_000_000)
        locked.withLock { $0 = false }
        try await Task.sleep(nanoseconds: 70_000_000)

        #expect(mgr.isFrozenBySystemSleepOrScreenLock == false)
        #expect(wakeEvents.withLock { $0 } == ["screen_unlocked"])
    }

    @Test(
        "B3.1.3: in-flight stage transaction serves atomic 25-field committed projection while passing live lock state"
    )
    func atomicStageProjectionDuringInFlightTransaction() async throws {
        let locked = OSAllocatedUnfairLock(initialState: false)
        let harness = Batch3StageHarness(
            displays: [Self.makeMainDisplay()], mainID: 1,
            windowFrame: StageRect(x: 100, y: 100, width: 1200, height: 780))
        let mgr = VirtualStageManager(
            displayController: harness, windowPositioner: harness,
            screenLockReader: { locked.withLock { $0 } },
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 120_000_000,
            daemonPID: 202)

        // Establish parked virtual stage first.
        let parked = await mgr.parkGeminiWindow(respectRecallHold: false)
        #expect(parked.ok == true)
        #expect(parked.status?.activeMode == .virtualStage)
        #expect(parked.status?.isGeminiParked == true)
        #expect(await mgr.currentLeaseMode == .isolatedStage)

        // Trigger a recreation (reconfigure throws -> teardownOwned suspends for 120ms settle before recreate).
        let destroyedFlag = OSAllocatedUnfairLock(initialState: false)
        harness.state.withLock { s in
            s.onDestroyDisplay = { destroyedFlag.withLock { $0 = true } }
        }
        let txTask = Task {
            await mgr.ensureStage(requestedWindowSize: StageSize(width: 1450, height: 820))
        }
        for _ in 0..<200 where !destroyedFlag.withLock({ $0 }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(destroyedFlag.withLock { $0 } == true)

        // Mid-transaction after teardownOwned destroyed the old display:
        // External readers MUST see the committed pre-transaction 25-field projection + leaseMode!
        let midSnap = await mgr.statusSnapshot(daemonRunning: true)
        let midStatusOutcome = await mgr.handle(.status)
        let midLease = await mgr.currentLeaseMode
        #expect(midSnap.activeMode == .virtualStage)
        #expect(midSnap.isGeminiParked == true)
        #expect(midStatusOutcome.status?.activeMode == .virtualStage)
        #expect(midLease == .isolatedStage)

        // Live screen lock MUST still penetrate sessionReadiness immediately during in-flight transaction!
        locked.withLock { $0 = true }
        let midReadiness = await mgr.sessionReadiness()
        #expect(midReadiness.interactiveState == .screenLocked)
        locked.withLock { $0 = false }

        let finalOut = await txTask.value
        #expect(finalOut.ok == true)
        #expect(finalOut.status?.activeMode == .virtualStage)
    }

    @Test("S3-Daemon0Hz: event-driven DispatchSourceRead listener serves clients, reaps tasks, and stops cleanly")
    func daemonZeroHzEventDrivenAcceptReapAndStop() async throws {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-0hz-\(String.lowerUUID(prefix: 8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sockPath = root.appendingPathComponent("gdd.sock").path
        let lockPath = root.appendingPathComponent("gdd.lock").path
        let daemon = try GDDDaemon(
            stateDir: root, slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            socketPath: sockPath, lockPath: lockPath,
            driver: FakeDriverForDaemon0Hz(),
            enableBackgroundKeeper: false, autoEnsureOnStart: false, recoverOnStart: false)

        let runTask = Task { try await daemon.run(installSignalHandlers: false) }
        let client = DaemonClient(
            socketPath: sockPath, timeoutMilliseconds: 2_000, enableAutoBootstrap: false)

        // Wait until socket is bound and ping responds cleanly across 2 sequential requests.
        var pingOK = false
        for _ in 0..<40 {
            if let resp = try? await client.ping(), resp.ok {
                pingOK = true
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(pingOK == true)
        let ping2 = try await client.ping()
        #expect(ping2.ok == true)

        // Wait briefly for client defer wakeup to reap finished serve tasks immediately (no 50ms poll).
        for _ in 0..<20 where daemon.unreapedServeTaskCountForTesting > 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(daemon.unreapedServeTaskCountForTesting == 0)

        daemon.requestStop()
        try await runTask.value
    }
}

private actor FakeDriverForDaemon0Hz: GeminiDriving {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
    }
    func readAuthorizedFolders() async -> [AuthorizedFolderEntry] { [] }
    func isUserActivelyUsingGeminiForeground() async -> Bool { false }
    func sessionExecutionCapability() async -> SessionExecutionCapability {
        SessionExecutionCapability(interactiveState: .active, isSystemSleepingOrDarkWake: false)
    }
    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(
            conversation: ConversationRef(id: "c_0hz"), appliedModel: request.model,
            appliedLevel: request.level, appliedMode: request.mode, appliedFolder: request.folder)
    }
    func read(_ conversation: ConversationRef) async throws -> TurnState { .done(markdown: "ok", steps: []) }
    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {}
}
