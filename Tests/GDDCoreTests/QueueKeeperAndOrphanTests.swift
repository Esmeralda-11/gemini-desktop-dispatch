import Darwin
import Foundation
import Testing
import os

@testable import GDDCore

private actor KeeperMockDriver: GeminiDriving {
    var doctorCalls = 0
    var readCalls = 0
    var submitted: [SubmitRequest] = []
    var recallReasons: [String] = []
    var foregroundActive = false
    var authorizedFolders: [AuthorizedFolderEntry] = []
    var probeByConv: [String: ConversationGenerationProbe] = [:]
    var orphanModalDismissCalls = 0
    var parkCalls = 0
    private var seq = 0

    func setForegroundActive(_ active: Bool) { foregroundActive = active }
    func setAuthorized(_ folders: [AuthorizedFolderEntry]) { authorizedFolders = folders }
    func setProbe(_ probe: ConversationGenerationProbe?, for convId: String) {
        probeByConv[convId] = probe
    }
    func counts() -> (doctor: Int, read: Int, submit: Int, recalls: [String]) {
        (doctorCalls, readCalls, submitted.count, recallReasons)
    }
    func extraCounts() -> (orphanDismissals: Int, parks: Int) {
        (orphanModalDismissCalls, parkCalls)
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
            conversation: ConversationRef(id: "conv-keeper-\(seq)"),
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

    func probeConversationGeneration(_ conversationId: String) async -> ConversationGenerationProbe {
        probeByConv[conversationId] ?? .notGenerating
    }

    func dismissOrphanSidebarDeleteModals() async -> Int {
        orphanModalDismissCalls += 1
        return 1
    }

    func parkWindowOnStageIfEnabled() async {
        parkCalls += 1
    }

    func isUserActivelyUsingGeminiForeground() async -> Bool { foregroundActive }
    func recallWindowToMainDisplay(reason: String) async { recallReasons.append(reason) }
}

@Suite("Single-Engine Background Keeper Zero-AX Harvest, Foreground Yield & 4-Step Orphan Healing")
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
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws
        )

        // Seed only terminal runs -> activeRunningAndQueuedCounts() == (0, 0).
        try ledger.upsertRun(
            RunRecord(
                runId: "job-done-old", mode: .task, strategy: .slotPack, status: .done,
                deliveryState: .delivered))
        let report = await pipeline.tickBackgroundKeeper()
        #expect(report.shortCircuited == true)
        let stats = await driver.counts()
        #expect(stats.doctor == 0 && stats.read == 0 && stats.submit == 0)
        // Must not even initialize slots directory when short-circuited!
        #expect(!FileManager.default.fileExists(atPath: slotsRoot.path))
    }

    @Test(
        "Zero-AX File Bus harvest transitions deliveryState to .pendingDelivery, yields to foreground user, promotes FIFO queue when clear, and marks .delivered on continue()"
    )
    func backgroundHarvestForegroundYieldQueueDrainAndContinueDelivery() async throws {
        let root = try makeTempRoot("gdd-keeper-flow")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        let driver = KeeperMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let singleSlot = try exec.pipeline.workspace.initSlots(count: 1)
        let authOne = singleSlot.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorized(authOne)

        // Launch 2 slot tasks into a 1-slot pool -> job1 running in slot-1, job2 queued in SQLite FIFO!
        let dispatched = await exec.execute(
            name: "dispatch",
            arguments: .object([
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
        #expect(rec1.deliveryState == .running)
        #expect(exec.pipeline.ledger.getRun(job2)?.status == .queued)

        // Simulate agent finishing job1 while Antigravity is closed (`Cmd+Q`) and user is actively typing in Gemini.app foreground!
        let slot1Folder = try #require(rec1.folder)
        try "# Offline Report 1\nCompleted cleanly.\n".write(
            to: URL(fileURLWithPath: slot1Folder).appendingPathComponent("outputs/REPORT.md"),
            atomically: true,
            encoding: .utf8
        )
        let beacon1 =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(rec1.runNonce)","status":"done","summary":"Finished Task 1","outputs":["outputs/REPORT.md"]}"#
        try beacon1.write(
            to: URL(fileURLWithPath: slot1Folder).appendingPathComponent("STATUS.json"), atomically: true,
            encoding: .utf8)

        await driver.setForegroundActive(true)
        let tick1 = await exec.pipeline.tickBackgroundKeeper()
        #expect(tick1.shortCircuited == false)
        #expect(tick1.harvestedIds == [job1])
        // Foreground yield: job1 was harvested zero-AX and slot-1 released, while job2 waited politely!
        #expect(tick1.dequeuedIds.isEmpty)
        #expect(await driver.counts().read == 0)
        let harvested1 = try #require(exec.pipeline.ledger.getRun(job1))
        #expect(harvested1.status == .done)
        #expect(harvested1.deliveryState == .pendingDelivery)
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
        let spec3 = String(
            decoding: try JSONEncoder().encode(
                QueuedTaskSpec(prompt: "Task 3", slotMode: "pack", strategy: .slotPack)), as: UTF8.self)
        try exec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-queued-3", mode: .task, strategy: .slotPack, status: .queued,
                queuedSpecJSON: spec3))
        let apprBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(running2.runNonce)","status":"needs_approval","summary":"Approve network?","blocking_issues":["允许","拒绝"]}"#
        try apprBeacon.write(
            to: URL(fileURLWithPath: try #require(running2.folder)).appendingPathComponent("STATUS.json"),
            atomically: true, encoding: .utf8)

        let tick3 = await exec.pipeline.tickBackgroundKeeper()
        #expect(tick3.approvalIds == [job2])
        #expect(tick3.dequeuedIds.isEmpty)
        #expect(exec.pipeline.ledger.getRun(job2)?.status == .needsApproval)
        #expect(await driver.counts().recalls.isEmpty)

        // When host agent reconnects and calls `continue(job_id: job1)`, `deliveryState` transitions to `.delivered`!
        let contOut = await exec.execute(
            name: "continue",
            arguments: .object([
                "action": .string("wait"),
                "job_id": .string(job1),
            ]))
        #expect(contOut.isError == false)
        #expect(contOut.payload["markdown"]?.stringValue?.contains("Offline Report 1") == true)
        #expect(exec.pipeline.ledger.getRun(job1)?.deliveryState == .delivered)
    }

    @Test("4-step conservative orphan healing + in-memory UIActor harvest claim mutual exclusion")
    func fourStepOrphanHealingAndUIActorHarvestExclusivity() async throws {
        let root = try makeTempRoot("gdd-keeper-orphans")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = KeeperMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 5)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let uiActor = UIActor()
        let pipeline = ExecutionPipeline(
            driver: driver,
            uiActor: uiActor,
            ledger: ledger,
            workspace: ws
        )

        let baseNow = Date().timeIntervalSince1970

        let acq1 = try await ws.acquireSlot(
            mode: "pack", runId: "job-rescue-1", runNonce: "nonce-rescue-1", brief: "Rescue me",
            preferredSlot: "slot-1")
        let acq2New = try await ws.acquireSlot(
            mode: "pack", runId: "job-live-2", runNonce: "nonce-live-2", brief: "Current owner",
            preferredSlot: "slot-2")
        let acq3 = try await ws.acquireSlot(
            mode: "pack", runId: "job-expired-inactive", runNonce: "nonce-exp-3", brief: "Stale task",
            preferredSlot: "slot-3")
        let acq4 = try await ws.acquireSlot(
            mode: "pack", runId: "job-expired-active", runNonce: "nonce-act-4",
            brief: "Long active writer", preferredSlot: "slot-4")
        let acq5 = try await ws.acquireSlot(
            mode: "pack", runId: "job-inflight-harvest", runNonce: "nonce-fin-5",
            brief: "In-flight harvest", preferredSlot: "slot-5")

        // Slot-1: Step 1 (Rescue valid beacon FIRST even if lease expired long ago!).
        try ledger.withSlotTransaction { map in map["slot-1"]?.expiresAt = baseNow - 3600 }
        try "Saved deliverable\n".write(
            to: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("outputs/RESULT.md"),
            atomically: true, encoding: .utf8)
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-rescue-1","status":"done","summary":"Rescued!"}"#
            .write(
                to: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("STATUS.json"),
                atomically: true, encoding: .utf8
            )
        try ledger.upsertRun(
            RunRecord(
                runId: "job-rescue-1", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-1", leaseId: acq1.leaseId, folder: acq1.slotPath, runNonce: "nonce-rescue-1",
                createdAt: baseNow - 4000, updatedAt: baseNow - 4000
            ))

        // Slot-2: Step 2 (Slot reassigned to `job-live-2` -> reap old `job-orphan-reassigned` WITHOUT touching `slot-2`'s new lease!).
        try ledger.upsertRun(
            RunRecord(
                runId: "job-orphan-reassigned", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-2", leaseId: "lease-old-dead", folder: acq2New.slotPath,
                runNonce: "nonce-old-dead",
                createdAt: baseNow - 5000, updatedAt: baseNow - 5000
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-live-2", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-2", leaseId: acq2New.leaseId, folder: acq2New.slotPath,
                runNonce: "nonce-live-2",
                createdAt: baseNow - 10, updatedAt: baseNow - 10
            ))

        // Slot-3: Step 3a (Lease expired >10m AND inactive >10m -> reap & release slot-3, saving partial output!).
        let staleOutFile = URL(fileURLWithPath: acq3.slotPath).appendingPathComponent("outputs/half.md")
        try "Half written 30m ago\n".write(to: staleOutFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseNow - 1800)],
            ofItemAtPath: staleOutFile.path)
        try ledger.withSlotTransaction { map in map["slot-3"]?.expiresAt = baseNow - 650 }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-expired-inactive", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-3", leaseId: acq3.leaseId, folder: acq3.slotPath, runNonce: "nonce-exp-3",
                createdAt: baseNow - 2500, updatedAt: baseNow - 1800
            ))

        // Slot-4: Step 3b (Lease expired >10m BUT actively writing file 2m ago -> MUST NOT reap!).
        let activeFile = URL(fileURLWithPath: acq4.slotPath).appendingPathComponent(
            "outputs/checkpoint.md")
        try "Fresh milestone 2m ago\n".write(to: activeFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseNow - 120)], ofItemAtPath: activeFile.path
        )
        try ledger.withSlotTransaction { map in map["slot-4"]?.expiresAt = baseNow - 650 }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-expired-active", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-4", leaseId: acq4.leaseId, folder: acq4.slotPath, runNonce: "nonce-act-4",
                createdAt: baseNow - 2500, updatedAt: baseNow - 1200
            ))

        // Step 4: Pure Ask reaper uses 1h (3600s) default — 2000s detached Ask stays protected, >3600s Ask is reaped!
        try ledger.upsertRun(
            RunRecord(
                runId: "job-long-ask-2000s", conversationId: "c-ask-live", mode: .ask, strategy: .ask,
                status: .running,
                createdAt: baseNow - 2000, updatedAt: baseNow - 2000, lastProgressAt: baseNow - 2000
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-stale-ask", conversationId: "c-ask", mode: .ask, strategy: .ask,
                status: .running,
                createdAt: baseNow - 3700, updatedAt: baseNow - 3700, lastProgressAt: baseNow - 3700
            ))

        // Slot-5: Active `uiActor` in-flight harvest claim -> background keeper MUST skip double-harvest & skip orphan cancellation!
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-fin-5","status":"done","summary":"In-flight test"}"#
            .write(
                to: URL(fileURLWithPath: acq5.slotPath).appendingPathComponent("STATUS.json"),
                atomically: true, encoding: .utf8
            )
        try ledger.upsertRun(
            RunRecord(
                runId: "job-inflight-harvest", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-5", leaseId: acq5.leaseId, folder: acq5.slotPath, runNonce: "nonce-fin-5",
                createdAt: baseNow - 50, updatedAt: baseNow - 20
            ))
        #expect(await uiActor.tryClaimHarvest("job-inflight-harvest") == true)

        let report1 = await pipeline.tickBackgroundKeeper(now: baseNow)

        // Check Step 1: rescued!
        #expect(report1.harvestedIds.contains("job-rescue-1"))
        #expect(ledger.getRun("job-rescue-1")?.status == .done)
        #expect(ledger.getRun("job-rescue-1")?.deliveryState == .pendingDelivery)

        // Check Step 2: reassigned orphan cancelled, live slot-2 lease untouched!
        #expect(report1.reapedOrphanIds.contains("job-orphan-reassigned"))
        #expect(ledger.getRun("job-orphan-reassigned")?.status == .cancelled)
        #expect(
            ledger.getRun("job-orphan-reassigned")?.errorReason
                == "Reaped orphaned slot run (slot reassigned).")
        #expect(ledger.getRun("job-live-2")?.status == .running)
        let slot2After = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-2" })
        #expect(
            slot2After.status == "leased" && slot2After.runId == "job-live-2"
                && slot2After.leaseId == acq2New.leaseId)

        // Check Step 3a: expired & inactive cancelled, partial snapshot saved, slot-3 released to idle!
        #expect(report1.reapedOrphanIds.contains("job-expired-inactive"))
        let expRec = try #require(ledger.getRun("job-expired-inactive"))
        #expect(expRec.status == .cancelled)
        #expect(expRec.errorReason == "Reaped orphaned slot run (lease expired & inactive).")
        #expect(expRec.partialSnapshotPath != nil)
        #expect(ledger.loadAllSlots().first { $0.slotId == "slot-3" }?.status == "idle")

        // Check Step 3b: expired lease with recent disk write protected AND lease renewed!
        #expect(!report1.reapedOrphanIds.contains("job-expired-active"))
        #expect(ledger.getRun("job-expired-active")?.status == .running)
        let slot4After = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-4" })
        #expect(slot4After.status == "leased")
        #expect((slot4After.expiresAt ?? 0) > baseNow + 1500)

        // Check Step 4: 2000s Ask protected (<3600s), 3700s stale Ask reaped!
        #expect(!report1.reapedOrphanIds.contains("job-long-ask-2000s"))
        #expect(ledger.getRun("job-long-ask-2000s")?.status == .running)
        #expect(report1.reapedOrphanIds.contains("job-stale-ask"))
        #expect(ledger.getRun("job-stale-ask")?.status == .cancelled)

        // While `uiActor` holds the harvest claim on `job-inflight-harvest`, keeper skipped it cleanly:
        #expect(!report1.harvestedIds.contains("job-inflight-harvest"))
        #expect(ledger.getRun("job-inflight-harvest")?.status == .running)

        // Once the in-flight harvest claim releases (e.g. cancelled waiter), next tick harvests `job-inflight-harvest` cleanly!
        await uiActor.releaseHarvest("job-inflight-harvest")
        let report2 = await pipeline.tickBackgroundKeeper(now: baseNow + 5)
        #expect(report2.harvestedIds == ["job-inflight-harvest"])
        #expect(ledger.getRun("job-inflight-harvest")?.status == .done)
        #expect(ledger.getRun("job-inflight-harvest")?.deliveryState == .pendingDelivery)
    }

    @Test(
        "Wave 2 regressions: offline grace lease renewal prevents queue hijack, depth<=10 & .git/index scan, slot_git orphan snapshot, reviewGate persistent blind review, and awaitRuns marks .delivered"
    )
    func wave2OfflineLeaseRenewalDeepGitScanSlotGitSnapshotReviewGateAndAwaitDelivered() async throws {
        let root = try makeTempRoot("gdd-keeper-wave2")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let repoRoot = root.appendingPathComponent("source-repo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repoRoot.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "let v = 1\n".write(
            to: repoRoot.appendingPathComponent("Sources/App.swift"), atomically: true, encoding: .utf8)

        for args in [
            ["init", "-q"], ["config", "user.email", "test@example.com"],
            ["config", "user.name", "Test"], ["add", "."], ["commit", "-q", "-m", "init"],
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.currentDirectoryURL = repoRoot
            p.environment = [
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
            ]
            p.arguments = args
            try p.run()
            p.waitUntilExit()
        }

        let baseNow = Date().timeIntervalSince1970
        let clock = OSAllocatedUnfairLock<Double>(initialState: baseNow)

        let driver = KeeperMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } }
        )
        let slots = try ws.initSlots(count: 2)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorized(auth)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 10_000_000,
            nowProvider: { clock.withLock { $0 } }
        )

        // 1. Deep directory (`depth = 5`), directory mtime, and `.git/index` activity detection (skipping `.build`).
        let probeSlot = root.appendingPathComponent("probe-slot", isDirectory: true)
        let deepDir = probeSlot.appendingPathComponent(
            "workspace/Sources/Deep/Mod/Sub", isDirectory: true)
        let buildDir = probeSlot.appendingPathComponent("workspace/.build", isDirectory: true)
        let gitLogsDir = probeSlot.appendingPathComponent("workspace/.git/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitLogsDir, withIntermediateDirectories: true)

        let deepFile = deepDir.appendingPathComponent("Feature.swift")
        let gitIndex = probeSlot.appendingPathComponent("workspace/.git/index")
        let buildCache = buildDir.appendingPathComponent("artifact.o")
        try "struct Feature {}\n".write(to: deepFile, atomically: true, encoding: .utf8)
        try "idx".write(to: gitIndex, atomically: true, encoding: .utf8)
        try "obj".write(to: buildCache, atomically: true, encoding: .utf8)

        let oldDate = Date(timeIntervalSince1970: baseNow - 1800)
        for url in [
            deepFile, gitIndex,
            probeSlot.appendingPathComponent("workspace/Sources/Deep/Mod/Sub"),
            probeSlot.appendingPathComponent("workspace/Sources/Deep/Mod"),
            probeSlot.appendingPathComponent("workspace/Sources/Deep"),
            probeSlot.appendingPathComponent("workspace/Sources"),
        ] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: url.path)
        }
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(
                slotPath: probeSlot.path, withinSeconds: 600, now: baseNow) == false)

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseNow - 30)], ofItemAtPath: deepFile.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: deepDir.path)
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(
                slotPath: probeSlot.path, withinSeconds: 600, now: baseNow) == true)

        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: deepFile.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseNow - 20)], ofItemAtPath: gitIndex.path)
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(
                slotPath: probeSlot.path, withinSeconds: 600, now: baseNow) == true)

        // 2. Offline lease expired inside +600s grace window (`expiresAt = baseNow - 120`) + queued task waiting:
        //    BOTH `drainQueueIfPossible()` and `tickBackgroundKeeper()` MUST renew lease and NEVER hijack `slot-1`!
        let acq1 = try await ws.acquireSlot(
            mode: "pack", runId: "job-grace-1", runNonce: "nonce-grace-1", brief: "Grace task",
            preferredSlot: "slot-1")
        let acq2 = try await ws.acquireSlot(
            mode: "git", runId: "job-git-orphan", runNonce: "nonce-git-2", brief: "Git task",
            sourceRepo: repoRoot.path, preferredSlot: "slot-2")
        try "In-progress work\n".write(
            to: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("outputs/draft.md"),
            atomically: true, encoding: .utf8)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-grace-1", mode: .task, strategy: .slotPack, status: .running,
                slotId: "slot-1", leaseId: acq1.leaseId, folder: acq1.slotPath, runNonce: "nonce-grace-1",
                createdAt: baseNow - 1920, updatedAt: baseNow - 1920
            ))
        let uncommittedURL = URL(fileURLWithPath: acq2.slotPath).appendingPathComponent(
            "workspace/Sources/Unfinished.swift")
        try "public let salvaged = 42\n".write(to: uncommittedURL, atomically: true, encoding: .utf8)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-git-orphan", mode: .task, strategy: .slotGit, status: .running,
                slotId: "slot-2", leaseId: acq2.leaseId, branch: acq2.branch, baseCommit: acq2.baseCommit,
                folder: acq2.slotPath, sourceRepo: repoRoot.path, workDir: acq2.workDir,
                runNonce: "nonce-git-2",
                createdAt: baseNow, updatedAt: baseNow
            ))

        let qSpec = String(
            decoding: try JSONEncoder().encode(
                QueuedTaskSpec(prompt: "Queued waiter", slotMode: "pack", strategy: .slotPack)),
            as: UTF8.self)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-fifo-waiter", mode: .task, strategy: .slotPack, status: .queued,
                queuedSpecJSON: qSpec))

        try ledger.withSlotTransaction { map in map["slot-1"]?.expiresAt = baseNow - 120 }
        let prematureDrain = await pipeline.drainQueueIfPossible()
        #expect(prematureDrain.isEmpty)
        #expect(ledger.getRun("job-fifo-waiter")?.status == .queued)
        #expect(
            (ledger.loadAllSlots().first { $0.slotId == "slot-1" }?.expiresAt ?? 0) > baseNow + 1500)
        #expect(
            FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("outputs/draft.md").path)
        )

        // 3. Advance clock to `futureNow = baseNow + 2600` so `slot-2` (`slot_git` with empty `outputs/`)
        //    is expired >600s & inactive >600s!
        let futureNow = baseNow + 2600
        clock.withLock { $0 = futureNow }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: futureNow - 60)],
            ofItemAtPath: URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("outputs/draft.md")
                .path
        )
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.expiresAt = futureNow - 700
            map["slot-2"]?.expiresAt = futureNow - 700
        }

        let tickGitOrphan = await pipeline.tickBackgroundKeeper(now: futureNow)
        #expect(!tickGitOrphan.reapedOrphanIds.contains("job-grace-1"))
        #expect(tickGitOrphan.reapedOrphanIds.contains("job-git-orphan"))
        let reapedGit = try #require(ledger.getRun("job-git-orphan"))
        #expect(reapedGit.status == .cancelled)
        let savedSnap = try #require(reapedGit.partialSnapshotPath)
        let salvagedFile = URL(fileURLWithPath: savedSnap).appendingPathComponent(
            "workspace/Sources/Unfinished.swift")
        #expect(try String(contentsOf: salvagedFile, encoding: .utf8).contains("salvaged = 42"))

        // 4. `reviewGate: true` build run dispatches persistent blind review (`keepHistory: true, isTemporary: false`),
        //    sets `deliveryState == .pendingDelivery`, and `awaitRuns` transitions `deliveryState` to `.delivered`!
        _ = try? pipeline.cancelRun("job-fifo-waiter")
        let acqRev = try await ws.acquireSlot(
            mode: "pack", runId: "job-review-fin", runNonce: "nonce-rev-1", brief: "Review gated",
            preferredSlot: "slot-2")
        try "# Deliverable\nClean output.\n".write(
            to: URL(fileURLWithPath: acqRev.slotPath).appendingPathComponent("outputs/REPORT.md"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-rev-1","status":"done","summary":"Built!"}"#
            .write(
                to: URL(fileURLWithPath: acqRev.slotPath).appendingPathComponent("STATUS.json"),
                atomically: true,
                encoding: .utf8
            )
        try ledger.upsertRun(
            RunRecord(
                runId: "job-review-fin", mode: .task, strategy: .slotPack, status: .running, stage: "build",
                reviewGate: true, slotId: "slot-2", leaseId: acqRev.leaseId, folder: acqRev.slotPath,
                runNonce: "nonce-rev-1",
                createdAt: futureNow - 100, updatedAt: futureNow - 100
            ))

        let harvestNow = futureNow + 5
        clock.withLock { $0 = harvestNow }
        let harvestRev = await pipeline.tickBackgroundKeeper(now: harvestNow)
        #expect(harvestRev.harvestedIds == ["job-review-fin"])
        let doneRev = try #require(ledger.getRun("job-review-fin"))
        #expect(doneRev.status == .done)
        #expect(doneRev.deliveryState == .pendingDelivery)
        #expect(doneRev.reviewJSON?.contains("\"dispatched\"") == true)

        let waited = try await pipeline.awaitRuns(
            runIds: ["job-review-fin"], waitMode: "all", waitSeconds: 15)
        #expect(waited.completedIds == ["job-review-fin"])
        #expect(waited.runs.first?.deliveryState == .delivered)
        #expect(ledger.getRun("job-review-fin")?.deliveryState == .delivered)
    }

    @Test("v5.7.0 B3b: 4h sleep jump keeps monotonic lease alive & indeterminate probe renews +300s")
    func v570MonotonicLeaseSurvivesOvernight4HourSleepJumpAndIndeterminateProbeNeverReaps()
        async throws
    {
        let root = try makeTempRoot("gdd-keeper-monotonic")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let wallClock = OSAllocatedUnfairLock<Double>(initialState: 1_750_000_000.0)
        let monoClock = OSAllocatedUnfairLock<Double>(initialState: 5_000.0)

        let driver = KeeperMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { wallClock.withLock { $0 } },
            uptimeProvider: { monoClock.withLock { $0 } }
        )
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            nowProvider: { wallClock.withLock { $0 } }
        )

        let startWall = wallClock.withLock { $0 }
        let acq1 = try await ws.acquireSlot(
            mode: "pack",
            runId: "job-sleep-safe",
            runNonce: "nonce-sleep-1",
            brief: "Long task across sleep",
            preferredSlot: "slot-1",
            ttlSec: 1800
        )
        ws.bindConversation(slotId: "slot-1", convId: "c_sleep_1")
        try ledger.upsertRun(
            RunRecord(
                runId: "job-sleep-safe",
                conversationId: "c_sleep_1",
                mode: .task,
                strategy: .slotPack,
                status: .running,
                slotId: "slot-1",
                leaseId: acq1.leaseId,
                folder: acq1.slotPath,
                runNonce: "nonce-sleep-1",
                createdAt: startWall,
                updatedAt: startWall
            )
        )

        // Backdate all files in slot-1 so disk-activity probe will see >4h inactivity after sleep.
        let oldDate = Date(timeIntervalSince1970: startWall)
        for sub in ["BRIEF.md", "inputs", "outputs"] {
            let p = URL(fileURLWithPath: acq1.slotPath).appendingPathComponent(sub).path
            try? FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: p)
        }

        // 1. Simulate 4-hour overnight Mac sleep: wall clock jumps +14,400s while systemUptime advances only +600s!
        let postSleepWall = startWall + 14_400.0
        wallClock.withLock { $0 = postSleepWall }
        monoClock.withLock { $0 = 5_600.0 }

        let slotBeforeTick = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slotBeforeTick.isExpired(at: postSleepWall) == true)
        #expect(ws.isMonotonicLeaseActive(for: slotBeforeTick, at: postSleepWall) == true)
        #expect(ws.isSlotClaimable(slotBeforeTick, at: postSleepWall) == false)

        let tickSleep = await pipeline.tickBackgroundKeeper(now: postSleepWall)
        #expect(tickSleep.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun("job-sleep-safe")?.status == .running)
        let healedSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect((healedSlot.expiresAt ?? 0) > postSleepWall + 1100)

        // 2. Now advance BOTH wall clock and monotonic uptime past TTL + 600s grace with no disk writes,
        //    and return `.indeterminate(reason:)` from generation probe -> must sweep orphan modals & renew +300s!
        let acq2 = try await ws.acquireSlot(
            mode: "pack",
            runId: "job-pending-conv",
            runNonce: "nonce-pend-2",
            brief: "Pending conv task",
            preferredSlot: "slot-2",
            ttlSec: 1800
        )
        ws.bindConversation(slotId: "slot-2", convId: "pending-unconfirmed-99")
        try ledger.upsertRun(
            RunRecord(
                runId: "job-pending-conv",
                conversationId: "pending-unconfirmed-99",
                mode: .task,
                strategy: .slotPack,
                status: .running,
                slotId: "slot-2",
                leaseId: acq2.leaseId,
                folder: acq2.slotPath,
                runNonce: "nonce-pend-2",
                createdAt: postSleepWall,
                updatedAt: postSleepWall
            )
        )
        let staleStamp = Date(timeIntervalSince1970: postSleepWall)
        for slotPath in [acq1.slotPath, acq2.slotPath] {
            for sub in ["BRIEF.md", "inputs", "outputs"] {
                let p = URL(fileURLWithPath: slotPath).appendingPathComponent(sub).path
                try? FileManager.default.setAttributes([.modificationDate: staleStamp], ofItemAtPath: p)
            }
        }

        let postTTLWall = postSleepWall + 2_600.0
        wallClock.withLock { $0 = postTTLWall }
        monoClock.withLock { $0 = 8_200.0 }
        await driver.setProbe(.indeterminate(reason: "modal_blocking_window"), for: "c_sleep_1")

        let tickIndeterminate = await pipeline.tickBackgroundKeeper(now: postTTLWall)
        #expect(tickIndeterminate.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun("job-sleep-safe")?.status == .running)
        #expect(ledger.getRun("job-pending-conv")?.status == .running)
        let extra = await driver.extraCounts()
        #expect(extra.orphanDismissals >= 2)
        let slot1Renewed = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        let slot2Renewed = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-2" })
        #expect((slot1Renewed.expiresAt ?? 0) >= postTTLWall + 295)
        #expect((slot2Renewed.expiresAt ?? 0) >= postTTLWall + 295)
    }

    @Test(
        "v5.7.0 B3c/d: single-slot needs_approval frees idle slot-2 & Ask queue + BRIEF zero-network")
    func v570SingleSlotNeedsApprovalDoesNotBlockOtherIdleSlotsOrAskQueuesAndBriefZeroNetworkRule()
        async throws
    {
        // 1. Verify `buildFileBusBrief` embeds the zero-network local command contract.
        let briefDoc = WorkspaceEngine.buildFileBusBrief(
            brief: "Run swift test",
            mode: "git",
            runNonce: "nonce-brief-check",
            workDirName: "workspace"
        )
        #expect(briefDoc.contains("RequiresNetworkAccess"))
        #expect(briefDoc.contains("`false`"))
        #expect(briefDoc.contains("Local Commands Zero-Network Default"))

        // 2. Verify slot-1 in `.needsApproval` protects slot-1 while allowing slot-2 & Ask queue to dequeue!
        let root = try makeTempRoot("gdd-keeper-approval-decouple")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        _ = try GDDConfigStore.update(stateDir: stateDir) { $0.profile = .power }

        let driver = KeeperMockDriver()
        let exec = try ToolExecutor(
            driver: driver,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        let twoSlots = try exec.pipeline.workspace.initSlots(count: 2)
        let authTwo = twoSlots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorized(authTwo)

        // Launch 1 slot task into slot-1 and transition it to `needs_approval` via STATUS.json.
        let firstOut = await exec.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Task needing approval"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ])
        )
        let job1 = try #require(firstOut.payload["job_id"]?.stringValue)
        let rec1 = try #require(exec.pipeline.ledger.getRun(job1))
        #expect(rec1.slotId == "slot-1")

        let approvalBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(rec1.runNonce)","#
            + #""status":"needs_approval","summary":"Need confirmation","blocking_issues":["允许"]}"#
        try approvalBeacon.write(
            to: URL(fileURLWithPath: try #require(rec1.folder)).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        let tickApproval = await exec.pipeline.tickBackgroundKeeper()
        #expect(tickApproval.approvalIds == [job1])
        #expect(exec.pipeline.ledger.getRun(job1)?.status == .needsApproval)

        // Reset park counter after initial launch; while job1 is in `.needsApproval`, stage must NOT re-park!
        let parksBeforeDequeue = await driver.extraCounts().parks

        // Enqueue a queued slot-pack task AND a queued pure Ask task -> next tick MUST dequeue BOTH!
        let slotSpec = String(
            decoding: try JSONEncoder().encode(
                QueuedTaskSpec(prompt: "Parallel slot-2 task", slotMode: "pack", strategy: .slotPack)),
            as: UTF8.self
        )
        let askSpec = String(
            decoding: try JSONEncoder().encode(
                QueuedTaskSpec(prompt: "Parallel Ask task", mode: .ask, strategy: .ask)),
            as: UTF8.self
        )
        try exec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-queued-slot2",
                mode: .task,
                strategy: .slotPack,
                status: .queued,
                queuedSpecJSON: slotSpec
            )
        )
        try exec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-queued-ask",
                mode: .ask,
                strategy: .ask,
                status: .queued,
                detach: true,
                queuedSpecJSON: askSpec
            )
        )

        let tickDecoupled = await exec.pipeline.tickBackgroundKeeper()
        #expect(Set(tickDecoupled.dequeuedIds) == Set(["job-queued-slot2", "job-queued-ask"]))
        let slot2Run = try #require(exec.pipeline.ledger.getRun("job-queued-slot2"))
        let askRun = try #require(exec.pipeline.ledger.getRun("job-queued-ask"))
        #expect(slot2Run.status == .running)
        #expect(slot2Run.slotId == "slot-2")
        #expect(askRun.status == .running)
        // Meanwhile slot-1 remains strictly owned by job1 in `.needsApproval`, and window was NOT re-parked!
        #expect(exec.pipeline.ledger.getRun(job1)?.status == .needsApproval)
        let slot1Lease = try #require(
            exec.pipeline.ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slot1Lease.runId == job1 && slot1Lease.status == "leased")
        #expect(await driver.extraCounts().parks == parksBeforeDequeue)
    }
}
