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
            conversation: ConversationRef(id: "c_wait_stub_1", title: "Wait Stub", isTemporary: true),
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
            enableDefaultQueueKeeper: false,
            autoEnsureOnStart: false,
            recoverOnStart: false
        )

        // 3A. Verify connection pool expansion & control-plane reservation constants:
        #expect(GDDDaemon.maxConcurrentClientConnections == 64)
        #expect(GDDDaemon.reservedControlPlaneConnections == 16)
        #expect(GDDDaemon.clientRequestReadTimeoutNanoseconds == 10_000_000_000)

        // 7A. `acquireSingleInstanceLock()` holds BOTH `gdd.lock` and `stage.lock` simultaneously!
        try daemon.acquireSingleInstanceLock()
        #expect(StageClient.isLockHeld(at: daemon.lockPath) == true)
        #expect(StageClient.isLockHeld(at: daemon.legacyStageLockPath) == true)

        // 9A. `withPrivateSocketUmask` creates files/inodes atomically with `0600` (`(st_mode & 0o077) == 0`)
        //     even when process default `umask` is `0o022`, and restores `0o022` cleanly afterwards!
        let savedMask = Darwin.umask(0o022)
        defer { _ = Darwin.umask(savedMask) }
        let atomicPath = root.appendingPathComponent("atomic-private-inode").path
        let createdFD = GDDDaemon.withPrivateSocketUmask {
            Darwin.open(atomicPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o777)
        }
        #expect(createdFD >= 0)
        if createdFD >= 0 { _ = Darwin.close(createdFD) }
        var inodeStat = Darwin.stat()
        #expect(Darwin.lstat(atomicPath, &inodeStat) == 0)
        #expect((inodeStat.st_mode & 0o077) == 0)
        let restoredProbe = Darwin.umask(0o022)
        #expect(restoredProbe == 0o022)

        // 9B. `isUnixSocketActivelyListening` returns `false` for absent paths & regular files (and `true` for live bound sockets when permitted):
        #expect(GDDDaemon.isUnixSocketActivelyListening(at: root.appendingPathComponent("absent.sock").path) == false)
        #expect(GDDDaemon.isUnixSocketActivelyListening(at: atomicPath) == false)
        let probeSockPath = root.appendingPathComponent("probe.sock").path
        let probeListenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if probeListenFD >= 0 {
            defer {
                _ = Darwin.close(probeListenFD)
                _ = Darwin.unlink(probeSockPath)
            }
            if var addr = StageClient.makeUnixSockAddr(path: probeSockPath) {
                let brc = GDDDaemon.withPrivateSocketUmask {
                    withUnsafePointer(to: &addr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.bind(probeListenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                        }
                    }
                }
                if brc == 0 && Darwin.listen(probeListenFD, 4) == 0 {
                    var sockStat = Darwin.stat()
                    #expect(Darwin.lstat(probeSockPath, &sockStat) == 0)
                    #expect((sockStat.st_mode & 0o077) == 0)
                    #expect(GDDDaemon.isUnixSocketActivelyListening(at: probeSockPath) == true)
                }
            }
        }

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
        _ = StageClient.writeLineFrame(waitFrame, to: cfd, deadlineNs: DispatchTime.now().uptimeNanoseconds + 2_000_000_000)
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
        #expect(StageClient.isLockHeld(at: daemon.lockPath) == false)
        #expect(StageClient.isLockHeld(at: daemon.legacyStageLockPath) == false)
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
            stageController: manager,
            stageMoveVerifyDelayNanoseconds: 0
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
        #expect(log.first == "origin")
        #expect(log.contains("size"))

        // 10B. Honest `false` return when WindowServer refuses to move/resize an out-of-bounds window:
        harness.state.withLock { s in
            s.windowFrame = StageRect(x: 210, y: 80, width: 1500, height: 920)
            s.refuseAllWindowMutations = true
        }
        let refusedResult = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(refusedResult == false)
        harness.state.withLock { $0.refuseAllWindowMutations = false }

        // 10C. When virtual stage is disabled (`.keepBehind`), main-screen fallback uses `visibleMainDisplayFrame`
        //      so a window hanging into the bottom Dock (`y=340, h=720 -> maxY=1060 > 1005`) is clamped into `visibleMain`!
        _ = await manager.handle(.stop)
        harness.state.withLock { s in
            s.windowFrame = StageRect(x: 100, y: 340, width: 1200, height: 720)
        }
        let clampedMainVis = await driver.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(clampedMainVis == true)
        let mainFrameAfter = try #require(harness.readGeminiWindowFrame())
        #expect(StageTopologyPlanner.isWindowFullyContained(mainFrameAfter, within: visibleMain, inset: 0.0))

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
}
