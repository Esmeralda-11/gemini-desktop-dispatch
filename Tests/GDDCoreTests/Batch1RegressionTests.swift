import Darwin
import Foundation
import Testing
import os

@testable import GDDCore

private actor Batch1MockDriver: GeminiDriving {
    var authorizedFolders: [AuthorizedFolderEntry] = []
    var submitted: [SubmitRequest] = []
    var turnStatesByConv: [String: [TurnState]] = [:]
    var stopTurnResultByConv: [String: Bool] = [:]
    var defaultStopTurnResult: Bool = true
    var stopTurnCalls: [String] = []
    var generatingByConv: [String: Bool] = [:]
    var probeOverrideByConv: [String: ConversationGenerationProbe] = [:]
    var isGeneratingCalls: [String] = []
    var geminiFrontmost: Bool = false
    var failNextFollowupSubmitError: Error?
    var recallReasons: [String] = []
    var releasedHoldReasons: [String?] = []
    private var nextSeq: Int = 0

    func setAuthorized(_ folders: [AuthorizedFolderEntry]) {
        authorizedFolders = folders
    }

    func setStopTurnResult(_ result: Bool, for convId: String? = nil) {
        if let convId {
            stopTurnResultByConv[convId] = result
        } else {
            defaultStopTurnResult = result
        }
    }

    func setGenerating(_ generating: Bool, for convId: String) {
        generatingByConv[convId] = generating
        probeOverrideByConv.removeValue(forKey: convId)
    }

    func setProbeOverride(_ probe: ConversationGenerationProbe?, for convId: String) {
        probeOverrideByConv[convId] = probe
    }

    func setGeminiFrontmost(_ frontmost: Bool) {
        geminiFrontmost = frontmost
    }

    func setTurnStates(_ states: [TurnState], for convId: String) {
        turnStatesByConv[convId] = states
    }

    func setFailNextFollowupSubmit(_ error: Error?) {
        failNextFollowupSubmitError = error
    }

    func getStopTurnCalls() -> [String] { stopTurnCalls }
    func getIsGeneratingCalls() -> [String] { isGeneratingCalls }
    func getRecallReasons() -> [String] { recallReasons }
    func getReleasedHoldReasons() -> [String?] { releasedHoldReasons }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            authorizedFolders: includeFolders ? authorizedFolders : []
        )
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        if req.conversation != nil, let err = failNextFollowupSubmitError {
            failNextFollowupSubmitError = nil
            throw err
        }
        submitted.append(req)
        nextSeq += 1
        let convId = req.conversation?.id ?? "c_batch1_\(nextSeq)"
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: "Batch1 \(nextSeq)"),
            appliedModel: req.model,
            appliedLevel: req.mode == .task ? nil : req.level,
            appliedMode: req.mode,
            appliedFolder: req.folder
        )
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        if var seq = turnStatesByConv[conv.id], !seq.isEmpty {
            let first = seq.removeFirst()
            turnStatesByConv[conv.id] = seq
            return first
        }
        return .running(elapsed: 1.0)
    }

    func stopTurn(_ conversationId: String) async -> Bool {
        stopTurnCalls.append(conversationId)
        return stopTurnResultByConv[conversationId] ?? defaultStopTurnResult
    }

    func isConversationGenerating(_ conversationId: String) async -> Bool {
        isGeneratingCalls.append(conversationId)
        return generatingByConv[conversationId] ?? false
    }

    func probeConversationGeneration(_ conversationId: String) async -> ConversationGenerationProbe {
        isGeneratingCalls.append(conversationId)
        if let override = probeOverrideByConv[conversationId] { return override }
        return (generatingByConv[conversationId] ?? false) ? .generating : .notGenerating
    }

    func isGeminiWindowFrontmost() async -> Bool { geminiFrontmost }

    func recallWindowToMainDisplay(reason: String) async {
        recallReasons.append(reason)
    }

    func releaseRecallHold(reason: String?) async {
        releasedHoldReasons.append(reason)
    }
}

@Suite("v5.7.0 Batch 1 Core Regressions: Quarantine, Rework Snapshot, Silent Approval, Long Audit & Route Cleanups")
struct Batch1RegressionTests {
    private func makeTempRoot(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePackTrack(_ prompt: String) -> CompiledTrack {
        CompiledTrack(
            roleLabel: "Batch1 Slot",
            prompt: prompt,
            strategy: .slotPack,
            mode: .task,
            model: "carbon",
            level: nil,
            attachDiff: false,
            downgradeBlocked: false
        )
    }

    @Test("P0-1: cancel & orphan reap invoke stopTurn, quarantine unstopped slots, and heal via keeper/10m cap")
    func cancelAndOrphanQuarantineLifecycleAndTenMinuteCap() async throws {
        let root = try makeTempRoot("gdd-b1-quarantine")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let baseNow = Date().timeIntervalSince1970
        let clock = OSAllocatedUnfairLock<Double>(initialState: baseNow)

        let driver = Batch1MockDriver()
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
            pollIntervalNanoseconds: 5_000_000,
            nowProvider: { clock.withLock { $0 } }
        )

        // Default GeminiDriving conformance safety check on SharedMockGeminiDriver.
        let defaultMock: any GeminiDriving = SharedMockGeminiDriver()
        #expect(await defaultMock.stopTurn("c_any") == true)
        #expect(await defaultMock.isConversationGenerating("c_any") == false)

        // 1. Slot-1: stopTurn succeeds -> cancelRunAndDrain snapshots and immediately releases slot-1 to "idle".
        let (launched, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Run 1"), makePackTrack("Run 2"), makePackTrack("Run 3 Queued")],
            detach: true
        )
        let run1 = launched[0]
        let run2 = launched[1]
        let run3Queued = launched[2]
        #expect(run1.status == .running && run2.status == .running && run3Queued.status == .queued)

        await driver.setStopTurnResult(true, for: run1.conversationId)
        await driver.setStopTurnResult(false, for: run2.conversationId)

        // Temporarily disable autoDrain to inspect slot-1 immediate idle transition vs slot-2 quarantine transition.
        pipeline.setShouldAutoDrainProvider { false }
        let cancelled1 = try await pipeline.cancelRunAndDrain(run1.runId)
        #expect(cancelled1.status == .cancelled)
        #expect(await driver.getStopTurnCalls() == [run1.conversationId])
        #expect(ledger.loadAllSlots().first { $0.slotId == run1.slotId }?.status == "idle")

        // Occupy slot-1 with another active run so slot-2 is the ONLY slot tested for quarantine blocking.
        pipeline.setShouldAutoDrainProvider { true }
        let drainedIntoSlot1 = await pipeline.drainQueueIfPossible()
        #expect(drainedIntoSlot1.map(\.runId) == [run3Queued.runId])
        #expect(drainedIntoSlot1.first?.slotId == run1.slotId)

        // Enqueue Run 4 waiting for a free slot, then cancel Run 2 while stopTurn returns false!
        let (queuedRuns4, _) = try await pipeline.launchPlan(tracks: [makePackTrack("Run 4 Queued")], detach: true)
        let run4Queued = try #require(queuedRuns4.first)
        #expect(run4Queued.status == .queued)

        let t0 = clock.withLock { $0 }
        let run2SlotId = try #require(run2.slotId)
        let run2Folder = try #require(run2.folder)
        try "work before cancel".write(
            to: URL(fileURLWithPath: run2Folder).appendingPathComponent("outputs/draft.md"),
            atomically: true,
            encoding: .utf8
        )
        let cancelled2 = try await pipeline.cancelRunAndDrain(run2.runId)
        #expect(cancelled2.status == .cancelled)
        #expect(cancelled2.partialSnapshotPath != nil)

        let qSlot = try #require(ledger.loadAllSlots().first { $0.slotId == run2SlotId })
        #expect(qSlot.status == "quarantined")
        #expect(qSlot.convId == run2.conversationId)
        #expect(qSlot.runId == run2.runId)
        #expect(qSlot.expiresAt == t0 + 180)
        #expect(qSlot.isClaimable(at: t0 + 60) == false)
        // Must remain unclaimable past the 180s retry timer until stopTurn succeeds or the 600s hard cap elapses!
        #expect(qSlot.isClaimable(at: t0 + 185) == false)
        #expect(qSlot.isClaimable(at: t0 + 601) == true)
        // Run 4 MUST stay queued because slot-2 is quarantined (zombie agent protection)!
        #expect(ledger.getRun(run4Queued.runId)?.status == .queued)

        // 2. At t0 + 185 (expired quarantine, < 10m cap), stopTurn STILL returns false -> re-quarantines for +180s.
        clock.withLock { $0 = t0 + 185 }
        _ = await pipeline.tickBackgroundKeeper(now: t0 + 185)
        let qSlotRetry1 = try #require(ledger.loadAllSlots().first { $0.slotId == run2SlotId })
        #expect(qSlotRetry1.status == "quarantined")
        #expect(qSlotRetry1.expiresAt == t0 + 365)
        #expect(qSlotRetry1.isClaimable(at: t0 + 200) == false)
        #expect(ledger.getRun(run4Queued.runId)?.status == .queued)

        // 3. At t0 + 370, stopTurn succeeds -> releases slot-2 back to "idle" and promotes queued Run 4!
        await driver.setStopTurnResult(true, for: run2.conversationId)
        clock.withLock { $0 = t0 + 370 }
        let healReport = await pipeline.tickBackgroundKeeper(now: t0 + 370)
        #expect(healReport.dequeuedIds == [run4Queued.runId])
        #expect(ledger.getRun(run4Queued.runId)?.status == .running)
        #expect(ledger.getRun(run4Queued.runId)?.slotId == run2SlotId)

        // 4. Orphan reap requires 2 consecutive `.notGenerating` probes, transitions unstopped slot to
        //    "quarantined", and 10m (600s) hard cap releases it!
        let run4Live = try #require(ledger.getRun(run4Queued.runId))
        let slot1Id = try #require(run1.slotId)
        await driver.setStopTurnResult(false, for: run4Live.conversationId)
        let orphanTick1Time = t0 + 3000
        clock.withLock { $0 = orphanTick1Time }
        try ledger.withSlotTransaction { map in
            map[slot1Id]?.expiresAt = orphanTick1Time + 3600
            map[run2SlotId]?.expiresAt = orphanTick1Time - 700
        }
        let orphanTick1 = await pipeline.tickBackgroundKeeper(now: orphanTick1Time)
        #expect(orphanTick1.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun(run4Live.runId)?.status == .running)

        let orphanTickTime = orphanTick1Time + 905
        clock.withLock { $0 = orphanTickTime }
        let orphanReport = await pipeline.tickBackgroundKeeper(now: orphanTickTime)
        #expect(orphanReport.reapedOrphanIds.contains(run4Live.runId))
        let orphanQSlot = try #require(ledger.loadAllSlots().first { $0.slotId == run2SlotId })
        #expect(orphanQSlot.status == "quarantined")
        #expect(orphanQSlot.convId == run4Live.conversationId)

        // Even if stopTurn NEVER succeeds, reaching 10 minutes (orphanTickTime + 601) releases back to "idle".
        let capTime = orphanTickTime + 601
        clock.withLock { $0 = capTime }
        _ = await pipeline.tickBackgroundKeeper(now: capTime)
        #expect(ledger.loadAllSlots().first { $0.slotId == run2SlotId }?.status == "idle")
    }

    @Test("P0-2: finalizeSlotRunClaimed verify_rework_submit_failed preserves rework-failed snapshot for resume")
    func verifyReworkSubmitFailurePreservesSnapshotForResume() async throws {
        let root = try makeTempRoot("gdd-b1-rework-snap")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = Batch1MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        let (launched, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Build HTML page")],
            verifyProfile: .htmlCheck,
            detach: true
        )
        let run = try #require(launched.first)
        let slotFolder = try #require(run.folder)

        // Write broken HTML (triggers reworkable VerifyGate .htmlCheck failure) + valuable draft markdown.
        try "<html><body>missing doctype</body></html>".write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("outputs/index.html"),
            atomically: true,
            encoding: .utf8
        )
        try "Important draft research notes".write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("outputs/NOTES.md"),
            atomically: true,
            encoding: .utf8
        )
        let beacon = """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(run.runNonce)",
          "status": "done",
          "summary": "Initial draft",
          "outputs": ["outputs/index.html", "outputs/NOTES.md"]
        }
        """
        try beacon.write(
            to: URL(fileURLWithPath: slotFolder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )

        // Inject follow-up submission failure on rework submit!
        await driver.setFailNextFollowupSubmit(
            DriverError.submissionFailed("Gemini send button ('send_button') not found or disabled."))

        let waited = try await pipeline.awaitRuns(
            runIds: [run.runId], waitMode: "all", waitSeconds: 15, verifyProfile: .htmlCheck)
        let failed = try #require(waited.runs.first)
        #expect(failed.status == .failed)
        #expect(failed.errorReason?.contains("verify_rework_submit_failed") == true)
        let snapPath = try #require(failed.partialSnapshotPath)
        #expect(snapPath.contains("partial-rework-failed"))
        #expect(
            FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: snapPath).appendingPathComponent("outputs/NOTES.md").path))

        // Verify `resumeRun` restores the exact saved work back into slot-1!
        let resumed = try await pipeline.resumeRun(runId: run.runId, noWait: true)
        #expect(resumed.status == .running)
        let restoredNotes = URL(fileURLWithPath: try #require(resumed.folder))
            .appendingPathComponent("outputs/NOTES.md")
        #expect(try String(contentsOf: restoredNotes, encoding: .utf8) == "Important draft research notes")
    }

    @Test("P1-4: resumeRun grace protection, 2048-entry disk scan with STATUS.json priority, and <3h generating")
    func resumeGraceProtectionLargeRepoDiskScanAndLongGeneratingProtection() async throws {
        let root = try makeTempRoot("gdd-b1-p14")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let baseNow = Date().timeIntervalSince1970
        let clock = OSAllocatedUnfairLock<Double>(initialState: baseNow)

        // 1. hasRecentSlotDiskActivity: STATUS.json priority + 2048 entry budget across >400 shallow stale files.
        let largeSlot = root.appendingPathComponent("large-slot", isDirectory: true)
        let wsDir = largeSlot.appendingPathComponent("workspace", isDirectory: true)
        let subDir = wsDir.appendingPathComponent("zzz_deep_module", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let staleDate = Date(timeIntervalSince1970: baseNow - 3600)
        for i in 0..<400 {
            let f = wsDir.appendingPathComponent(String(format: "aaa_file_%04d.txt", i))
            try Data("stale".utf8).write(to: f)
            try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: f.path)
        }
        let deepEdited = subDir.appendingPathComponent("ActiveFix.swift")
        try Data("let fixed = true\n".utf8).write(to: deepEdited)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: deepEdited.path)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: subDir.path)
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(slotPath: largeSlot.path, withinSeconds: 600, now: baseNow)
                == false)

        // Recent edit inside zzz_deep_module is detected with default 2048 budget (would fail under old 256 cap).
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseNow - 30)], ofItemAtPath: deepEdited.path)
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(slotPath: largeSlot.path, withinSeconds: 600, now: baseNow)
                == true)

        // Reset deepEdited to stale and touch root STATUS.json -> detected immediately via Priority 1 check.
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: deepEdited.path)
        let statusFile = largeSlot.appendingPathComponent("STATUS.json")
        try Data("{}".utf8).write(to: statusFile)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: baseNow - 10)], ofItemAtPath: statusFile.path)
        #expect(
            ExecutionPipeline.hasRecentSlotDiskActivity(slotPath: largeSlot.path, withinSeconds: 600, now: baseNow)
                == true)

        // 2. resumeRun calls refreshGraceProtectedLeases so a just-expired (+60s in 600s grace) live slot stays safe.
        let driver = Batch1MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } }
        )
        let slots = try ws.initSlots(count: 1)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            nowProvider: { clock.withLock { $0 } }
        )

        let (activeRuns, _) = try await pipeline.launchPlan(tracks: [makePackTrack("Live 31m task")], detach: true)
        let liveRun = try #require(activeRuns.first)
        // Simulate lease expired 60s ago (`expiresAt = baseNow - 60`, inside +600s grace window) at current time.
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.expiresAt = baseNow - 60
        }

        // Seed a failed job with a valid partial snapshot on disk and attempt manual resumeRun.
        let snapDir = root.appendingPathComponent("saved-partial", isDirectory: true)
        try FileManager.default.createDirectory(
            at: snapDir.appendingPathComponent("outputs", isDirectory: true), withIntermediateDirectories: true)
        try "checkpoint".write(
            to: snapDir.appendingPathComponent("outputs/cp.md"), atomically: true, encoding: .utf8)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-to-resume",
                conversationId: "c_old",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .failed,
                errorReason: "failed earlier",
                partialSnapshotPath: snapDir.path
            ))

        let resumeResult = try await pipeline.resumeRun(runId: "job-to-resume", noWait: true)
        // Must queue instead of hijacking slot-1, and slot-1's lease must be renewed!
        #expect(resumeResult.status == .queued)
        #expect(ledger.getRun(liveRun.runId)?.status == .running)
        let renewedSlot1 = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(renewedSlot1.runId == liveRun.runId)
        #expect((renewedSlot1.expiresAt ?? 0) >= baseNow + 1700)
        _ = try pipeline.cancelRun("job-to-resume")

        // 3. Long read-only audit with zero disk writes:
        //    At 45m (2700s < 10800s 3h cap) with expired lease (> +600s) and isConversationGenerating == true,
        //    tickBackgroundKeeper renews lease by 30m (1800s) and skips orphan reaping!
        await driver.setGenerating(true, for: liveRun.conversationId)
        let t45m = baseNow + 2700
        clock.withLock { $0 = t45m }
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.expiresAt = t45m - 700
        }
        let tickGenerating = await pipeline.tickBackgroundKeeper(now: t45m)
        #expect(tickGenerating.reapedOrphanIds.isEmpty)
        #expect(await driver.getIsGeneratingCalls().contains(liveRun.conversationId))
        #expect(ledger.getRun(liveRun.runId)?.status == .running)
        let afterRenew = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(afterRenew.expiresAt == t45m + WorkspaceEngine.defaultTTLSeconds)

        //    Once wall-clock reaches >= 10800s (3h hard cap), even if isConversationGenerating == true, keeper reaps!
        let t3h = baseNow + 10_805
        clock.withLock { $0 = t3h }
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.expiresAt = t3h - 700
        }
        let tick3hCap = await pipeline.tickBackgroundKeeper(now: t3h)
        #expect(tick3hCap.reapedOrphanIds == [liveRun.runId])
        #expect(ledger.getRun(liveRun.runId)?.status == .cancelled)
    }

    @Test("Item 5: Full-slot >16KB escalation queues FIFO, single prompt defaults to 1 track, and zero update_notice")
    func fullSlot16KBEscalationQueuesWithoutTruncationAndSingleTrackDefault() async throws {
        let root = try makeTempRoot("gdd-b1-route")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let bigFile = root.appendingPathComponent("big_context.md")
        try String(repeating: "Architecture context line.\n", count: 1200).write(
            to: bigFile, atomically: true, encoding: .utf8)

        // Pre-seed cached update_state.json with newer version v99.9.0 to assert zero update_notice in dispatch
        // and zero automatic refresh on GDDEngine boot.
        _ = await UpdateChecker.refreshIfDue(
            stateDir: stateDir, now: 1_800_000_000, force: true, currentVersion: Tools.version
        ) { _ in Data(#"{"name":"gemini-desktop-dispatch","version":"99.9.0"}"#.utf8) }
        let autoFetchCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let stateKey = UpdateChecker.stateFileURL(stateDir: stateDir).path
        UpdateChecker.testFetchers.withLock {
            $0[stateKey] = { _ in
                autoFetchCount.withLock { $0 += 1 }
                return Data(#"{"name":"gemini-desktop-dispatch","version":"99.9.1"}"#.utf8)
            }
        }
        defer { _ = UpdateChecker.testFetchers.withLock { $0.removeValue(forKey: stateKey) } }

        let driver = Batch1MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        let engine = try GDDEngine(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot
        )
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(autoFetchCount.withLock { $0 } == 0)

        // 1. Occupy the single slot first.
        let occupy = await engine.executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Occupy slot-1"),
                "slot_mode": .string("pack"),
                "detach": .bool(true),
            ]))
        #expect(occupy.isError == false)
        #expect(occupy.payload["update_notice"] == nil)

        // 2. Dispatch a >16KB Chinese review/comparison prompt with `files` while 0 slots are idle
        //    and without `parallel: true`:
        //    - MUST NOT split into 2/3 parallel tracks (track_count == 1)
        //    - MUST escalate to zero-truncation `.slotPack` and queue in SQLite FIFO (status == "queued"),
        //      never silently degrading to truncated `.ask`!
        let bigQueued = await engine.executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("请全面审查并对比这份架构文档的优缺点与安全漏洞"),
                "files": .array([.string(bigFile.path)]),
                "detach": .bool(true),
            ]))
        #expect(bigQueued.isError == false)
        #expect(bigQueued.payload["update_notice"] == nil)
        #expect(bigQueued.payload["parallel"] == nil)
        #expect(bigQueued.payload["status"]?.stringValue == "queued")
        #expect(bigQueued.payload["strategy"]?.stringValue == "slot_pack")
        #expect(bigQueued.payload["routing"]?["escalated_to_slot"]?.boolValue == true)
        #expect(bigQueued.payload["routing"]?["track_count"]?.intValue == 1)

        // 3. `@g compare A vs B` and explicit `tasks` array still fan out into multi-track parallel runs.
        let cmpParsed = try CommandParser.parse("@g compare 方案A vs 方案B")
        let cmpPlan = try RouteCompiler.compile(RouteCompileRequest(
            prompt: cmpParsed.cleanedPrompt,
            requestedIntent: cmpParsed.explicitIntent ?? .auto,
            explicitTasks: cmpParsed.compareTasks
        ))
        #expect(cmpPlan.tracks.count == 2)

        // 4. Removed legacy alias `no_wait` returns explicit validation_error (never silently blocks),
        //    and `continue` tool schema exposes `detach`.
        let rejectedNoWait = await engine.executor.execute(
            name: "dispatch",
            arguments: .object(["prompt": .string("hi"), "no_wait": .bool(true)]))
        #expect(rejectedNoWait.isError == true)
        #expect(rejectedNoWait.payload["error_code"]?.stringValue == "validation_error")
        let continueTool = try #require(Tools.definitions.first { $0.name == "continue" })
        #expect(continueTool.inputSchema["properties"]?["detach"] != nil)
    }

    @Test("Blind-review P0/P1 closures: sibling quarantine guard, no infinite lease self-renewal, foreground yield, approval recovery")
    func blindReviewClosuresQuarantineRenewalForegroundAndApproval() async throws {
        let root = try makeTempRoot("gdd-br-closures")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let baseNow = Date().timeIntervalSince1970
        let clock = OSAllocatedUnfairLock<Double>(initialState: baseNow)

        let driver = Batch1MockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } }
        )
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorized(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let executor = try ToolExecutor(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir,
            slotsRoot: slotsRoot,
            nowProvider: { clock.withLock { $0 } }
        )
        let pipeline = executor.pipeline

        // 1. P0-1: At t0 + 185s (< 600s quarantine cap), reserving idle slot-1 MUST NOT wipe quarantined slot-2!
        let (pair, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Slot1 Work"), makePackTrack("Slot2 Work")],
            detach: true
        )
        let r1 = pair[0]
        let r2 = pair[1]
        await driver.setStopTurnResult(true, for: r1.conversationId)
        await driver.setStopTurnResult(false, for: r2.conversationId)
        _ = try await pipeline.cancelRunAndDrain(r1.runId)
        _ = try await pipeline.cancelRunAndDrain(r2.runId)
        let slot2Id = try #require(r2.slotId)
        let t185 = baseNow + 185
        clock.withLock { $0 = t185 }

        // Check effectiveState & inspect(slots) exclude quarantined slot from `available`.
        let qBefore = try #require(ledger.loadAllSlots().first { $0.slotId == slot2Id })
        #expect(qBefore.effectiveState(at: t185) == "quarantined")
        let slotInspect = await executor.execute(name: "inspect", arguments: .object(["scope": .string("slots")]))
        #expect(slotInspect.payload["available"]?.intValue == 1)
        #expect(slotInspect.payload["quarantined"]?.intValue == 1)

        // Now launch a new task into idle slot-1 at t0 + 185 -> slot-2 MUST remain quarantined & untouched!
        let (launched3, _) = try await pipeline.launchPlan(tracks: [makePackTrack("Slot1 New")], detach: true)
        let r3 = try #require(launched3.first)
        #expect(r3.slotId == r1.slotId)
        let qAfter = try #require(ledger.loadAllSlots().first { $0.slotId == slot2Id })
        #expect(qAfter.status == "quarantined")
        #expect(qAfter.runId == r2.runId)

        // 2. P1-2: Frontmost Gemini defers background stopTurn retry on quarantined slot-2 (< 600s cap).
        await driver.setGeminiFrontmost(true)
        let stopCallsBefore = await driver.getStopTurnCalls().count
        _ = await pipeline.tickBackgroundKeeper(now: t185)
        #expect(await driver.getStopTurnCalls().count == stopCallsBefore)
        #expect(ledger.loadAllSlots().first { $0.slotId == slot2Id }?.status == "quarantined")

        // Release slot-2 via 600s hard cap even while frontmost (without calling stopTurn UI).
        let t610 = baseNow + 610
        clock.withLock { $0 = t610 }
        _ = await pipeline.tickBackgroundKeeper(now: t610)
        #expect(await driver.getStopTurnCalls().count == stopCallsBefore)
        #expect(ledger.loadAllSlots().first { $0.slotId == slot2Id }?.status == "idle")
        await driver.setGeminiFrontmost(false)

        // 3. P0-2: Silent slot with zero disk activity MUST NOT self-renew every 25m; after expiresAt + 600 it probes!
        let r3SlotId = try #require(r3.slotId)
        let r3Folder = try #require(r3.folder)
        let initialExp = try #require(ledger.loadAllSlots().first { $0.slotId == r3SlotId }?.expiresAt)
        // Age slot files so hasRecentSlotDiskActivity == false.
        let oldDate = Date(timeIntervalSince1970: baseNow - 3600)
        for item in (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: r3Folder, isDirectory: true), includingPropertiesForKeys: nil)) ?? []
        {
            try? FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: item.path)
        }
        // Tick at expiresAt - 200 (inside last 5m of lease, zero disk activity) -> MUST NOT renew!
        let tBeforeExp = initialExp - 200
        clock.withLock { $0 = tBeforeExp }
        _ = await pipeline.tickBackgroundKeeper(now: tBeforeExp)
        #expect(ledger.loadAllSlots().first { $0.slotId == r3SlotId }?.expiresAt == initialExp)

        // Pack-mode root file write IS detected by hasRecentSlotDiskActivity.
        let packRootArtifact = URL(fileURLWithPath: r3Folder, isDirectory: true).appendingPathComponent("draft_note.md")
        try "pack progress".write(to: packRootArtifact, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: tBeforeExp)], ofItemAtPath: packRootArtifact.path)
        #expect(ExecutionPipeline.hasRecentSlotDiskActivity(slotPath: r3Folder, withinSeconds: 600, now: tBeforeExp) == true)
        try FileManager.default.removeItem(at: packRootArtifact)

        // Past expiresAt + 600 with `.deferredForeground` -> MUST NOT reap live run!
        await driver.setProbeOverride(.deferredForeground, for: r3.conversationId)
        let tPastGrace = initialExp + 605
        clock.withLock { $0 = tPastGrace }
        let deferredTick = await pipeline.tickBackgroundKeeper(now: tPastGrace)
        #expect(deferredTick.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun(r3.runId)?.status == .running)

        // 4. P1-4 + P2-3: File-bus STATUS.json mentioning "oauth" MUST NOT recall window,
        //    and human-resolved STATUS.json="done" settles via background keeper & releases hold!
        let oauthBlockedBeacon = """
        {"schema":"gdd-slot-pack/v1","run_nonce":"\(r3.runNonce)","status":"blocked","summary":"Waiting for oauth client secret"}
        """
        try oauthBlockedBeacon.write(
            to: URL(fileURLWithPath: r3Folder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        let blockedRes = try await pipeline.awaitRuns(runIds: [r3.runId], waitMode: "all", waitSeconds: 15)
        #expect(blockedRes.approvalRuns.count == 1)
        #expect(await driver.getRecallReasons().isEmpty)

        // Now write STATUS.json="done" (simulating human resolved in main app) -> tickBackgroundKeeper settles it!
        try "done content".write(
            to: URL(fileURLWithPath: r3Folder).appendingPathComponent("outputs/final.md"),
            atomically: true,
            encoding: .utf8
        )
        let doneBeacon = """
        {"schema":"gdd-slot-pack/v1","run_nonce":"\(r3.runNonce)","status":"done","summary":"Resolved","outputs":["outputs/final.md"]}
        """
        try doneBeacon.write(
            to: URL(fileURLWithPath: r3Folder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )
        let settleTick = await pipeline.tickBackgroundKeeper(now: tPastGrace + 10)
        #expect(settleTick.harvestedIds.contains(r3.runId))
        #expect(ledger.getRun(r3.runId)?.status == .done)
        #expect(await driver.getReleasedHoldReasons().contains("needs_approval"))
    }
}
