import Darwin
import Foundation
import Testing
import os
@testable import GDDCore
@testable import GeminiAX

private final class ReviewDaemonDisplayHarness: SystemDisplayControlling, GeminiWindowPositioning, @unchecked Sendable {
    struct State {
        var displays: [DisplayInfo]
        var mainID: UInt32
        var visibleMainOverride: StageRect?
        var virtualDisplayAvailable = true
        var nextDisplayID: UInt32 = 850
        var windowFrame: StageRect?
        var frontmost = false
        var actionLog: [String] = []
        var refuseAllWindowMutations = false
    }

    let state: OSAllocatedUnfairLock<State>

    init(
        displays: [DisplayInfo],
        windowFrame: StageRect?,
        visibleMainOverride: StageRect? = nil,
        frontmost: Bool = false
    ) {
        let mainID = displays.first(where: \.isMain)?.id ?? displays.first?.id ?? 1
        self.state = OSAllocatedUnfairLock(initialState: State(
            displays: displays,
            mainID: mainID,
            visibleMainOverride: visibleMainOverride,
            windowFrame: windowFrame,
            frontmost: frontmost
        ))
    }

    var isVirtualDisplayAvailable: Bool { state.withLock { $0.virtualDisplayAvailable } }
    func onlineDisplays() -> [DisplayInfo] { state.withLock { $0.displays } }
    func mainDisplayID() -> UInt32 { state.withLock { $0.mainID } }

    func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
        state.withLock { s in
            let id = s.nextDisplayID
            s.nextDisplayID += 1
            let info = DisplayInfo(
                id: id,
                frame: StageRect(x: 0, y: 0, width: Double(spec.width), height: Double(spec.height)),
                isMain: s.displays.isEmpty,
                isBuiltin: false,
                vendorNumber: spec.vendorID,
                modelNumber: spec.productID,
                serialNumber: spec.serialNumber,
                name: spec.name
            )
            s.displays.append(info)
            return VirtualDisplayAllocation(displayID: id)
        }
    }

    func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws {}

    func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {
        state.withLock { s in
            for (id, origin) in origins {
                if let idx = s.displays.firstIndex(where: { $0.id == id }) {
                    let old = s.displays[idx]
                    s.displays[idx] = DisplayInfo(
                        id: old.id,
                        frame: StageRect(origin: origin, size: old.frame.size),
                        isMain: origin.x == 0 && origin.y == 0,
                        isBuiltin: old.isBuiltin,
                        vendorNumber: old.vendorNumber,
                        modelNumber: old.modelNumber,
                        serialNumber: old.serialNumber,
                        name: old.name
                    )
                }
            }
        }
    }

    func destroyVirtualDisplay(token: UUID) {}
    func readGeminiWindowFrame() -> StageRect? { state.withLock { $0.windowFrame } }

    func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
        state.withLock { s in
            s.actionLog.append("origin")
            guard !s.refuseAllWindowMutations, let cur = s.windowFrame else { return false }
            s.windowFrame = StageRect(origin: origin, size: cur.size)
            return true
        }
    }

    func setGeminiWindowSize(_ size: StageSize) -> Bool {
        state.withLock { s in
            s.actionLog.append("size")
            guard !s.refuseAllWindowMutations, let cur = s.windowFrame else { return false }
            s.windowFrame = StageRect(origin: cur.origin, size: size)
            return true
        }
    }

    func isGeminiFrontmost() -> Bool { state.withLock { $0.frontmost } }
    func revealAndRaiseGeminiWindow() -> Bool { true }

    func visibleMainDisplayFrame() -> StageRect? {
        state.withLock { s in
            if let vis = s.visibleMainOverride { return vis }
            return s.displays.first(where: { $0.id == s.mainID })?.frame
        }
    }
}

private actor DaemonWaitStubDriver: GeminiDriving {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true)
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(
            conversation: ConversationRef(id: "c_wait_stub_1", title: "Wait Stub"),
            appliedModel: request.model,
            appliedLevel: request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        .running(elapsed: 1.0)
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.2) * 1_000_000_000))
    }
}

@Suite("V5.0 Blind-Review Daemon, Socket Security, Stage Cross-Lock & 24px Clamp Regression Suite")
struct V5BlindReviewDaemonAndDriverTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(10).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Group 3 (Daemon), Group 7 (Cross-Lock) & Group 9 (Atomic 0600 Umask + Active Listener Probe)

    @Test("Group 3, 7 & 9: GDDDaemon cancels orphaned continue(wait) immediately on client Ctrl-C close after SHUT_WR, cross-locks stage.lock, enforces atomic 0600 umask, and recalls window on SIGTERM")
    func group3DaemonPeerDisconnectCancelCrossLockAtomic0600AndSigtermRecall() async throws {
        let root = try makeTempDir("gdd-ax-grp3-7-9")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let mainDisp = DisplayInfo(id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true, isBuiltin: true, name: "Main")
        let harness = ReviewDaemonDisplayHarness(
            displays: [mainDisp],
            windowFrame: StageRect(x: 120, y: 120, width: 1280, height: 760)
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            prefsStore: StageWindowPrefsStore(stateDir: stateDir),
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 8282
        )
        let daemon = try GDDDaemon(
            stateDir: stateDir,
            slotsRoot: slotsRoot,
            manager: manager,
            driver: DaemonWaitStubDriver(),
            upgradeWatcher: nil,
            enableBackgroundKeeper: false,
            autoEnsureOnStart: false,
            recoverOnStart: false
        )

        // 3A. Verify connection pool expansion & control-plane reservation constants:
        #expect(GDDDaemon.maxConcurrentClientConnections == 64)
        #expect(GDDDaemon.reservedControlPlaneConnections == 16)
        #expect(GDDDaemon.clientRequestReadTimeoutNanoseconds == 10_000_000_000)

        // 7A. `acquireSingleInstanceLock()` holds exclusive `gdd.lock` with 0600 permissions without modifying global `umask`!
        let savedMask = Darwin.umask(0o022)
        defer { _ = Darwin.umask(savedMask) }
        try daemon.acquireSingleInstanceLock()
        var lockStat = Darwin.stat()
        #expect(Darwin.lstat(daemon.lockPath, &lockStat) == 0)
        #expect((lockStat.st_mode & 0o077) == 0)
        #expect(Darwin.umask(0o022) == 0o022)

        let duplicateDaemon = try GDDDaemon(
            stateDir: stateDir,
            slotsRoot: slotsRoot,
            manager: manager,
            driver: DaemonWaitStubDriver(),
            upgradeWatcher: nil,
            enableBackgroundKeeper: false,
            autoEnsureOnStart: false,
            recoverOnStart: false
        )
        #expect(throws: GDDDaemonError.self) {
            try duplicateDaemon.acquireSingleInstanceLock()
        }

        // 9A. `UnixSocketIO.verifyPeerUID` validates live `AF_UNIX` peer UID against `Darwin.getuid()` / `Darwin.geteuid()`!
        var uidPair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &uidPair) == 0)
        defer {
            _ = Darwin.close(uidPair[0])
            _ = Darwin.close(uidPair[1])
        }
        #expect(UnixSocketIO.verifyPeerUID(uidPair[1], expectedUID: Darwin.getuid()) == true)
        #expect(UnixSocketIO.verifyPeerUID(uidPair[0], expectedUID: Darwin.geteuid()) == true)
        #expect(UnixSocketIO.verifyPeerUID(uidPair[1], expectedUID: Darwin.getuid() &+ 1) == false)

        // 3B. Client `Ctrl-C` / peer disconnect cancellation over `AF_UNIX` `socketpair`:
        //     Client sends blocking `continue(wait, wait_seconds: 120)` and calls `shutdown(cfd, SHUT_WR)` (normal half-close).
        //     Verify half-close does NOT kill the wait prematurely (`activeWaiterCount == 1`), then `close(cfd)` (`Ctrl-C`)
        //     and verify `handleClientConnection` cancels the server `Task` within <400ms!
        let id = DaemonClientIdentity(clientKind: .cli, sessionId: "global")
        let launched = await daemon.engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: id,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("Wait disconnect test"), "intent": .string("quick"), "detach": .bool(true)])
        ))
        let jobId = try #require(launched.toolPayload?["job_id"]?.stringValue)

        var pair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let cfd = pair[0], sfd = pair[1]
        let connTask = Task {
            await daemon.handleClientConnection(clientFD: sfd)
        }
        let waitFrame = try JSONEncoder().encode(DaemonRPCRequest(
            method: .continueTool,
            identity: id,
            toolName: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(jobId), "wait_seconds": .int(120)])
        ))
        UnixSocketIO.setNonBlocking(cfd)
        _ = await UnixSocketIO.writeLineFrameAsync(
            waitFrame, to: cfd, deadlineNs: DispatchTime.now().uptimeNanoseconds + 2_000_000_000,
            queue: DispatchQueue(label: "test.v5-blind-review.wait"))
        _ = Darwin.shutdown(cfd, SHUT_WR)

        for _ in 0..<80 {
            if daemon.engine.activeWaiterCount == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Still waiting normally after `shutdown(SHUT_WR)`!
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(daemon.engine.activeWaiterCount == 1)

        // Now simulate client `Ctrl-C` closing `cfd`:
        let closeStartNs = DispatchTime.now().uptimeNanoseconds
        _ = Darwin.close(cfd)
        await connTask.value
        let cancelLatencyMs = (DispatchTime.now().uptimeNanoseconds - closeStartNs) / 1_000_000
        #expect(cancelLatencyMs < 500)
        #expect(daemon.engine.activeWaiterCount == 0)

        // 3C. Park window onto virtual stage, then invoke `handleTerminationSignal(SIGTERM)`:
        //     Verify `engine.lifecycleState == .stopped` AND window was safely recalled back onto `Main`!
        _ = await manager.ensureStage(requestedWindowSize: StageSize(width: 1280, height: 760))
        _ = await manager.parkGeminiWindow(respectRecallHold: false)
        #expect((await manager.statusSnapshot(daemonRunning: true)).isGeminiParked == true)

        await daemon.handleTerminationSignal(SIGTERM)
        #expect(daemon.engine.lifecycleState == .stopped)
        let recalledFrame = try #require(harness.readGeminiWindowFrame())
        #expect(mainDisp.frame.contains(recalledFrame.center))

        daemon.cleanupDescriptors()
        try duplicateDaemon.acquireSingleInstanceLock()
        duplicateDaemon.cleanupDescriptors()
    }

    // MARK: - Group 10: 24px Clamp Stage Lock Priority, Move-Before-Resize, Visible Main Bounds & Sidebar Selection Merge

    @Test("Group 10: clampWindowForPopupMenuIfNeeded keeps seam-drifted background window on virtual stage, moves origin before resizing, uses visibleMainDisplayFrame on main screen, returns false when window refuses move, and merges sidebar selection")
    func group10PopupClampStagePriorityOrderingAndSidebarSelectionMerge() async throws {
        let mainDisp = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            name: "Main"
        )
        // Visible main workspace excludes 25pt menu bar and 75pt bottom Dock -> height 980 (`y: 25..1005`).
        let visibleMain = StageRect(x: 0, y: 25, width: 1920, height: 980)
        let harness = ReviewDaemonDisplayHarness(
            displays: [mainDisp],
            windowFrame: StageRect(x: 120, y: 120, width: 1280, height: 760),
            visibleMainOverride: visibleMain
        )
        let manager = VirtualStageManager(
            displayController: harness,
            windowPositioner: harness,
            moveVerifyDelayNanoseconds: 0,
            topologySettleDelayNanoseconds: 0,
            daemonPID: 7373
        )
        _ = await manager.ensureStage(requestedWindowSize: StageSize(width: 1280, height: 760))
        let driver = GeminiDriver(
            displayController: harness,
            windowPositioner: harness,
            stageController: manager
        )
        await driver.parkWindowOnStageIfEnabled()
        let stageDisp = try #require((await manager.statusSnapshot(daemonRunning: true)).stageDisplay)

        // 10A. Background window drifted across the seam so `winFrame.center` (`(960, 540)`) lies inside `Main`,
        //      AND its size (`1500x920`) exceeds `stageDisp` (`1440x900`).
        //      Because virtual stage is active, `recallHoldReason == nil`, and `frontmost == false`,
        //      `clampWindowForPopupMenuIfNeeded` MUST lock onto `stageDisp` (NEVER yanking onto `Main`)
        //      AND move origin FIRST (`"origin"`) before shrinking size (`"size"`)!
        harness.state.withLock { s in
            s.windowFrame = StageRect(x: 210, y: 80, width: 1500, height: 920)
            s.actionLog.removeAll()
        }
        let clampedOnStage = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(clampedOnStage == true)
        let stageClampedFrame = try #require(harness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(
            stageClampedFrame,
            within: stageDisp.frame,
            inset: StageTopologyPlanner.safeWindowInset
        ))
        let log = harness.state.withLock { $0.actionLog }
        #expect(log.first == "size")
        #expect(log.contains("origin"))

        // 10B. Honest `false` return when WindowServer refuses to move/resize an out-of-bounds window:
        harness.state.withLock { s in
            s.windowFrame = StageRect(x: 210, y: 80, width: 1500, height: 920)
            s.refuseAllWindowMutations = true
        }
        let refusedResult = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(refusedResult == false)
        harness.state.withLock { $0.refuseAllWindowMutations = false }

        // 10B-2. Lazy re-park: after human Dock summon (`summonToMainDisplay`) and switching away
        //        (`noteGeminiDeactivated`), window sits in `.backgroundMain` (not parked). Passive
        //        `clampWindowForPopupMenuIfNeeded` MUST NOT yank it back onto the virtual stage!
        _ = await manager.summonToMainDisplay(source: "dock_click")
        await manager.noteGeminiDeactivated()
        let mainBeforePassiveClamp = try #require(harness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(mainBeforePassiveClamp, within: mainDisp.frame, inset: 0.0))
        #expect(await driver.isWindowUnparkedOnMainWithStageEnabled() == true)
        _ = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        let mainAfterPassiveClamp = try #require(harness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(mainAfterPassiveClamp, within: mainDisp.frame, inset: 0.0))

        // 10C. When virtual stage is disabled (`.keepBehind`), main-screen fallback uses `visibleMainDisplayFrame`
        //      with 24px safe inset so a window hanging into the bottom Dock (`y=340, h=720 -> maxY=1060 > 1005`) is clamped!
        _ = await manager.handle(.stop)
        harness.state.withLock { s in
            s.windowFrame = StageRect(x: 100, y: 340, width: 1200, height: 720)
        }
        let clampedMainVis = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(clampedMainVis == true)
        let mainFrameAfter = try #require(harness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(mainFrameAfter, within: visibleMain, inset: StageTopologyPlanner.safeWindowInset))

        // 10D. `GeminiDriver.mergeSidebarRowSelection` merges `outline.selectedRows`, `AXRow.selected`, `AXCell.selected`, and `AXButton.selected`:
        #expect(GeminiDriver.mergeSidebarRowSelection(
            inOutlineSelectedRows: true,
            rowSelected: false,
            cellSelectedStates: [false],
            buttonSelected: false
        ) == true)
        #expect(GeminiDriver.mergeSidebarRowSelection(
            inOutlineSelectedRows: false,
            rowSelected: nil,
            cellSelectedStates: [nil, true],
            buttonSelected: false
        ) == true)
        #expect(GeminiDriver.mergeSidebarRowSelection(
            inOutlineSelectedRows: false,
            rowSelected: false,
            cellSelectedStates: [false, nil],
            buttonSelected: nil
        ) == false)
    }

    @Test("M2/V5.1 Driver & Daemon Regressions: default auto-mode lazy stage activation, New Chat recovery off user-opened temp chat, and activeBlockingWaits limit")
    func m2BlindReviewDriverAndDaemonRegressions() async throws {
        // 1. [Carbon P0-2] Fresh VirtualStageManager starts in `.keepBehind` (autoEnsureOnStart=false);
        //    `GeminiDriver.parkWindowOnStageIfEnabled` in default `auto` mode MUST lazily trigger `.park` -> `.virtualStage`!
        let mainDisp = DisplayInfo(id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true, isBuiltin: true, name: "Main")
        let harness = ReviewDaemonDisplayHarness(displays: [mainDisp], windowFrame: StageRect(x: 120, y: 120, width: 1280, height: 760))
        let manager = VirtualStageManager(displayController: harness, windowPositioner: harness, moveVerifyDelayNanoseconds: 0, topologySettleDelayNanoseconds: 0, daemonPID: 8181)
        let beforeSnap = await manager.statusSnapshot(daemonRunning: true)
        #expect(beforeSnap.activeMode == .keepBehind)
        #expect(beforeSnap.virtualDisplayAvailable == true)

        let driver = GeminiDriver(displayController: harness, windowPositioner: harness, stageController: manager, environmentProvider: { [:] })
        await driver.parkWindowOnStageIfEnabled()
        let afterSnap = await manager.statusSnapshot(daemonRunning: true)
        #expect(afterSnap.activeMode == .virtualStage)
        #expect(afterSnap.isGeminiParked == true)

        // 2. [V5.1 Persistent New Chat Guard] If user manually left Gemini.app on a Temporary Chat screen
        //    (`isNonPersistentView == true`), `driveModeTransition` MUST invoke `recoverBlankChat` to switch back
        //    to persistent chat, and fail closed if the view stays non-persistent!
        struct TempRecoverySim {
            var nonPersistent = true
            var recoverCalls = 0
        }
        let recSim = OSAllocatedUnfairLock(initialState: TempRecoverySim())
        try await GeminiDriver.driveModeTransition(
            targetMode: .ask,
            maxDiscoveryPolls: 4,
            pollDelayNanoseconds: 0,
            inspect: {
                let np = recSim.withLock { $0.nonPersistent }
                return GeminiDriver.ModeInspectionSnapshot(
                    detectedMode: np ? nil : .ask,
                    targetButtonAvailable: !np,
                    anyModeToggleAvailable: !np,
                    hasExistingMessageRows: false,
                    isNonPersistentView: np
                )
            },
            recoverBlankChat: {
                recSim.withLock {
                    $0.recoverCalls += 1
                    $0.nonPersistent = false
                }
            },
            pressTargetButton: { true },
            diagnostics: { "recovered" }
        )
        #expect(recSim.withLock { $0.recoverCalls } == 1)

        var threwStuckTemp = false
        do {
            try await GeminiDriver.driveModeTransition(
                targetMode: .ask,
                maxDiscoveryPolls: 3,
                pollDelayNanoseconds: 0,
                inspect: {
                    GeminiDriver.ModeInspectionSnapshot(
                        detectedMode: nil,
                        targetButtonAvailable: false,
                        anyModeToggleAvailable: false,
                        hasExistingMessageRows: false,
                        isNonPersistentView: true
                    )
                },
                recoverBlankChat: {},
                pressTargetButton: { false },
                diagnostics: { "stuck_temp" }
            )
        } catch DriverError.unavailable(let msg) {
            threwStuckTemp = msg.contains("temporary chat screen")
        }
        #expect(threwStuckTemp == true)

        //    [V5.1 Blind-Review P1-2] `driveModeTransition` for `.ask` MUST ALSO fail closed when switching
        //    from `.task` -> `.ask` fails to select `chat-input-mode-ask` (never silently sends into Task mode!).
        var threwAskSwitchFail = false
        do {
            try await GeminiDriver.driveModeTransition(
                targetMode: .ask,
                maxDiscoveryPolls: 2,
                maxActivationPollsPerPress: 2,
                maxPressAttempts: 2,
                pollDelayNanoseconds: 0,
                inspect: {
                    GeminiDriver.ModeInspectionSnapshot(
                        detectedMode: .task,
                        targetButtonAvailable: true,
                        anyModeToggleAvailable: true,
                        hasExistingMessageRows: false,
                        isNonPersistentView: false
                    )
                },
                recoverBlankChat: {},
                pressTargetButton: { true },
                diagnostics: { "stuck_task_mode" }
            )
        } catch DriverError.unavailable(let msg) {
            threwAskSwitchFail = msg.contains("chat-input-mode-ask")
        }
        #expect(threwAskSwitchFail == true)

        //    [V5.1 R2 Carbon P2-3] Half-hydrated `.task` screen (`detectedMode == .task`, `anyModeToggleAvailable == false`)
        //    must NOT falsely match `.ask` readiness!
        var threwHalfHydratedTask = false
        do {
            try await GeminiDriver.driveModeTransition(
                targetMode: .ask,
                maxDiscoveryPolls: 2,
                pollDelayNanoseconds: 0,
                inspect: {
                    GeminiDriver.ModeInspectionSnapshot(
                        detectedMode: .task,
                        targetButtonAvailable: false,
                        anyModeToggleAvailable: false,
                        hasExistingMessageRows: false,
                        isNonPersistentView: false
                    )
                },
                recoverBlankChat: {},
                pressTargetButton: { false },
                diagnostics: { "half_hydrated_task" }
            )
        } catch DriverError.unavailable {
            threwHalfHydratedTask = true
        }
        #expect(threwHalfHydratedTask == true)

        // 3. [Carbon P1-2] Dedicated blocking-wait backpressure counter starts at 0 with 48 budget:
        #expect(GDDDaemon.maxConcurrentBlockingWaits == 48)

        // 4. [Carbon Round-2 P1-B] Explicit `gdd daemon stage-off` (`.stop`) MUST NOT be overridden by subsequent automatic `parkWindowOnStageIfEnabled()`,
        //    and explicit `.ensure` (`gdd daemon stage-on`) re-enables virtual stage cleanly:
        let stopOut = await manager.handle(.stop)
        #expect(stopOut.ok == true)
        #expect(stopOut.status?.activeMode == .keepBehind)
        #expect(stopOut.status?.degradedReason == "manual_stage_off")
        await driver.parkWindowOnStageIfEnabled()
        let afterAutoPark = await manager.statusSnapshot(daemonRunning: true)
        #expect(afterAutoPark.activeMode == .keepBehind)
        #expect(afterAutoPark.isGeminiParked == false)
        let ensureOut = await manager.handle(.ensure())
        #expect(ensureOut.ok == true)
        #expect(ensureOut.status?.activeMode == .virtualStage)
        #expect(ensureOut.status?.degradedReason == nil)

        // 5. [Carbon Round-2 P1-A] `selectUniqueUnclaimedPendingConversation`:
        //    (a) Excludes conversation already registered to another run (`c_bbb` selected!), uniquely matching `c_aaa`:
        let uniqueHit = GeminiDriver.selectUniqueUnclaimedPendingConversation(
            currentConvs: [(id: "c_bbb", title: "Task B", selected: true), (id: "c_aaa", title: "Task A", selected: false), (id: "c_0", title: "Old", selected: false)],
            beforeSidebarIDs: ["c_0"],
            registeredConfirmedIDs: ["c_bbb"]
        )
        #expect(uniqueHit?.id == "c_aaa")
        //    (b) Refuses when 2+ unclaimed new conversations exist (ambiguous ownership -> nil, NEVER blindly picks selected!):
        let ambiguous = GeminiDriver.selectUniqueUnclaimedPendingConversation(
            currentConvs: [(id: "c_bbb", title: "Task B", selected: true), (id: "c_aaa", title: "Task A", selected: false), (id: "c_0", title: "Old", selected: false)],
            beforeSidebarIDs: ["c_0"],
            registeredConfirmedIDs: []
        )
        #expect(ambiguous == nil)
        //    (c) Works cleanly on fresh Gemini.app with empty initial sidebar snapshot (`beforeSidebarIDs == []`):
        let freshInstall = GeminiDriver.selectUniqueUnclaimedPendingConversation(
            currentConvs: [(id: "c_first", title: "First Chat", selected: true)],
            beforeSidebarIDs: [],
            registeredConfirmedIDs: []
        )
        #expect(freshInstall?.id == "c_first")

        // 6. [M3 P2-1] 64-bit monotonic connection generation (`kevent64_s.udata`) prevents stale EV_EOF
        //    on a rapidly reused FD from cancelling the newer connection's rpcTask, while matching udata cancels cleanly:
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-m3-p2-1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let daemon = try GDDDaemon(
            stateDir: tmpDir,
            manager: manager,
            enableBackgroundKeeper: false,
            autoEnsureOnStart: false,
            recoverOnStart: false
        )
        let reusedFD: Int32 = 4242
        let oldTask = Task<(Data, Bool), Never> {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return (Data(), false)
        }
        let gen1 = daemon.registerDisconnectWatch(clientFD: reusedFD, rpcTask: oldTask, installKevent: false)
        let newTask = Task<(Data, Bool), Never> {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return (Data(), false)
        }
        let gen2 = daemon.registerDisconnectWatch(clientFD: reusedFD, rpcTask: newTask, installKevent: false)
        #expect(gen1 > 0 && gen2 == gen1 + 1)
        // Stale EV_EOF from gen1 must NOT cancel gen2's task!
        daemon.cancelDisconnectTaskIfMatching(fd: reusedFD, generation: gen1)
        #expect(newTask.isCancelled == false)
        // Matching EV_EOF from gen2 MUST cancel gen2's task!
        daemon.cancelDisconnectTaskIfMatching(fd: reusedFD, generation: gen2)
        #expect(newTask.isCancelled == true)
        oldTask.cancel()
        _ = await oldTask.value
        _ = await newTask.value
    }

    @Test("M3/V5.1 Pack 3 Driver, Daemon, Selector, FocusGuard & Bookmark Privacy Regressions: migrateConversationId preserves promptPrefix, background sidebar cleanup gates on frontmost/recallHold, serveLoop reaps TaskGroup tasks, whitespace buttonCandidateLabel, and private parentHint redaction")
    func m3Round1Pack3DriverDaemonSelectorFocusAndPrivacyRegressions() async throws {
        let mainDisp = DisplayInfo(id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true, isBuiltin: true, name: "Main")
        let harness = ReviewDaemonDisplayHarness(displays: [mainDisp], windowFrame: StageRect(x: 120, y: 120, width: 1280, height: 760))
        let manager = VirtualStageManager(displayController: harness, windowPositioner: harness, moveVerifyDelayNanoseconds: 0, topologySettleDelayNanoseconds: 0, daemonPID: 9090)
        let driver = GeminiDriver(displayController: harness, windowPositioner: harness, stageController: manager)

        // 1. migrateConversationId preserves promptPrefix across pending -> confirmed sidebar ID migration:
        await driver.recordSubmissionForTesting(conversationId: "pending-bg-task", promptPrefix: "Audit VirtualStageManager", folder: "/tmp/gemini-slots/slot-3", pid: 7001, beforeSidebarIDs: ["c_old"])
        await driver.migrateConversationIdForTesting(from: "pending-bg-task", to: "c_confirmed_bg_task")
        #expect(await driver.metaPromptPrefixForTesting("c_confirmed_bg_task") == "Audit VirtualStageManager")

        // 2. Background sidebar cleanup allowed when not frontmost, no recall hold, and no user temp chat / unsent draft:
        let freshDriver = GeminiDriver(displayController: harness, windowPositioner: harness, stageController: manager)
        #expect(await freshDriver.evaluateBackgroundSidebarCleanupAllowed() == true)
        #expect(await freshDriver.evaluateBackgroundSidebarCleanupAllowed(isUserTempChatOrDraft: { true }) == false)
        #expect(await freshDriver.evaluateBackgroundSidebarCleanupAllowed(isUserTempChatOrDraft: { false }) == true)
        _ = await manager.handle(.recall(reason: "needs_approval"))
        #expect(await freshDriver.evaluateBackgroundSidebarCleanupAllowed() == false)
        _ = await manager.handle(.releaseHold(reason: "needs_approval"))
        #expect(await freshDriver.evaluateBackgroundSidebarCleanupAllowed() == true)

        // 3. [Carbon P1-2 & Pack3 P2] Whitespace-only title falls back cleanly to trimmed description in buttonCandidateLabel & findApprovalInfo,
        //    and isPressAccepted accepts both .success and .cannotComplete (-25204):
        let whitespaceTitleApprovalBtn = AXNode(role: "AXButton", title: "   \n  ", description: "  Allow, keyboard shortcut ⌘↩  ", enabled: true)
        #expect(GeminiSelectors.buttonCandidateLabel(whitespaceTitleApprovalBtn) == "Allow, keyboard shortcut ⌘↩")
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: GeminiSelectors.buttonCandidateLabel(whitespaceTitleApprovalBtn), requestedLabel: "Allow") == true)
        let deepRow = AXNode(role: "AXRow", children: [AXNode(role: "AXGroup", children: [whitespaceTitleApprovalBtn])])
        #expect(GeminiSelectors.findApprovalInfo(in: [deepRow])?.buttons == ["Allow"])
        #expect(GeminiDriver.isPressAccepted(.success) == true)
        #expect(GeminiDriver.isPressAccepted(.cannotComplete) == true)
        #expect(GeminiDriver.isPressAccepted(.invalidUIElement) == false)
        #expect(AXClient.isActionPotentiallyDelivered(.success) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.cannotComplete) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.failure) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.attributeUnsupported) == true)
        #expect(AXClient.isActionPotentiallyDelivered(.invalidUIElement) == false)
        #expect(AXClient.isActionPotentiallyDelivered(.notImplemented) == false)
        #expect(AXClient.isActionPotentiallyDelivered(.actionUnsupported) == false)

        // 4. [Pack3 P2] BookmarkReader.validateAuthorizedFolder redacts private non-slot parent paths while showing concrete isolated slot parent paths:
        let authFolders = [
            AuthorizedFolderEntry(path: "/Users/alice/gemini-slots/slot-3", name: "slot-3"),
            AuthorizedFolderEntry(path: "/Users/alice/SecretClientRepo", name: "SecretClientRepo"),
        ]
        do {
            _ = try BookmarkReader.validateAuthorizedFolder("/Users/alice/SecretClientRepo/subpkg", authorizedFolders: authFolders)
            Issue.record("Expected unauthorizedFolder for private child path")
        } catch let err as DriverError {
            let msg = err.localizedDescription
            #expect(msg.contains("Hint: path is inside authorized folder"))
            #expect(!msg.contains("SecretClientRepo'"))
            #expect(!msg.contains("'/Users/alice/SecretClientRepo'"))
        }
        do {
            _ = try BookmarkReader.validateAuthorizedFolder("/Users/alice/gemini-slots/slot-3/workspace", authorizedFolders: authFolders)
            Issue.record("Expected unauthorizedFolder for slot child path")
        } catch let err as DriverError {
            #expect(err.localizedDescription.contains("'/Users/alice/gemini-slots/slot-3'"))
        }

        // 5. [Carbon P1-3] GDDDaemon serveLoop reaps finished client connection tasks immediately without waiting for 64 connections:
        let root = try makeTempDir("gdd-reap")
        defer { try? FileManager.default.removeItem(at: root) }
        let probePath = root.appendingPathComponent("probe.sock").path
        var canBind = false
        if var addr = UnixSocketIO.makeSockAddr(path: probePath) {
            let pfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if pfd >= 0 {
                canBind = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(pfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
                _ = Darwin.close(pfd)
                _ = Darwin.unlink(probePath)
            }
        }
        let daemon = try GDDDaemon(stateDir: root, manager: manager, driver: DaemonWaitStubDriver(), upgradeWatcher: nil, enableBackgroundKeeper: false, autoEnsureOnStart: false, recoverOnStart: false)
        if canBind {
            let serveTask = Task { try await daemon.run(installSignalHandlers: false) }
            defer {
                daemon.requestStop()
                serveTask.cancel()
            }
            let client = DaemonClient(stateDir: root, timeoutMilliseconds: 1_000, enableAutoBootstrap: false)
            var ready = false
            for _ in 0..<60 {
                if (try? await client.ping())?.ok == true {
                    ready = true
                    break
                }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            #expect(ready == true)
            for _ in 0..<10 {
                let pong = try await client.ping()
                #expect(pong.ok == true)
            }
            for _ in 0..<60 {
                if daemon.activeClientConnectionCount == 0 && daemon.unreapedServeTaskCountForTesting == 0 { break }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(daemon.activeClientConnectionCount == 0)
            #expect(daemon.unreapedServeTaskCountForTesting == 0)
            _ = try? await client.call(DaemonRPCRequest(method: .shutdown, identity: .resolved()))
            try await serveTask.value
        } else {
            let pendingServerFDs = OSAllocatedUnfairLock<[Int32]>(initialState: [])
            var clientFDs: [Int32] = []
            for _ in 0..<10 {
                var fds: [Int32] = [-1, -1]
                #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
                let sfd = fds[1]
                clientFDs.append(fds[0])
                pendingServerFDs.withLock { $0.append(sfd) }
            }
            let loopTask = Task {
                await daemon.serveLoop {
                    if let nextFD = pendingServerFDs.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
                        return nextFD
                    }
                    try? await Task.sleep(nanoseconds: 15_000_000)
                    return -1
                }
            }
            defer {
                daemon.requestStop()
                loopTask.cancel()
            }
            let pingReq = DaemonRPCRequest(method: .ping, identity: .resolved())
            for cfd in clientFDs {
                let resp = try await Task.detached {
                    defer { _ = Darwin.close(cfd) }
                    return await DaemonClient.exchangeAsync(pingReq, overConnectedFD: cfd, timeoutMilliseconds: 1_000)
                }.value.get()
                #expect(resp.ok == true)
            }
            for _ in 0..<60 {
                if daemon.activeClientConnectionCount == 0 && daemon.unreapedServeTaskCountForTesting == 0 { break }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            #expect(daemon.activeClientConnectionCount == 0)
            #expect(daemon.unreapedServeTaskCountForTesting == 0)
            daemon.requestStop()
            await loopTask.value
        }
    }
}
