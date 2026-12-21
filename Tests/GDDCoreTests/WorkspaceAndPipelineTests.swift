import Darwin
import Foundation
import Testing
import os

@testable import GDDCore

private actor MockGeminiDriver: GeminiDriving {
    var submittedRequests: [SubmitRequest] = []
    var turnStatesByConvId: [String: [TurnState]] = [:]
    var readErrorByConvId: [String: Error] = [:]
    var readErrorsSequenceByConvId: [String: [Error]] = [:]
    var submitErrorOnce: Error? = nil
    var submitErrorsSequence: [Error] = []
    var doctorNotesOverride: [String] = []
    var authorizedFoldersOverride: [AuthorizedFolderEntry]? = nil
    var onSubmitWriteBeacon: (@Sendable (SubmitRequest) -> Void)? = nil
    private var nextId = 0

    func setResponses(for convId: String, states: [TurnState]) {
        turnStatesByConvId[convId] = states
    }

    func setReadError(for convId: String, error: Error) {
        readErrorByConvId[convId] = error
    }

    func setReadErrorSequence(for convId: String, errors: [Error]) {
        readErrorsSequenceByConvId[convId] = errors
    }

    func setSubmitErrorOnce(_ error: Error?) {
        submitErrorOnce = error
    }

    func setSubmitErrorsSequence(_ errors: [Error]) {
        submitErrorsSequence = errors
    }

    func setDoctorNotes(_ notes: [String]) {
        doctorNotesOverride = notes
    }

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]?) {
        authorizedFoldersOverride = folders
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
            availableLevelsByModel: includeModels
                ? [
                    "auto": [],
                    "hydrogen": ["low", "medium", "high"],
                    "neon": ["low", "medium", "high"],
                    "carbon": ["low", "medium", "high"],
                ] : [:],
            authorizedFolders: includeFolders
                ? (authorizedFoldersOverride ?? [AuthorizedFolderEntry(path: "/tmp/slot-1", name: "slot-1")]) : [],
            notes: doctorNotesOverride
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        if !submitErrorsSequence.isEmpty {
            throw submitErrorsSequence.removeFirst()
        }
        if let err = submitErrorOnce {
            submitErrorOnce = nil
            throw err
        }
        submittedRequests.append(request)
        onSubmitWriteBeacon?(request)
        nextId += 1
        let convId = request.conversation?.id ?? "conv-mock-\(nextId)"
        let ref = ConversationRef(id: convId, title: "Mock \(nextId)")
        return SubmitResult(
            conversation: ref,
            appliedModel: request.model,
            appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        if var errSeq = readErrorsSequenceByConvId[conversation.id], !errSeq.isEmpty {
            let err = errSeq.removeFirst()
            readErrorsSequenceByConvId[conversation.id] = errSeq
            throw err
        }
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
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["init", "-b", "main"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.email", "test@example.com"], currentDirectory: dir)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.name", "Test"], currentDirectory: dir)
        try "hello world\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["add", "."], currentDirectory: dir)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["commit", "-m", "initial"], currentDirectory: dir)
    }

    @Test(
        "WorkspaceEngine preserves slot root inode, isolates git clone, validates run_nonce beacon, blocks .env harvest, and snapshots APFS"
    )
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
        try "hello world v2\n".write(
            to: sourceRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let extraBriefFile = root.appendingPathComponent("extra-notes.md")
        try "Line 1 header\nLine 2 token=sk-secret1234567890abcdef123456\nLine 3 footer\n".write(
            to: extraBriefFile, atomically: true, encoding: .utf8)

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
        let inputsDirURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true).appendingPathComponent(
            "inputs", isDirectory: true)
        let stagedNotePath = inputsDirURL.appendingPathComponent("extra-notes.md").path
        #expect(FileManager.default.fileExists(atPath: stagedNotePath))
        let stagedNote = try String(contentsOfFile: stagedNotePath, encoding: .utf8)
        #expect(!stagedNote.contains("Line 1 header"))
        #expect(!stagedNote.contains("sk-secret1234567890abcdef123456"))
        #expect(stagedNote.contains("[REDACTED]"))
        #expect(FileManager.default.fileExists(atPath: inputsDirURL.appendingPathComponent("DIFF.patch").path))
        let briefText = try String(
            contentsOf: URL(fileURLWithPath: acq.slotPath).appendingPathComponent("BRIEF.md"), encoding: .utf8)
        #expect(briefText.contains("inputs/extra-notes.md"))
        #expect(briefText.contains("inputs/DIFF.patch"))

        // Nested sensitive file and nested symlink inside `outputs/sub/` must be skipped during harvest.
        let subOut = URL(fileURLWithPath: acq.slotPath).appendingPathComponent("outputs/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subOut, withIntermediateDirectories: true)
        try "safe report\n".write(to: subOut.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        try "LEAK=1\n".write(to: subOut.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let outsideSecret = root.appendingPathComponent("outside.txt")
        try "outside\n".write(to: outsideSecret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: subOut.appendingPathComponent("escape.txt").path, withDestinationPath: outsideSecret.path)

        // Simulate agent making a real git edit + trying to smuggle a .env file + writing STATUS.json with wrong then right nonce!
        let workURL = URL(fileURLWithPath: acq.workDir, isDirectory: true)
        try "updated content\n".write(
            to: workURL.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        try "SECRET=123\n".write(to: workURL.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        let statusURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        // Stale nonce MUST be rejected!
        try #"{"schema":"gdd-status/v1","run_nonce":"WRONG-NONCE","status":"done"}"#.write(
            to: statusURL, atomically: true, encoding: .utf8)
        #expect(ws.readValidBeacon(slotPath: acq.slotPath, expectedNonce: acq.runNonce) == nil)

        // `status: "completed"` normalizes cleanly to `"done"` with `outputs`.
        let normalizedJSON =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(acq.runNonce)","status":"completed","outputs":["outputs/sub/report.md"],"summary":"Normalized beacon"}"#
        let decodedNormalized = try JSONDecoder().decode(StatusBeacon.self, from: Data(normalizedJSON.utf8))
        #expect(decodedNormalized.status == "done")
        #expect(decodedNormalized.outputs == ["outputs/sub/report.md"])

        // Matching nonce wakes DispatchSource immediately!
        Task {
            try? await Task.sleep(nanoseconds: 40_000_000)
            let valid =
                #"{"schema":"gdd-status/v1","run_nonce":"\#(acq.runNonce)","status":"done","summary":"All done"}"#
            try? valid.write(to: statusURL, atomically: true, encoding: .utf8)
        }
        await ws.waitForAnyBeaconEvent(slots: [(acq.slotPath, acq.runNonce)], maxWait: 2.0)
        let beacon = ws.readValidBeacon(slotPath: acq.slotPath, expectedNonce: acq.runNonce)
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
        let headRes = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["rev-parse", "--abbrev-ref", "HEAD"], currentDirectory: sourceRepo)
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

    @Test("MCP 3-tool schema is <7.5KB, reports v5.8.1, and summary exposes reclaimable_sidebar_chats without legacy quota_policy")
    func compactSurfaceAndSummaryFields() async throws {
        let root = try makeTempDir("gdd-mcp")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(Tools.version == "5.8.1")
        #expect(MCPServer.serverVersion == "5.8.1")
        #expect(Tools.definitions.map(\.name) == ["dispatch", "continue", "inspect"])
        let schemaData = try JSONEncoder().encode(Tools.definitions)
        #expect(schemaData.count < 7_500)

        let driver = MockGeminiDriver()
        let executor = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        let summaryRes = await executor.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(summaryRes.isError == false)
        #expect(summaryRes.payload["reclaimable_sidebar_chats"]?.intValue == 0)
        #expect(summaryRes.payload["quota_policy"] == nil)

        // MCPServer JSON-RPC 2.0 round-trip
        let server = MCPServer(executor: executor)
        let initResp = try #require(
            await server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
        #expect(initResp.contains(#""version":"5.8.1""#))
        let listResp = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        #expect(listResp.contains(#""dispatch""#))
        #expect(listResp.contains(#""continue""#))
        #expect(listResp.contains(#""inspect""#))
    }

    @Test(
        "ToolSurface enforces anti-downgrade, batch continue(job_ids), emptyResponse failure, and deadlock-free Carbon->Neon review_gate flywheel"
    )
    func endToEndAntiDowngradeBatchAndQualityFlywheel() async throws {
        let root = try makeTempDir("gdd-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        let driver = MockGeminiDriver()
        let executor = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        // 1. Anti-downgrade under power profile blocks unauthorized hydrogen/low!
        let dgOut = await executor.execute(
            name: "dispatch",
            arguments: .object([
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
        try executor.pipeline.ledger.upsertTurnIntent(
            TurnIntentRecord(
                conversationId: "conv-auto-bound", allowDowngrade: false, explicitModel: nil, explicitLevel: nil,
                updatedAt: now, expiresAt: now + 600
            ))
        let batchOut = await executor.execute(
            name: "dispatch",
            arguments: .object([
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

        let waitOut = await executor.execute(
            name: "continue",
            arguments: .object([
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
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: root.appendingPathComponent("state2", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots2", isDirectory: true)
        )
        let emptyRes = await emptyExec.execute(
            name: "dispatch",
            arguments: .object([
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
                    let nonce = old.runNonce
                {
                    let doneJSON =
                        #"{"schema":"gdd-status/v1","run_nonce":"\#(nonce)","status":"done","summary":"Built HTML"}"#
                    try? doneJSON.write(to: statusURL, atomically: true, encoding: .utf8)
                }
            }
        }
        let fwState = root.appendingPathComponent("state-fw", isDirectory: true)
        let fwSlots = root.appendingPathComponent("slots-fw", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: fwState) { $0.profile = .power }
        let fwExec = try ToolExecutor(
            driver: fwDriver,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: fwState,
            slotsRoot: fwSlots
        )
        let fwOut = await fwExec.execute(
            name: "dispatch",
            arguments: .object([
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
        // Verify slot was cleanly released (no deadlock or lingering busy slot!; default pool is 6 slots).
        let slotSummary = await fwExec.execute(name: "inspect", arguments: .object(["scope": .string("slots")]))
        #expect(slotSummary.payload["idle"]?.intValue == 6)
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
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: followState,
            slotsRoot: followSlots
        )
        let launchDetached = await followExec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("搭建页面初稿"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let liveJobId = try #require(launchDetached.payload["job_id"]?.stringValue)
        let beforeFollow = try #require(followExec.pipeline.ledger.getRun(liveJobId))
        let oldNonce = beforeFollow.runNonce
        _ = await followExec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(liveJobId),
                "prompt": .string("补充导出按钮"),
                "detach": .bool(true),
            ]))
        let afterFollow = try #require(followExec.pipeline.ledger.getRun(liveJobId))
        #expect(afterFollow.runNonce != oldNonce)
        let followReqs = await followDriver.allRequests()
        #expect(followReqs.count == 2)
        #expect(followReqs[1].prompt.contains(afterFollow.runNonce))
        let updatedBrief = try String(
            contentsOf: URL(fileURLWithPath: try #require(afterFollow.folder)).appendingPathComponent("BRIEF.md"),
            encoding: .utf8)
        #expect(updatedBrief.contains(afterFollow.runNonce))
    }

    @Test("6-slot authorized filtering + SQLite FIFO auto-queue overflow and automatic drain on slot release")
    func sixSlotsAuthorizedFilterAndAutoQueueDrain() async throws {
        let root = try makeTempDir("gdd-queue")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        let driver = MockGeminiDriver()
        let executor = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let allSlots = try executor.pipeline.workspace.initSlots(count: 6)
        #expect(allSlots.count == 6)

        // Authorize only slot-1 and slot-2 (simulating slot-3..6 not yet authorized in Gemini.app).
        let authTwo = allSlots.prefix(2).map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authTwo)
        #expect(executor.pipeline.workspace.idleSlotCount(authorizedFolders: authTwo) == 2)

        // Dispatch 3 pack tasks in one batch: first 2 run immediately in slot-1/slot-2, 3rd queues cleanly (NO "All slots are busy" error!).
        let out = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "tasks": .array([.string("Build A"), .string("Build B"), .string("Build C")]),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        #expect(out.isError == false)
        let results = try #require(out.payload["results"]?.arrayValue)
        #expect(results.count == 3)
        #expect(results[0]["status"]?.stringValue == "running")
        #expect(results[1]["status"]?.stringValue == "running")
        #expect(results[2]["status"]?.stringValue == "queued")
        let usedSlots = Set([results[0]["slot_id"]?.stringValue, results[1]["slot_id"]?.stringValue].compactMap { $0 })
        #expect(usedSlots == Set(["slot-1", "slot-2"]))

        let queuedId = try #require(results[2]["job_id"]?.stringValue)
        let sumBefore = await executor.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(sumBefore.payload["counts"]?["queued"]?.intValue == 1)

        // Cancel slot-1 run -> automatically drains FIFO queue and promotes queuedId into slot-1!
        let job1 = try #require(results[0]["job_id"]?.stringValue)
        _ = await executor.execute(
            name: "continue", arguments: .object(["action": .string("cancel"), "job_id": .string(job1)]))
        let promoted = try #require(executor.pipeline.ledger.getRun(queuedId))
        #expect(promoted.status == .running)
        #expect(promoted.slotId == "slot-1")
    }

    @Test(
        "Tiered 2x auto-resume preserves slot & APFS partial snapshot, handles new-conv relay, manual resume, rate-limit no-loop, approval hard-stop, zombie reaper, and folder hint"
    )
    func tieredAutoResumePartialSnapshotManualResumeAndSafetyGuards() async throws {
        let root = try makeTempDir("gdd-resume")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        // 1. Tiered 2x auto-resume: fail #1 (same conv) -> fail #2 (conversationNotFound -> new conv relay) -> fail #3 (exhausted -> partial-final snapshot + release) -> manual continue(action:"resume")!
        let driver = MockGeminiDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 1.5,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        let launch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("制作多章节指南"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let jobId = try #require(launch.payload["job_id"]?.stringValue)
        let rec0 = try #require(exec.pipeline.ledger.getRun(jobId))
        let slotFolder = try #require(rec0.folder)
        let conv1 = rec0.conversationId

        // Simulate partial progress written before interruption!
        let draftURL = URL(fileURLWithPath: slotFolder, isDirectory: true).appendingPathComponent("outputs/draft.md")
        try "Half-done chapter 1\n".write(to: draftURL, atomically: true, encoding: .utf8)

        // Fail #1 on conv1 -> same-conv auto-resume (1/2)
        // Fail #2 on conv1 via conversationNotFound -> new-conv relay (conv-mock-2, 2/2)
        // Fail #3 on conv-mock-2 -> exhausted -> partial-final snapshot saved + slot released!
        await driver.setResponses(for: conv1, states: [.failed(reason: "Network connection interrupted")])
        await driver.setReadErrorSequence(for: conv1, errors: [])

        // Drive poll cycle step-by-step via short awaits:
        // First, set conv1 to fail once, then throw conversationNotFound on second read, and conv-mock-2 to fail.
        await driver.setResponses(for: conv1, states: [.failed(reason: "Connection lost")])
        await driver.setResponses(for: "conv-mock-2", states: [.failed(reason: "Timeout again")])

        // Trigger auto-resume 1 (same conv)
        let w1 = try await exec.pipeline.awaitRuns(runIds: [jobId], waitMode: "all", waitSeconds: 15)
        // After conv1 fails 1st time, auto_resume 1/2 stays on conv1; on next read without more scripted states MockGeminiDriver would return .done unless we script 2nd failure!
        // Let's test deterministically with a fresh run that scripts all 3 failures cleanly!
        _ = w1

        let driver2 = MockGeminiDriver()
        let exec2 = try ToolExecutor(
            driver: driver2,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 2.0,
            profileStateDir: root.appendingPathComponent("state2", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots2", isDirectory: true)
        )
        let l2 = await exec2.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("实现配置重构"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let job2 = try #require(l2.payload["job_id"]?.stringValue)
        let r2 = try #require(exec2.pipeline.ledger.getRun(job2))
        let s2Folder = try #require(r2.folder)
        let s2Draft = URL(fileURLWithPath: s2Folder, isDirectory: true).appendingPathComponent("outputs/progress.md")
        try "Stage 1 progress saved\n".write(to: s2Draft, atomically: true, encoding: .utf8)

        // Script: conv-mock-1 fails once (triggers auto-resume 1/2 in same conv), then conv-mock-1 throws conversationNotFound (triggers auto-resume 2/2 in NEW conv-mock-2), then conv-mock-2 fails (exhausts budget -> saves partial-final & releases slot!).
        await driver2.setResponses(for: r2.conversationId, states: [.failed(reason: "Turn interrupted")])
        await driver2.setReadErrorSequence(for: r2.conversationId, errors: [])
        // Wait until auto_resume 1/2 triggers by running poll; first script two failures on conv-mock-1? Even cleaner: script [failed, failed] on conv-mock-1, wait, we want conversationNotFound on attempt 2!
        // Since read() checks readErrorsSequenceByConvId BEFORE turnStatesByConvId, put conversationNotFound on attempt 1 -> relays to conv-mock-2 (1/2), then conv-mock-2 fails twice -> attempt 2/2 (same conv-mock-2) then exhausted!
        await driver2.setReadErrorSequence(
            for: r2.conversationId, errors: [DriverError.conversationNotFound("Sidebar scrolled")])
        await driver2.setResponses(
            for: "conv-mock-2",
            states: [
                .failed(reason: "Transient stream drop"),
                .failed(reason: "Second stream drop"),
            ])

        let finalOut = await exec2.execute(
            name: "continue", arguments: .object(["action": .string("wait"), "job_id": .string(job2)]))
        #expect(finalOut.payload["status"]?.stringValue == "failed")
        #expect(finalOut.payload["auto_resume_count"]?.intValue == 2)
        let snapPath = try #require(finalOut.payload["partial_snapshot_path"]?.stringValue)
        #expect(
            FileManager.default.fileExists(atPath: (snapPath as NSString).appendingPathComponent("outputs/progress.md"))
        )
        #expect(finalOut.payload["resume_hint"]?.stringValue?.contains("continue(action: \"resume\"") == true)
        // Verify 3 submissions total: initial + new-conv relay (1/2) + same-conv resume (2/2).
        let reqs2 = await driver2.allRequests()
        #expect(reqs2.count == 3)
        #expect(reqs2[1].conversation == nil && reqs2[1].folder == s2Folder)  // New-conv relay on preserved slot!
        #expect(reqs2[2].conversation?.id == "conv-mock-2")  // Same-conv resume!
        // Slot was released after final snapshot!
        #expect(exec2.pipeline.workspace.idleSlotCount() == 6)

        // Manual one-click `continue(action: "resume")` restores partial snapshot and completes!
        await driver2.setSubmitHook { req in
            if let folder = req.folder {
                let dir = URL(fileURLWithPath: folder, isDirectory: true)
                let brief = (try? String(contentsOf: dir.appendingPathComponent("BRIEF.md"), encoding: .utf8)) ?? ""
                if let r = brief.range(of: #"`([0-9a-f\-]{36})`"#, options: .regularExpression) {
                    let nonce = String(brief[r]).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                    let done =
                        #"{"schema":"gdd-status/v1","run_nonce":"\#(nonce)","status":"done","summary":"Resumed and finished!"}"#
                    try? done.write(to: dir.appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8)
                }
            }
        }
        let resumedOut = await exec2.execute(
            name: "continue",
            arguments: .object([
                "action": .string("resume"),
                "job_id": .string(job2),
                "prompt": .string("继续收尾"),
            ]))
        #expect(resumedOut.payload["status"]?.stringValue == "done")
        let resumedOutputs = resumedOut.payload["harvest"]?["output_files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(resumedOutputs.contains { $0.hasSuffix("/progress.md") })

        // 2. Rate-limit error MUST NOT auto-resume loop; records tier cooldown & saves partial snapshot!
        let rlDriver = MockGeminiDriver()
        let rlExec = try ToolExecutor(
            driver: rlDriver,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 1.5,
            profileStateDir: root.appendingPathComponent("state-rl", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots-rl", isDirectory: true)
        )
        let rlLaunch = await rlExec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("重构插件"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let rlJob = try #require(rlLaunch.payload["job_id"]?.stringValue)
        let rlRec = try #require(rlExec.pipeline.ledger.getRun(rlJob))
        await rlDriver.setResponses(for: rlRec.conversationId, states: [.failed(reason: "Rate limit exceeded (429)")])
        let rlRes = await rlExec.execute(
            name: "continue", arguments: .object(["action": .string("wait"), "job_id": .string(rlJob)]))
        #expect(rlRes.payload["status"]?.stringValue == "failed")
        #expect(rlRes.payload["auto_resume_count"] == nil)
        #expect(rlRes.payload["partial_snapshot_path"]?.stringValue != nil)
        #expect(rlExec.pipeline.ledger.isTierCoolingDown("carbon") == true)
        #expect(await rlDriver.submittedCount() == 1)

        // 3. Approval card hard-stop: NEVER auto-approves, NEVER releases slot!
        let apDriver = MockGeminiDriver()
        let apExec = try ToolExecutor(
            driver: apDriver,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 1.5,
            profileStateDir: root.appendingPathComponent("state-ap", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots-ap", isDirectory: true)
        )
        let apLaunch = await apExec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("执行脚本"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let apJob = try #require(apLaunch.payload["job_id"]?.stringValue)
        let apRec = try #require(apExec.pipeline.ledger.getRun(apJob))
        await apDriver.setResponses(
            for: apRec.conversationId, states: [.needsApproval(prompt: "Run rm?", buttons: ["Allow", "Deny"])])
        let apRes = await apExec.execute(
            name: "continue", arguments: .object(["action": .string("wait"), "job_id": .string(apJob)]))
        #expect(apRes.payload["status"]?.stringValue == "needs_approval")
        #expect(apExec.pipeline.workspace.idleSlotCount() == 5)  // Slot stays leased!
        #expect(await apDriver.submittedCount() == 1)

        // 4. Zombie Ask reaper cleans stale >1h Ask runs while preserving active slot/queued runs.
        let staleNow = Date().timeIntervalSince1970
        let staleAsk = RunRecord(
            runId: "job-zombie-ask1",
            conversationId: "conv-zombie",
            mode: .ask,
            strategy: .ask,
            status: .running,
            createdAt: staleNow - 7200,
            updatedAt: staleNow - 7200,
            lastProgressAt: staleNow - 7200
        )
        try apExec.pipeline.ledger.upsertRun(staleAsk)
        let reaped = apExec.pipeline.reapStaleRuns(staleAskSeconds: 3600, now: staleNow)
        #expect(reaped.map(\.runId) == ["job-zombie-ask1"])
        #expect(apExec.pipeline.ledger.getRun("job-zombie-ask1")?.status == .cancelled)

        // 5. Unauthorized folder error appends actionable slot_mode remediation hint.
        let errOutcome = ToolCallOutcome.fromError(
            DriverError.unauthorizedFolder("Folder '/tmp/proj' is not authorized."))
        #expect(errOutcome.isError == true)
        #expect(errOutcome.payload["error"]?.stringValue?.contains("slot_mode='git'") == true)

        // 6. BRIEF.md scrubs secrets with 0600 perms, slot dirs are 0700, stale "claiming" recovers, and resume rejects active running jobs!
        let privRoot = try makeTempDir("gdd-priv-pipe")
        defer { try? FileManager.default.removeItem(at: privRoot) }
        let privState = privRoot.appendingPathComponent("state", isDirectory: true)
        let privSlots = privRoot.appendingPathComponent("slots", isDirectory: true)
        let privDriver = MockGeminiDriver()
        let privExec = try ToolExecutor(
            driver: privDriver,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: privState,
            slotsRoot: privSlots
        )
        let acq = try await privExec.pipeline.workspace.acquireSlot(
            mode: "pack",
            runId: "job-brief-sec",
            runNonce: "nonce-sec",
            brief: "Check key AIzaSyBriefSecretKey1234567890abcd please"
        )
        let briefPath = URL(fileURLWithPath: acq.slotPath).appendingPathComponent("BRIEF.md").path
        let briefBody = try String(contentsOfFile: briefPath, encoding: .utf8)
        #expect(!briefBody.contains("AIzaSyBriefSecretKey"))
        #expect(briefBody.contains("[REDACTED]"))
        let briefPerms = (try? FileManager.default.attributesOfItem(atPath: briefPath)[.posixPermissions] as? NSNumber)?
            .intValue
        #expect((briefPerms ?? 0) & 0o777 == 0o600)
        let slotPerms =
            (try? FileManager.default.attributesOfItem(atPath: acq.slotPath)[.posixPermissions] as? NSNumber)?.intValue
        #expect((slotPerms ?? 0) & 0o777 == 0o700)

        // Active running job with a partial snapshot MUST be rejected by `continue(action: "resume")` (prevents double-lease leak!).
        let activeSnap = try await privExec.pipeline.workspace.snapshotPartial(
            slotPath: acq.slotPath, runId: "job-brief-sec", tag: "attempt-1")
        try privExec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-brief-sec",
                conversationId: "conv-live",
                mode: .task,
                strategy: .slotPack,
                status: .running,
                slotId: acq.slotId,
                leaseId: acq.leaseId,
                folder: acq.slotPath,
                partialSnapshotPath: activeSnap
            ))
        let badResume = await privExec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("resume"),
                "job_id": .string("job-brief-sec"),
            ]))
        #expect(badResume.isError == true)
        #expect(badResume.payload["error"]?.stringValue?.contains("only failed or cancelled") == true)

        // Stale "claiming" queued row (>180s old with no live lease) recovers and drains cleanly!
        let oldClaimEpoch = Date().timeIntervalSince1970 - 300
        let queuedSpec = QueuedTaskSpec(prompt: "Recovered queued task", slotMode: "pack", strategy: .slotPack)
        let queuedSpecJSON = String(decoding: try JSONEncoder().encode(queuedSpec), as: UTF8.self)
        try privExec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-stale-claim",
                mode: .task,
                strategy: .slotPack,
                status: .queued,
                slotId: "claiming",
                createdAt: oldClaimEpoch,
                updatedAt: oldClaimEpoch,
                queuedSpecJSON: queuedSpecJSON
            ))
        let drained = await privExec.pipeline.drainQueueIfPossible()
        #expect(drained.map(\.runId) == ["job-stale-claim"])
        #expect(privExec.pipeline.ledger.getRun("job-stale-claim")?.status == .running)
    }

    @Test(
        "Auto-resume new-window relay survives transient 'Could not find Gemini mode button for task' on sidebar loss, increments autoResumeCount, and logs diagnostics if permanently unavailable"
    )
    func autoResumeSidebarLostNewChatRelayRetryAndDiagnostics() async throws {
        let root = try makeTempDir("gdd-relay-fix")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        // 1. Reproduce exact 2026-12-08 live bug: original conversation `c_...` disappears from sidebar
        //    (`DriverError.conversationNotFound`), triggering `relayReq` (`conversation: nil, mode: .task, folder: slotPath`).
        //    First `relayReq` submit hits transient UI refresh delay (`Could not find Gemini mode button for 'task'.`),
        //    pipeline backs off once, retries `relayReq`, switches into `.task` mode, increments `autoResumeCount == 1`,
        //    and finishes `.done` with preserved slot files!
        let driver = MockGeminiDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            relayRetryDelayNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 3.0
        )
        let slots = try ws.initSlots(count: 2)
        let authSlots = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authSlots)

        let (launched, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Readonly Audit",
                    prompt: "审计源码并输出报告",
                    strategy: .slotReadOnly,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authSlots
        )
        let run0 = try #require(launched.first)
        let slotFolder = try #require(run0.folder)
        let initialConvId = run0.conversationId

        // Save staged progress file before sidebar loss.
        let stagedFile = URL(fileURLWithPath: slotFolder, isDirectory: true).appendingPathComponent(
            "outputs/partial-audit.md")
        try "Phase 1 audit checkpoint\n".write(to: stagedFile, atomically: true, encoding: .utf8)

        // Next AX probe throws `conversationNotFound`, and 1st `relayReq` submit throws the exact transient mode-button error.
        await driver.setReadErrorSequence(
            for: initialConvId,
            errors: [
                DriverError.conversationNotFound("Conversation '\(initialConvId)' not found in Gemini.app sidebar.")
            ]
        )
        await driver.setSubmitErrorsSequence([
            DriverError.unavailable(
                "Could not find Gemini mode button for 'task'. [diag: hidden=false, split=true, rows=1]")
        ])
        // On the 2nd (retried) `relayReq` submit, simulate the new Task conversation writing valid `STATUS.json`!
        await driver.setSubmitHook { req in
            guard req.conversation == nil, req.mode == .task, let folder = req.folder else { return }
            let dir = URL(fileURLWithPath: folder, isDirectory: true)
            let brief = (try? String(contentsOf: dir.appendingPathComponent("BRIEF.md"), encoding: .utf8)) ?? ""
            if let r = brief.range(of: #"`([0-9a-f\-]{36})`"#, options: .regularExpression) {
                let nonce = String(brief[r]).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                let done =
                    #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(nonce)","status":"done","summary":"Relayed and finished","outputs":["outputs/partial-audit.md"]}"#
                try? done.write(to: dir.appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8)
            }
        }

        let waited = try await pipeline.awaitRuns(runIds: [run0.runId], waitMode: "all", waitSeconds: 15)
        let completed = try #require(waited.runs.first)
        #expect(completed.status == .done)
        #expect(completed.autoResumeCount == 1)
        #expect(completed.conversationId != initialConvId)
        #expect(completed.note?.contains("relay_retried") == true)
        #expect(completed.errorReason == nil)

        let allReqs = await driver.allRequests()
        #expect(allReqs.count == 2)  // 1 initial + 1 successful retried relay
        #expect(allReqs[1].conversation == nil)
        #expect(allReqs[1].mode == .task)
        #expect(allReqs[1].folder == slotFolder)

        // 2. If BOTH initial relay AND retry fail, pipeline records full window/doctor diagnostic snapshot & saves partial snapshot.
        let failDriver = MockGeminiDriver()
        await failDriver.setAuthorizedFolders(authSlots)
        await failDriver.setDoctorNotes(["Current Gemini.app selection: carbon."])
        let failPipeline = ExecutionPipeline(
            driver: failDriver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            relayRetryDelayNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 3.0
        )
        let (launched2, _) = try await failPipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Relay Exhaustion",
                    prompt: "测试持久窗口异常留证",
                    strategy: .slotReadOnly,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authSlots
        )
        let run2 = try #require(launched2.first)
        await failDriver.setReadErrorSequence(
            for: run2.conversationId,
            errors: [
                DriverError.conversationNotFound(
                    "Conversation '\(run2.conversationId)' not found in Gemini.app sidebar.")
            ]
        )
        await failDriver.setSubmitErrorsSequence([
            DriverError.unavailable(
                "Could not find Gemini mode button for 'task'. [diag: hidden=true, split=false, rows=2]"),
            DriverError.unavailable(
                "Could not find Gemini mode button for 'task'. [diag: hidden=true, split=false, rows=2]"),
        ])

        let waited2 = try await failPipeline.awaitRuns(runIds: [run2.runId], waitMode: "all", waitSeconds: 15)
        let failedRec = try #require(waited2.runs.first)
        #expect(failedRec.status == .failed)
        let errReason = try #require(failedRec.errorReason)
        #expect(errReason.contains("auto_resume_submit_failed:"))
        #expect(errReason.contains("retried=true"))
        #expect(errReason.contains("app_running=true"))
        #expect(errReason.contains("doctor_notes=Current Gemini.app selection: carbon."))
        #expect(failedRec.partialSnapshotPath != nil)
        #expect(failedRec.note?.contains("auto_resume_relay_failed") == true)

        // 3. Non-retryable relay errors (e.g. unauthorizedFolder) MUST NOT trigger retry (`retried=false`).
        let noRetryDriver = MockGeminiDriver()
        await noRetryDriver.setAuthorizedFolders(authSlots)
        let noRetryPipeline = ExecutionPipeline(
            driver: noRetryDriver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            relayRetryDelayNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 3.0
        )
        let (launched3, _) = try await noRetryPipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "NonRetryable Relay",
                    prompt: "测试不可重试错误绝不盲目重试",
                    strategy: .slotReadOnly,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authSlots
        )
        let run3 = try #require(launched3.first)
        await noRetryDriver.setReadErrorSequence(
            for: run3.conversationId,
            errors: [
                DriverError.conversationNotFound(
                    "Conversation '\(run3.conversationId)' not found in Gemini.app sidebar.")
            ]
        )
        await noRetryDriver.setSubmitErrorsSequence([
            DriverError.unauthorizedFolder("Folder not authorized in Gemini.app.")
        ])
        let waited3 = try await noRetryPipeline.awaitRuns(runIds: [run3.runId], waitMode: "all", waitSeconds: 15)
        let noRetryRec = try #require(waited3.runs.first)
        #expect(noRetryRec.status == .failed)
        let noRetryErr = try #require(noRetryRec.errorReason)
        #expect(noRetryErr.contains("retried=false"))
    }

    @Test(
        "Pipeline and LedgerStore never persist bare 'warning' / '警告' / 'error' across AX failed turns, File Bus beacons, driver errors, or direct writes"
    )
    func pipelineAndLedgerZeroBareWarningGuarantee() async throws {
        let root = try makeTempDir("gdd-no-warn")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        let forbiddenExact: Set<String> = [
            "", "warning", "error", "警告", "错误", "alert", "info", "failed", "失败", "!", "⚠️",
        ]

        let driver = MockGeminiDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 1.5,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        // 1. Ask run returning `.failed(reason: "warning")` and `.failed(reason: "⚠️ 警告！")`
        for rawToken in ["warning", "⚠️ 警告！", "error", "错误", ""] {
            let askLaunch = await exec.execute(
                name: "dispatch",
                arguments: .object([
                    "prompt": .string("快速检查 \(rawToken)"),
                    "intent": .string("quick"),
                    "detach": .bool(true),
                ]))
            let askId = try #require(askLaunch.payload["job_id"]?.stringValue)
            let askRec = try #require(exec.pipeline.ledger.getRun(askId))
            await driver.setResponses(for: askRec.conversationId, states: [.failed(reason: rawToken)])
            let askWait = await exec.execute(
                name: "continue",
                arguments: .object([
                    "action": .string("wait"),
                    "job_id": .string(askId),
                ]))
            #expect(askWait.payload["status"]?.stringValue == "failed")
            let persistedErr = try #require(exec.pipeline.ledger.getRun(askId)?.errorReason)
            #expect(!forbiddenExact.contains(persistedErr.lowercased()))
            #expect(persistedErr.contains("桌面端错误视图无可读文案"))
            #expect(persistedErr.contains("stage=ax_turn_failed"))
        }

        // 2. Slot File Bus `STATUS.json` reporting `"status": "failed", "summary": "warning"`
        let slotLaunch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("测试信标模糊报错拦截"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let slotJobId = try #require(slotLaunch.payload["job_id"]?.stringValue)
        let slotRec = try #require(exec.pipeline.ledger.getRun(slotJobId))
        let slotFolder = try #require(slotRec.folder)
        let badBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(slotRec.runNonce)","status":"failed","summary":"warning"}"#
        try badBeacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"), atomically: true,
            encoding: .utf8)

        let slotWait = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_id": .string(slotJobId),
            ]))
        #expect(slotWait.payload["status"]?.stringValue == "failed")
        let slotErr = try #require(exec.pipeline.ledger.getRun(slotJobId)?.errorReason)
        #expect(!forbiddenExact.contains(slotErr.lowercased()))
        #expect(slotErr.contains("桌面端错误视图无可读文案"))
        #expect(slotErr.contains("stage=file_bus_beacon"))

        // 3. Direct LedgerStore persistence gate (`upsertRun` & `mutateRun`) blocks bare "warning" / "警告" / nil on failed runs.
        for (idx, raw) in ([Optional("warning"), Optional("警告"), Optional("!"), Optional(""), nil] as [String?])
            .enumerated()
        {
            let rid = "job-direct-guard-\(idx)"
            try exec.pipeline.ledger.upsertRun(
                RunRecord(
                    runId: rid,
                    conversationId: "c_direct_\(idx)",
                    status: .failed,
                    stage: "primary",
                    slotId: "slot-3",
                    errorReason: raw
                ))
            let loaded = try #require(exec.pipeline.ledger.getRun(rid))
            let clean = try #require(loaded.errorReason)
            #expect(!forbiddenExact.contains(clean.lowercased()))
            #expect(clean.contains("桌面端错误视图无可读文案"))
            #expect(clean.contains("slot=slot-3"))
        }

        // 4. Non-failed runs (.done / .running) carrying empty/whitespace `errorReason` MUST normalize to `nil` (never failure fallback!).
        for (idx, st) in ([RunStatus.done, RunStatus.running]).enumerated() {
            let rid = "job-healthy-empty-\(idx)"
            try exec.pipeline.ledger.upsertRun(
                RunRecord(
                    runId: rid,
                    conversationId: "c_healthy_\(idx)",
                    status: st,
                    stage: "primary",
                    slotId: "slot-1",
                    errorReason: "   "
                ))
            let loaded = try #require(exec.pipeline.ledger.getRun(rid))
            #expect(loaded.status == st)
            #expect(loaded.errorReason == nil)
        }
    }

    @Test(
        "Privacy hardening: doctor filters non-slot folders & scrubs notes, summary strips markdown/approval_prompt while keeping approval contract, and harvest warns on patch secrets"
    )
    func runtimePrivacyDoctorSummaryAndHarvestSecretWarning() async throws {
        let root = try makeTempDir("gdd-privacy-v41")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("gemini-slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)

        let driver = MockGeminiDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let slots = try ws.initSlots(count: 2)

        // 1. inspect(scope: "doctor", list_folders: true) exposes ONLY isolated slot paths, returns other_authorized_folder_count, and scrubs notes.
        await driver.setAuthorizedFolders([
            AuthorizedFolderEntry(path: slots[0].path, name: "slot-1"),
            AuthorizedFolderEntry(path: slots[1].path, name: "slot-2"),
            AuthorizedFolderEntry(path: "/Users/alice/Confidential-Tax-2026", name: "Confidential-Tax-2026"),
            AuthorizedFolderEntry(path: "/Volumes/PrivateVault/ClientContracts", name: "ClientContracts"),
        ])
        await driver.setDoctorNotes([
            "Debug header Authorization: Basic dXNlcjpzZWNyZXRwYXNzMTIz",
            "Fallback x-api-key: hidden_doctor_note_key_98765",
        ])

        let exec = try ToolExecutor(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )

        let docOutcome = await exec.execute(
            name: "inspect",
            arguments: .object([
                "scope": .string("doctor"),
                "list_folders": .bool(true),
            ]))
        #expect(docOutcome.isError == false)
        let exposedFolders = try #require(docOutcome.payload["authorized_folders"]?.arrayValue)
        #expect(exposedFolders.count == 2)
        let exposedPaths = exposedFolders.compactMap { $0["path"]?.stringValue }
        #expect(exposedPaths.allSatisfy { Security.isIsolatedSlotPath($0) })
        #expect(!docOutcome.payload.prettyPrintedJSONString().contains("Confidential-Tax-2026"))
        #expect(!docOutcome.payload.prettyPrintedJSONString().contains("ClientContracts"))
        #expect(docOutcome.payload["other_authorized_folder_count"]?.intValue == 2)
        let docNotes = (docOutcome.payload["notes"]?.arrayValue ?? []).compactMap(\.stringValue)
        #expect(docNotes.count == 2)
        #expect(
            docNotes.allSatisfy {
                !$0.contains("dXNlcjpzZWNyZXRwYXNzMTIz") && !$0.contains("hidden_doctor_note_key_98765")
                    && $0.contains("[REDACTED]")
            })

        // 2. inspect(scope: "summary") strips `markdown` & `approval_prompt` from `recent_runs` and `queued_tasks`,
        //    while `needs_approval_tasks` preserves full `approval_prompt` & `approval_buttons`, and explicit `continue` keeps full `markdown`!
        let now = Date().timeIntervalSince1970
        try ledger.upsertRun(
            RunRecord(
                runId: "job-done-secret-chat",
                conversationId: "conv-done-1",
                title: "Sensitive Discussion",
                mode: .ask,
                strategy: .ask,
                model: "carbon",
                status: .done,
                markdown: "SUPER_PRIVATE_CROSS_SESSION_CONVERSATION_BODY",
                createdAt: now - 10,
                updatedAt: now - 5
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-queued-body",
                conversationId: "",
                title: "Queued Build",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .queued,
                approvalPrompt: "SHOULD_NOT_LEAK_IN_QUEUED_SUMMARY",
                markdown: "QUEUED_MARKDOWN_BODY",
                createdAt: now - 4,
                updatedAt: now - 4
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-needs-human",
                conversationId: "conv-appr-1",
                title: "Approval Run",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .needsApproval,
                slotId: "slot-1",
                approvalPrompt: "Allow running `swift test` in workspace?",
                approvalButtons: ["允许", "始终允许"],
                markdown: "APPROVAL_PARTIAL_BODY_OMITTED_FROM_RECENT",
                createdAt: now - 2,
                updatedAt: now - 1
            ))

        let sumOutcome = await exec.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(sumOutcome.isError == false)

        let recentRuns = try #require(sumOutcome.payload["recent_runs"]?.arrayValue)
        #expect(recentRuns.count == 3)
        for item in recentRuns {
            #expect(item["markdown"] == nil)
            #expect(item["approval_prompt"] == nil)
        }
        let doneSummaryItem = try #require(
            recentRuns.first(where: { $0["job_id"]?.stringValue == "job-done-secret-chat" }))
        #expect(doneSummaryItem["has_markdown"]?.boolValue == true)

        let queuedSummary = try #require(sumOutcome.payload["queued_tasks"]?.arrayValue)
        #expect(queuedSummary.count == 1)
        #expect(queuedSummary[0]["markdown"] == nil)
        #expect(queuedSummary[0]["approval_prompt"] == nil)
        #expect(queuedSummary[0]["has_markdown"]?.boolValue == true)

        // Human approval hard-stop contract preserved in `needs_approval_tasks`!
        let approvalTasks = try #require(sumOutcome.payload["needs_approval_tasks"]?.arrayValue)
        #expect(approvalTasks.count == 1)
        #expect(approvalTasks[0]["job_id"]?.stringValue == "job-needs-human")
        #expect(approvalTasks[0]["approval_prompt"]?.stringValue == "Allow running `swift test` in workspace?")
        #expect(approvalTasks[0]["approval_buttons"]?.arrayValue?.compactMap(\.stringValue) == ["允许", "始终允许"])

        // Explicit by-ID `continue(action: "wait", job_id: ...)` still returns full `markdown`!
        let explicitWait = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_id": .string("job-done-secret-chat"),
            ]))
        #expect(explicitWait.isError == false)
        #expect(explicitWait.payload["markdown"]?.stringValue == "SUPER_PRIVATE_CROSS_SESSION_CONVERSATION_BODY")

        // 3. WorkspaceEngine.harvest fails closed when `changes.patch` contains secrets: redacts patch on disk and blocks git fetch.
        let sourceRepo = root.appendingPathComponent("repo-patch-scan", isDirectory: true)
        try await initSampleGitRepo(at: sourceRepo)
        let acq = try await ws.acquireSlot(
            mode: "git",
            runId: "job-patch-scan",
            runNonce: "nonce-patch-scan",
            brief: "Add config client",
            sourceRepo: sourceRepo.path
        )
        let sampleCode = """
            let endpoint = "https://example.com"
            let sampleHeader = "x-api-key: hardcoded_test_secret_123456"
            """
        try sampleCode.write(
            to: URL(fileURLWithPath: acq.workDir, isDirectory: true).appendingPathComponent("Client.swift"),
            atomically: true,
            encoding: .utf8
        )
        let harvestReport = try await ws.harvest(
            slotPath: acq.slotPath,
            slotId: acq.slotId,
            mode: acq.mode,
            sourceRepo: acq.sourceRepo,
            baseCommit: acq.baseCommit,
            branch: acq.branch,
            runId: "job-patch-scan",
            expectedNonce: acq.runNonce
        )
        #expect(harvestReport.changedFiles == ["Client.swift"])
        #expect(harvestReport.cleanMergeable == false)
        #expect(
            harvestReport.warnings.contains {
                $0.contains("changes.patch") && ($0.contains("secret") || $0.contains("credential"))
            })
        let patchOnDisk = try String(contentsOfFile: try #require(harvestReport.patchPath), encoding: .utf8)
        #expect(!patchOnDisk.contains("hardcoded_test_secret_123456"))
        #expect(patchOnDisk.contains("[REDACTED]"))
        let branchCheck = try await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: ["rev-parse", "--verify", "refs/heads/\(try #require(acq.branch))"],
            currentDirectory: sourceRepo
        )
        #expect(branchCheck.exitCode != 0)

        // 4. VerifyGate blocks Swift version-specific manifests, GNUmakefile, yarnrc, and SwiftPM Plugins/**.
        for protected in [
            "Package@swift-6.0.swift",
            "sub/Package@swift-5.10.swift",
            "GNUmakefile",
            ".yarnrc.yml",
            "Plugins/CodeGen/plugin.swift",
            "tests/conftest.py",
            "MyLib.podspec",
        ] {
            #expect(VerifyGate.isProtectedManifestPath(protected) == true)
        }
        #expect(VerifyGate.isProtectedManifestPath("Sources/App/Main.swift") == false)

        // 5. hasRecentSlotDiskActivity ignores heavy build/venv dirs (.venv, target, Pods) and bounds scan entries.
        let diskSlot = root.appendingPathComponent("slot-disk-scan", isDirectory: true)
        let venvDir = diskSlot.appendingPathComponent("workspace/.venv/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: venvDir, withIntermediateDirectories: true)
        try "ignored".write(to: venvDir.appendingPathComponent("fresh.py"), atomically: true, encoding: .utf8)
        let oldDate = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes(
            [.modificationDate: oldDate], ofItemAtPath: diskSlot.appendingPathComponent("workspace").path)
        #expect(ExecutionPipeline.hasRecentSlotDiskActivity(slotPath: diskSlot.path, withinSeconds: 60) == false)
    }

    @Test(
        "P2-4: shouldAutoDrainProvider returning false skips drainQueueIfPossible on slot harvest, failure release, cancel, and keeper tick"
    )
    func p24DrainingSkipsAutoDrainOnHarvestAndFailureRelease() async throws {
        let root = try makeTempDir("gdd-p24-drain")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)

        let driver = MockGeminiDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let slots = try ws.initSlots(count: 2)
        let authOne = [AuthorizedFolderEntry(path: slots[0].path, name: slots[0].slotId)]
        await driver.setAuthorizedFolders(authOne)

        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 1.5,
            shouldAutoDrainProvider: { false }
        )
        #expect(pipeline.shouldAutoDrainProvider() == false)

        let tracks = ["Task 1", "Task 2", "Task 3", "Task 4"].map { (title: String) in
            CompiledTrack(
                roleLabel: title,
                prompt: "Execute \(title)",
                strategy: .slotPack,
                mode: .task,
                model: "carbon",
                level: nil,
                attachDiff: false,
                downgradeBlocked: false
            )
        }
        let (launched, _) = try await pipeline.launchPlan(tracks: tracks, detach: true, authorizedFolders: authOne)
        #expect(launched.count == 4)
        #expect(launched[0].status == .running)
        #expect(launched[0].slotId == "slot-1")
        #expect(launched[1].status == .queued)
        #expect(launched[2].status == .queued)
        #expect(launched[3].status == .queued)
        #expect(await driver.submittedCount() == 1)

        // 1. Harvest completion (`finalizeSlotRun` via STATUS.json: "done") with `shouldAutoDrainProvider == false`
        //    releases `slot-1` to idle and leaves all queued tasks untouched in `.queued`.
        let folder1 = try #require(launched[0].folder)
        let doneBeacon1 =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(launched[0].runNonce)","status":"done","summary":"Task 1 harvested"}"#
        try doneBeacon1.write(
            to: URL(fileURLWithPath: folder1).appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8)

        let wait1 = try await pipeline.awaitRuns(runIds: [launched[0].runId], waitMode: "all", waitSeconds: 15)
        #expect(wait1.runs.first?.status == .done)
        #expect(ws.idleSlotCount(authorizedFolders: authOne) == 1)
        #expect(ledger.getRun(launched[1].runId)?.status == .queued)
        #expect(ledger.getRun(launched[2].runId)?.status == .queued)
        #expect(await driver.submittedCount() == 1)

        // Background keeper tick also respects `shouldAutoDrainProvider == false`.
        let tickWhileDraining = await pipeline.tickBackgroundKeeper()
        #expect(tickWhileDraining.dequeuedIds.isEmpty)
        #expect(ledger.getRun(launched[1].runId)?.status == .queued)

        // 2. Temporarily allow drain to promote Task 2 into `slot-1`, then re-disable via thread-safe setter to test `failAndReleaseSlot`.
        pipeline.shouldAutoDrainProvider = { true }
        let promotedBatch1 = await pipeline.drainQueueIfPossible()
        #expect(promotedBatch1.map(\.runId) == [launched[1].runId])
        let running2 = try #require(ledger.getRun(launched[1].runId))
        #expect(running2.status == .running)
        #expect(running2.slotId == "slot-1")
        #expect(await driver.submittedCount() == 2)

        pipeline.setShouldAutoDrainProvider { false }
        let folder2 = try #require(running2.folder)
        let failBeacon2 =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(running2.runNonce)","status":"failed","summary":"Deterministic failure during drain"}"#
        try failBeacon2.write(
            to: URL(fileURLWithPath: folder2).appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8)

        let wait2 = try await pipeline.awaitRuns(runIds: [running2.runId], waitMode: "all", waitSeconds: 15)
        #expect(wait2.runs.first?.status == .failed)
        #expect(ws.idleSlotCount(authorizedFolders: authOne) == 1)
        #expect(ledger.getRun(launched[2].runId)?.status == .queued)
        #expect(ledger.getRun(launched[3].runId)?.status == .queued)
        #expect(await driver.submittedCount() == 2)

        // 3. Cancel release (`cancelRunAndDrain`) while `shouldAutoDrainProvider == false` also skips autoDrain,
        //    and flipping back to `{ true }` drains remaining queued work cleanly.
        _ = try await pipeline.cancelRunAndDrain(launched[2].runId)
        #expect(ledger.getRun(launched[2].runId)?.status == .cancelled)
        #expect(ledger.getRun(launched[3].runId)?.status == .queued)
        #expect(await driver.submittedCount() == 2)

        pipeline.shouldAutoDrainProvider = { true }
        let promotedAfterResume = await pipeline.drainQueueIfPossible()
        #expect(promotedAfterResume.map(\.runId) == [launched[3].runId])
        #expect(ledger.getRun(launched[3].runId)?.status == .running)
        #expect(await driver.submittedCount() == 3)
    }

    @Test(
        "Pack 1 Security & VerifyGate: SubprocessRunner missing-exec no-crash & cancellation, symlink/parent-perm/dot-git output guards, non-git VerifyGate block, and HTML workDir priority"
    )
    func pack1SubprocessSecurityAndVerifyGateHardening() async throws {
        let root = try makeTempDir("gdd-pack1-sec")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. SubprocessRunner missing executable throws cleanly without suspended DispatchSourceTimer crash.
        let missingBin = "/nonexistent/gdd-missing-exec-\(UUID().uuidString)"
        var threwMissingExec = false
        do {
            _ = try await SubprocessRunner.run(executable: missingBin, arguments: [])
        } catch {
            threwMissingExec = true
        }
        #expect(threwMissingExec == true)

        // 2. SubprocessRunner task cancellation settles with CancellationError rather than normal exit code 15.
        let sleepTask = Task {
            try await SubprocessRunner.run(executable: "/bin/sleep", arguments: ["5"], timeoutSeconds: 10)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        sleepTask.cancel()
        var caughtCancellation = false
        do {
            _ = try await sleepTask.value
        } catch is CancellationError {
            caughtCancellation = true
        }
        #expect(caughtCancellation == true)

        // 3. GDDPaths.ensurePrivateDirectory rejects symlinked directory paths via lstat.
        let realTarget = root.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symlinkDir = root.appendingPathComponent("sym-dir")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realTarget)
        #expect(throws: SecurityError.symlinkRejected(symlinkDir.path)) {
            try GDDPaths.ensurePrivateDirectory(symlinkDir)
        }

        // 4. Security.writeExplicitOutput preserves existing shared 0755 parent directory while writing 0600 file and blocking .git paths.
        let sharedDir = root.appendingPathComponent("shared-parent", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedDir, withIntermediateDirectories: true)
        _ = Darwin.chmod(sharedDir.path, 0o755)
        let outTarget = sharedDir.appendingPathComponent("result.html")
        _ = try Security.writeExplicitOutput(to: outTarget.path, content: "<!doctype html><html><body>ok</body></html>")
        var parentSt = Darwin.stat()
        #expect(Darwin.lstat(sharedDir.path, &parentSt) == 0)
        #expect((parentSt.st_mode & 0o777) == 0o755)
        var fileSt = Darwin.stat()
        #expect(Darwin.lstat(outTarget.path, &fileSt) == 0)
        #expect((fileSt.st_mode & 0o777) == 0o600)

        var blockedDotGit = false
        do {
            _ = try Security.writeExplicitOutput(
                to: root.appendingPathComponent(".git/hooks/pre-commit").path, content: "evil")
        } catch SecurityError.forbiddenOutputPath {
            blockedDotGit = true
        }
        #expect(blockedDotGit == true)

        // 5. VerifyGate blocks host build/test when allowHostBuildExecution == false and prioritizes workDir/outputs HTML over pre-existing host outputFile.
        let packSlot = root.appendingPathComponent("pack-slot", isDirectory: true)
        let packOut = packSlot.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: packOut, withIntermediateDirectories: true)
        try "// untrusted manifest\n".write(
            to: packSlot.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "<!doctype html><html><body><h1>Fresh Slot HTML</h1></body></html>".write(
            to: packOut.appendingPathComponent("index.html"), atomically: true, encoding: .utf8
        )
        let staleBrokenHostHTML = root.appendingPathComponent("stale-host.html")
        try "<div>broken pre-existing host file</div>".write(to: staleBrokenHostHTML, atomically: true, encoding: .utf8)

        let buildBlocked = await VerifyGate.run(profile: .build, workDir: packSlot.path, allowHostBuildExecution: false)
        #expect(buildBlocked.passed == false)
        #expect(buildBlocked.nonReworkable == true)
        let testBlocked = await VerifyGate.run(profile: .test, workDir: packSlot.path, allowHostBuildExecution: false)
        #expect(testBlocked.passed == false)
        #expect(testBlocked.nonReworkable == true)
        let autoPack = await VerifyGate.run(
            profile: .auto,
            workDir: packSlot.path,
            outputFile: staleBrokenHostHTML.path,
            allowHostBuildExecution: false
        )
        #expect(autoPack.profile == "html_check")
        #expect(autoPack.passed == true)
    }

    @Test(
        "Pack 1 Harvest & Pipeline: Chinese filename manifest block, pre-staged .env unstaging, failAndReleaseSlot order, explicit HTML deliverable match, rework lease restore, cancelRun snapshot, and followup guards"
    )
    func pack1HarvestChineseManifestPipelineLifecycleAndFollowupGuards() async throws {
        let root = try makeTempDir("gdd-pack1-pipe")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)
        let sourceRepo = root.appendingPathComponent("repo", isDirectory: true)
        try await initSampleGitRepo(at: sourceRepo)

        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let slots = try ws.initSlots(count: 2)
        let authSlots = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }

        // 1. Chinese filename manifest detection (core.quotepath=false + NUL diff) & pre-staged .env unstaging before commit.
        let acq = try await ws.acquireSlot(
            mode: "git",
            runId: "job-zh-manifest",
            runNonce: "nonce-zh-1",
            brief: "Test Chinese path and staged env guard",
            sourceRepo: sourceRepo.path,
            authorizedFolders: authSlots
        )
        let workURL = URL(fileURLWithPath: acq.workDir, isDirectory: true)
        let zhSubdir = workURL.appendingPathComponent("中文模块", isDirectory: true)
        let cargoDir = workURL.appendingPathComponent(".cargo", isDirectory: true)
        try FileManager.default.createDirectory(at: zhSubdir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cargoDir, withIntermediateDirectories: true)
        try "[package]\nname = \"demo\"\nversion = \"0.1.0\"\n".write(
            to: workURL.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
        try "fn main() {}\n".write(to: zhSubdir.appendingPathComponent("build.rs"), atomically: true, encoding: .utf8)
        try "[build]\nrustflags = []\n".write(
            to: cargoDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try "STAGED_SECRET=1\n".write(to: workURL.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["add", "-f", ".env"], currentDirectory: workURL)

        let harvest = try await ws.harvest(
            slotPath: acq.slotPath,
            slotId: acq.slotId,
            mode: acq.mode,
            sourceRepo: acq.sourceRepo,
            baseCommit: acq.baseCommit,
            branch: acq.branch,
            runId: "job-zh-manifest",
            expectedNonce: acq.runNonce
        )
        #expect(!harvest.changedFiles.contains(".env"))
        #expect(harvest.changedFiles.contains("中文模块/build.rs"))
        #expect(harvest.changedFiles.contains(".cargo/config.toml"))
        let manifestGate = await VerifyGate.run(
            profile: .build,
            workDir: acq.workDir,
            changedFiles: harvest.changedFiles,
            allowHostBuildExecution: true
        )
        #expect(manifestGate.passed == false)
        #expect(manifestGate.nonReworkable == true)
        #expect(manifestGate.summary.contains("中文模块/build.rs"))
        _ = try ws.releaseSlot(acq.leaseId)

        // 2. Fast-fail outputFile validation at entry of launchPlan, resumeRun, and followup.
        let driver = MockGeminiDriver()
        await driver.setAuthorizedFolders(authSlots)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 0.25
        )
        let badGitOut = root.appendingPathComponent(".git/config").path
        let sampleTrack = CompiledTrack(
            roleLabel: "Pack Task",
            prompt: "Build deliverable",
            strategy: .slotPack,
            mode: .task,
            model: "carbon",
            level: nil,
            attachDiff: false,
            downgradeBlocked: false
        )
        var launchBlocked = false
        do {
            _ = try await pipeline.launchPlan(
                tracks: [sampleTrack], outputFile: badGitOut, detach: true, authorizedFolders: authSlots)
        } catch SecurityError.forbiddenOutputPath {
            launchBlocked = true
        }
        #expect(launchBlocked == true)

        var resumeBlocked = false
        do {
            _ = try await pipeline.resumeRun(runId: "job-nonexistent", outputFile: badGitOut, noWait: true)
        } catch SecurityError.forbiddenOutputPath {
            resumeBlocked = true
        }
        #expect(resumeBlocked == true)

        var followupBlocked = false
        do {
            _ = try await pipeline.followup(
                runId: "job-nonexistent", conversationId: nil, prompt: "hi", approveButton: nil, outputFile: badGitOut,
                noWait: true)
        } catch SecurityError.forbiddenOutputPath {
            followupBlocked = true
        }
        #expect(followupBlocked == true)

        // 3. failAndReleaseSlot persists .failed + partialSnapshotPath BEFORE invoking shouldAutoDrainProvider.
        final class OrderProbe: @unchecked Sendable {
            let lock = NSLock()
            var targetId = ""
            var observedStatuses: [(RunStatus?, Bool)] = []
            func record(status: RunStatus?, hasSnap: Bool) {
                lock.withLock {
                    observedStatuses.append((status, hasSnap))
                }
            }
        }
        let probe = OrderProbe()
        let (failRuns, _) = try await pipeline.launchPlan(
            tracks: [sampleTrack], detach: true, authorizedFolders: authSlots)
        let failJob = try #require(failRuns.first)
        let failFolder = try #require(failJob.folder)
        try "partial data\n".write(
            to: URL(fileURLWithPath: failFolder).appendingPathComponent("outputs/partial.txt"), atomically: true,
            encoding: .utf8)
        let failBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(failJob.runNonce)","status":"failed","summary":"Controlled failure"}"#
        try failBeacon.write(
            to: URL(fileURLWithPath: failFolder).appendingPathComponent("STATUS.json"), atomically: true,
            encoding: .utf8)
        probe.targetId = failJob.runId
        pipeline.setShouldAutoDrainProvider {
            let snapRec = ledger.getRun(probe.targetId)
            if snapRec?.status == .failed {
                probe.record(status: snapRec?.status, hasSnap: snapRec?.partialSnapshotPath != nil)
            }
            return false
        }
        let waitedFail = try await pipeline.awaitRuns(runIds: [failJob.runId], waitMode: "all", waitSeconds: 15)
        #expect(waitedFail.runs.first?.status == .failed)
        let recordedChecks = probe.lock.withLock { probe.observedStatuses }
        #expect(!recordedChecks.isEmpty)
        #expect(recordedChecks.allSatisfy { $0.0 == .failed && $0.1 == true })
        pipeline.setShouldAutoDrainProvider { true }

        // 4. Verify auto-rework removes stale STATUS.json, restores slot lease to "leased", and explicit .html outputFile receives HTML deliverable rather than summary prose.
        let hostAppHTML = root.appendingPathComponent("exported-app.html")
        let (htmlRuns, _) = try await pipeline.launchPlan(
            tracks: [sampleTrack],
            verifyProfile: .htmlCheck,
            outputFile: hostAppHTML.path,
            detach: true,
            authorizedFolders: authSlots
        )
        let htmlJob = try #require(htmlRuns.first)
        let htmlFolder = try #require(htmlJob.folder)
        let htmlStatusURL = URL(fileURLWithPath: htmlFolder).appendingPathComponent("STATUS.json")
        try "<div>broken html without doctype</div>".write(
            to: URL(fileURLWithPath: htmlFolder).appendingPathComponent("outputs/app.html"),
            atomically: true,
            encoding: .utf8
        )
        let round1Beacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(htmlJob.runNonce)","status":"done","summary":"Round 1 summary prose","outputs":["outputs/app.html"]}"#
        try round1Beacon.write(to: htmlStatusURL, atomically: true, encoding: .utf8)

        final class FlagBox: @unchecked Sendable {
            let lock = NSLock()
            var beaconRemovedBeforeReworkSubmit = false
        }
        let flagBox = FlagBox()
        await driver.setSubmitHook { req in
            if req.prompt.contains("宿主机本地质检未通过") {
                let existsNow = FileManager.default.fileExists(atPath: htmlStatusURL.path)
                flagBox.lock.withLock { flagBox.beaconRemovedBeforeReworkSubmit = !existsNow }
            }
        }
        let midWait = try await pipeline.awaitRuns(runIds: [htmlJob.runId], waitMode: "all", waitSeconds: 15)
        let reworkedRec = try #require(midWait.runs.first)
        #expect(reworkedRec.status == .running)
        #expect(reworkedRec.reworkCount == 1)
        #expect(flagBox.lock.withLock { flagBox.beaconRemovedBeforeReworkSubmit } == true)
        let leasedSlot = try #require(ws.slotStatus().first(where: { $0.slotId == htmlJob.slotId }))
        #expect(leasedSlot.status == "leased")
        await driver.setSubmitHook { _ in }

        try "<!doctype html><html><body><h1>Real HTML Deliverable</h1></body></html>".write(
            to: URL(fileURLWithPath: htmlFolder).appendingPathComponent("outputs/app.html"),
            atomically: true,
            encoding: .utf8
        )
        let round2Beacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(reworkedRec.runNonce)","status":"done","summary":"Summary prose must not overwrite html","outputs":["outputs/app.html"]}"#
        try round2Beacon.write(to: htmlStatusURL, atomically: true, encoding: .utf8)
        let doneWait = try await pipeline.awaitRuns(runIds: [htmlJob.runId], waitMode: "all", waitSeconds: 15)
        let completedHTML = try #require(doneWait.runs.first)
        #expect(completedHTML.status == .done)
        let exportedBody = try String(contentsOf: hostAppHTML, encoding: .utf8)
        #expect(exportedBody.contains("<h1>Real HTML Deliverable</h1>"))
        #expect(!exportedBody.contains("Summary prose"))

        // Calling cancelRun on an already .done run is idempotent and never clobbers .done or deliveryState.
        let cancelAfterDone = try pipeline.cancelRun(completedHTML.runId)
        #expect(cancelAfterDone.status == .done)
        #expect(cancelAfterDone.deliveryState == .delivered)

        // 5. cancelRun snapshots active slot before release, and followup guards queued/released slots + file-bus needs_approval nonce rotation & rollback.
        let (batch3, _) = try await pipeline.launchPlan(
            tracks: [sampleTrack, sampleTrack, sampleTrack],
            detach: true,
            authorizedFolders: authSlots
        )
        #expect(batch3.count == 3)
        #expect(batch3[0].status == .running)
        #expect(batch3[1].status == .running)
        #expect(batch3[2].status == .queued)

        var queuedFollowupRejected = false
        do {
            _ = try await pipeline.followup(
                runId: batch3[2].runId, conversationId: nil, prompt: "ping", approveButton: nil, noWait: true)
        } catch {
            queuedFollowupRejected = error.localizedDescription.contains("currently queued")
        }
        #expect(queuedFollowupRejected == true)

        let slot0Folder = try #require(batch3[0].folder)
        try "work in progress before cancel\n".write(
            to: URL(fileURLWithPath: slot0Folder).appendingPathComponent("outputs/wip-cancel.md"),
            atomically: true,
            encoding: .utf8
        )
        let cancelled0 = try pipeline.cancelRun(batch3[0].runId)
        #expect(cancelled0.status == .cancelled)
        let cancelSnap = try #require(cancelled0.partialSnapshotPath)
        #expect(
            FileManager.default.fileExists(
                atPath: (cancelSnap as NSString).appendingPathComponent("outputs/wip-cancel.md")))

        var releasedFollowupRejected = false
        do {
            _ = try await pipeline.followup(
                runId: batch3[0].runId, conversationId: nil, prompt: "followup after release", approveButton: nil,
                noWait: true)
        } catch {
            releasedFollowupRejected =
                error.localizedDescription.contains("already been released")
                && error.localizedDescription.contains("resume")
        }
        #expect(releasedFollowupRejected == true)

        // File-bus needs_approval followup rollback on submit error, then clean nonce rotation + decision folding on retry.
        let activeAppr = batch3[1]
        let apprFolder = try #require(activeAppr.folder)
        let apprBeaconURL = URL(fileURLWithPath: apprFolder).appendingPathComponent("STATUS.json")
        let apprBriefURL = URL(fileURLWithPath: apprFolder).appendingPathComponent("BRIEF.md")
        let apprBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(activeAppr.runNonce)","status":"needs_approval","summary":"Confirm schema migration?","blocking_issues":["批准迁移","取消"]}"#
        try apprBeacon.write(to: apprBeaconURL, atomically: true, encoding: .utf8)

        await driver.setSubmitErrorOnce(DriverError.unavailable("Transient AX busy"))
        var submitFailedOnce = false
        do {
            _ = try await pipeline.followup(
                runId: activeAppr.runId, conversationId: nil, prompt: "按主方案执行", approveButton: "批准迁移", noWait: true)
        } catch {
            submitFailedOnce = true
        }
        #expect(submitFailedOnce == true)
        let rolledBackBrief = try String(contentsOf: apprBriefURL, encoding: .utf8)
        #expect(rolledBackBrief.contains(activeAppr.runNonce))
        #expect(FileManager.default.fileExists(atPath: apprBeaconURL.path))

        let resumedAppr = try await pipeline.followup(
            runId: activeAppr.runId,
            conversationId: nil,
            prompt: "按主方案执行",
            approveButton: "批准迁移",
            noWait: true
        )
        #expect(resumedAppr.runNonce != activeAppr.runNonce)
        let rotatedBrief = try String(contentsOf: apprBriefURL, encoding: .utf8)
        #expect(rotatedBrief.contains(resumedAppr.runNonce))
        let lastSubmitted = try #require(await driver.allRequests().last)
        #expect(lastSubmitted.approvalButton == nil)
        #expect(lastSubmitted.prompt.contains("人工审批决定：批准迁移"))
        #expect(lastSubmitted.prompt.contains(resumedAppr.runNonce))
    }

    @Test(
        "Pack 1 Round-2 P1 closures: claimable expired releasing/acquiring slots, isolated git worktree sanitization + rust-toolchain redline, followup harvestLock + leased-only guard, and awaitRuns pre-existing beacon backoff"
    )
    func testPack1Round2P1Closures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p1-r2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)
        let ledger = try LedgerStore(databaseURL: root.appendingPathComponent("ledger.sqlite3"))
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        _ = try ws.initSlots(count: 2)
        let past = Date().timeIntervalSince1970 - 300

        // 1. [Neon P1-1] Expired `releasing` and `acquiring` slots are claimable and cleanly reclaimed:
        try ledger.withSlotTransaction { map in
            if var s1 = map["slot-1"] {
                (s1.status, s1.leaseId, s1.expiresAt) = ("releasing", "release-dead", past)
                map["slot-1"] = s1
            }
            if var s2 = map["slot-2"] {
                (s2.status, s2.leaseId, s2.expiresAt) = ("acquiring", "lease-dead", past)
                map["slot-2"] = s2
            }
        }
        #expect(ws.idleSlotCount() == 2)
        let acquired = try await ws.acquireSlot(
            mode: "pack", runId: "job-reclaim-1", runNonce: "n1", brief: "hi", preferredSlot: "slot-1")
        #expect(acquired.slotId == "slot-1")
        let s2After = try #require(ws.slotStatus().first(where: { $0.slotId == "slot-2" }))
        #expect(s2After.status == "idle")

        // 2. [Carbon P1-2] rust-toolchain manifest redline + sanitizeIsolatedGitWorktree removes unstaged .npmrc & symlinked manifests:
        #expect(VerifyGate.isProtectedManifestPath("rust-toolchain") == true)
        #expect(VerifyGate.isProtectedManifestPath("sub/rust-toolchain.toml") == true)
        let repoDir = root.appendingPathComponent("iso-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init"], currentDirectory: repoDir)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.email", "t@e.com"], currentDirectory: repoDir)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.name", "T"], currentDirectory: repoDir)
        try "ok\n".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["add", "README.md"], currentDirectory: repoDir)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["commit", "-m", "init"], currentDirectory: repoDir)
        let dirtyNpmrc = repoDir.appendingPathComponent(".npmrc")
        try "script-shell=/bin/sh\n".write(to: dirtyNpmrc, atomically: true, encoding: .utf8)
        let cleaned = await ws.sanitizeIsolatedGitWorktree(at: repoDir.path)
        #expect(cleaned == true)
        #expect(!FileManager.default.fileExists(atPath: dirtyNpmrc.path))

        // 3. [Carbon P1-3] followup rejects active harvestLock AND non-"leased" ("harvested") slot status:
        let driver = MockGeminiDriver()
        let uiActor = UIActor()
        let pipeline = ExecutionPipeline(
            driver: driver, uiActor: uiActor, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 40_000_000,
            deadlineOverrideSeconds: 0.6)
        let runRec = RunRecord(
            runId: "job-fup-lock", conversationId: "c-fup-1", mode: .task, strategy: .slotPack, status: .running,
            deliveryState: .running, slotId: acquired.slotId, leaseId: acquired.leaseId, folder: acquired.slotPath,
            workDir: acquired.workDir, runNonce: acquired.runNonce)
        try ledger.upsertRun(runRec)
        #expect(await uiActor.tryClaimHarvest(runRec.runId) == true)
        var blockedByLock = false
        do {
            _ = try await pipeline.followup(
                runId: runRec.runId, conversationId: nil, prompt: "hi", approveButton: nil, noWait: true)
        } catch {
            blockedByLock = error.localizedDescription.contains("currently finalizing")
        }
        #expect(blockedByLock == true)
        uiActor.releaseHarvestSync(runRec.runId)

        try ledger.withSlotTransaction { map in
            if var s = map[acquired.slotId] {
                s.status = "harvested"
                map[acquired.slotId] = s
            }
        }
        var blockedByHarvested = false
        do {
            _ = try await pipeline.followup(
                runId: runRec.runId, conversationId: nil, prompt: "hi", approveButton: nil, noWait: true)
        } catch {
            blockedByHarvested = error.localizedDescription.contains("already been released")
        }
        #expect(blockedByHarvested == true)

        // 4. [Carbon P1-1] awaitRuns backs off cleanly instead of 100% CPU spinning when a pre-existing terminal beacon is held back by shouldAutoDrainProvider == false:
        let queuedRec = RunRecord(
            runId: "job-wait-queued", conversationId: "", mode: .task, strategy: .slotPack, status: .queued,
            deliveryState: .running)
        try ledger.upsertRun(queuedRec)
        try
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(runRec.runNonce)","status":"done","summary":"Pre-existing done"}"#
            .write(
                to: URL(fileURLWithPath: acquired.slotPath).appendingPathComponent("STATUS.json"), atomically: true,
                encoding: .utf8)
        let drainCount = OSAllocatedUnfairLock(initialState: 0)
        pipeline.setShouldAutoDrainProvider {
            drainCount.withLock { $0 += 1 }
            return false
        }
        let t0 = Date()
        let waitRes = try await pipeline.awaitRuns(runIds: [queuedRec.runId], waitMode: "all", waitSeconds: 1)
        let elapsed = Date().timeIntervalSince(t0)
        #expect(waitRes.stillRunningIds == [queuedRec.runId])
        #expect(elapsed >= 0.4)
        // With 40ms poll backoff over 0.6s, shouldAutoDrainProvider is checked ~15 times, NEVER thousands of busy-spin iterations!
        #expect(drainCount.withLock { $0 } < 40)
    }

    @Test(
        "Pack 1 Round-3 closures: symlink/gitfile isolated worktree integrity guard, slot_git VerifyProfile.auto fail-closed on sanitize failure, and expectedLeaseId guard"
    )
    func testPack1Round3SecurityAndGateClosures() async throws {
        let root = try makeTempDir("gdd-p1-r3")
        var lockedDirsToRestore: [URL] = []
        defer {
            for d in lockedDirsToRestore {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
            }
            try? FileManager.default.removeItem(at: root)
        }
        let ledger = try LedgerStore(databaseURL: root.appendingPathComponent("ledger.sqlite3"))
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true))
        _ = try ws.initSlots(count: 2)

        // Create an external host git repo with dirty uncommitted file + ignored .env to prove zero cross-boundary damage.
        let extRepo = root.appendingPathComponent("external-host-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: extRepo, withIntermediateDirectories: true)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init"], currentDirectory: extRepo)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.email", "t@e.com"], currentDirectory: extRepo)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.name", "T"], currentDirectory: extRepo)
        try ".env\nignored_ro/\n".write(
            to: extRepo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "v1\n".write(to: extRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["add", ".gitignore", "README.md"], currentDirectory: extRepo)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["commit", "-m", "init"], currentDirectory: extRepo)
        let extBase =
            (try await SubprocessRunner.run(
                executable: "/usr/bin/git", arguments: ["rev-parse", "HEAD"], currentDirectory: extRepo)).stdoutString
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let extEnv = extRepo.appendingPathComponent(".env")
        let extDirty = extRepo.appendingPathComponent("README.md")
        try "SECRET=keep-me\n".write(to: extEnv, atomically: true, encoding: .utf8)
        try "uncommitted-user-work\n".write(to: extDirty, atomically: true, encoding: .utf8)

        // 1. [Carbon R3 P1-2] Symlinked slot/workspace -> external host repo MUST be rejected everywhere without touching external repo:
        let fakeSlot = root.appendingPathComponent("fake-slot-symlink", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeSlot, withIntermediateDirectories: true)
        let symlinkWS = fakeSlot.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: symlinkWS.path, withDestinationPath: extRepo.path)
        #expect(WorkspaceEngine.isValidIsolatedGitWorktreeRoot(symlinkWS, expectedParent: fakeSlot) == false)
        #expect(await ws.sanitizeIsolatedGitWorktree(at: symlinkWS.path, expectedParent: fakeSlot.path) == false)
        #expect(await ExecutionPipeline.slotGitHasAnyChanges(slotPath: fakeSlot.path, baseCommit: extBase) == false)
        var harvestRejectedSymlink = false
        do {
            _ = try await ws.harvest(
                slotPath: fakeSlot.path, slotId: "slot-1", mode: "git", sourceRepo: extRepo.path, baseCommit: extBase,
                branch: "gemini/slot-1-sym", runId: "job-sym-1", expectedNonce: "n-sym")
        } catch SecurityError.symlinkRejected {
            harvestRejectedSymlink = true
        }
        #expect(harvestRejectedSymlink == true)
        #expect(FileManager.default.fileExists(atPath: extEnv.path))
        #expect((try String(contentsOf: extDirty, encoding: .utf8)) == "uncommitted-user-work\n")

        // 2. [Carbon R3 P1-2 + Neon R3 P2-1] Plain-text `gitdir:` file at workspace/.git MUST be rejected:
        let gitfileSlot = root.appendingPathComponent("fake-slot-gitfile", isDirectory: true)
        let gitfileWS = gitfileSlot.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: gitfileWS, withIntermediateDirectories: true)
        try "gitdir: \(extRepo.appendingPathComponent(".git").path)\n".write(
            to: gitfileWS.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        #expect(WorkspaceEngine.isValidIsolatedGitWorktreeRoot(gitfileWS, expectedParent: gitfileSlot) == false)
        #expect(await ws.sanitizeIsolatedGitWorktree(at: gitfileWS.path, expectedParent: gitfileSlot.path) == false)
        var harvestRejectedGitfile = false
        do {
            _ = try await ws.harvest(
                slotPath: gitfileSlot.path, slotId: "slot-1", mode: "git", sourceRepo: extRepo.path,
                baseCommit: extBase, branch: "gemini/slot-1-gf", runId: "job-gf-1", expectedNonce: "n-gf")
        } catch SecurityError.symlinkRejected {
            harvestRejectedGitfile = true
        }
        #expect(harvestRejectedGitfile == true)

        // 3. [Carbon R3 P1-1] slot_git + VerifyProfile.auto MUST fail closed (NOT fall back to html_check passed) when isolated worktree sanitization fails:
        let cleanSrc = root.appendingPathComponent("clean-src-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: cleanSrc, withIntermediateDirectories: true)
        _ = try await SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init"], currentDirectory: cleanSrc)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.email", "t@e.com"], currentDirectory: cleanSrc)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["config", "user.name", "T"], currentDirectory: cleanSrc)
        try "ignored_ro/\n".write(to: cleanSrc.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "base\n".write(to: cleanSrc.appendingPathComponent("main.txt"), atomically: true, encoding: .utf8)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["add", ".gitignore", "main.txt"], currentDirectory: cleanSrc)
        _ = try await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: ["commit", "-m", "init"], currentDirectory: cleanSrc)

        let driver = MockGeminiDriver()
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 10_000_000,
            deadlineOverrideSeconds: 2.0)
        let acquired = try await ws.acquireSlot(
            mode: "git", runId: "job-auto-failclosed", runNonce: "n-auto-fc", brief: "edit", sourceRepo: cleanSrc.path,
            preferredSlot: "slot-1")
        let wsURL = URL(fileURLWithPath: acquired.workDir, isDirectory: true)
        try "updated\n".write(to: wsURL.appendingPathComponent("main.txt"), atomically: true, encoding: .utf8)
        // Create a read-only ignored directory so `harvest` succeeds (clean git status), `snapshotStage` copies it, and `git clean -fdx` fails!
        let roDir = wsURL.appendingPathComponent("ignored_ro", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        try "locked\n".write(to: roDir.appendingPathComponent("trap.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        lockedDirsToRestore.append(roDir)
        let snapRoDir = root.appendingPathComponent(
            "runs/job-auto-failclosed/primary/workspace/ignored_ro", isDirectory: true)
        lockedDirsToRestore.append(snapRoDir)
        let finalSnapRoDir = root.appendingPathComponent(
            "runs/job-auto-failclosed/partial-final/workspace/ignored_ro", isDirectory: true)
        lockedDirsToRestore.append(finalSnapRoDir)

        let autoRun = RunRecord(
            runId: "job-auto-failclosed", conversationId: "c-auto-fc", mode: .task, strategy: .slotGit,
            status: .running, deliveryState: .running, slotId: acquired.slotId, leaseId: acquired.leaseId,
            branch: acquired.branch, baseCommit: acquired.baseCommit, folder: acquired.slotPath,
            sourceRepo: acquired.sourceRepo, workDir: acquired.workDir, runNonce: acquired.runNonce,
            requestedVerifyProfile: "auto")
        try ledger.upsertRun(autoRun)
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"n-auto-fc","status":"done","summary":"done"}"#.write(
            to: URL(fileURLWithPath: acquired.slotPath).appendingPathComponent("STATUS.json"), atomically: true,
            encoding: .utf8)
        let waitAuto = try await pipeline.awaitRuns(
            runIds: [autoRun.runId], waitMode: "all", waitSeconds: 15, verifyProfile: .auto)
        let finalAuto = try #require(waitAuto.runs.first)
        #expect(finalAuto.status == .failed)
        #expect(finalAuto.errorReason?.contains("failed to snapshot or sanitize isolated git worktree") == true)

        // 4. [Carbon R3 P2-1] renewSlotLease ignores mismatched expectedLeaseId:
        let s2 = try await ws.acquireSlot(
            mode: "pack", runId: "job-lease-cas", runNonce: "n-cas", brief: "hi", preferredSlot: "slot-2")
        let beforeExp = try #require(ws.slotStatus().first(where: { $0.slotId == "slot-2" })?.expiresAt)
        ws.renewSlotLease(slotId: "slot-2", expectedLeaseId: "lease-wrong", ttlSec: 9999)
        let afterWrongExp = try #require(ws.slotStatus().first(where: { $0.slotId == "slot-2" })?.expiresAt)
        #expect(afterWrongExp == beforeExp)
        ws.renewSlotLease(slotId: "slot-2", expectedLeaseId: s2.leaseId, ttlSec: 9999)
        let afterRightExp = try #require(ws.slotStatus().first(where: { $0.slotId == "slot-2" })?.expiresAt)
        #expect(afterRightExp > beforeExp + 1000)
    }
}
