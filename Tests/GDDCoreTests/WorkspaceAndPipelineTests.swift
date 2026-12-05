import Darwin
import Foundation
import Testing
@testable import GDDCore

private actor MockGeminiDriver: GeminiDriving {
    var submittedRequests: [SubmitRequest] = []
    var turnStatesByConvId: [String: [TurnState]] = [:]
    var readErrorByConvId: [String: Error] = [:]
    var onSubmitWriteBeacon: (@Sendable (SubmitRequest) -> Void)? = nil
    private var nextId = 0

    func setResponses(for convId: String, states: [TurnState]) {
        turnStatesByConvId[convId] = states
    }

    func setReadError(for convId: String, error: Error) {
        readErrorByConvId[convId] = error
    }

    func setSubmitHook(_ hook: @escaping @Sendable (SubmitRequest) -> Void) {
        onSubmitWriteBeacon = hook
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
            authorizedFolders: includeFolders ? [AuthorizedFolderEntry(path: "/tmp/slot-1", name: "slot-1")] : []
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        submittedRequests.append(request)
        onSubmitWriteBeacon?(request)
        nextId += 1
        let convId = request.conversation?.id ?? "conv-mock-\(nextId)"
        let ref = ConversationRef(id: convId, title: "Mock \(nextId)", isTemporary: !request.keepHistory && request.mode == .ask)
        return SubmitResult(
            conversation: ref,
            appliedModel: request.model,
            appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        if let err = readErrorByConvId[conversation.id] {
            throw err
        }
        if var seq = turnStatesByConvId[conversation.id], !seq.isEmpty {
            let next = seq.removeFirst()
            if !seq.isEmpty {
                turnStatesByConvId[conversation.id] = seq
            }
            return next
        }
        return .done(markdown: "Mock reply for \(conversation.id)", steps: [])
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.02) * 1_000_000_000))
    }

    func submittedCount() -> Int { submittedRequests.count }
    func allRequests() -> [SubmitRequest] { submittedRequests }
}

@Suite("WorkspaceEngine, File Bus, ExecutionPipeline, Blind Review & MCP Surface")
struct WorkspaceAndPipelineTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func initSampleGitRepo(at dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init", "-b", "main"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["config", "user.email", "test@example.com"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["config", "user.name", "Test"], currentDirectory: dir)
        try "hello world\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["add", "."], currentDirectory: dir)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["commit", "-m", "initial"], currentDirectory: dir)
    }

    @Test("WorkspaceEngine preserves slot root inode, isolates git clone, validates run_nonce beacon, blocks .env harvest, and snapshots APFS")
    func workspaceInodeGitBeaconAndHarvest() async throws {
        let root = try makeTempDir("gdd-ws")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)
        let sourceRepo = root.appendingPathComponent("repo", isDirectory: true)
        try await initSampleGitRepo(at: sourceRepo)

        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let slots = try ws.initSlots(count: 2)
        #expect(slots.count == 2)

        // Capture slot-1 root inode BEFORE acquire & release.
        let slot1Path = slotsRoot.appendingPathComponent("slot-1").path
        var stBefore = stat()
        #expect(stat(slot1Path, &stBefore) == 0)

        // Modify tracked file in source repo to verify v4.1 stages BOTH `inputFiles` and `inputs/DIFF.patch` in git slot!
        try "hello world v2\n".write(to: sourceRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let extraBriefFile = root.appendingPathComponent("extra-notes.md")
        try "Line 1 header\nLine 2 token=sk-secret1234567890abcdef123456\nLine 3 footer\n".write(to: extraBriefFile, atomically: true, encoding: .utf8)

        let acq = try await ws.acquireSlot(
            mode: "git",
            runId: "run-git-1",
            runNonce: "nonce-test-001",
            brief: "Update README",
            sourceRepo: sourceRepo.path,
            inputFiles: [ContextFileSpec(path: extraBriefFile.path, startLine: 2, endLine: 2)],
            diff: "working"
        )
        #expect(acq.slotId == "slot-1")
        #expect(acq.branch?.hasPrefix("gemini/slot-1-") == true)
        // Dirty worktree warning surfaced cleanly.
        #expect(acq.warnings.contains { $0.contains("uncommitted changes") })
        let inputsDirURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true).appendingPathComponent("inputs", isDirectory: true)
        let stagedNotePath = inputsDirURL.appendingPathComponent("extra-notes.md").path
        #expect(FileManager.default.fileExists(atPath: stagedNotePath))
        let stagedNote = try String(contentsOfFile: stagedNotePath, encoding: .utf8)
        #expect(!stagedNote.contains("Line 1 header"))
        #expect(!stagedNote.contains("sk-secret1234567890abcdef123456"))
        #expect(stagedNote.contains("[REDACTED]"))
        #expect(FileManager.default.fileExists(atPath: inputsDirURL.appendingPathComponent("DIFF.patch").path))
        let briefText = try String(contentsOf: URL(fileURLWithPath: acq.slotPath).appendingPathComponent("BRIEF.md"), encoding: .utf8)
        #expect(briefText.contains("inputs/extra-notes.md"))
        #expect(briefText.contains("inputs/DIFF.patch"))

        // Nested sensitive file and nested symlink inside `outputs/sub/` must be skipped during harvest.
        let subOut = URL(fileURLWithPath: acq.slotPath).appendingPathComponent("outputs/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subOut, withIntermediateDirectories: true)
        try "safe report\n".write(to: subOut.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        try "LEAK=1\n".write(to: subOut.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let outsideSecret = root.appendingPathComponent("outside.txt")
        try "outside\n".write(to: outsideSecret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: subOut.appendingPathComponent("escape.txt").path, withDestinationPath: outsideSecret.path)

        // Simulate agent making a real git edit + trying to smuggle a .env file + writing STATUS.json with wrong then right nonce!
        let workURL = URL(fileURLWithPath: acq.workDir, isDirectory: true)
        try "updated content\n".write(to: workURL.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        try "SECRET=123\n".write(to: workURL.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        let statusURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        // Stale nonce MUST be rejected!
        try #"{"schema":"gdd-status/v1","run_nonce":"WRONG-NONCE","status":"done"}"#.write(to: statusURL, atomically: true, encoding: .utf8)
        #expect(ws.readValidBeacon(slotPath: acq.slotPath, expectedNonce: acq.runNonce) == nil)

        // Legacy `state: "completed"` and `artifacts` keys decode cleanly when `run_nonce` matches.
        let legacyJSON = #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(acq.runNonce)","state":"completed","artifacts":["outputs/sub/report.md"],"summary":"Legacy beacon"}"#
        let decodedLegacy = try JSONDecoder().decode(StatusBeacon.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.status == "done")
        #expect(decodedLegacy.outputs == ["outputs/sub/report.md"])

        // Matching nonce wakes DispatchSource immediately!
        Task {
            try? await Task.sleep(nanoseconds: 40_000_000)
            let valid = #"{"schema":"gdd-status/v1","run_nonce":"\#(acq.runNonce)","status":"done","summary":"All done"}"#
            try? valid.write(to: statusURL, atomically: true, encoding: .utf8)
        }
        let beacon = await ws.waitForBeaconEvent(slotPath: acq.slotPath, expectedNonce: acq.runNonce, maxWait: 2.0)
        #expect(beacon?.status == "done")
        #expect(beacon?.summary == "All done")

        // Harvest must block .env smuggling, create clean changes.patch, and keep source repo on main!
        let harvest = try await ws.harvest(
            slotPath: acq.slotPath,
            slotId: acq.slotId,
            mode: acq.mode,
            sourceRepo: acq.sourceRepo,
            baseCommit: acq.baseCommit,
            branch: acq.branch,
            runId: "run-git-1",
            expectedNonce: acq.runNonce
        )
        #expect(harvest.changedFiles.contains("feature.txt"))
        #expect(!harvest.changedFiles.contains(".env"))
        #expect(harvest.outputFiles.contains { $0.hasSuffix("/sub/report.md") })
        #expect(!harvest.outputFiles.contains { $0.contains(".env") || $0.contains("escape.txt") })
        #expect(harvest.warnings.contains { $0.contains(".env") })
        #expect(harvest.warnings.contains { $0.contains("escape.txt") })
        #expect(harvest.cleanMergeable == true)
        #expect(harvest.patchPath != nil)

        // Verify source repo HEAD is still main and untouched.
        let headRes = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["rev-parse", "--abbrev-ref", "HEAD"], currentDirectory: sourceRepo)
        #expect(headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "main")

        // APFS stage snapshot preserves work before releasing slot!
        let snapPath = try await ws.snapshotStage(slotPath: acq.slotPath, runId: "run-git-1", stage: "stage-1")
        let snapDir = URL(fileURLWithPath: snapPath, isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: snapDir.appendingPathComponent("workspace/feature.txt").path))

        // Release slot clears children while strictly preserving slot-1 root inode!
        _ = try ws.releaseSlot(acq.slotId)
        var stAfter = stat()
        #expect(stat(slot1Path, &stAfter) == 0)
        #expect(stAfter.st_ino == stBefore.st_ino)
        #expect(FileManager.default.fileExists(atPath: snapDir.appendingPathComponent("workspace/feature.txt").path))
    }

    @Test("MCP 3-tool schema is <7.5KB, reports v4.1.0, and hard-blocks forbidden shell/binary keys")
    func compactSurfaceAndSecurityBlocks() async throws {
        let root = try makeTempDir("gdd-mcp")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(Tools.version == "4.1.0")
        #expect(MCPServer.serverVersion == "4.1.0")
        #expect(Tools.definitions.map(\.name) == ["dispatch", "continue", "inspect"])
        let schemaData = try JSONEncoder().encode(Tools.definitions)
        #expect(schemaData.count < 7_500)

        let driver = MockGeminiDriver()
        let executor = try ToolExecutor(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // Security invariant blocks across all tools
        for forbiddenKey in ["bin_path", "shell_command", "detect_py"] {
            let res = await executor.execute(name: "dispatch", arguments: .object([
                "prompt": .string("hello"),
                forbiddenKey: .string("/tmp/evil.sh"),
            ]))
            #expect(res.isError == true)
            #expect(res.payload["error_code"]?.stringValue == "security_blocked")
        }

        // MCPServer JSON-RPC 2.0 round-trip
        let server = MCPServer(executor: executor)
        let initResp = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
        #expect(initResp.contains(#""version":"4.1.0""#))
        let listResp = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        #expect(listResp.contains(#""dispatch""#))
        #expect(listResp.contains(#""continue""#))
        #expect(listResp.contains(#""inspect""#))
    }

    @Test("ToolSurface enforces anti-downgrade, batch continue(job_ids), emptyResponse failure, and deadlock-free Carbon->Neon review_gate flywheel")
    func endToEndAntiDowngradeBatchAndQualityFlywheel() async throws {
        let root = try makeTempDir("gdd-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        try ProfileStore.save(.power, stateDir: stateDir)

        let driver = MockGeminiDriver()
        let executor = try ToolExecutor(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        // 1. Anti-downgrade under power profile blocks unauthorized hydrogen/low!
        let dgOut = await executor.execute(name: "dispatch", arguments: .object([
            "prompt": .string("深度拆解这段架构设计"),
            "intent": .string("deep"),
            "model": .string("hydrogen"),
            "level": .string("low"),
        ]))
        #expect(dgOut.isError == false)
        #expect(dgOut.payload["routing"]?["downgrade_blocked"]?.boolValue == true)
        let firstReq = await driver.allRequests().first
        #expect(firstReq?.model != "hydrogen")
        #expect(firstReq?.level != "low")

        // 2. Detach 2 parallel tasks with `output_file` + auto-bound session_id, then batch-wait WITHOUT re-passing `output_file`!
        let batchOutPath = root.appendingPathComponent("batch-combined.md").path
        // Seed active human turn intent so session_id auto-binds even when omitted.
        let now = Date().timeIntervalSince1970
        try executor.pipeline.ledger.upsertTurnIntent(TurnIntentRecord(
            conversationId: "conv-auto-bound", allowDowngrade: false, explicitModel: nil, explicitLevel: nil, updatedAt: now, expiresAt: now + 600
        ))
        let batchOut = await executor.execute(name: "dispatch", arguments: .object([
            "tasks": .array([.string("Task A"), .string("Task B")]),
            "output_file": .string(batchOutPath),
            "detach": .bool(true),
        ]))
        #expect(batchOut.isError == false)
        // v4.1 fix: no duplicate `tasks` copy bloating JSON!
        #expect(batchOut.payload["tasks"] == nil)
        let runIds = (batchOut.payload["results"]?.arrayValue ?? []).compactMap { $0["job_id"]?.stringValue }
        #expect(runIds.count == 2)
        #expect(executor.pipeline.ledger.getRun(runIds[0])?.sessionId == "conv-auto-bound")

        let waitOut = await executor.execute(name: "continue", arguments: .object([
            "action": .string("wait"),
            "job_ids": .array(runIds.map(JSONValue.string)),
            "wait_mode": .string("all"),
        ]))
        #expect(waitOut.isError == false)
        #expect(waitOut.payload["all_terminal"]?.boolValue == true)
        #expect(waitOut.payload["tasks"] == nil)
        #expect(waitOut.payload["saved_to"]?.stringValue?.hasSuffix("/batch-combined.md") == true)
        #expect(FileManager.default.fileExists(atPath: batchOutPath))
        let savedCombined = try String(contentsOfFile: batchOutPath, encoding: .utf8)
        #expect(savedCombined.contains("Mock reply"))

        // 3. DriverError.emptyResponse must mark run as failed (never done).
        let emptyDriver = MockGeminiDriver()
        await emptyDriver.setReadError(for: "conv-mock-1", error: DriverError.emptyResponse("empty"))
        let emptyExec = try ToolExecutor(
            driver: emptyDriver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui2.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: root.appendingPathComponent("state2", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots2", isDirectory: true)
        )
        let emptyRes = await emptyExec.execute(name: "dispatch", arguments: .object([
            "prompt": .string("Say hello"),
            "intent": .string("quick"),
        ]))
        #expect(emptyRes.payload["status"]?.stringValue == "failed")

        // 4. Quality Flywheel: Carbon build -> VerifyGate html_check -> APFS snapshot + slot release -> Neon High blind review!
        let fwDriver = MockGeminiDriver()
        await fwDriver.setSubmitHook { req in
            if let folder = req.folder {
                let dir = URL(fileURLWithPath: folder, isDirectory: true)
                let outDir = dir.appendingPathComponent("outputs", isDirectory: true)
                try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
                try? #"<!doctype html><html><body><h1>Flywheel OK</h1></body></html>"#.write(
                    to: outDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8
                )
                // Also extract run_nonce from initial STATUS.json and mark done!
                let statusURL = dir.appendingPathComponent("STATUS.json")
                if let data = try? Data(contentsOf: statusURL),
                   let old = try? JSONDecoder().decode(StatusBeacon.self, from: data),
                   let nonce = old.runNonce {
                    let doneJSON = #"{"schema":"gdd-status/v1","run_nonce":"\#(nonce)","status":"done","summary":"Built HTML"}"#
                    try? doneJSON.write(to: statusURL, atomically: true, encoding: .utf8)
                }
            }
        }
        let fwState = root.appendingPathComponent("state-fw", isDirectory: true)
        let fwSlots = root.appendingPathComponent("slots-fw", isDirectory: true)
        try ProfileStore.save(.power, stateDir: fwState)
        let fwExec = try ToolExecutor(
            driver: fwDriver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui-fw.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: fwState,
            slotsRoot: fwSlots
        )
        let fwOut = await fwExec.execute(name: "dispatch", arguments: .object([
            "prompt": .string("制作一个极简产品原型 HTML 单页"),
            "intent": .string("build"),
            "slot_mode": .string("pack"),
            "verify": .string("html_check"),
            "review_gate": .bool(true),
        ]))
        #expect(fwOut.isError == false)
        #expect(fwOut.payload["status"]?.stringValue == "done")
        #expect(fwOut.payload["verify"]?["passed"]?.boolValue == true)
        #expect(fwOut.payload["blind_review"] != nil)
        #expect(fwOut.payload["blind_review"]?["review_model"]?.stringValue == "neon")
        // Verify slot was cleanly released (no deadlock or lingering busy slot!).
        let slotSummary = await fwExec.execute(name: "inspect", arguments: .object(["scope": .string("slots")]))
        #expect(slotSummary.payload["idle"]?.intValue == 4)
        // Verify 2 submissions happened: 1 Carbon Task build + 1 Neon High Ask blind review!
        let fwReqs = await fwDriver.allRequests()
        #expect(fwReqs.count == 2)
        #expect(fwReqs[0].mode == .task)
        #expect(fwReqs[0].model == "carbon")
        #expect(fwReqs[0].level == nil)
        #expect(fwReqs[1].mode == .ask)
        #expect(fwReqs[1].model == "neon")
        #expect(fwReqs[1].level == "high")

        // 5. Active slot follow-up rotates `run_nonce` AND propagates the new nonce into BOTH `BRIEF.md` and the follow-up prompt.
        let followDriver = MockGeminiDriver()
        let followState = root.appendingPathComponent("state-follow", isDirectory: true)
        let followSlots = root.appendingPathComponent("slots-follow", isDirectory: true)
        let followExec = try ToolExecutor(
            driver: followDriver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui-follow.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: followState,
            slotsRoot: followSlots
        )
        let launchDetached = await followExec.execute(name: "dispatch", arguments: .object([
            "prompt": .string("搭建页面初稿"),
            "intent": .string("build"),
            "slot_mode": .string("pack"),
            "detach": .bool(true),
        ]))
        let liveJobId = try #require(launchDetached.payload["job_id"]?.stringValue)
        let beforeFollow = try #require(followExec.pipeline.ledger.getRun(liveJobId))
        let oldNonce = beforeFollow.runNonce
        _ = await followExec.execute(name: "continue", arguments: .object([
            "action": .string("reply"),
            "job_id": .string(liveJobId),
            "prompt": .string("补充导出按钮"),
            "no_wait": .bool(true),
        ]))
        let afterFollow = try #require(followExec.pipeline.ledger.getRun(liveJobId))
        #expect(afterFollow.runNonce != oldNonce)
        let followReqs = await followDriver.allRequests()
        #expect(followReqs.count == 2)
        #expect(followReqs[1].prompt.contains(afterFollow.runNonce))
        let updatedBrief = try String(contentsOf: URL(fileURLWithPath: try #require(afterFollow.folder)).appendingPathComponent("BRIEF.md"), encoding: .utf8)
        #expect(updatedBrief.contains(afterFollow.runNonce))
    }
}
