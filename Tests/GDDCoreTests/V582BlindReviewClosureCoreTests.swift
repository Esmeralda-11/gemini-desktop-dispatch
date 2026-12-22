import Darwin
import Foundation
import Testing
import os

@testable import GDDCore

private final class ClosureMockCoreDriver: GeminiDriving, @unchecked Sendable {
    struct Mutable: Sendable {
        var sessionState: SessionInteractiveState = .active
        var frontmost = false
        var submitRequests: [SubmitRequest] = []
        var readySidebarIds: Set<String> = []
        var turnStatesByConvId: [String: TurnState] = [:]
        var authorizedFolders: [AuthorizedFolderEntry] = []
    }

    let state = OSAllocatedUnfairLock<Mutable>(initialState: Mutable())

    func sessionInteractiveState() async -> SessionInteractiveState {
        state.withLock { $0.sessionState }
    }

    func isGeminiWindowFrontmost() async -> Bool {
        state.withLock { $0.frontmost }
    }

    func isUserActivelyUsingGeminiForeground() async -> Bool {
        state.withLock { $0.frontmost }
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        _ = includeModels
        let folders = includeFolders ? state.withLock { $0.authorizedFolders } : []
        return DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true,
            authorizedFolders: folders, notes: [])
    }

    func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        state.withLock { $0.authorizedFolders }
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        state.withLock { s in
            s.submitRequests.append(req)
            let convId = req.conversation?.id ?? "conv-sub-\(s.submitRequests.count)"
            return SubmitResult(
                conversation: ConversationRef(id: convId, title: "Mock"),
                appliedModel: req.model,
                appliedLevel: req.level,
                appliedMode: req.mode,
                appliedFolder: req.folder
            )
        }
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        state.withLock { s in
            s.turnStatesByConvId[conv.id] ?? .running(elapsed: 1.0)
        }
    }

    func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        let ready = state.withLock { $0.readySidebarIds }
        return SidebarReadySnapshot(readyIds: ready)
    }

    func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        _ = (conversationId, allowUnminimize)
        return true
    }
}

@Suite("v5.8.2 Dual-Model Blind Review Closure (GDDCore: P0-3, P1-5, P1-6, P2-1..2 & Version 5.8.2)")
struct V582BlindReviewClosureCoreTests {
    @Test("Version Single Source of Truth: Tools.version and DoctorReport default version equal 5.8.2")
    func versionSingleSourceOfTruthIs582() {
        #expect(Tools.version == "5.8.2")
        let doc = DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
        #expect(doc.version == "5.8.2")
    }

    @Test("P0-3: Lock-screen VerifyGate rework runs harvest & VerifyGate once, keeps slot leased, dispatches on unlock")
    func p0_3_lockScreenVerifyGateReworkExecutesOncePreservesLeaseAndDispatchesOnUnlock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p0-3-rework-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (3_000_000.0, 10_000.0))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: runsRoot,
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path) }
        let driver = ClosureMockCoreDriver()
        driver.state.withLock { $0.authorizedFolders = auth }
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            nowProvider: { clock.withLock { $0.wall } },
            shouldAutoDrainProvider: { false }
        )

        let initialNonce = UUID().uuidString.lowercased()
        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-rework-lock", runNonce: initialNonce,
            brief: "Generate valid HTML prototype", preferredSlot: "slot-1", authorizedFolders: auth)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-rework-lock", conversationId: "conv-rework-1", mode: .task,
                strategy: .slotPack, model: "carbon", status: .running, stage: "build",
                maxRework: 2, slotId: acq.slotId, leaseId: acq.leaseId, folder: acq.slotPath,
                workDir: acq.workDir, runNonce: initialNonce,
                requestedVerifyProfile: VerifyProfile.htmlCheck.rawValue,
                createdAt: 3_000_000, updatedAt: 3_000_000, lastProgressAt: 3_000_000
            ))

        // Write broken HTML (missing <!DOCTYPE html>) + STATUS.json == "done" while screen is locked!
        let brokenHTMLURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true)
            .appendingPathComponent("outputs/index.html")
        try Data("<html><body>broken without doctype</body></html>".utf8).write(to: brokenHTMLURL)
        let beaconURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true)
            .appendingPathComponent("STATUS.json")
        let beaconJSON = """
            {
              "schema": "gdd-slot-pack/v1",
              "run_nonce": "\(initialNonce)",
              "status": "done",
              "summary": "Drafted HTML",
              "outputs": ["outputs/index.html"]
            }
            """
        try Data(beaconJSON.utf8).write(to: beaconURL)

        // Phase 0: `.screenLocked` freezes even File Bus harvest while keeping slot leased and 0 UI submits.
        driver.state.withLock { $0.sessionState = .screenLocked }
        clock.withLock {
            $0.wall += 5
            $0.up += 5
        }
        _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        let afterLockedTick = try #require(ledger.getRun("job-rework-lock"))
        #expect(afterLockedTick.status == .running)
        #expect(afterLockedTick.verifyJSON == nil)
        #expect(afterLockedTick.note == nil)
        #expect(driver.state.withLock { $0.submitRequests.count } == 0)

        // Phase 1: `.displayAsleepUnlocked` (unparked) allows File Bus harvest & VerifyGate ONCE,
        // restores slot to "leased" (not "harvested"!), and records `note = "verify_rework_deferred:<nonce>"`.
        driver.state.withLock { $0.sessionState = .displayAsleepUnlocked }
        clock.withLock {
            $0.wall += 5
            $0.up += 5
        }
        _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })

        let afterTick1 = try #require(ledger.getRun("job-rework-lock"))
        #expect(afterTick1.status == .running)
        #expect(afterTick1.reworkCount == 0)
        #expect(afterTick1.note == "verify_rework_deferred:\(initialNonce)")
        #expect(afterTick1.verifyJSON != nil)
        let slotAfterTick1 = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slotAfterTick1.status == "leased")
        #expect(ws.isSlotClaimable(slotAfterTick1, at: clock.withLock { $0.wall }) == false)
        #expect(driver.state.withLock { $0.submitRequests.count } == 0)

        // Mutate outputs/index.html on disk AFTER Tick #1 to prove Ticks #2, #3, #4 (and pollSingleRunOnce)
        // NEVER re-run `harvest` or `VerifyGate` while locked!
        let runSnapshotOutURL = runsRoot.appendingPathComponent(
            "job-rework-lock/outputs/index.html")
        let firstHarvestedContent = try String(contentsOf: runSnapshotOutURL, encoding: .utf8)
        try Data("<!DOCTYPE html><html><body>mutated-during-lock</body></html>".utf8)
            .write(to: brokenHTMLURL)

        for _ in 0..<3 {
            clock.withLock {
                $0.wall += 600
                $0.up += 600
            }
            _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
            _ = try await pipeline.pollSingleRunOnce(
                try #require(ledger.getRun("job-rework-lock")),
                verifyProfile: .htmlCheck, checkAXNow: true, autoDrain: false)
        }

        // Verify `runs/<runId>/outputs/index.html` was NOT overwritten (0 duplicate harvests!),
        // slot is STILL `"leased"` and unclaimable even after 1805s, and activeLeaseElapsedSeconds == 0!
        let postLockHarvestedContent = try String(contentsOf: runSnapshotOutURL, encoding: .utf8)
        #expect(postLockHarvestedContent == firstHarvestedContent)
        let slotDuringLock = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slotDuringLock.status == "leased")
        #expect(ws.isSlotClaimable(slotDuringLock, at: clock.withLock { $0.wall }) == false)
        #expect(driver.state.withLock { $0.submitRequests.count } == 0)

        // Unlock session (`.active`): next keeper tick dispatches cached rework prompt ONCE without re-harvesting!
        driver.state.withLock { $0.sessionState = .active }
        clock.withLock {
            $0.wall += 5
            $0.up += 5
        }
        _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })

        let afterUnlock = try #require(ledger.getRun("job-rework-lock"))
        #expect(afterUnlock.status == .running)
        #expect(afterUnlock.reworkCount == 1)
        #expect(afterUnlock.runNonce != initialNonce)
        #expect(afterUnlock.note?.contains("auto_rework_verify round 1/2") == true)
        #expect(driver.state.withLock { $0.submitRequests.count } == 1)
        #expect(try String(contentsOf: runSnapshotOutURL, encoding: .utf8) == firstHarvestedContent)
    }

    @Test("P1-5: Post-unlock keeper harvests detached Ask / blind-review before reapStaleRuns & gates ToolSurface")
    func p1_5_unlockHarvestsDetachedAskBeforeStaleReapAndGatesToolSurfaceReap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p1-5-reap-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let clock = OSAllocatedUnfairLock<Double>(initialState: 4_000_000.0)
        let driver = ClosureMockCoreDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } }
        )
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 10_000_000, deadlineOverrideSeconds: 0.05,
            profileStateDir: stateDir, slotsRoot: slotsRoot,
            nowProvider: { clock.withLock { $0 } }
        )
        exec.pipeline.setShouldAutoDrainProvider { false }

        try ledger.upsertRun(
            RunRecord(
                runId: "job-blind-review-1",
                conversationId: "conv-review-ready",
                title: "Independent Blind Review",
                mode: .ask,
                strategy: .ask,
                model: "neon",
                status: .running,
                deliveryState: .running,
                stage: "blind_review",
                detach: true,
                createdAt: 4_000_000,
                updatedAt: 4_000_000,
                lastProgressAt: 4_000_000
            ))

        // Lock screen for 2 hours (`7,200s > 3,600s` staleAskSeconds!), and verify neither `inspect(summary)`
        // nor `continue(tick)` reaps the run while locked:
        driver.state.withLock {
            $0.sessionState = .screenLocked
            $0.readySidebarIds = ["conv-review-ready"]
            $0.turnStatesByConvId["conv-review-ready"] = .done(
                markdown: "{\"verdict\":\"pass\",\"blocking_issues\":[]}",
                steps: [],
                imageCardCount: 0)
        }
        clock.withLock { $0 += 7_200 }

        _ = await exec.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        _ = await exec.execute(name: "continue", arguments: .object(["action": .string("tick")]))
        #expect(ledger.getRun("job-blind-review-1")?.status == .running)

        // Reset timestamps to pre-sleep (`4_000_000`, 7,200s old) to directly exercise zero-tick deep sleep
        // -> immediate unlock: `tickBackgroundKeeper` MUST harvest ready sidebar runs BEFORE `reapStaleRuns`!
        var preWakeRecord = try #require(ledger.getRun("job-blind-review-1"))
        preWakeRecord.updatedAt = 4_000_000
        preWakeRecord.lastProgressAt = 4_000_000
        try ledger.upsertRun(preWakeRecord)

        driver.state.withLock { $0.sessionState = .active }
        let unlockReport = await exec.pipeline.tickBackgroundKeeper(now: clock.withLock { $0 })
        #expect(unlockReport.harvestedIds.contains("job-blind-review-1"))
        let harvestedReview = try #require(ledger.getRun("job-blind-review-1"))
        #expect(harvestedReview.status == .done)
        #expect(harvestedReview.markdown?.contains("\"verdict\":\"pass\"") == true)
    }

    @Test("P1-6, P2-1 & P2-2: Non-accruing lock-screen lease renewal & >256 selective pendingBindPauses eviction")
    func p1_6_and_p2_nonAccruingLockLeaseRenewalAndSelectivePendingBindEviction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p1-6-lease-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (5_000_000.0, 50_000.0))
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path) }
        let driver = ClosureMockCoreDriver()
        driver.state.withLock { $0.authorizedFolders = auth }
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            nowProvider: { clock.withLock { $0.wall } },
            shouldAutoDrainProvider: { false }
        )

        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-long-lock", runNonce: UUID().uuidString.lowercased(),
            brief: "Active 10m then 4h lock", preferredSlot: "slot-1", authorizedFolders: auth)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-long-lock", conversationId: "conv-long-lock", mode: .task,
                strategy: .slotPack, model: "carbon", status: .running,
                slotId: acq.slotId, leaseId: acq.leaseId, folder: acq.slotPath, workDir: acq.workDir,
                runNonce: acq.runNonce, createdAt: 5_000_000, updatedAt: 5_000_000,
                lastProgressAt: 5_000_000
            ))

        // 1. Run active for 600s (10 minutes) and renew with `accrueActiveTime: true`:
        clock.withLock {
            $0.wall += 600
            $0.up += 600
        }
        ws.renewSlotLease(
            slotId: "slot-1", accrueActiveTime: true, expectedLeaseId: acq.leaseId,
            now: clock.withLock { $0.wall })

        // 2. Lock screen for 4 hours (`14,400s` > `10,800s` 3h active cap!), renewing every 15 minutes
        //    with `accrueActiveTime: false`:
        driver.state.withLock { $0.sessionState = .screenLocked }
        for _ in 0..<16 {
            clock.withLock {
                $0.wall += 900
                $0.up += 900
            }
            _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        }

        // Total wall/uptime elapsed is 15,000s (> 10,800s!), yet `activeLeaseElapsedSeconds` stayed ~600s!
        let slotAfter4hLock = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        let activeElapsed = ws.activeLeaseElapsedSeconds(
            for: slotAfter4hLock, wallNow: clock.withLock { $0.wall }, fallbackCreatedAt: 5_000_000)
        #expect(activeElapsed >= 599.0 && activeElapsed <= 605.0)

        // Unlock and run an active keeper tick: slot MUST NOT be reaped as a 3-hour orphan!
        driver.state.withLock { $0.sessionState = .active }
        clock.withLock {
            $0.wall += 2
            $0.up += 2
        }
        let postUnlockTick = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        #expect(postUnlockTick.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun("job-long-lock")?.status == .running)

        // 3. P2-2: `observePendingBindElapsed` with >256 entries evicts ONLY >3600s stale entries,
        //    preserving recent paused lock-screen accumulators!
        let baseNow = 6_000_000.0
        for idx in 0..<140 {
            _ = pipeline.observePendingBindElapsed(
                runId: "stale-\(idx)", createdAt: baseNow - 5_000, now: baseNow - 4_000, isActive: true)
        }
        // Recent paused run started at `baseNow - 130`, active for 5s, then paused across 120s lock:
        _ = pipeline.observePendingBindElapsed(
            runId: "live-paused-bind", createdAt: baseNow - 130, now: baseNow - 125, isActive: true)
        _ = pipeline.observePendingBindElapsed(
            runId: "live-paused-bind", createdAt: baseNow - 130, now: baseNow - 5, isActive: false)

        // Insert 130 more recent entries to push count > 256 and trigger selective pruning:
        for idx in 0..<130 {
            _ = pipeline.observePendingBindElapsed(
                runId: "recent-\(idx)", createdAt: baseNow - 20, now: baseNow - 2, isActive: true)
        }

        // Resume `live-paused-bind` at `baseNow`: active elapsed must stay ~5s (125s paused preserved!).
        let resumedBindElapsed = pipeline.observePendingBindElapsed(
            runId: "live-paused-bind", createdAt: baseNow - 130, now: baseNow, isActive: true)
        #expect(resumedBindElapsed >= 4.9 && resumedBindElapsed <= 5.1)
    }
}
