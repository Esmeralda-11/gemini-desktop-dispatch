import Darwin
import Foundation
import SQLite3
import Testing
import os

@testable import GDDCore

@Suite("v5.6.0 Fix Slot A Regressions: P0-1 Beacon Lock Guard, P1-1 Queue Lease, P1-2/3 Followup & P2-1 AutoDrain")
struct V560FixSlotARegressionTests {
    private func makeTempRoot(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDriver() -> SharedMockGeminiDriver {
        SharedMockGeminiDriver(conversationPrefix: "conv-v560")
    }

    private func makeSlotTrack(_ label: String, prompt: String = "Build slot artifact") -> CompiledTrack {
        CompiledTrack(
            roleLabel: label, prompt: prompt, strategy: .slotPack, mode: .task, model: "carbon",
            level: nil, attachDiff: false, downgradeBlocked: false)
    }

    @Test("[Carbon P0-1] Late beacon poll after followup nonce rotation or cancelRun never harvests or wipes new slot")
    func p01LateBeaconAfterFollowupRotationOrCancelNeverHarvestsOrReleasesNewSlot() async throws {
        let root = try makeTempRoot("gdd-v560-p01")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = makeDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000)

        let (launched1, _) = try await pipeline.launchPlan(
            tracks: [makeSlotTrack("Slot Turn 1")], detach: true, authorizedFolders: auth)
        let run1Snap = try #require(launched1.first)
        let slotPath = try #require(run1Snap.folder)
        let beaconURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        try "Turn 1 draft\n".write(
            to: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("outputs/REPORT.md"),
            atomically: true, encoding: .utf8)
        let oldDoneBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(run1Snap.runNonce)","status":"done","#
            + #""summary":"Turn 1 done","outputs":["outputs/REPORT.md"]}"#
        try oldDoneBeacon.write(to: beaconURL, atomically: true, encoding: .utf8)

        let rotated = try await pipeline.followup(
            runId: run1Snap.runId, conversationId: nil, prompt: "Continue turn 2",
            approveButton: nil, noWait: true)
        #expect(rotated.status == .running)
        #expect(rotated.runNonce != run1Snap.runNonce)

        try oldDoneBeacon.write(to: beaconURL, atomically: true, encoding: .utf8)
        await driver.setResponses(for: rotated.conversationId, states: [.running(elapsed: 1.0)])
        let afterStalePoll = try await pipeline.pollSingleRunOnce(run1Snap, verifyProfile: .none, checkAXNow: false)
        #expect(afterStalePoll.status == .running)
        #expect(afterStalePoll.runNonce == rotated.runNonce)
        let afterStaleFinalize = try await pipeline.finalizeSlotRun(
            run1Snap, beaconMarkdown: "stale", verifyProfile: .none, wallElapsed: 1.0)
        #expect(afterStaleFinalize.status == .running)
        #expect(afterStaleFinalize.runNonce == rotated.runNonce)
        let afterStaleFail = try await pipeline.failAndReleaseSlot(
            run1Snap, reason: "stale fail", snapshotTag: "final", note: nil, wallElapsed: 1.0, autoDrain: false)
        #expect(afterStaleFail.status == .running)
        #expect(ws.slotStatus().first?.status == "leased")
        #expect(ws.slotStatus().first?.leaseId == rotated.leaseId)

        ws.removeStaleBeacon(slotPath: slotPath)
        let noBeaconPoll = try await pipeline.pollSingleRunOnce(rotated, verifyProfile: .none, checkAXNow: false)
        #expect(noBeaconPoll.status == .running)
        #expect(ws.slotStatus().first?.status == "leased")

        let preCancelSnap = try #require(ledger.getRun(rotated.runId))
        let cancelled = try pipeline.cancelRun(preCancelSnap.runId)
        #expect(cancelled.status == .cancelled)
        #expect(ws.slotStatus().first?.status == "idle")

        let (launched2, _) = try await pipeline.launchPlan(
            tracks: [makeSlotTrack("Slot New Owner")], detach: true, authorizedFolders: auth)
        let run2 = try #require(launched2.first)
        #expect(run2.slotId == "slot-1")
        #expect(run2.leaseId != preCancelSnap.leaseId)
        let run2WipURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("outputs/run2-wip.md")
        try "Run 2 live progress\n".write(to: run2WipURL, atomically: true, encoding: .utf8)

        _ = try await ws.harvest(
            slotPath: slotPath, slotId: "slot-1", mode: "pack", sourceRepo: nil, baseCommit: nil, branch: nil,
            runId: preCancelSnap.runId, expectedNonce: preCancelSnap.runNonce, expectedLeaseId: preCancelSnap.leaseId)
        let slotAfterStaleHarvest = try #require(ws.slotStatus().first)
        #expect(slotAfterStaleHarvest.status == "leased")
        #expect(slotAfterStaleHarvest.leaseId == run2.leaseId)
        #expect(slotAfterStaleHarvest.runId == run2.runId)

        let lateFinalizedCancelled = try await pipeline.finalizeSlotRun(
            preCancelSnap, beaconMarkdown: "late done", verifyProfile: .none, wallElapsed: 2.0)
        #expect(lateFinalizedCancelled.status == .cancelled)
        let lateFailedCancelled = try await pipeline.failAndReleaseSlot(
            preCancelSnap, reason: "late fail", snapshotTag: "final", note: nil, wallElapsed: 2.0, autoDrain: false)
        #expect(lateFailedCancelled.status == .cancelled)
        #expect(ledger.getRun(preCancelSnap.runId)?.status == .cancelled)
        #expect(ws.slotStatus().first?.status == "leased")
        #expect(ws.slotStatus().first?.leaseId == run2.leaseId)
        #expect(FileManager.default.fileExists(atPath: run2WipURL.path))
    }

    @Test("[Neon P1-1 + Carbon P2-2] drainQueueCore releases leased slot on post-acquire DB error & transient retry")
    func p11DrainQueueReleasesSlotOnLedgerWriteErrorAndTransientDriverError() async throws {
        let root = try makeTempRoot("gdd-v560-p11")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = makeDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000)

        let spec1JSON = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(prompt: "Queued task 1", slotMode: "pack", strategy: .slotPack))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-drain-db-err", mode: .task, strategy: .slotPack,
                status: .queued, queuedSpecJSON: spec1JSON))

        var rawDB: OpaquePointer?
        #expect(sqlite3_open(ledger.databaseURL.path, &rawDB) == SQLITE_OK)
        defer { if let rawDB { sqlite3_close(rawDB) } }
        let triggerSQL = """
            CREATE TRIGGER abort_post_acquire_lease_bind
            BEFORE UPDATE ON runs
            WHEN NEW.payload_json LIKE '%"leaseId":"lease-%'
            BEGIN
                SELECT RAISE(ABORT, 'simulated_post_acquire_db_write_failure');
            END
            """
        if let rawDB {
            #expect(sqlite3_exec(rawDB, triggerSQL, nil, nil, nil) == SQLITE_OK)
        }

        let drainedOnDBErr = await pipeline.drainQueueCore(authorizedFolders: auth)
        #expect(drainedOnDBErr.isEmpty)
        let slotAfterDBErr = try #require(ws.slotStatus().first)
        #expect(slotAfterDBErr.status == "idle")
        #expect(slotAfterDBErr.leaseId == nil)
        #expect(ws.idleSlotCount(authorizedFolders: auth) == 1)
        let failedRec = try #require(ledger.getRun("job-drain-db-err"))
        #expect(failedRec.status == .failed)
        #expect(failedRec.slotId == nil)
        #expect(failedRec.leaseId == nil)

        if let rawDB {
            #expect(sqlite3_exec(rawDB, "DROP TRIGGER abort_post_acquire_lease_bind", nil, nil, nil) == SQLITE_OK)
        }

        let snapDir = root.appendingPathComponent("partial-snap", isDirectory: true)
        try FileManager.default.createDirectory(
            at: snapDir.appendingPathComponent("outputs", isDirectory: true), withIntermediateDirectories: true)
        try "checkpoint\n".write(
            to: snapDir.appendingPathComponent("outputs/wip.md"), atomically: true, encoding: .utf8)
        let spec2JSON = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(
                prompt: "Resume queued task", slotMode: "pack", strategy: .slotPack,
                restoreSnapshotPath: snapDir.path))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-drain-transient", mode: .task, strategy: .slotPack, status: .queued,
                branch: "gemini/preserved-branch", baseCommit: "abc1234deadbeef",
                queuedSpecJSON: spec2JSON))
        await driver.setSubmitErrorOnce(DriverError.transientWindowLost("Gemini window momentarily unavailable"))

        let drainedTransient = await pipeline.drainQueueCore(authorizedFolders: auth)
        #expect(drainedTransient.isEmpty)
        #expect(ws.slotStatus().first?.status == "idle")
        let keptQueued = try #require(ledger.getRun("job-drain-transient"))
        #expect(keptQueued.status == .queued)
        #expect(keptQueued.slotId == nil)
        #expect(keptQueued.leaseId == nil)
        #expect(keptQueued.branch == "gemini/preserved-branch")
        #expect(keptQueued.baseCommit == "abc1234deadbeef")

        let drainedRecovered = await pipeline.drainQueueCore(authorizedFolders: auth)
        #expect(drainedRecovered.map(\.runId) == ["job-drain-transient"])
        #expect(ledger.getRun("job-drain-transient")?.status == .running)
    }

    @Test("[Knife 4 + P1-2] Followup blocks cross-species morphing and clears aspectRatio/batchOutputDir on plain ask")
    func p12FollowupCrossSpeciesRejectionAndPlainAskCleanup() async throws {
        let root = try makeTempRoot("gdd-v560-p12")
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        // Case A: askImage -> followup with connected_app is rejected with validation_error.
        let batchA = root.appendingPathComponent("batch-a", isDirectory: true)
        await driver.setResponses(
            for: "conv-v560-1", states: [.done(markdown: "", steps: [], imageCardCount: 1)])
        let r1 = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "command": .string("image"),
                "prompt": .string("Draw geometric poster"),
                "aspect_ratio": .string("16:9"),
                "output_dir": .string(batchA.path),
            ]))
        #expect(r1.isError == false)
        let jobA = try #require(r1.payload["job_id"]?.stringValue)
        let convA = try #require(exec.pipeline.ledger.getRun(jobA)?.conversationId)

        let badSwitchToApp = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobA),
                "prompt": .string("Apply brand palette"),
                "connected_app": .string("@Google Pomelli"),
            ]))
        #expect(badSwitchToApp.isError == true)
        #expect(badSwitchToApp.payload["error_code"]?.stringValue == "validation_error")
        #expect(
            badSwitchToApp.payload["error"]?.stringValue
                == "Cannot switch an image-generation conversation to connected_app; start a new Ask run instead.")

        // Plain Ask reply with external .md output_file clears aspectRatio & batchOutputDir and transitions to .ask.
        let externalNotes = root.appendingPathComponent("outside-notes/copy.md")
        await driver.setResponses(
            for: convA, states: [.done(markdown: "Packaging copy notes", steps: [], imageCardCount: 0)])
        let plainAskOut = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobA),
                "prompt": .string("Write packaging copy"),
                "output_file": .string(externalNotes.path),
            ]))
        #expect(plainAskOut.isError == false)
        #expect(plainAskOut.payload["strategy"]?.stringValue == "ask")
        #expect(plainAskOut.payload["aspect_ratio"] == nil)
        let persistedA = try #require(exec.pipeline.ledger.getRun(jobA))
        #expect(persistedA.strategy == .ask)
        #expect(persistedA.aspectRatio == nil)
        #expect(persistedA.batchOutputDir == nil)
        #expect(try String(contentsOf: externalNotes, encoding: .utf8) == "Packaging copy notes")

        // Case B: connected_app conversation -> followup with aspect_ratio is rejected with validation_error;
        // whitespace-only aspectRatio + connected_app normalizes to nil and succeeds in same species!
        await driver.setResponses(
            for: "conv-v560-3", states: [.done(markdown: "Notebook summary", steps: [], imageCardCount: 0)])
        let appRun = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Summarize notebook"),
                "connected_app": .string("Gemini Notebook"),
            ]))
        #expect(appRun.isError == false)
        let jobB = try #require(appRun.payload["job_id"]?.stringValue)
        let convB = try #require(exec.pipeline.ledger.getRun(jobB)?.conversationId)

        let badSwitchToImage = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(jobB),
                "prompt": .string("Draw poster"),
                "aspect_ratio": .string("16:9"),
            ]))
        #expect(badSwitchToImage.isError == true)
        #expect(badSwitchToImage.payload["error_code"]?.stringValue == "validation_error")

        await driver.setResponses(
            for: convB, states: [.done(markdown: "Verified notes", steps: [], imageCardCount: 0)])
        let sameSpeciesSwitch = try await exec.pipeline.followup(
            runId: jobB, conversationId: nil, prompt: "Verify citations", approveButton: nil,
            aspectRatio: "   \t  ", connectedApp: "@Verify AI")
        #expect(sameSpeciesSwitch.strategy == .ask)
        #expect(sameSpeciesSwitch.connectedApp == "Verify AI")
        #expect(sameSpeciesSwitch.aspectRatio == nil)
    }

    @Test("[Carbon P1-3 + Neon P1-3 + P2-1] connected_app binary files guard, slot image guard & non-slot autoDrain")
    func p13ConnectedAppBinaryFilesSlotImageGuardAndNonSlotAutoDrain() async throws {
        let root = try makeTempRoot("gdd-v560-p13")
        defer { try? FileManager.default.removeItem(at: root) }
        let samplePng = root.appendingPathComponent("logo.png")
        try writeSharedTestPNG(at: samplePng, marker: 0x4A)

        let driver = makeDriver()
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true))

        let topOut = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Create brand social post"),
                "connected_app": .string("@Google Pomelli"),
                "files": .array([.string(samplePng.path)]),
            ]))
        #expect(topOut.isError == true)
        #expect(topOut.payload["error_code"]?.stringValue == "validation_error")
        let topMsg = try #require(topOut.payload["error"]?.stringValue)
        #expect(topMsg.contains("input_files"))
        #expect(!topMsg.contains("not Task/slot runs"))

        let taskOut = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "tasks": .array([
                    .object([
                        "prompt": .string("Create variant 1"),
                        "connected_app": .string("Google Pomelli"),
                    ]),
                ]),
                "files": .array([.string(samplePng.path)]),
            ]))
        #expect(taskOut.isError == true)
        #expect(taskOut.payload["error_code"]?.stringValue == "validation_error")
        #expect(taskOut.payload["error"]?.stringValue?.contains("input_files") == true)

        let slots = try exec.pipeline.workspace.initSlots(count: 1)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let slotLaunch = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Build prototype"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        let slotJobId = try #require(slotLaunch.payload["job_id"]?.stringValue)
        let badSlotReply = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("reply"),
                "job_id": .string(slotJobId),
                "prompt": .string("Generate image"),
                "aspect_ratio": .string("16:9"),
                "no_wait": .bool(true),
            ]))
        #expect(badSlotReply.isError == true)
        #expect(badSlotReply.payload["error_code"]?.stringValue == "validation_error")

        // [Neon P2-1] handleNonSlotTurnDone empty-response failure respects `autoDrain: false`.
        let activeEmptyAsk = RunRecord(
            runId: "job-empty-ask", conversationId: "conv-empty-ask", mode: .ask, strategy: .ask, status: .running)
        try exec.pipeline.ledger.upsertRun(activeEmptyAsk)
        let queuedAskSpec = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(
                prompt: "Should stay queued when autoDrain=false",
                slotMode: "none", mode: .ask, strategy: .ask))
        try exec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-queued-ask", mode: .ask, strategy: .ask, status: .queued, queuedSpecJSON: queuedAskSpec))
        await driver.setResponses(for: "conv-empty-ask", states: [.done(markdown: "   ", steps: [], imageCardCount: 0)])

        let failedEmpty = try await exec.pipeline.pollSingleRunOnce(
            activeEmptyAsk, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(failedEmpty.status == .failed)
        #expect(exec.pipeline.ledger.getRun("job-queued-ask")?.status == .queued)
    }
}
