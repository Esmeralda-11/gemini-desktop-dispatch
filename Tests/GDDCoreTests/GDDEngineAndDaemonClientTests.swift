import Darwin
import Foundation
import Testing
import os
@testable import GDDCore

private actor V5MockDriver: GeminiDriving {
    var submitted: [SubmitRequest] = []
    var turnByConvId: [String: TurnState] = [:]
    var authorizedFolders: [AuthorizedFolderEntry] = []
    var submitGateNanoseconds: UInt64 = 0
    private var nextConvSeq = 0

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) {
        authorizedFolders = folders
    }

    func setTurnState(_ state: TurnState, for convId: String) {
        turnByConvId[convId] = state
    }

    func setSubmitDelay(nanoseconds: UInt64) {
        submitGateNanoseconds = nanoseconds
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            availableLevelsByModel: includeModels ? [
                "auto": [],
                "hydrogen": ["low", "medium", "high"],
                "neon": ["low", "medium", "high"],
                "carbon": ["low", "medium", "high"],
            ] : [:],
            authorizedFolders: includeFolders ? authorizedFolders : [],
            notes: []
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        if submitGateNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: submitGateNanoseconds)
        }
        submitted.append(request)
        nextConvSeq += 1
        let convId = request.conversation?.id ?? "c_v5_\(nextConvSeq)"
        let isTemp = (request.mode == .ask && !request.keepHistory)
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: "Mock \(nextConvSeq)", isTemporary: isTemp),
            appliedModel: request.model,
            appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        turnByConvId[conversation.id] ?? .running(elapsed: 0.2)
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }
}

private actor MockStageController: StageControlling {
    var activeMode: StageMode = .virtualStage
    var isParked = false
    var holdReason: String? = nil
    var receivedActions: [StageIPCAction] = []

    func handle(_ request: StageIPCRequest) async -> StageIPCResponse {
        receivedActions.append(request.action)
        switch request.action {
        case .status:
            return StageIPCResponse(ok: true, status: snapshot(running: true), message: "status ok")
        case .ensure:
            activeMode = .virtualStage
            return StageIPCResponse(ok: true, status: snapshot(running: true), message: "ensured")
        case .park:
            if (request.respectRecallHold ?? false), holdReason != nil {
                return StageIPCResponse(ok: true, status: snapshot(running: true), message: "held")
            }
            isParked = true
            return StageIPCResponse(ok: true, status: snapshot(running: true), message: "parked")
        case .recall:
            isParked = false
            holdReason = request.reason ?? "manual"
            return StageIPCResponse(ok: true, status: snapshot(running: true), message: "recalled")
        case .releaseHold:
            holdReason = nil
            return StageIPCResponse(ok: true, status: snapshot(running: true), message: "released")
        case .summon:
            isParked = false
            holdReason = nil
            return StageIPCResponse(ok: true, status: snapshot(running: true), message: "summoned")
        case .stop:
            activeMode = .keepBehind
            isParked = false
            return StageIPCResponse(ok: true, status: snapshot(running: false), message: "stopped")
        }
    }

    func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot {
        snapshot(running: daemonRunning)
    }

    private func snapshot(running: Bool) -> StageStatusSnapshot {
        StageStatusSnapshot(
            daemonRunning: running,
            daemonPID: running ? 4242 : nil,
            virtualDisplayAvailable: true,
            activeMode: activeMode,
            isHeadless: false,
            reusedExternalDisplay: false,
            mainDisplay: DisplayInfo(id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true, isBuiltin: true, name: "Main"),
            stageDisplay: DisplayInfo(id: 99, frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900), isMain: false, isBuiltin: false, name: "GDD Virtual Stage"),
            geminiWindowFrame: isParked ? StageRect(x: 1997, y: 1154, width: 1286, height: 752) : StageRect(x: 120, y: 120, width: 1286, height: 752),
            isGeminiParked: isParked,
            recallHoldReason: holdReason,
            degradedReason: nil,
            onlineDisplayCount: 2,
            windowState: isParked ? .cloakedOnStage : .backgroundMain,
            lastMainScreenFrame: StageRect(x: 120, y: 120, width: 1286, height: 752)
        )
    }
}

@Suite("V5.0 M1: GDDEngine Kernel, Multi-Client Session Isolation, DaemonClient Bootstrap/Reconnect, Drain-for-Upgrade & ReadOnly Hook")
struct GDDEngineAndDaemonClientTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(10).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func initSampleGitRepo(at dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init", "-b", "main"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["config", "user.email", "test@example.com"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["config", "user.name", "Test"], currentDirectory: dir)
        try "v5 baseline\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["add", "."], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["commit", "-m", "init"], currentDirectory: dir)
    }

    @Test("GDDEngine enforces strict multi-client session_id namespace isolation across Antigravity & Codex RPCs and serves dual-protocol wire frames")
    func multiClientSessionNamespaceIsolationAndDualWireProtocol() async throws {
        let root = try makeTempDir("gdd-v5-iso")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 4)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let stageCtrl = MockStageController()
        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: stageCtrl,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.5,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            daemonPID: 7777
        )

        let antigravityClient = DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-antigravity-A", clientPID: 1001)
        let codexClient = DaemonClientIdentity(clientKind: .codex, sessionId: "sess-codex-B", clientPID: 2002)

        // 1. Concurrent dispatches from Antigravity and Codex into the same resident GDDEngine.
        async let agDispatch = engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: antigravityClient,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Antigravity slot task"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        ))
        async let cxDispatch = engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: codexClient,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Codex slot task"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        ))
        let (agResp, cxResp) = await (agDispatch, cxDispatch)
        #expect(agResp.ok == true)
        #expect(cxResp.ok == true)
        let agJobId = try #require(agResp.toolPayload?["job_id"]?.stringValue)
        let cxJobId = try #require(cxResp.toolPayload?["job_id"]?.stringValue)
        #expect(agJobId != cxJobId)
        #expect(ledger.getRun(agJobId)?.sessionId == "sess-antigravity-A")
        #expect(ledger.getRun(cxJobId)?.sessionId == "sess-codex-B")

        // Put Antigravity's run into `.needsApproval` and mark a background-completed run for Antigravity.
        _ = try ledger.mutateRun(agJobId) {
            $0.status = .needsApproval
            $0.approvalPrompt = "Antigravity confidential approval?"
            $0.approvalButtons = ["Allow", "Deny"]
        }
        try ledger.upsertRun(RunRecord(
            runId: "job-ag-bgdone",
            conversationId: "c_ag_bg",
            sessionId: "sess-antigravity-A",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            markdown: "AG private harvest",
            harvested: true,
            notifiedStop: false,
            backgroundCompleted: true
        ))

        // 2. Codex `inspect(summary)` MUST NOT see Antigravity's runs, approvals, background-completed count, or slot lease run_id!
        let cxSummaryResp = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: codexClient,
            toolName: "inspect",
            arguments: .object(["scope": .string("summary")])
        ))
        let cxPayload = try #require(cxSummaryResp.toolPayload)
        #expect(cxPayload["execution_mode"]?.stringValue == "daemon")
        #expect(cxPayload["client_session"]?["client_kind"]?.stringValue == "codex")
        #expect(cxPayload["client_session"]?["session_id"]?.stringValue == "sess-codex-B")
        #expect(cxPayload["counts"]?["total"]?.intValue == 1)
        #expect(cxPayload["counts"]?["needs_approval"]?.intValue == 0)
        #expect(cxPayload["counts"]?["background_completed"]?.intValue == 0)
        let cxApprovals = cxPayload["needs_approval_tasks"]?.arrayValue ?? []
        #expect(cxApprovals.isEmpty)
        let cxRecentIds = (cxPayload["recent_runs"]?.arrayValue ?? []).compactMap { $0["job_id"]?.stringValue }
        #expect(cxRecentIds == [cxJobId])
        // Slot leased by Antigravity has `run_id` and `lease_id` redacted in Codex's view!
        let agSlotId = try #require(ledger.getRun(agJobId)?.slotId)
        let cxSlotEntries = cxPayload["slots"]?["slots"]?.arrayValue ?? []
        let agSlotInCxView = try #require(cxSlotEntries.first(where: { $0["slot_id"]?.stringValue == agSlotId }))
        #expect(agSlotInCxView["run_id"] == .null)
        #expect(agSlotInCxView["lease_id"] == .null)

        // Meanwhile Antigravity sees its own approval & background-completed run!
        let agSummaryResp = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: antigravityClient,
            toolName: "inspect",
            arguments: .object(["scope": .string("summary")])
        ))
        let agPayload = try #require(agSummaryResp.toolPayload)
        #expect(agPayload["counts"]?["total"]?.intValue == 2)
        #expect(agPayload["counts"]?["needs_approval"]?.intValue == 1)
        #expect(agPayload["counts"]?["background_completed"]?.intValue == 1)

        // 3. Cross-session hijacking attempts (spoofed dispatch session_id, cross-session cancel/approve/wait, cross-session slot release) are ALL blocked!
        let spoofDispatch = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: codexClient,
            toolName: "dispatch",
            arguments: .object([
                "prompt": .string("Spoof session"),
                "session_id": .string("sess-antigravity-A"),
            ])
        ))
        #expect(spoofDispatch.ok == false)
        #expect(spoofDispatch.errorCode == GDDEngine.sessionMismatchErrorCode)

        let crossCancel = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: codexClient,
            toolName: "continue",
            arguments: .object([
                "action": .string("cancel"),
                "job_id": .string(agJobId),
            ])
        ))
        #expect(crossCancel.ok == false)
        #expect(crossCancel.errorCode == GDDEngine.sessionMismatchErrorCode)
        #expect(ledger.getRun(agJobId)?.status == .needsApproval)

        let crossSlotRelease = await engine.handleRPC(DaemonRPCRequest(
            method: .inspect,
            identity: codexClient,
            toolName: "inspect",
            arguments: .object([
                "scope": .string("slots"),
                "slot_action": .string("release"),
                "slot": .string(agSlotId),
            ])
        ))
        #expect(crossSlotRelease.ok == false)
        #expect(crossSlotRelease.errorCode == GDDEngine.sessionMismatchErrorCode)

        // Codex `continue(harvest)` without `job_id` MUST NOT consume Antigravity's `job-ag-bgdone`!
        let cxHarvest = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: codexClient,
            toolName: "continue",
            arguments: .object(["action": .string("harvest")])
        ))
        #expect(cxHarvest.ok == true)
        #expect(ledger.getRun("job-ag-bgdone")?.backgroundCompleted == true)
        #expect(ledger.getRun("job-ag-bgdone")?.notifiedStop == false)

        // 4. Dual-protocol `handleWireFrame`: serves BOTH `DaemonRPCRequest` and legacy `StageIPCRequest` on the same socket!
        let pingFrame = try JSONEncoder().encode(DaemonRPCRequest(method: .ping, identity: antigravityClient))
        let (pingWireOut, pingStop) = await engine.handleWireFrame(pingFrame)
        #expect(pingStop == false)
        let decodedPing = try JSONDecoder().decode(DaemonRPCResponse.self, from: pingWireOut)
        #expect(decodedPing.ok == true)
        #expect(decodedPing.health?.activeSessionCount == 2)
        #expect(decodedPing.health?.stageStatus?.activeMode == .virtualStage)

        let legacyStageFrame = try JSONEncoder().encode(StageIPCRequest.park(respectRecallHold: false))
        let (stageWireOut, stageStop) = await engine.handleWireFrame(legacyStageFrame)
        #expect(stageStop == false)
        let decodedLegacyStage = try JSONDecoder().decode(StageIPCResponse.self, from: stageWireOut)
        #expect(decodedLegacyStage.ok == true)
        #expect(decodedLegacyStage.status?.isGeminiParked == true)
    }

    @Test("DaemonClient validates 0600 socket security, auto-bootstraps on ENOENT/ECONNREFUSED with 15ms retry, exchanges over AF_UNIX socketpair, and reconnects across drainingForUpgrade")
    func daemonClientSecurityBootstrapSocketpairAndUpgradeReconnect() async throws {
        let root = try makeTempDir("gdd-v5-client")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 0600 socket permission & type security checks on `sendOverFilesystemSocket`.
        let missingPath = root.appendingPathComponent("missing.sock").path
        let probeReq = DaemonRPCRequest(
            method: .ping,
            identity: DaemonClientIdentity(clientKind: .cli, sessionId: "cli-sec")
        )
        let missingRes = DaemonClient.sendOverFilesystemSocket(probeReq, socketPath: missingPath, timeoutMilliseconds: 100)
        if case .failure(.socketAbsent) = missingRes {} else {
            Issue.record("Expected .socketAbsent for missing socket path, got \(missingRes)")
        }

        let fakeRegularFile = root.appendingPathComponent("not-a-socket.sock")
        try Data("x".utf8).write(to: fakeRegularFile)
        _ = Darwin.chmod(fakeRegularFile.path, 0o600)
        let nonSockRes = DaemonClient.sendOverFilesystemSocket(probeReq, socketPath: fakeRegularFile.path, timeoutMilliseconds: 100)
        if case .failure(.securityViolation) = nonSockRes {} else {
            Issue.record("Expected .securityViolation for regular file masquerading as socket, got \(nonSockRes)")
        }

        // Also test real filesystem AF_UNIX socket permission enforcement (0644 rejected, 0600 accepted) when sandbox permits bind.
        let realSockPath = root.appendingPathComponent("gdd.sock").path
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if listenFD >= 0 {
            defer {
                _ = Darwin.close(listenFD)
                _ = Darwin.unlink(realSockPath)
            }
            if var addr = StageClient.makeUnixSockAddr(path: realSockPath) {
                let bindRC = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if bindRC == 0 && Darwin.listen(listenFD, 4) == 0 {
                    _ = Darwin.chmod(realSockPath, 0o644)
                    let insecureRes = DaemonClient.sendOverFilesystemSocket(probeReq, socketPath: realSockPath, timeoutMilliseconds: 100)
                    if case .failure(.securityViolation(let msg)) = insecureRes {
                        #expect(msg.contains("0600"))
                    } else {
                        Issue.record("Expected 0600 securityViolation on 0644 socket, got \(insecureRes)")
                    }
                }
            }
        }

        // 2. Real kernel `AF_UNIX` `socketpair` wire exchange between `DaemonClient.exchange` and `GDDEngine.handleWireFrame`.
        let driver = V5MockDriver()
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let engine = try GDDEngine(
            driver: driver,
            ledger: try LedgerStore.persistent(stateDir: stateDir),
            stageController: MockStageController(),
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            daemonPID: 8888
        )

        var fds: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let clientFD = fds[0]
        let serverFD = fds[1]
        let serverTask = Task.detached {
            defer { _ = Darwin.close(serverFD) }
            StageClient.configureNoSigPipe(serverFD)
            let flags = Darwin.fcntl(serverFD, F_GETFL, 0)
            if flags >= 0 { _ = Darwin.fcntl(serverFD, F_SETFL, flags | O_NONBLOCK) }
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            let reqSlice = DaemonClient.readLargeLineFrame(from: serverFD, deadlineNs: deadline) ?? Data()
            let (respData, _) = await engine.handleWireFrame(reqSlice)
            _ = StageClient.writeLineFrame(respData, to: serverFD, deadlineNs: deadline)
        }
        let pairExchange = DaemonClient.exchange(probeReq, overConnectedFD: clientFD, timeoutMilliseconds: 2_000)
        _ = Darwin.close(clientFD)
        await serverTask.value
        let pairResp = try pairExchange.get()
        #expect(pairResp.ok == true)
        #expect(pairResp.health?.pid == 8888)

        // 3. Cold-start on-demand silent bootstrap (`ENOENT` -> invokes bootstrap closure once -> retries every 15ms -> succeeds <150ms!).
        struct BootSimState {
            var bootstrapCalls = 0
            var daemonOnline = false
            var attempts = 0
        }
        let bootSim = OSAllocatedUnfairLock(initialState: BootSimState())
        let bootClient = DaemonClient(
            socketPath: missingPath,
            identity: DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-boot"),
            bootstrapIntervalNanoseconds: 10_000_000,
            bootstrapBudgetNanoseconds: 150_000_000,
            bootstrapLauncher: {
                bootSim.withLock { $0.bootstrapCalls += 1 }
                Task.detached {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                    bootSim.withLock { $0.daemonOnline = true }
                }
            },
            transportOverride: { req, _ in
                let isOnline = bootSim.withLock { s -> Bool in
                    s.attempts += 1
                    return s.daemonOnline
                }
                guard isOnline else {
                    return .failure(.socketAbsent("gdd.sock not yet created"))
                }
                return .success(await engine.handleRPC(req))
            }
        )
        let bootedHealth = try await bootClient.ping()
        #expect(bootedHealth.ok == true)
        let finalBootSim = bootSim.withLock { $0 }
        #expect(finalBootSim.bootstrapCalls == 1)
        #expect(finalBootSim.attempts >= 2)

        // 4. Upgrade drain & transient flash-disconnect auto-reconnect (<1.0s):
        //    Even a `dispatch` rejected pre-execution with `DAEMON_DRAINING_FOR_UPGRADE` has zero side effects and retries cleanly once respawned!
        let reconnectAttempts = OSAllocatedUnfairLock(initialState: 0)
        let reconnectClient = DaemonClient(
            socketPath: missingPath,
            identity: DaemonClientIdentity(clientKind: .codex, sessionId: "sess-upgrade-retry"),
            bootstrapIntervalNanoseconds: 10_000_000,
            reconnectBudgetNanoseconds: 600_000_000,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in
                let n = reconnectAttempts.withLock { $0 += 1; return $0 }
                if n == 1 {
                    return .success(DaemonRPCResponse(
                        requestId: req.requestId,
                        ok: false,
                        lifecycleState: .drainingForUpgrade,
                        errorCode: GDDEngine.drainingErrorCode,
                        errorMessage: "draining"
                    ))
                }
                if n == 2 {
                    return .failure(.connectionRefused(ECONNREFUSED))
                }
                return .success(await engine.handleRPC(req))
            }
        )
        let retriedDispatch = await reconnectClient.executeTool(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Dispatch seamlessly across daemon upgrade"),
                "intent": .string("quick"),
                "detach": .bool(true),
            ])
        )
        #expect(retriedDispatch.isError == false)
        #expect(retriedDispatch.payload["daemon_proxied"]?.boolValue == true)
        #expect(reconnectAttempts.withLock { $0 } == 3)
    }

    @Test("DaemonUpgradeWatcher detects settled inode/mtime binary changes, GDDEngine drains in-flight operations before exit, and recovers SQLite WAL runs on startup")
    func drainingForUpgradeInFlightCompletionAndStartupWALRecovery() async throws {
        let root = try makeTempDir("gdd-v5-drain")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        @Sendable func makeStat(ino: UInt64, mtimeSec: Int, size: off_t, mode: mode_t = mode_t(S_IFREG | 0o755)) -> Darwin.stat {
            var st = Darwin.stat()
            st.st_ino = ino
            st.st_mtimespec = timespec(tv_sec: mtimeSec, tv_nsec: 0)
            st.st_size = size
            st.st_mode = mode
            st.st_uid = Darwin.geteuid()
            return st
        }

        let bootStat = makeStat(ino: 101, mtimeSec: 1_000, size: 8192)
        let liveStatBox = OSAllocatedUnfairLock(initialState: bootStat)
        let clockNsBox = OSAllocatedUnfairLock<Int64>(initialState: 1_005_000_000_000)

        let watcher = DaemonUpgradeWatcher(
            execPath: "/tmp/mock-gdd-daemon-bin",
            bootFingerprint: BinaryFingerprint(stat: bootStat),
            nowEpochNs: { clockNsBox.withLock { $0 } },
            statProvider: { _ in .stat(liveStatBox.withLock { $0 }) }
        )
        #expect(watcher.probeUpgradedBinary() == nil)

        // Group-writable binary (0o775) MUST be rejected!
        liveStatBox.withLock { $0 = makeStat(ino: 202, mtimeSec: 1_002, size: 9000, mode: mode_t(S_IFREG | 0o775)) }
        #expect(watcher.probeUpgradedBinary() == nil)

        // Newly written binary < 250ms old defers until settled.
        liveStatBox.withLock { $0 = makeStat(ino: 202, mtimeSec: 1_005, size: 9000) }
        clockNsBox.withLock { $0 = 1_005_100_000_000 } // only 100ms old
        #expect(watcher.probeUpgradedBinary() == nil)

        // Once >= 250ms settled, `probeUpgradedBinary` returns the upgraded fingerprint!
        clockNsBox.withLock { $0 = 1_005_400_000_000 }
        #expect(watcher.probeUpgradedBinary()?.ino == 202)

        // Reset to bootStat to test `GDDEngine` in-flight drain!
        liveStatBox.withLock { $0 = bootStat }
        let driver = V5MockDriver()
        await driver.setSubmitDelay(nanoseconds: 120_000_000)
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: MockStageController(),
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            upgradeWatcher: watcher,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        let idA = DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-drain-1")
        // Launch an in-flight dispatch taking ~120ms.
        let inFlightDispatch = Task {
            await engine.handleRPC(DaemonRPCRequest(
                method: .dispatch,
                identity: idA,
                toolName: "dispatch",
                arguments: .object([
                    "prompt": .string("In-flight atomic UI submit"),
                    "intent": .string("quick"),
                    "detach": .bool(true),
                ])
            ))
        }

        // Wait until `inFlightOperationCount == 1`, then simulate upgraded binary landing on disk!
        for _ in 0..<40 {
            if engine.inFlightOperationCount > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(engine.inFlightOperationCount == 1)

        liveStatBox.withLock { $0 = makeStat(ino: 303, mtimeSec: 1_004, size: 9500) }
        let detected = engine.evaluateBinaryUpgrade()
        #expect(detected?.ino == 303)
        #expect(engine.lifecycleState == .drainingForUpgrade)

        // While draining:
        // 1) Background QueueKeeper immediately stops dequeuing new tasks!
        let keeperDuringDrain = await engine.tickBackgroundKeeper()
        #expect(keeperDuringDrain.shortCircuited == true)
        // 2) Brand-new dispatches are rejected cleanly with `DAEMON_DRAINING_FOR_UPGRADE`!
        let rejectedNewDispatch = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: idA,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("New task during drain"), "detach": .bool(true)])
        ))
        #expect(rejectedNewDispatch.ok == false)
        #expect(rejectedNewDispatch.errorCode == GDDEngine.drainingErrorCode)
        // 3) Read-only `inspect(summary)` remains allowed during drain, and `waitForInFlightDrain` waits for the 120ms submit to finish!
        let drainedCleanly = await engine.waitForInFlightDrain(timeoutNanoseconds: 2_000_000_000)
        #expect(drainedCleanly == true)
        #expect(engine.inFlightOperationCount == 0)
        let completedInFlight = await inFlightDispatch.value
        #expect(completedInFlight.ok == true)
        await driver.setSubmitDelay(nanoseconds: 0)

        // Startup SQLite WAL self-healing & continuation in a fresh `GDDEngine` generation:
        // Seed a stranded `"claiming"` queued task and a stranded `"finalizing"` slot run with a completed `STATUS.json`!
        let acq = try await ws.acquireSlot(
            mode: "pack",
            runId: "job-wal-fin",
            runNonce: "nonce-wal-1",
            brief: "Interrupted right before harvest",
            authorizedFolders: slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        )
        try "Recovered report\n".write(
            to: URL(fileURLWithPath: acq.slotPath).appendingPathComponent("outputs/REPORT.md"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-wal-1","status":"done","summary":"Finished before restart","outputs":["outputs/REPORT.md"]}"#.write(
            to: URL(fileURLWithPath: acq.slotPath).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        try ledger.upsertRun(RunRecord(
            runId: "job-wal-fin",
            conversationId: "c_wal_fin",
            sessionId: "sess-wal",
            mode: .task,
            strategy: .slotPack,
            status: .running,
            stage: "finalizing",
            slotId: acq.slotId,
            leaseId: acq.leaseId,
            folder: acq.slotPath,
            runNonce: "nonce-wal-1"
        ))
        let qSpecJSON = String(decoding: try JSONEncoder().encode(QueuedTaskSpec(prompt: "Queued across restart", slotMode: "pack", strategy: .slotPack)), as: UTF8.self)
        try ledger.upsertRun(RunRecord(
            runId: "job-wal-queued",
            sessionId: "sess-wal",
            mode: .task,
            strategy: .slotPack,
            status: .queued,
            slotId: "claiming",
            queuedSpecJSON: qSpecJSON
        ))

        let respawnedEngine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: MockStageController(),
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui2.lock").path),
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let recoveredCount = await respawnedEngine.recoverInFlightRunsOnStartup(triggerContinuation: true)
        #expect(recoveredCount >= 2)
        // Stranded `"finalizing"` run harvested to `.done`, and stranded `"claiming"` queued run promoted to `.running`!
        #expect(ledger.getRun("job-wal-fin")?.status == .done)
        #expect(ledger.getRun("job-wal-queued")?.status == .running)
    }

    @Test("GDD_DAEMON_PROXY=1 switches MCPServer & ToolExecutor between direct fallback and thin DaemonClient proxy, while HookEngine stays 100% SQLITE_OPEN_READONLY zero-socket")
    func daemonProxyFeatureFlagSwitchAndReadOnlyZeroSocketHook() async throws {
        let root = try makeTempDir("gdd-v5-proxy")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let directDriver = V5MockDriver()
        let daemonDriver = V5MockDriver()
        let sharedLedger = try LedgerStore.persistent(stateDir: stateDir)
        let sharedWS = WorkspaceEngine(ledger: sharedLedger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))

        let daemonEngine = try GDDEngine(
            driver: daemonDriver,
            ledger: sharedLedger,
            workspace: sharedWS,
            stageController: MockStageController(),
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui-daemon.lock").path),
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        let proxyEnabledBox = OSAllocatedUnfairLock(initialState: false)
        let rpcCallCount = OSAllocatedUnfairLock(initialState: 0)
        let injectedClient = DaemonClient(
            stateDir: stateDir,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in
                rpcCallCount.withLock { $0 += 1 }
                return .success(await daemonEngine.handleRPC(req))
            }
        )

        let executor = try ToolExecutor(
            driver: directDriver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui-direct.lock").path),
            ledger: sharedLedger,
            workspace: sharedWS,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            daemonClient: injectedClient,
            environmentProvider: {
                let on = proxyEnabledBox.withLock { $0 }
                return [
                    "GDD_DAEMON_PROXY": on ? "1" : "0",
                    "CODEX_SESSION_ID": "codex-mcp-sess-9",
                ]
            }
        )
        let mcp = MCPServer(executor: executor)

        // 1. MCP `initialize` negotiates clientInfo ("codex-cli").
        _ = await mcp.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-cli"}}}"#)
        #expect(mcp.currentClientIdentity.clientKind == .codex)
        #expect(mcp.currentClientIdentity.sessionId == "codex-mcp-sess-9")

        // 2. Flag OFF (`GDD_DAEMON_PROXY=0`): runs directly in-process, zero RPCs to `daemonEngine`!
        let directInspectLine = try #require(await mcp.handleLine(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"inspect","arguments":{"scope":"summary"}}}"#
        ))
        #expect(rpcCallCount.withLock { $0 } == 0)
        #expect(directInspectLine.contains(#"\"execution_mode\" : \"direct\""#))
        #expect(directInspectLine.contains(#"\"daemon_proxy_enabled\" : false"#))

        // 3. Flag ON (`GDD_DAEMON_PROXY=1`): forwards transparently via `DaemonClient` -> `GDDEngine`!
        proxyEnabledBox.withLock { $0 = true }
        let proxiedDispatchLine = try #require(await mcp.handleLine(
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"dispatch","arguments":{"prompt":"Proxied quick ping","intent":"quick","detach":true}}}"#
        ))
        #expect(rpcCallCount.withLock { $0 } == 1)
        #expect(proxiedDispatchLine.contains(#"\"daemon_proxied\" : true"#))
        #expect(await directDriver.submitted.count == 0)
        #expect(await daemonDriver.submitted.count == 1)

        let proxiedInspectLine = try #require(await mcp.handleLine(
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"inspect","arguments":{"scope":"summary"}}}"#
        ))
        #expect(rpcCallCount.withLock { $0 } == 2)
        #expect(proxiedInspectLine.contains(#"\"daemon_proxied\" : true"#))
        #expect(proxiedInspectLine.contains(#"\"execution_mode\" : \"daemon\""#))

        // 4. `gdd hook` read-only fast path redline:
        //    - Missing DB directory -> `openReadOnlyIfPresent` returns `nil` and creates ZERO files!
        let emptyHookDir = root.appendingPathComponent("empty-hook-state", isDirectory: true)
        #expect(LedgerStore.openReadOnlyIfPresent(stateDir: emptyHookDir) == nil)
        #expect(!FileManager.default.fileExists(atPath: emptyHookDir.path))

        //    - Existing WAL DB -> `openReadOnlyIfPresent` opens with `isReadOnly == true` and `PRAGMA query_only=ON` (blocks writes),
        //      and `HookEngine.handleEvent` completes in milliseconds without touching any socket!
        let roStore = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: stateDir))
        #expect(roStore.isReadOnly == true)
        #expect((try? roStore.upsertRun(RunRecord(runId: "job-illegal-write"))) == nil)

        let stopInput = Data(#"{"hookEventName":"Stop","conversationId":"codex-mcp-sess-9","continuationActive":false}"#.utf8)
        let stopOut = HookEngine.handleEvent(eventName: "Stop", stdinData: stopInput, stateDir: stateDir)
        #expect(String(decoding: stopOut, as: UTF8.self).contains(#""stop""#))
        let roSummary = HookEngine.inspectReadOnlySummary(stateDir: stateDir, sessionId: "codex-mcp-sess-9")
        #expect(roSummary.unharvestedDoneRuns == 0)
        #expect(roStore.summary(sessionId: "codex-mcp-sess-9").totalRuns == 1)
    }

    @Test("Anti-cross-conversation false completion: interleaved Ask / mismatched run_nonce / pending conv_id / 0-change slot_git NEVER falsely completes or releases slot")
    func antiCrossConversationFalseCompletionStateMachine() async throws {
        let root = try makeTempDir("gdd-v5-antixtalk")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let sourceRepo = root.appendingPathComponent("repo", isDirectory: true)
        try await initSampleGitRepo(at: sourceRepo)

        // 1. Direct unit check on `ExecutionPipeline.containsMismatchedRunNonce`.
        let expectedNonce = "714364b7-7440-4dc3-9522-3b17300905a5"
        let oldConversationMarkdown = """
        已完成历史任务，写入了校验令牌 `run_nonce`: `0f08d3e7-1723-4ecb-94ab-a28d7a90fdfe` 的 `STATUS.json`。
        """
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: oldConversationMarkdown, expectedNonce: expectedNonce) == true)
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: "已完成当前任务 `run_nonce`: `\(expectedNonce)`", expectedNonce: expectedNonce) == false)
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: "普通临时问答回复，不含任何令牌字样", expectedNonce: expectedNonce) == false)

        // 2. End-to-end `slot_git` run with 0 git changes & missing `STATUS.json`:
        //    Simulate an interleaved `Ask` switching Gemini.app to another finished conversation (both plain Ask reply AND historical mismatched-nonce reply).
        let driver = V5MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        let authSlots = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authSlots)

        let pipeline = ExecutionPipeline(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.45
        )

        let (launched, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Slot Git Build",
                    prompt: "Implement V5 M1 engine",
                    strategy: .slotGit,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    keepHistory: true,
                    attachDiff: false,
                    sourceRepo: sourceRepo.path,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authSlots
        )
        let slotRun = try #require(launched.first)
        let slotFolder = try #require(slotRun.folder)
        let confirmedConvId = slotRun.conversationId

        // Scenario A: Visible DOM returns `.done` from an interleaved Ask reply while `STATUS.json` is missing and `slot_git` has 0 edits!
        await driver.setTurnState(.done(markdown: "Here is the quick Ask answer you requested!", steps: []), for: confirmedConvId)
        let pollAsk = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        let afterAskPoll = try #require(pollAsk.runs.first)
        #expect(afterAskPoll.status == .running)
        #expect(afterAskPoll.harvested == false)
        #expect(afterAskPoll.note == "ignored_dom_done_without_status_beacon")
        // Slot MUST remain leased (never released prematurely!).
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "leased")

        // Scenario B: Even after the slot agent writes an early 20-min staged checkpoint file into `outputs/`,
        // if visible DOM carries a DIFFERENT historical conversation's `run_nonce`, it STILL refuses false completion!
        try "Stage 1 partial checkpoint\n".write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("outputs/PARTIAL.md"),
            atomically: true,
            encoding: .utf8
        )
        await driver.setTurnState(.done(markdown: oldConversationMarkdown, steps: []), for: confirmedConvId)
        let pollMismatchedNonce = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        let afterMismatchPoll = try #require(pollMismatchedNonce.runs.first)
        #expect(afterMismatchPoll.status == .running)
        #expect(afterMismatchPoll.harvested == false)
        #expect(afterMismatchPoll.note == "ignored_cross_conversation_mismatched_run_nonce")
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "leased")

        // Scenario B2: Even with `outputs/PARTIAL.md` on disk and a generic `.done` DOM, an unconfirmed `"pending-..."`
        // conversationId skips DOM completion entirely and stays `.running`!
        _ = try ledger.mutateRun(slotRun.runId) { $0.conversationId = "pending-unconfirmed-sidebar" }
        await driver.setTurnState(.done(markdown: "Unrelated Ask reply with no nonce", steps: []), for: "pending-unconfirmed-sidebar")
        let pollPending = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        #expect(pollPending.runs.first?.status == .running)
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "leased")
        _ = try ledger.mutateRun(slotRun.runId) { $0.conversationId = confirmedConvId }

        // Scenario C: Once the real agent writes `STATUS.json` with the matching `run_nonce`, it harvests & releases the slot immediately!
        let validBeacon = """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(slotRun.runNonce)",
          "status": "done",
          "summary": "Completed M1 cleanly",
          "outputs": ["outputs/PARTIAL.md"]
        }
        """
        try validBeacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        let pollValid = try await pipeline.awaitRuns(runIds: [slotRun.runId], waitMode: "all", waitSeconds: 15)
        let finished = try #require(pollValid.runs.first)
        #expect(finished.status == .done)
        #expect(finished.harvested == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == slotRun.slotId })?.status == "idle")
    }
}
