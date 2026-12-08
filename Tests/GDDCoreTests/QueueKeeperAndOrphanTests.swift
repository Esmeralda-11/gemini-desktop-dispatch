import Darwin
import Foundation
import Testing
@testable import GDDCore

private actor KeeperMockDriver: GeminiDriving {
    var doctorCalls = 0
    var readCalls = 0
    var submitted: [SubmitRequest] = []
    var recallReasons: [String] = []
    var foregroundActive = false
    var authorizedFolders: [AuthorizedFolderEntry] = []
    private var seq = 0

    func setForegroundActive(_ active: Bool) { foregroundActive = active }
    func setAuthorized(_ folders: [AuthorizedFolderEntry]) { authorizedFolders = folders }
    func counts() -> (doctor: Int, read: Int, submit: Int, recalls: [String]) {
        (doctorCalls, readCalls, submitted.count, recallReasons)
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        doctorCalls += 1
        return DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true,
            authorizedFolders: includeFolders ? authorizedFolders : []
        )
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        submitted.append(req)
        seq += 1
        return SubmitResult(
            conversation: ConversationRef(id: "conv-keeper-\(seq)", isTemporary: false),
            appliedModel: req.model,
            appliedLevel: nil,
            appliedMode: req.mode,
            appliedFolder: req.folder
        )
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        readCalls += 1
        return .running(elapsed: 1)
    }

    func isUserActivelyUsingGeminiForeground() async -> Bool { foregroundActive }
    func recallWindowToMainDisplay(reason: String) async { recallReasons.append(reason) }
}

@Suite("QueueKeeper Zero-AX Background Harvest, Foreground Yield & 4-Step Orphan Healing")
struct QueueKeeperAndOrphanTests {
    private func makeTempRoot(_ prefix: String) throws -> URL {
        let url = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("Idle short-circuit performs zero AX calls and zero slot filesystem initialization")
    func idleZeroOverheadShortCircuit() async throws {
        let root = try makeTempRoot("gdd-keeper-idle")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = KeeperMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let pipeline = ExecutionPipeline(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            ledger: ledger,
            workspace: ws
        )

        // Seed only terminal runs -> activeRunningAndQueuedCounts() == (0, 0).
        try ledger.upsertRun(RunRecord(runId: "job-done-old", mode: .task, strategy: .slotPack, status: .done, harvested: true))
        let report = await pipeline.tickBackgroundKeeper()
        #expect(report.shortCircuited == true)
        let stats = await driver.counts()
        #expect(stats.doctor == 0 && stats.read == 0 && stats.submit == 0)
        // Must not even initialize slots directory when short-circuited!
        #expect(!FileManager.default.fileExists(atPath: slotsRoot.path))
    }

    @Test("Zero-AX File Bus harvest sets backgroundCompleted=true, yields to foreground user, promotes FIFO queue when clear, and clears flag on continue()")
    func backgroundHarvestForegroundYieldQueueDrainAndContinueClear() async throws {
        let root = try makeTempRoot("gdd-keeper-flow")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        try ProfileStore.save(.power, stateDir: stateDir)

        let driver = KeeperMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let singleSlot = try exec.pipeline.workspace.initSlots(count: 1)
        let authOne = singleSlot.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorized(authOne)

        // Launch 2 slot tasks into a 1-slot pool -> job1 running in slot-1, job2 queued in SQLite FIFO!
        let dispatched = await exec.execute(name: "dispatch", arguments: .object([
            "tasks": .array([.string("Task 1"), .string("Task 2")]),
            "intent": .string("build"),
            "slot_mode": .string("pack"),
            "detach": .bool(true),
        ]))
        let results = try #require(dispatched.payload["results"]?.arrayValue)
        let job1 = try #require(results[0]["job_id"]?.stringValue)
        let job2 = try #require(results[1]["job_id"]?.stringValue)
        let rec1 = try #require(exec.pipeline.ledger.getRun(job1))
        #expect(rec1.status == .running)
        #expect(exec.pipeline.ledger.getRun(job2)?.status == .queued)

        // Simulate agent finishing job1 while Antigravity is closed (`Cmd+Q`) and user is actively typing in Gemini.app foreground!
        let slot1Folder = try #require(rec1.folder)
        try "# Offline Report 1\nCompleted cleanly.\n".write(
            to: URL(fileURLWithPath: slot1Folder).appendingPathComponent("outputs/REPORT.md"),
            atomically: true,
            encoding: .utf8
        )
        let beacon1 = #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(rec1.runNonce)","status":"done","summary":"Finished Task 1","outputs":["outputs/REPORT.md"]}"#
        try beacon1.write(to: URL(fileURLWithPath: slot1Folder).appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8)

        await driver.setForegroundActive(true)
        let tick1 = await exec.pipeline.tickBackgroundKeeper()
        #expect(tick1.shortCircuited == false)
        #expect(tick1.harvestedIds == [job1])
        // Foreground yield: job1 was harvested zero-AX and slot-1 released, while job2 waited politely!
        #expect(tick1.dequeuedIds.isEmpty)
        #expect(await driver.counts().read == 0)
        let harvested1 = try #require(exec.pipeline.ledger.getRun(job1))
        #expect(harvested1.status == .done)
        #expect(harvested1.harvested == true)
        #expect(harvested1.backgroundCompleted == true)
        #expect(harvested1.notifiedStop == false)
        #expect(exec.pipeline.workspace.idleSlotCount(authorizedFolders: authOne) == 1)
        #expect(exec.pipeline.ledger.getRun(job2)?.status == .queued)

        // User leaves Gemini.app foreground -> next tick promotes FIFO head job2 into slot-1!
        await driver.setForegroundActive(false)
        let tick2 = await exec.pipeline.tickBackgroundKeeper()
        #expect(tick2.dequeuedIds == [job2])
        let running2 = try #require(exec.pipeline.ledger.getRun(job2))
        #expect(running2.status == .running)
        #expect(running2.slotId == "slot-1")

        // If job2 hits `needs_approval` in STATUS.json while a 3rd job is queued, keeper recalls window & hard-stops queue!
        let spec3 = String(decoding: try JSONEncoder().encode(QueuedTaskSpec(prompt: "Task 3", slotMode: "pack", strategy: .slotPack)), as: UTF8.self)
        try exec.pipeline.ledger.upsertRun(RunRecord(runId: "job-queued-3", mode: .task, strategy: .slotPack, status: .queued, queuedSpecJSON: spec3))
        let apprBeacon = #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(running2.runNonce)","status":"needs_approval","summary":"Approve network?","blocking_issues":["允许","拒绝"]}"#
        try apprBeacon.write(to: URL(fileURLWithPath: try #require(running2.folder)).appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8)

        let tick3 = await exec.pipeline.tickBackgroundKeeper()
        #expect(tick3.approvalIds == [job2])
        #expect(tick3.dequeuedIds.isEmpty)
        #expect(exec.pipeline.ledger.getRun(job2)?.status == .needsApproval)
        #expect(await driver.counts().recalls.contains("needs_approval"))

        // When host agent reconnects and calls `continue(job_id: job1)`, `backgroundCompleted` is cleared to false!
        let contOut = await exec.execute(name: "continue", arguments: .object([
            "action": .string("wait"),
            "job_id": .string(job1),
        ]))
        #expect(contOut.isError == false)
        #expect(contOut.payload["markdown"]?.stringValue?.contains("Offline Report 1") == true)
        #expect(exec.pipeline.ledger.getRun(job1)?.backgroundCompleted == false)
    }

    @Test("4-step conservative orphan healing + finalizing atomic lock & >180s crash recovery")
    func fourStepOrphanHealingAndFinalizingAtomicity() async throws {
        let root = try makeTempRoot("gdd-keeper-orphans")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = KeeperMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 5)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let pipeline = ExecutionPipeline(
            driver: driver,
            uiLock: UILock(lockFilePath: root.appendingPathComponent("ui.lock").path),
            ledger: ledger,
            workspace: ws
        )

        let baseNow = Date().timeIntervalSince1970

        // Acquire all 5 slots first while leases are fresh so `acquireSlot` setup never prematurely sweeps backdated leases!
        let acq1 = try await ws.acquireSlot(mode: "pack", runId: "job-rescue-1", runNonce: "nonce-rescue-1", brief: "Rescue me", preferredSlot: "slot-1")
        let acq2New = try await ws.acquireSlot(mode: "pack", runId: "job-live-2", runNonce: "nonce-live-2", brief: "Current owner", preferredSlot: "slot-2")
        let acq3 = try await ws.acquireSlot(mode: "pack", runId: "job-expired-inactive", runNonce: "nonce-exp-3", brief: "Stale task", preferredSlot: "slot-3")
        let acq4 = try await ws.acquireSlot(mode: "pack", runId: "job-expired-active", runNonce: "nonce-act-4", brief: "Long active writer", preferredSlot: "slot-4")
        let acq5 = try await ws.acquireSlot(mode: "pack", runId: "job-finalizing-lock", runNonce: "nonce-fin-5", brief: "Finalizing", preferredSlot: "slot-5")

        // Slot-1: Step 1 (Rescue valid beacon FIRST even if lease expired long ago!).
        try ledger.withSlotTransaction { map in map["slot-1"]?.expiresAt = baseNow - 3600 }
        try "Saved deliverable\n".write(to: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("outputs/RESULT.md"), atomically: true, encoding: .utf8)
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-rescue-1","status":"done","summary":"Rescued!"}"#.write(
            to: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8
        )
        try ledger.upsertRun(RunRecord(
            runId: "job-rescue-1", mode: .task, strategy: .slotPack, status: .running,
            slotId: "slot-1", leaseId: acq1.leaseId, folder: acq1.slotPath, runNonce: "nonce-rescue-1",
            createdAt: baseNow - 4000, updatedAt: baseNow - 4000
        ))

        // Slot-2: Step 2 (Slot reassigned to `job-live-2` -> reap old `job-orphan-reassigned` WITHOUT touching `slot-2`'s new lease!).
        try ledger.upsertRun(RunRecord(
            runId: "job-orphan-reassigned", mode: .task, strategy: .slotPack, status: .running,
            slotId: "slot-2", leaseId: "lease-old-dead", folder: acq2New.slotPath, runNonce: "nonce-old-dead",
            createdAt: baseNow - 5000, updatedAt: baseNow - 5000
        ))
        try ledger.upsertRun(RunRecord(
            runId: "job-live-2", mode: .task, strategy: .slotPack, status: .running,
            slotId: "slot-2", leaseId: acq2New.leaseId, folder: acq2New.slotPath, runNonce: "nonce-live-2",
            createdAt: baseNow - 10, updatedAt: baseNow - 10
        ))

        // Slot-3: Step 3a (Lease expired >10m AND inactive >10m -> reap & release slot-3, saving partial output!).
        let staleOutFile = URL(fileURLWithPath: acq3.slotPath).appendingPathComponent("outputs/half.md")
        try "Half written 30m ago\n".write(to: staleOutFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: baseNow - 1800)], ofItemAtPath: staleOutFile.path)
        try ledger.withSlotTransaction { map in map["slot-3"]?.expiresAt = baseNow - 650 }
        try ledger.upsertRun(RunRecord(
            runId: "job-expired-inactive", mode: .task, strategy: .slotPack, status: .running,
            slotId: "slot-3", leaseId: acq3.leaseId, folder: acq3.slotPath, runNonce: "nonce-exp-3",
            createdAt: baseNow - 2500, updatedAt: baseNow - 1800
        ))

        // Slot-4: Step 3b (Lease expired >10m BUT actively writing file 2m ago -> MUST NOT reap!).
        let activeFile = URL(fileURLWithPath: acq4.slotPath).appendingPathComponent("outputs/checkpoint.md")
        try "Fresh milestone 2m ago\n".write(to: activeFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: baseNow - 120)], ofItemAtPath: activeFile.path)
        try ledger.withSlotTransaction { map in map["slot-4"]?.expiresAt = baseNow - 650 }
        try ledger.upsertRun(RunRecord(
            runId: "job-expired-active", mode: .task, strategy: .slotPack, status: .running,
            slotId: "slot-4", leaseId: acq4.leaseId, folder: acq4.slotPath, runNonce: "nonce-act-4",
            createdAt: baseNow - 2500, updatedAt: baseNow - 1200
        ))

        // Step 4: Pure Ask run stuck >1800s -> reaped!
        try ledger.upsertRun(RunRecord(
            runId: "job-stale-ask", conversationId: "c-ask", mode: .ask, strategy: .ephemeralAsk, status: .running,
            createdAt: baseNow - 2000, updatedAt: baseNow - 2000, lastProgressAt: baseNow - 2000
        ))

        // Slot-5: Active `stage == "finalizing"` (<180s) -> atomic guard MUST skip double-harvest AND skip orphan cancellation!
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-fin-5","status":"done","summary":"Finalizing test"}"#.write(
            to: URL(fileURLWithPath: acq5.slotPath).appendingPathComponent("STATUS.json"), atomically: true, encoding: .utf8
        )
        try ledger.upsertRun(RunRecord(
            runId: "job-finalizing-lock", mode: .task, strategy: .slotPack, status: .running, stage: "finalizing",
            slotId: "slot-5", leaseId: acq5.leaseId, folder: acq5.slotPath, runNonce: "nonce-fin-5",
            createdAt: baseNow - 50, updatedAt: baseNow - 20
        ))

        let report1 = await pipeline.tickBackgroundKeeper(now: baseNow)

        // Check Step 1: rescued!
        #expect(report1.harvestedIds.contains("job-rescue-1"))
        #expect(ledger.getRun("job-rescue-1")?.status == .done)
        #expect(ledger.getRun("job-rescue-1")?.backgroundCompleted == true)

        // Check Step 2: reassigned orphan cancelled, live slot-2 lease untouched!
        #expect(report1.reapedOrphanIds.contains("job-orphan-reassigned"))
        #expect(ledger.getRun("job-orphan-reassigned")?.status == .cancelled)
        #expect(ledger.getRun("job-orphan-reassigned")?.errorReason == "Reaped orphaned slot run (slot reassigned).")
        #expect(ledger.getRun("job-live-2")?.status == .running)
        let slot2After = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-2" })
        #expect(slot2After.status == "leased" && slot2After.runId == "job-live-2" && slot2After.leaseId == acq2New.leaseId)

        // Check Step 3a: expired & inactive cancelled, partial snapshot saved, slot-3 released to idle!
        #expect(report1.reapedOrphanIds.contains("job-expired-inactive"))
        let expRec = try #require(ledger.getRun("job-expired-inactive"))
        #expect(expRec.status == .cancelled)
        #expect(expRec.errorReason == "Reaped orphaned slot run (lease expired & inactive).")
        #expect(expRec.partialSnapshotPath != nil)
        #expect(ledger.loadAllSlots().first { $0.slotId == "slot-3" }?.status == "idle")

        // Check Step 3b: expired lease with recent disk write protected!
        #expect(!report1.reapedOrphanIds.contains("job-expired-active"))
        #expect(ledger.getRun("job-expired-active")?.status == .running)
        #expect(ledger.loadAllSlots().first { $0.slotId == "slot-4" }?.status == "leased")

        // Check Step 4: stale Ask reaped!
        #expect(report1.reapedOrphanIds.contains("job-stale-ask"))
        #expect(ledger.getRun("job-stale-ask")?.status == .cancelled)

        // Check active finalizing (<180s): untouched while another worker holds transition!
        #expect(!report1.unstuckFinalizingIds.contains("job-finalizing-lock"))
        #expect(!report1.harvestedIds.contains("job-finalizing-lock"))
        #expect(ledger.getRun("job-finalizing-lock")?.status == .running)
        #expect(ledger.getRun("job-finalizing-lock")?.stage == "finalizing")

        // Advance clock >180s (`baseNow + 200`): stuck `finalizing` self-heals back to `"primary"` and harvests cleanly!
        let report2 = await pipeline.tickBackgroundKeeper(now: baseNow + 200)
        #expect(report2.unstuckFinalizingIds == ["job-finalizing-lock"])
        #expect(report2.harvestedIds == ["job-finalizing-lock"])
        #expect(ledger.getRun("job-finalizing-lock")?.status == .done)
        #expect(ledger.getRun("job-finalizing-lock")?.backgroundCompleted == true)
    }
}
