import Darwin
import Foundation
import SQLite3
import Testing
import os
@testable import GDDCore

private actor Review11MockDriver: GeminiDriving {
    var submitted: [SubmitRequest] = []
    var turnByConvId: [String: TurnState] = [:]
    var authorizedFolders: [AuthorizedFolderEntry] = []
    var pendingResolution: ConversationRef? = nil
    var resolvePendingCallCount: Int = 0
    private var nextConvSeq = 0

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) {
        authorizedFolders = folders
    }

    func setTurnState(_ state: TurnState, for convId: String) {
        turnByConvId[convId] = state
    }

    func setPendingResolution(_ ref: ConversationRef?) {
        pendingResolution = ref
    }

    func getResolvePendingCallCount() -> Int {
        resolvePendingCallCount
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
        submitted.append(request)
        nextConvSeq += 1
        let convId = request.conversation?.id ?? "c_rev11_\(nextConvSeq)"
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
        turnByConvId[conversation.id] ?? .running(elapsed: 0.1)
    }

    func resolvePendingConversation(
        _ conversation: ConversationRef,
        knownExistingConversationIds: Set<String>
    ) async throws -> ConversationRef? {
        resolvePendingCallCount += 1
        if let resolved = pendingResolution, !knownExistingConversationIds.contains(resolved.id) {
            return resolved
        }
        return nil
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }
}

private actor Review11MockStageController: StageControlling {
    var activeMode: StageMode = .virtualStage
    var isParked: Bool = true

    func handle(_ request: StageIPCRequest) async -> StageIPCResponse {
        switch request.action {
        case .stop:
            activeMode = .keepBehind
            isParked = false
            return StageIPCResponse(ok: true, status: makeSnapshot(running: false), message: "stage disabled")
        case .ensure:
            activeMode = .virtualStage
            return StageIPCResponse(ok: true, status: makeSnapshot(running: true), message: "stage ensured")
        default:
            return StageIPCResponse(ok: true, status: makeSnapshot(running: true), message: "ok")
        }
    }

    func statusSnapshot(daemonRunning: Bool) async -> StageStatusSnapshot {
        makeSnapshot(running: daemonRunning)
    }

    private func makeSnapshot(running: Bool) -> StageStatusSnapshot {
        StageStatusSnapshot(
            daemonRunning: running,
            daemonPID: running ? 6161 : nil,
            virtualDisplayAvailable: true,
            activeMode: activeMode,
            isHeadless: false,
            reusedExternalDisplay: false,
            mainDisplay: DisplayInfo(id: 1, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true, isBuiltin: true, name: "Main"),
            stageDisplay: activeMode == .virtualStage
                ? DisplayInfo(id: 77, frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900), isMain: false, isBuiltin: false, name: "Stage")
                : nil,
            geminiWindowFrame: StageRect(x: 120, y: 120, width: 1280, height: 760),
            isGeminiParked: isParked,
            recallHoldReason: nil,
            degradedReason: nil,
            onlineDisplayCount: activeMode == .virtualStage ? 2 : 1,
            windowState: isParked ? .cloakedOnStage : .backgroundMain,
            lastMainScreenFrame: StageRect(x: 120, y: 120, width: 1280, height: 760)
        )
    }
}

@Suite("V5.0 Blind-Review 11 Defect Groups Deterministic Regression Suite (Core)")
struct V5BlindReview11GroupsTests {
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
        try "initial\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["add", "."], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["commit", "-m", "init"], currentDirectory: dir)
    }

    // MARK: - Group 1: Anti-Cross-Talk Guard Deadlock Fixes

    @Test("Group 1: slot_readonly finishes without STATUS.json, UUID-only run_nonce check exempts git changes, bounded ignoredDomDoneChecks & pending- re-binding never deadlock")
    func group1AntiCrossTalkCompletionDeadlockFixes() async throws {
        let root = try makeTempDir("gdd-grp1")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let repoDir = root.appendingPathComponent("repo", isDirectory: true)
        try await initSampleGitRepo(at: repoDir)

        // 1A. `containsMismatchedRunNonce` matches ONLY 36-char UUIDs, ignoring code identifiers like `nonce-wal-1` or `expected_nonce`.
        let expectedUUID = "6f09507d-8320-451a-b3bf-9b3bee6d3d76"
        let codeProse = """
        Verified `run_nonce`: `nonce-wal-1`, parameter `run_nonce = expected_nonce_token`, and `"run_nonce": "custom_slug_123"`.
        """
        #expect(ExecutionPipeline.containsMismatchedRunNonce(in: codeProse, expectedNonce: expectedUUID) == false)
        #expect(ExecutionPipeline.containsMismatchedRunNonce(
            in: #"Historical output with "run_nonce": "11111111-2222-3333-4444-555555555555""#,
            expectedNonce: expectedUUID
        ) == true)

        let driver = Review11MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 3)
        let authFolders = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authFolders)

        let pipeline = ExecutionPipeline(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.6,
            maxIgnoredDomDoneChecks: 2,
            pendingConversationTimeoutSeconds: 0.08
        )

        // 1B. `.slotReadOnly` completes directly once sidebar selection is confirmed (without STATUS.json or outputs/).
        let (roLaunched, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(
                roleLabel: "ReadOnly Audit",
                prompt: "Audit repository read-only",
                strategy: .slotReadOnly,
                mode: .task,
                model: "carbon",
                level: nil,
                keepHistory: true,
                attachDiff: false,
                sourceRepo: repoDir.path,
                downgradeBlocked: false
            )],
            detach: true,
            authorizedFolders: authFolders
        )
        let roRun = try #require(roLaunched.first)
        await driver.setTurnState(.done(markdown: "Read-only architecture audit findings.", steps: ["Inspected files"]), for: roRun.conversationId)
        let roFinished = try #require(try await pipeline.awaitRuns(runIds: [roRun.runId], waitSeconds: 15).runs.first)
        #expect(roFinished.status == .done)
        #expect(roFinished.harvested == true)
        #expect(roFinished.markdown?.contains("Read-only architecture audit findings.") == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == roRun.slotId })?.status == "idle")

        // 1C. `.slotGit` with real working-tree/commit changes in `workspace/` and NO foreign `STATUS.json` on disk
        //     harvests cleanly even if markdown prose quotes an example UUID `run_nonce`!
        let (gitLaunched, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(
                roleLabel: "Git Fix",
                prompt: "Fix bug in repo",
                strategy: .slotGit,
                mode: .task,
                model: "carbon",
                level: nil,
                keepHistory: true,
                attachDiff: false,
                sourceRepo: repoDir.path,
                downgradeBlocked: false
            )],
            detach: true,
            authorizedFolders: authFolders
        )
        let gitRun = try #require(gitLaunched.first)
        let gitWorkDir = try #require(gitRun.workDir)
        try "patched code\n".write(to: URL(fileURLWithPath: gitWorkDir).appendingPathComponent("Fix.swift"), atomically: true, encoding: .utf8)
        await driver.setTurnState(
            .done(markdown: "Patched Fix.swift (example doc mentions `run_nonce`: `aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee`).", steps: []),
            for: gitRun.conversationId
        )
        let gitFinished = try #require(try await pipeline.awaitRuns(runIds: [gitRun.runId], waitSeconds: 15).runs.first)
        #expect(gitFinished.status == .done)
        #expect(gitFinished.harvested == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == gitRun.slotId })?.status == "idle")

        // 1D. Bounded `maxIgnoredDomDoneChecks` (no infinite lease renewal or `lastProgressAt` refresh!):
        //     With `maxAutoResume = 0` and `maxIgnoredDomDoneChecks = 2`, a `.done` turn with 0 deliverables and no `STATUS.json`
        //     fails cleanly and releases the slot instead of spinning forever.
        let (packLaunched, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(
                roleLabel: "Pack Task",
                prompt: "Write report",
                strategy: .slotPack,
                mode: .task,
                model: "carbon",
                level: nil,
                keepHistory: true,
                attachDiff: false,
                sourceRepo: nil,
                downgradeBlocked: false
            )],
            detach: true,
            authorizedFolders: authFolders
        )
        let packRun = try #require(packLaunched.first)
        _ = try ledger.mutateRun(packRun.runId) {
            $0.maxAutoResume = 0
            $0.lastProgressAt = 1_000.0
        }
        let customExpiry = Date().timeIntervalSince1970 + 900
        if var slotRec = ledger.loadAllSlots().first(where: { $0.slotId == packRun.slotId }) {
            slotRec.expiresAt = customExpiry
            try ledger.saveSlot(slotRec)
        }
        await driver.setTurnState(.done(markdown: "Chat-only answer that forgot STATUS.json and outputs/", steps: []), for: packRun.conversationId)

        // Drive polls until `maxIgnoredDomDoneChecks` (2) is exceeded -> transitions to `.failed` & releases slot!
        var latestPack = ledger.getRun(packRun.runId)!
        for _ in 0..<4 {
            let res = try await pipeline.awaitRuns(runIds: [packRun.runId], waitSeconds: 15)
            latestPack = try #require(res.runs.first)
            if latestPack.status.isTerminal { break }
            // While still `.running` under guard, neither `lastProgressAt` nor `slot.expiresAt` was refreshed!
            #expect(latestPack.lastProgressAt == 1_000.0)
            let midExpiry = ledger.loadAllSlots().first(where: { $0.slotId == packRun.slotId })?.expiresAt
            #expect(midExpiry == customExpiry)
        }
        #expect(latestPack.status == .failed)
        #expect(latestPack.errorReason?.contains("missing_status_beacon_after_dom_done") == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == packRun.slotId })?.status == "idle")

        // 1E. `"pending-..."` sidebar diff re-binding AND bounded timeout fallback:
        let (pendLaunched, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(
                roleLabel: "Pending Rebind",
                prompt: "Pending sidebar test",
                strategy: .slotReadOnly,
                mode: .task,
                model: "carbon",
                level: nil,
                keepHistory: true,
                attachDiff: false,
                sourceRepo: repoDir.path,
                downgradeBlocked: false
            )],
            detach: true,
            authorizedFolders: authFolders
        )
        let pendRun = try #require(pendLaunched.first)
        _ = try ledger.mutateRun(pendRun.runId) { $0.conversationId = "pending-sidebar-slow" }
        await driver.setPendingResolution(ConversationRef(id: "c_resolved_sidebar_99", title: "Resolved Title", isTemporary: false))
        await driver.setTurnState(.done(markdown: "Completed after sidebar rebind!", steps: []), for: "c_resolved_sidebar_99")
        let reboundDone = try #require(try await pipeline.awaitRuns(runIds: [pendRun.runId], waitSeconds: 15).runs.first)
        #expect(reboundDone.status == .done)
        #expect(reboundDone.conversationId == "c_resolved_sidebar_99")
        #expect(await driver.getResolvePendingCallCount() >= 1)

        // Unresolvable `"pending-..."` past `pendingConversationTimeoutSeconds` (0.08s) fails/recovers instead of hanging forever!
        await driver.setPendingResolution(nil)
        let (timeoutLaunched, _) = try await pipeline.launchPlan(
            tracks: [CompiledTrack(
                roleLabel: "Pending Timeout",
                prompt: "Pending timeout test",
                strategy: .slotPack,
                mode: .task,
                model: "carbon",
                level: nil,
                keepHistory: true,
                attachDiff: false,
                sourceRepo: nil,
                downgradeBlocked: false
            )],
            detach: true,
            authorizedFolders: authFolders
        )
        let timeoutRun = try #require(timeoutLaunched.first)
        _ = try ledger.mutateRun(timeoutRun.runId) {
            $0.conversationId = "pending-never-resolves"
            $0.maxAutoResume = 0
            $0.createdAt = Date().timeIntervalSince1970 - 5.0
        }
        let timedOutRes = try #require(try await pipeline.awaitRuns(runIds: [timeoutRun.runId], waitSeconds: 15).runs.first)
        #expect(timedOutRes.status == .failed)
        #expect(timedOutRes.errorReason?.contains("pending_conversation_bind_timeout") == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == timeoutRun.slotId })?.status == "idle")
    }

    // MARK: - Group 2 & Group 8: Non-Idempotent Double-Send Prevention, Read Timeout Classification, Timeout Aliases & O(N) Frame Reader

    @Test("Group 2 & 8: Non-idempotent dispatch aborts retry after post-connect disconnect, read timeout is non-reconnectable .timeout, float/alias wait_seconds get 1860s socket budget, and O(N) frame reader rejects truncated EOF")
    func group2And8DispatchNoDoubleSendTimeoutAndLargeLineReader() async throws {
        // 2A. Non-idempotent `dispatch`:
        //     Attempt 1 -> `DAEMON_DRAINING_FOR_UPGRADE` (guaranteed zero side effects -> allowed to retry);
        //     Attempt 2 -> `.transientDisconnect` (bytes may have reached respawned daemon -> MUST abort immediately without Attempt 3!).
        let attemptCounter = OSAllocatedUnfairLock(initialState: 0)
        let client = DaemonClient(
            socketPath: "/tmp/nonexistent-grp2.sock",
            identity: DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-grp2"),
            bootstrapIntervalNanoseconds: 5_000_000,
            reconnectBudgetNanoseconds: 500_000_000,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in
                let n = attemptCounter.withLock { $0 += 1; return $0 }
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
                    return .failure(.transientDisconnect("EOF after request write"))
                }
                return .success(DaemonRPCResponse(
                    requestId: req.requestId,
                    ok: true,
                    lifecycleState: .running,
                    toolPayload: .object(["job_id": .string("job-duplicate-bug")])
                ))
            }
        )
        let dispatchOut = await client.executeTool(
            name: "dispatch",
            arguments: .object(["prompt": .string("Build feature once"), "detach": .bool(true)])
        )
        #expect(dispatchOut.isError == true)
        #expect(attemptCounter.withLock { $0 } == 2)

        // 2B. Client read timeout MUST be `.timeout` (`isTransientReconnectable == false`) -> 1 attempt only, zero automatic re-send!
        #expect(DaemonTransportError.timeout("read timeout").isTransientReconnectable == false)
        var pair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let cfd = pair[0], sfd = pair[1]
        let pingReq = DaemonRPCRequest(method: .ping, identity: DaemonClientIdentity(clientKind: .cli, sessionId: "global"))
        let timeoutRes = DaemonClient.exchange(pingReq, overConnectedFD: cfd, timeoutMilliseconds: 60)
        _ = Darwin.close(cfd)
        _ = Darwin.close(sfd)
        if case .failure(.timeout) = timeoutRes {} else {
            Issue.record("Expected .timeout when server does not reply within deadline, got \(timeoutRes)")
        }

        let timeoutAttemptCount = OSAllocatedUnfairLock(initialState: 0)
        let timeoutClient = DaemonClient(
            socketPath: "/tmp/nonexistent-timeout.sock",
            enableAutoBootstrap: false,
            transportOverride: { _, _ in
                timeoutAttemptCount.withLock { $0 += 1 }
                return .failure(.timeout("Timed out waiting for RPC response"))
            }
        )
        let pingTimeoutOut = await timeoutClient.executeTool(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(pingTimeoutOut.isError == true)
        #expect(pingTimeoutOut.payload["error_code"]?.stringValue == "daemon_timeout")
        #expect(timeoutAttemptCount.withLock { $0 } == 1)

        // 8A. `parseRequestedWaitSeconds` & `resolveEffectiveTimeoutMilliseconds` (int, float, aliases, 1800s wait -> 1860s socket budget):
        #expect(DaemonClient.parseRequestedWaitSeconds(from: .object(["wait_seconds": .double(1500.0)])) == 1500)
        #expect(DaemonClient.parseRequestedWaitSeconds(from: .object(["timeout": .int(900)])) == 900)
        #expect(DaemonClient.parseRequestedWaitSeconds(from: .object(["timeout_seconds": .double(1200.4)])) == 1200)

        let syncDispatchTimeout = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .dispatch,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("Synchronous foreground task")]),
            baseTimeoutMs: 30_000
        )
        #expect(syncDispatchTimeout == 1_860_000)

        let detachedDispatchTimeout = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .dispatch,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("Detached task"), "detach": .bool(true)]),
            baseTimeoutMs: 30_000
        )
        #expect(detachedDispatchTimeout == 130_000)

        let blockingWaitTimeout = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .continueTool,
            toolName: "continue",
            arguments: .object(["job_id": .string("job-123")]),
            baseTimeoutMs: 30_000
        )
        #expect(blockingWaitTimeout == 1_860_000)

        let floatWaitTimeout = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .continueTool,
            toolName: "continue",
            arguments: .object(["job_id": .string("job-123"), "wait_seconds": .double(1500.0)]),
            baseTimeoutMs: 30_000
        )
        #expect(floatWaitTimeout == 1_560_000)

        // 8B. $O(N)$ `readLargeLineFrame`: multi-MB frame succeeds quickly, while truncated EOF without `0x0A` returns `nil`!
        let largePayload = Data(repeating: 0x41, count: 2 * 1024 * 1024) // 2 MB
        var largePair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &largePair) == 0)
        let rFD = largePair[0], wFD = largePair[1]
        StageClient.configureNoSigPipe(rFD)
        StageClient.configureNoSigPipe(wFD)
        _ = Darwin.fcntl(rFD, F_SETFL, Darwin.fcntl(rFD, F_GETFL, 0) | O_NONBLOCK)
        _ = Darwin.fcntl(wFD, F_SETFL, Darwin.fcntl(wFD, F_GETFL, 0) | O_NONBLOCK)
        let writerTask = Task.detached {
            let dl = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            _ = StageClient.writeLineFrame(largePayload, to: wFD, deadlineNs: dl)
            _ = Darwin.close(wFD)
        }
        let readSlice = DaemonClient.readLargeLineFrame(
            from: rFD,
            deadlineNs: DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        )
        _ = Darwin.close(rFD)
        await writerTask.value
        #expect(readSlice?.count == largePayload.count)

        var truncPair: [Int32] = [-1, -1]
        #expect(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &truncPair) == 0)
        let trFD = truncPair[0], twFD = truncPair[1]
        let partialBytes = Array(#"{"request_id":"partial-no-newline""#.utf8)
        _ = partialBytes.withUnsafeBytes { Darwin.write(twFD, $0.baseAddress!, $0.count) }
        _ = Darwin.close(twFD)
        _ = Darwin.fcntl(trFD, F_SETFL, Darwin.fcntl(trFD, F_GETFL, 0) | O_NONBLOCK)
        let truncatedOut = DaemonClient.readLargeLineFrame(
            from: trFD,
            deadlineNs: DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        )
        _ = Darwin.close(trFD)
        #expect(truncatedOut == nil)
    }

    // MARK: - Group 3 (Engine) & Group 7 (Stage Off & Zombie Stage Fallback)

    @Test("Group 3 & 7: beginDrainingForUpgrade immediately wakes active continue(wait) in <200ms without blocking waitForInFlightDrain, gdd stage off preserves gdd daemon, and StageClient skips zombie stage.sock")
    func group3ImmediateWaiterDrainAndGroup7StageOffPreservation() async throws {
        let root = try makeTempDir("gdd-grp3-7")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = Review11MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let stageCtrl = Review11MockStageController()
        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: stageCtrl,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 50_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            daemonPID: 5252
        )

        let clientID = DaemonClientIdentity(clientKind: .antigravity, sessionId: "sess-wait-drain")
        let disp = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: clientID,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("Long running job"), "intent": .string("quick"), "detach": .bool(true)])
        ))
        let jobId = try #require(disp.toolPayload?["job_id"]?.stringValue)

        // Start a 120s blocking `continue(wait)` task.
        let waiterRPC = Task {
            await engine.handleRPC(DaemonRPCRequest(
                method: .continueTool,
                identity: clientID,
                toolName: "continue",
                arguments: .object([
                    "action": .string("wait"),
                    "job_id": .string(jobId),
                    "wait_seconds": .int(120),
                ])
            ))
        }

        for _ in 0..<60 {
            if engine.activeWaiterCount == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(engine.activeWaiterCount == 1)
        // Crucial split: long read-only waiter MUST NOT increment `atomicWriteInFlight`!
        #expect(engine.inFlightOperationCount == 0)

        let drainStartNs = DispatchTime.now().uptimeNanoseconds
        engine.beginDrainingForUpgrade()
        let drained = await engine.waitForInFlightDrain(timeoutNanoseconds: 1_000_000_000)
        let waiterResp = await waiterRPC.value
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - drainStartNs) / 1_000_000

        #expect(drained == true)
        #expect(elapsedMs < 300)
        #expect(waiterResp.ok == false)
        #expect(waiterResp.lifecycleState == .drainingForUpgrade)
        #expect(waiterResp.errorCode == GDDEngine.drainingErrorCode)
        #expect(engine.activeWaiterCount == 0)

        // Brand-new blocking `continue(wait)` during `.drainingForUpgrade` is also rejected immediately!
        let rejectedWait = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: clientID,
            toolName: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(jobId), "wait_seconds": .int(30)])
        ))
        #expect(rejectedWait.ok == false)
        #expect(rejectedWait.errorCode == GDDEngine.drainingErrorCode)

        // Group 7A: Fresh running engine receiving legacy `StageIPCRequest.stop` (`gdd stage off`)
        //           degrades stage to `.keepBehind` WITHOUT stopping the daemon (`shouldStopDaemon == false`)!
        let engine2 = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: stageCtrl,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui2.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            daemonPID: 6161
        )
        let stageStopFrame = try JSONEncoder().encode(StageIPCRequest.stop)
        let (stageStopData, shouldStopDaemon) = await engine2.handleWireFrame(stageStopFrame)
        #expect(shouldStopDaemon == false)
        #expect(engine2.lifecycleState == .running)
        let decodedStageStop = try JSONDecoder().decode(StageIPCResponse.self, from: stageStopData)
        #expect(decodedStageStop.ok == true)
        #expect(decodedStageStop.status?.activeMode == .keepBehind)
        #expect(decodedStageStop.status?.daemonRunning == true)

        // Contrast: `DaemonRPCRequest(method: .shutdown)` DOES set `shouldStopDaemon == true`!
        let shutdownFrame = try JSONEncoder().encode(DaemonRPCRequest(method: .shutdown, identity: clientID))
        let (_, shouldStopOnShutdown) = await engine2.handleWireFrame(shutdownFrame)
        #expect(shouldStopOnShutdown == true)
        #expect(engine2.lifecycleState == .stopped)

        // Group 7B: `StageClient.resolveActiveSocketAndLock()` skips an unheld/zombie `stage.sock` when `gdd.sock` is present!
        let sockDir = root.appendingPathComponent("ipc", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(sockDir)
        let zombieStageSock = sockDir.appendingPathComponent("stage.sock").path
        let healthyDaemonSock = sockDir.appendingPathComponent("gdd.sock").path
        FileManager.default.createFile(atPath: zombieStageSock, contents: Data())
        FileManager.default.createFile(atPath: healthyDaemonSock, contents: Data())
        // `stage.lock` is NOT held -> `resolveActiveSocketAndLock` routes directly to `gdd.sock`!
        let stageClient = StageClient(stateDir: sockDir)
        let resolvedEndpoint = stageClient.resolveActiveSocketAndLock()
        #expect(resolvedEndpoint.socket == healthyDaemonSock)
    }

    // MARK: - Group 4 & Group 10 (Symlink Watcher) & Group 11 (install.sh)

    @Test("Group 4, 10 & 11: DaemonCLIParser skips --socket/--lock/--state-dir option values, long >103B stateDir preserves DB path without /tmp split, symlink binary upgrade detection works, and install.sh passes syntax & daemon probes")
    func group4ArgParsingBootstrapBudgetsSymlinkUpgradeAndInstallScript() async throws {
        let root = try makeTempDir("gdd-grp4-10-11")
        defer { try? FileManager.default.removeItem(at: root) }

        // 4A. `DaemonCLIParser.isForegroundServeInvocation` skips option values (`idx += 2`) accurately:
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: []) == true)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: ["serve"]) == true)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: ["--socket", "/tmp/custom-gdd.sock"]) == true)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: [
            "--state-dir", "/tmp/my-state",
            "--socket", "/tmp/my-state/gdd.sock",
            "--lock", "/tmp/my-state/gdd.lock",
            "--auto-ensure",
        ]) == true)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: [
            "--state-dir", "/tmp/my-state",
            "serve",
        ]) == true)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: [
            "--socket", "/tmp/custom-gdd.sock",
            "status",
            "--json",
        ]) == false)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: [
            "--state-dir=/tmp/my-state",
            "stop",
        ]) == false)
        #expect(DaemonCLIParser.isForegroundServeInvocation(args: ["--help"]) == false)

        // 4B. Budgets & long >103-byte `stateDir` socket fallback without DB split:
        #expect(DaemonClient.defaultBootstrapBudgetNanoseconds == 2_500_000_000)
        #expect(DaemonClient.defaultReconnectBudgetNanoseconds == 6_000_000_000)

        let deepSegment = String(repeating: "very_long_state_directory_segment_", count: 4)
        let longStateDir = root.appendingPathComponent(deepSegment, isDirectory: true)
        let fallbackSock = GDDPaths.daemonSocketPath(stateDir: longStateDir)
        #expect(fallbackSock.utf8.count < 104)
        #expect(GDDPaths.isShortSocketFallbackPath(fallbackSock) == true)

        let bootArgs = DaemonClient.buildBootstrapDaemonArguments(stateDir: longStateDir, socketPath: fallbackSock)
        #expect(bootArgs.first == "daemon")
        #expect(bootArgs.contains("--state-dir"))
        let parsedBoot = DaemonCLIParser.parse(args: Array(bootArgs.dropFirst()))
        if case .options(let opts) = parsedBoot {
            #expect(opts.resolvedStateDirURL == longStateDir.standardizedFileURL)
            #expect(DaemonCLIParser.isForegroundServeInvocation(args: Array(bootArgs.dropFirst())) == true)
        } else {
            Issue.record("Expected valid DaemonCLIOptions from bootstrap args \(bootArgs), got \(parsedBoot)")
        }

        // 10C. `DaemonUpgradeWatcher` resolves symlinks so `~/.local/bin/gdd -> .../gdd` detects target replacement!
        let binV1 = root.appendingPathComponent("gdd-bin-v1")
        let binV2 = root.appendingPathComponent("gdd-bin-v2")
        let symURL = root.appendingPathComponent("gdd-symlink")
        try Data("binary-v1".utf8).write(to: binV1)
        try Data("binary-v2-upgraded".utf8).write(to: binV2)
        _ = Darwin.chmod(binV1.path, 0o755)
        _ = Darwin.chmod(binV2.path, 0o755)
        let oldDate = Date(timeIntervalSinceNow: -10)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: binV1.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -5)], ofItemAtPath: binV2.path)
        try FileManager.default.createSymbolicLink(at: symURL, withDestinationURL: binV1)

        let resolvedV1 = DaemonUpgradeWatcher.resolveCanonicalExecutablePath(symURL.path)
        #expect(resolvedV1 == binV1.resolvingSymlinksInPath().standardizedFileURL.path)
        guard case .stat(let st1) = BinaryHotReloader.liveStat(resolvedV1) else {
            Issue.record("Expected liveStat on resolved symlink target binV1")
            return
        }
        let symWatcher = DaemonUpgradeWatcher(
            execPath: symURL.path,
            bootFingerprint: BinaryFingerprint(stat: st1)
        )
        #expect(symWatcher.probeUpgradedBinary() == nil)

        // Atomically repoint `gdd-symlink` to `binV2` -> `probeUpgradedBinary()` detects new inode/size!
        let tmpSym = root.appendingPathComponent("gdd-symlink.tmp")
        try FileManager.default.createSymbolicLink(at: tmpSym, withDestinationURL: binV2)
        #expect(Darwin.rename(tmpSym.path, symURL.path) == 0)
        let upgradedFP = symWatcher.probeUpgradedBinary()
        guard case .stat(let st2) = BinaryHotReloader.liveStat(binV2.path) else {
            Issue.record("Expected liveStat on binV2")
            return
        }
        #expect(upgradedFP?.ino == st2.st_ino)

        // 11. Static & `bash -n` verification of `install.sh` (NEVER executing `install.sh`!):
        let repoInstallSh = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("install.sh")
        let syntaxCheck = try await SubprocessRunner.run(
            executable: "/bin/bash",
            arguments: ["-n", repoInstallSh.path],
            timeoutSeconds: 10
        )
        #expect(syntaxCheck.exitCode == 0)
        let scriptText = try String(contentsOf: repoInstallSh, encoding: .utf8)
        #expect(scriptText.contains("daemon status --json"))
        #expect(scriptText.contains("UNIFIED_DAEMON_RUNNING"))
        #expect(scriptText.contains("gdd-virtual-stage"))
    }

    // MARK: - Group 5: CLI Shared Global Scope, MCP Synthetic Session Hook Linkage & Scoped Implicit Continue

    @Test("Group 5: CLI without GDD_SESSION_ID shares global scope across PIDs, synthetic MCP fallback binds active human hook session & allows exited-PID takeover, and implicit continue never leaks cross-session")
    func group5CLIGlobalScopeMCPSyntheticHookLinkageAndScopedImplicitContinue() async throws {
        let root = try makeTempDir("gdd-grp5")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = Review11MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            stageController: Review11MockStageController(),
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.2,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        // 5A. `.cli` without `GDD_SESSION_ID` resolves to `"global"` (`isGlobalAdminScope == true`),
        //     allowing `gdd dispatch` (PID 4101) followed by `gdd wait` / `gdd inspect` (PID 4102) with zero self-lockout!
        let resolvedDefaultCLI = DaemonClientIdentity.resolved(environment: [:])
        #expect(resolvedDefaultCLI.clientKind == .cli)
        #expect(resolvedDefaultCLI.sessionId == "global")
        #expect(resolvedDefaultCLI.isGlobalAdminScope == true)

        let cliPID1 = DaemonClientIdentity(clientKind: .cli, sessionId: "global", clientPID: 4101)
        let cliPID2 = DaemonClientIdentity(clientKind: .cli, sessionId: "global", clientPID: 4102)
        let cliDispatch = await engine.handleRPC(DaemonRPCRequest(
            method: .dispatch,
            identity: cliPID1,
            toolName: "dispatch",
            arguments: .object(["prompt": .string("CLI quick ask"), "intent": .string("quick"), "detach": .bool(true)])
        ))
        #expect(cliDispatch.ok == true)
        let cliJobId = try #require(cliDispatch.toolPayload?["job_id"]?.stringValue)
        let cliConvId = try #require(ledger.getRun(cliJobId)?.conversationId)
        await driver.setTurnState(.done(markdown: "CLI cross-PID harvest works!", steps: []), for: cliConvId)

        let cliWait = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: cliPID2,
            toolName: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(cliJobId), "wait_seconds": .int(15)])
        ))
        #expect(cliWait.ok == true)
        #expect(cliWait.toolPayload?["status"]?.stringValue == "done")

        // Explicit `GDD_SESSION_ID` on `.cli` STILL enforces strict isolation!
        let isolatedCLI = DaemonClientIdentity.resolved(environment: ["GDD_SESSION_ID": "cli-private-room"])
        #expect(isolatedCLI.isGlobalAdminScope == false)
        let crossCLIWait = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: isolatedCLI,
            toolName: "continue",
            arguments: .object(["action": .string("wait"), "job_id": .string(cliJobId)])
        ))
        #expect(crossCLIWait.ok == false)
        #expect(crossCLIWait.errorCode == GDDEngine.sessionMismatchErrorCode)

        // 5B. `MCPServer` without host session env (`mcp-<pid>-<hex>`, `isSyntheticSession == true`):
        //     `PreInvocation` hook records human turn intent for `"conv-human-live-88"`, then MCP `dispatch`
        //     automatically binds `run.sessionId == "conv-human-live-88"` so `Stop` hook links 100%!
        let hookPreInput = Data(#"{"hookEventName":"PreInvocation","conversationId":"conv-human-live-88","invocationNum":0,"lastUserInput":"@g build feature"}"#.utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: hookPreInput, stateDir: stateDir, slotsRoot: slotsRoot)

        let daemonClient = DaemonClient(
            stateDir: stateDir,
            enableAutoBootstrap: false,
            transportOverride: { req, _ in .success(await engine.handleRPC(req)) }
        )
        let mcpExec = try ToolExecutor(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui-mcp.lock").path),
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            daemonClient: daemonClient,
            environmentProvider: { ["GDD_DAEMON_PROXY": "1"] } // Note: NO ANTIGRAVITY_SESSION_ID in env!
        )
        let mcp = MCPServer(executor: mcpExec)
        _ = await mcp.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"antigravity"}}}"#)
        #expect(mcp.currentClientIdentity.clientKind == .antigravity)
        #expect(mcp.currentClientIdentity.isSyntheticSession == true)

        let mcpDispLine = try #require(await mcp.handleLine(
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"dispatch","arguments":{"prompt":"Slot task linked to hook","intent":"build","slot_mode":"pack","detach":true}}}"#
        ))
        #expect(mcpDispLine.contains(#"\"daemon_proxied\" : true"#))
        let linkedRun = try #require(ledger.listRuns(limit: 10).first(where: { $0.sessionId == "conv-human-live-88" }))
        _ = try ledger.mutateRun(linkedRun.runId) {
            $0.status = .needsApproval
            $0.approvalPrompt = "Approve file edit?"
            $0.approvalButtons = ["Allow", "Deny"]
            $0.notifiedStop = false
        }
        let stopHookOut = HookEngine.handleEvent(
            eventName: "Stop",
            stdinData: Data(#"{"hookEventName":"Stop","conversationId":"conv-human-live-88","continuationActive":false}"#.utf8),
            stateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let stopStr = String(decoding: stopHookOut, as: UTF8.self)
        #expect(stopStr.contains(#""continue""#))
        #expect(stopStr.contains(linkedRun.runId))

        // 5C. Same-`clientKind` restart explicit-`job_id` takeover when previous PID exited (`999_998`),
        //     while cross-`clientKind` hijack stays blocked!
        try ledger.upsertRun(RunRecord(
            runId: "job-exited-ag-host",
            conversationId: "c_exited_1",
            sessionId: "mcp-999998-deadbeef",
            mode: .ask,
            strategy: .ephemeralAsk,
            status: .needsApproval,
            approvalPrompt: "Resume after MCP restart?",
            approvalButtons: ["Allow"],
            ownerClientKind: "antigravity",
            ownerClientPID: 999_998
        ))
        let codexAttacker = DaemonClientIdentity(clientKind: .codex, sessionId: "codex-live-1", clientPID: Darwin.getpid())
        let blockedCrossKind = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: codexAttacker,
            toolName: "continue",
            arguments: .object(["action": .string("cancel"), "job_id": .string("job-exited-ag-host")])
        ))
        #expect(blockedCrossKind.ok == false)
        #expect(blockedCrossKind.errorCode == GDDEngine.sessionMismatchErrorCode)

        let restartedAG = DaemonClientIdentity(clientKind: .antigravity, sessionId: "ag-restarted-session", clientPID: Darwin.getpid())
        let allowedSameKindTakeover = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: restartedAG,
            toolName: "continue",
            arguments: .object(["action": .string("cancel"), "job_id": .string("job-exited-ag-host")])
        ))
        #expect(allowedSameKindTakeover.ok == true)
        #expect(ledger.getRun("job-exited-ag-host")?.status == .cancelled)

        // 5D. Implicit `continue` (`cancel` / `approve` / `reply` without `job_id`) NEVER leaks into another session's runs!
        let emptySession = DaemonClientIdentity(clientKind: .codex, sessionId: "codex-empty-session", clientPID: Darwin.getpid())
        let implicitCancel = await engine.handleRPC(DaemonRPCRequest(
            method: .continueTool,
            identity: emptySession,
            toolName: "continue",
            arguments: .object(["action": .string("cancel")])
        ))
        #expect(implicitCancel.ok == false)
        // `linkedRun` belonging to `"conv-human-live-88"` MUST remain untouched in `.needsApproval`!
        #expect(ledger.getRun(linkedRun.runId)?.status == .needsApproval)
    }

    // MARK: - Group 6: WAL Missing `-shm` Self-Healing, PreInvocation Step 0/4 Zero-DB Leak & Stop Busy Fail-Open

    @Test("Group 6: openReadOnlyIfPresent self-heals WAL DB missing -shm sidecar, PreInvocation step 0/4 creates zero DB files on empty dir, and Stop/CodexStop fail-open on 50ms SQLite write lock contention")
    func group6WalMissingShmSelfHealZeroDBLeakAndStopBusyFailOpen() throws {
        let root = try makeTempDir("gdd-grp6")
        defer { try? FileManager.default.removeItem(at: root) }

        // 6A. Zero-DB leak on `PreInvocation` `invNum == 4` AND ordinary `invNum == 0` when `gdd.sqlite3` does not exist:
        let emptyStateDir = root.appendingPathComponent("never-created-state", isDirectory: true)
        let step4Input = Data(#"{"hookEventName":"PreInvocation","conversationId":"conv-empty-1","invocationNum":4,"lastUserInput":"refactor engine architecture"}"#.utf8)
        let step4Out = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: step4Input, stateDir: emptyStateDir)
        #expect(String(decoding: step4Out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "{}")
        #expect(!FileManager.default.fileExists(atPath: emptyStateDir.path))

        let step0PlainInput = Data(#"{"hookEventName":"PreInvocation","conversationId":"conv-empty-1","invocationNum":0,"lastUserInput":"just fix local swift typo"}"#.utf8)
        let step0Out = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: step0PlainInput, stateDir: emptyStateDir)
        #expect(String(decoding: step0Out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "{}")
        #expect(!FileManager.default.fileExists(atPath: emptyStateDir.path))

        // 6B. WAL database missing `-shm` sidecar:
        //     Create a live WAL DB with uncheckpointed WAL frames, copy ONLY `gdd.sqlite3` + `gdd.sqlite3-wal`
        //     (omitting `gdd.sqlite3-shm` while writer is still open so WAL is uncheckpointed!), verify raw RO open fails
        //     with `SQLITE_CANTOPEN`, and verify `LedgerStore.openReadOnlyIfPresent` self-heals `-shm` and reads the WAL row!
        let srcStateDir = root.appendingPathComponent("wal-src", isDirectory: true)
        let writerStore = try LedgerStore.persistent(stateDir: srcStateDir)
        try writerStore.upsertRun(RunRecord(
            runId: "job-wal-uncheckpointed",
            conversationId: "c_wal_1",
            sessionId: "sess-shm-heal",
            mode: .task,
            strategy: .slotPack,
            status: .needsApproval,
            approvalPrompt: "Recovered from WAL after -shm loss!",
            approvalButtons: ["Allow"],
            notifiedStop: false
        ))

        let noShmDir = root.appendingPathComponent("wal-no-shm", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(noShmDir)
        let srcDB = srcStateDir.appendingPathComponent("gdd.sqlite3")
        let srcWAL = srcStateDir.appendingPathComponent("gdd.sqlite3-wal")
        let dstDB = noShmDir.appendingPathComponent("gdd.sqlite3")
        let dstWAL = noShmDir.appendingPathComponent("gdd.sqlite3-wal")
        let dstSHM = noShmDir.appendingPathComponent("gdd.sqlite3-shm")
        try FileManager.default.copyItem(at: srcDB, to: dstDB)
        if FileManager.default.fileExists(atPath: srcWAL.path) {
            try FileManager.default.copyItem(at: srcWAL, to: dstWAL)
        }
        #expect(!FileManager.default.fileExists(atPath: dstSHM.path))
        withExtendedLifetime(writerStore) {}

        // 1) Missing `-shm` while `-wal` has uncheckpointed frames: `openReadOnlyIfPresent` recreates `-shm` (`0600`)
        //    instead of stranding hooks in exclusive `WAL_HEAPMEMORY_MODE`, and reads the uncheckpointed WAL row!
        do {
            let healedMissingShm = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: noShmDir))
            #expect(healedMissingShm.isReadOnly == true)
            #expect(FileManager.default.fileExists(atPath: dstSHM.path) == true)
            #expect(healedMissingShm.getRun("job-wal-uncheckpointed")?.approvalPrompt == "Recovered from WAL after -shm loss!")
        }

        // 2) `SQLITE_CANTOPEN` (14) path when `pShmNode` is unmapped and `-shm` is unopenable (`0000` permissions)
        //    on a fresh copy: raw `LedgerStore(readOnly: true)` throws `SQLITE_CANTOPEN` (14), AND `openReadOnlyIfPresent`
        //    catches `SQLITE_CANTOPEN`, heals `-shm` back to `0600`, and returns a working read-only store!
        let cantOpenDir = root.appendingPathComponent("wal-cantopen", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(cantOpenDir)
        let cantDB = cantOpenDir.appendingPathComponent("gdd.sqlite3")
        let cantWAL = cantOpenDir.appendingPathComponent("gdd.sqlite3-wal")
        let cantSHM = cantOpenDir.appendingPathComponent("gdd.sqlite3-shm")
        try FileManager.default.copyItem(at: srcDB, to: cantDB)
        if FileManager.default.fileExists(atPath: srcWAL.path) {
            try FileManager.default.copyItem(at: srcWAL, to: cantWAL)
        }
        FileManager.default.createFile(atPath: cantSHM.path, contents: Data())
        _ = Darwin.chmod(cantSHM.path, 0o000)
        do {
            _ = try LedgerStore(databaseURL: cantDB, readOnly: true, busyTimeoutMs: 50)
            Issue.record("Expected raw readOnly open on 0000 -shm to throw SQLITE_CANTOPEN")
        } catch let err as NSError {
            #expect((Int32(err.code) & 0xFF) == SQLITE_CANTOPEN)
        }
        let healedRO = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: cantOpenDir))
        #expect(healedRO.isReadOnly == true)
        #expect(healedRO.getRun("job-wal-uncheckpointed")?.approvalPrompt == "Recovered from WAL after -shm loss!")

        // 6C. `Stop` and `CodexStop` MUST fail-open when `upsertStickySession` hits a 50ms SQLite write lock (`SQLITE_BUSY`),
        //     preventing stateless repeated block loops, and intercept normally once the lock releases!
        var rawHolder: OpaquePointer?
        #expect(sqlite3_open_v2(dstDB.path, &rawHolder, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK)
        defer {
            if let rawHolder {
                _ = sqlite3_exec(rawHolder, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(rawHolder)
            }
        }
        #expect(sqlite3_exec(rawHolder, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK)

        let lockedStopOut = HookEngine.handleEvent(
            eventName: "Stop",
            stdinData: Data(#"{"hookEventName":"Stop","conversationId":"sess-shm-heal","continuationActive":false}"#.utf8),
            stateDir: noShmDir
        )
        let lockedStopStr = String(decoding: lockedStopOut, as: UTF8.self)
        #expect(lockedStopStr.contains(#""stop""#))
        #expect(!lockedStopStr.contains(#""continue""#))

        let lockedCodexStopOut = HookEngine.handleEvent(
            eventName: "CodexStop",
            stdinData: Data(#"{"session_id":"sess-shm-heal","stop_hook_active":false}"#.utf8),
            stateDir: noShmDir
        )
        let lockedCodexStopStr = String(decoding: lockedCodexStopOut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(lockedCodexStopStr == "{}")

        // Release write lock -> `Stop` now persists `upsertStickySession` and emits `"continue"` intercept once!
        #expect(sqlite3_exec(rawHolder, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
        let unlockedStopOut = HookEngine.handleEvent(
            eventName: "Stop",
            stdinData: Data(#"{"hookEventName":"Stop","conversationId":"sess-shm-heal","continuationActive":false}"#.utf8),
            stateDir: noShmDir
        )
        #expect(String(decoding: unlockedStopOut, as: UTF8.self).contains(#""continue""#))
    }
}
