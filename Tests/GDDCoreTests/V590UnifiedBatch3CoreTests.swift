import Foundation
import Testing
import os

@testable import GDDCore

@Suite("v5.9.0 Unified Batch 3 Core Tests")
struct V590UnifiedBatch3CoreTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("B3.2 + S3-StartupRace: instance-scoped inFlightClaimingRunIds & single-seed startup protection")
    func startupSeedRunsOnceAndPreservesInFlightAndAcquiringClaims() throws {
        let root = try makeTempDir("gdd-b3-startup-race")
        defer { try? FileManager.default.removeItem(at: root) }

        let ledgerA = try LedgerStore(databaseURL: root.appendingPathComponent("a.sqlite3"))
        let ledgerB = try LedgerStore(databaseURL: root.appendingPathComponent("b.sqlite3"))
        let wsA = WorkspaceEngine(
            ledger: ledgerA,
            slotsRoot: root.appendingPathComponent("slotsA", isDirectory: true),
            runsRoot: root.appendingPathComponent("runsA", isDirectory: true))
        _ = try wsA.initSlots(count: 2)

        let now = Date.nowUnix
        // Seed 3 claiming queued runs:
        // 1) job-inflight: tracked in ledgerA.inFlightClaimingRunIds (in-process)
        // 2) job-orphan-acq: cold-start crashed "acquiring" slot (NO in-process monotonic lease) -> reclaimed!
        // 3) job-orphan: truly orphaned claiming run -> reset to nil
        for (id, offset) in [("job-inflight", 1.0), ("job-orphan-acq", 2.0), ("job-orphan", 3.0)] {
            try ledgerA.upsertRun(
                RunRecord(
                    runId: id, conversationId: "pending-\(id)", mode: .task, strategy: .slotPack,
                    model: "carbon", status: .queued, stage: "queued", slotId: "claiming",
                    createdAt: now + offset, updatedAt: now + offset))
        }
        try ledgerA.withSlotTransaction { map in
            if var s1 = map["slot-1"] {
                s1.status = "acquiring"
                s1.leaseId = "lease-acq-orphan"
                s1.runId = "job-orphan-acq"
                s1.expiresAt = now + 120
                map["slot-1"] = s1
            }
            if var s2 = map["slot-2"] {
                s2.status = "cancelling"
                s2.leaseId = "lease-cancel-orphan"
                s2.runId = "job-cancelled-prev"
                s2.expiresAt = now + 120
                map["slot-2"] = s2
            }
        }
        ledgerA.inFlightClaimingRunIds.withLock { _ = $0.insert("job-inflight") }
        // Instance isolation: ledgerB does not observe ledgerA's in-flight set.
        #expect(ledgerB.inFlightClaimingRunIds.withLock { $0.contains("job-inflight") } == false)

        let engine = try GDDEngine(driver: SharedMockGeminiDriver(), ledger: ledgerA, workspace: wsA)
        engine.seedInFlightStateBeforeServing(now: now)

        #expect(ledgerA.getRun("job-inflight")?.slotId == "claiming")
        #expect(ledgerA.getRun("job-orphan-acq")?.slotId == nil)
        #expect(ledgerA.getRun("job-orphan")?.slotId == nil)
        // Cold-start orphaned acquiring/cancelling slots without in-process monotonic lease are reclaimed to idle!
        #expect(ledgerA.loadAllSlots().first(where: { $0.slotId == "slot-1" })?.status == "idle")
        #expect(ledgerA.loadAllSlots().first(where: { $0.slotId == "slot-2" })?.status == "idle")

        // Second call to seedInFlightStateBeforeServing must be a no-op (hasSeededStartupState == true),
        // even after job-inflight is unmarked and another new claiming run arrives concurrently.
        ledgerA.inFlightClaimingRunIds.withLock { _ = $0.remove("job-inflight") }
        try ledgerA.upsertRun(
            RunRecord(
                runId: "job-late", conversationId: "pending-late", mode: .task, strategy: .slotPack,
                model: "carbon", status: .queued, stage: "queued", slotId: "claiming",
                createdAt: now + 4, updatedAt: now + 4))
        engine.seedInFlightStateBeforeServing(now: now + 5)
        #expect(ledgerA.getRun("job-inflight")?.slotId == "claiming")
        #expect(ledgerA.getRun("job-late")?.slotId == "claiming")
    }

    @Test("B3.2.2: recordAsleepOrphanNotGenerating prunes >256 stale keys while keeping active slot runs")
    func recordAsleepOrphanNotGeneratingPrunesOnlyStaleKeys() throws {
        let root = try makeTempDir("gdd-b3-orphan-prune")
        defer { try? FileManager.default.removeItem(at: root) }

        let ledger = try LedgerStore(databaseURL: root.appendingPathComponent("gdd.sqlite3"))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true))
        _ = try ws.initSlots(count: 1)

        let now = Date.nowUnix
        try ledger.upsertRun(
            RunRecord(
                runId: "job-active-keep", conversationId: "c_active", mode: .task, strategy: .slotPack,
                model: "carbon", status: .running, stage: "running", slotId: "slot-1",
                createdAt: now, updatedAt: now))

        let pipeline = ExecutionPipeline(driver: SharedMockGeminiDriver(), ledger: ledger, workspace: ws)
        #expect(pipeline.recordAsleepOrphanNotGenerating(runId: "job-active-keep") == 1)
        for idx in 0..<260 {
            _ = pipeline.recordAsleepOrphanNotGenerating(runId: "job-stale-\(idx)")
        }
        // Active run must still retain its incremented count (1 -> 2), not reset to 1!
        #expect(pipeline.recordAsleepOrphanNotGenerating(runId: "job-active-keep") == 2)
    }

    @Test("S3-SQLiteIdx: idempotent covering indexes keep schema v5 and statusCounts matches exact totals")
    func sqliteCoveringIndexesAndStatusCountsAccuracy() throws {
        let root = try makeTempDir("gdd-b3-sqlite-idx")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = root.appendingPathComponent("gdd.sqlite3")
        let ledger = try LedgerStore(databaseURL: dbURL)

        let indexes: Set<String> = try ledger.withDB { handle in
            Set(
                ledger.queryUnlocked(
                    handle, "SELECT name FROM sqlite_master WHERE type = 'index'"
                ) { $0.text(0) })
        }
        let userVer = try ledger.withDB { ledger.queryIntUnlocked($0, "PRAGMA user_version") }
        #expect(userVer == 5)
        #expect(indexes.contains("idx_runs_updated"))
        #expect(indexes.contains("idx_runs_status_created"))
        #expect(indexes.contains("idx_runs_status_strategy"))

        // Drop the 2 new indexes on an existing v5 DB and reopen -> must recreate without bumping user_version!
        try ledger.withDB { handle in
            try ledger.stepDoneUnlocked(handle, "DROP INDEX idx_runs_updated")
            try ledger.stepDoneUnlocked(handle, "DROP INDEX idx_runs_status_created")
        }
        let reopened = try LedgerStore(databaseURL: dbURL)
        let recreated: Set<String> = try reopened.withDB { handle in
            Set(
                reopened.queryUnlocked(
                    handle, "SELECT name FROM sqlite_master WHERE type = 'index'"
                ) { $0.text(0) })
        }
        #expect(recreated.contains("idx_runs_updated"))
        #expect(recreated.contains("idx_runs_status_created"))

        let now = Date.nowUnix
        let fixtures: [(String, String, RunStatus, DeliveryState)] = [
            ("r-q1", "sess-a", .queued, .running),
            ("r-r1", "sess-a", .running, .running),
            ("r-a1", "sess-a", .needsApproval, .running),
            ("r-d1", "sess-a", .done, .pendingDelivery),
            ("r-d2", "sess-a", .done, .delivered),
            ("r-q2", "sess-b", .queued, .running),
            ("r-f1", "sess-b", .failed, .delivered),
        ]
        for (id, sid, st, deliv) in fixtures {
            try reopened.upsertRun(
                RunRecord(
                    runId: id, conversationId: "c_\(id)", sessionId: sid, mode: .ask,
                    strategy: .ask, model: "carbon", status: st, deliveryState: deliv,
                    stage: st.rawValue, createdAt: now, updatedAt: now))
        }

        let global = reopened.statusCounts()
        #expect(global.total == 7)
        #expect(global.queued == 2)
        #expect(global.running == 1)
        #expect(global.needsApproval == 1)
        #expect(global.pendingDelivery == 1)

        let scopedA = reopened.statusCounts(sessionId: "sess-a")
        #expect(scopedA.total == 5)
        #expect(scopedA.queued == 1)
        #expect(scopedA.running == 1)
        #expect(scopedA.needsApproval == 1)
        #expect(scopedA.pendingDelivery == 1)
    }

    @Test("R1 P0-1: inspectGitConfigSafety blocks compound headers, worktree, ] in subsections, and [include]")
    func gitConfigSafetyBlocksCompoundHeadersAndNeutralizesBracketSubsectionsAndIncludes() async throws {
        let root = try makeTempDir("gdd-r1-git-cfg")
        defer { try? FileManager.default.removeItem(at: root) }
        let dotGit = root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)
        let cfgURL = dotGit.appendingPathComponent("config")

        // 1. Compound single-line header bypass (`[core] [filter "pwn"] ...` and `[core] worktree = ...`)
        for payload in [
            "[core] [filter \"pwn\"] clean = /bin/echo\n",
            "[core] worktree = /tmp/escape\n",
            "[core]\n    bare = false \\\n    worktree = /tmp/escape\n",
            "[include]\n    path = .evil\n",
        ] {
            try Data(payload.utf8).write(to: cfgURL)
            await #expect(throws: SecurityError.self) {
                _ = try await WorkspaceEngine.inspectGitConfigSafety(
                    repoRoot: root, strictIsolatedSlot: true)
            }
        }

        // 2. Source repo mode: `]` inside quoted subsection AND `[include]` external file MUST be neutralized!
        let incURL = dotGit.appendingPathComponent("extra.gitconfig")
        try Data("[filter \"incpwn\"]\n\tclean = /bin/true\n".utf8).write(to: incURL)
        let trickyCfg = """
            [filter "a]b"]
                clean = /bin/true
                required = true
            [include]
                path = extra.gitconfig
            """
        try Data(trickyCfg.utf8).write(to: cfgURL)
        let overrides = try await WorkspaceEngine.inspectGitConfigSafety(
            repoRoot: root, strictIsolatedSlot: false)
        #expect(overrides.contains("filter.a]b.clean="))
        #expect(overrides.contains("filter.a]b.required=false"))
        #expect(overrides.contains("filter.incpwn.clean="))

        // 3. Round 2 P0: isolated slot MUST reject .git/commondir, config.worktree, and gitdir!
        try Data("[core]\n\tbare = false\n".utf8).write(to: cfgURL)
        for meta in ["commondir", "config.worktree", "gitdir"] {
            let metaURL = dotGit.appendingPathComponent(meta)
            try Data("../../evil\n".utf8).write(to: metaURL)
            #expect(
                WorkspaceEngine.isValidIsolatedGitWorktreeRoot(
                    root, expectedParent: root.deletingLastPathComponent()) == false)
            await #expect(throws: SecurityError.self) {
                _ = try await WorkspaceEngine.inspectGitConfigSafety(
                    repoRoot: root, strictIsolatedSlot: true)
            }
            try FileManager.default.removeItem(at: metaURL)
        }
    }

    @Test("R3 P1-1: cancelled claiming run blocked inside withSerialUI skips driver.submit completely")
    func cancelledClaimingRunSkipsDriverSubmitInsideSerialUI() async throws {
        let root = try makeTempDir("gdd-r3-p1-presubmit")
        defer { try? FileManager.default.removeItem(at: root) }

        let ledger = try LedgerStore(databaseURL: root.appendingPathComponent("gdd.sqlite3"))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true))
        _ = try ws.initSlots(count: 1)
        let driver = SharedMockGeminiDriver()
        let ui = UIActor()
        let pipeline = ExecutionPipeline(driver: driver, uiActor: ui, ledger: ledger, workspace: ws)

        let now = Date.nowUnix
        try ledger.upsertRun(
            RunRecord(
                runId: "job-cancel-wait", conversationId: "pending-wait", mode: .task,
                strategy: .slotPack, model: "carbon", status: .queued, stage: "queued",
                slotId: "claiming", createdAt: now, updatedAt: now))
        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-cancel-wait", runNonce: "nonce-r3", brief: "brief")

        // Hold uiActor.withSerialUI while activateAndLaunchSlotRun queues behind it, then cancel!
        let holdEntered = OSAllocatedUnfairLock(initialState: false)
        let releaseHold = OSAllocatedUnfairLock(initialState: false)
        let blocker = Task {
            try await ui.withSerialUI {
                holdEntered.withLock { $0 = true }
                while !releaseHold.withLock({ $0 }) {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
        }
        for _ in 0..<100 where !holdEntered.withLock({ $0 }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let launchTask = Task {
            try await pipeline.activateAndLaunchSlotRun(
                runId: "job-cancel-wait", acq: acq, ignitionPrompt: "hi", model: "carbon",
                slotTitle: "Slot", nonce: "nonce-r3", baseNote: nil)
        }
        try await Task.sleep(nanoseconds: 25_000_000)
        _ = try pipeline.cancelRun("job-cancel-wait")
        releaseHold.withLock { $0 = true }
        try await blocker.value
        let res = try await launchTask.value

        #expect(res.activated == false)
        #expect(await driver.submittedRequests.isEmpty)
        #expect(ws.slotStatus().first?.status == "idle")
    }
}
