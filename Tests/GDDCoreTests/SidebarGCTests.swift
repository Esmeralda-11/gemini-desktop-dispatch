import Foundation
import GDDCore
import Testing

private actor GCMockDriver: GeminiDriving {
    var outcomesByConvId: [String: SidebarDeletionOutcome] = [:]
    var deletedCalls: [String] = []
    var deferBackgroundCleanup = false
    var frontmost = false

    func setOutcomes(_ map: [String: SidebarDeletionOutcome]) { outcomesByConvId = map }
    func setDeferBackgroundCleanup(_ flag: Bool) { deferBackgroundCleanup = flag }
    func setFrontmost(_ flag: Bool) { frontmost = flag }
    func recordedDeleteCalls() -> [String] { deletedCalls }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
    }
    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(conversation: ConversationRef(id: "c_gc_mock"), appliedModel: request.model)
    }
    func read(_ conv: ConversationRef) async throws -> TurnState {
        .done(markdown: "ok", steps: [])
    }
    func isGeminiWindowFrontmost() async -> Bool { frontmost }
    func shouldDeferBackgroundSidebarCleanup() async -> Bool { deferBackgroundCleanup }

    func deleteManagedConversation(_ convId: String) async -> Bool {
        await deleteManagedConversationDetailed(convId) == .deleted
    }

    func deleteManagedConversationDetailed(_ convId: String) async -> SidebarDeletionOutcome {
        deletedCalls.append(convId)
        return outcomesByConvId[convId] ?? .deleted
    }
}

@Suite("Tiered Sidebar Auto-GC Policy, Manual gdd gc CLI & Guardrails")
struct SidebarGCTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let url = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test(
        "Pure SidebarGCPlanner enforces 30m task/ask TTL, 24h+15 image shield, active/pending/cleaned guards, and env"
    )
    func purePolicyTruthTable() {
        let now: Double = 1_800_000_000
        var runs: [RunRecord] = [
            // Eligible task & ask (>= 30m, terminal, delivered)
            RunRecord(
                runId: "r-task-old", conversationId: "c_task_old", title: "Old Task",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: now - 3600, updatedAt: now - 2400),
            RunRecord(
                runId: "r-ask-old", conversationId: "c_ask_old", title: "Old Ask",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 2000, updatedAt: now - 1900),
            // Within 30m TTL -> protected
            RunRecord(
                runId: "r-task-fresh", conversationId: "c_task_fresh",
                mode: .task, strategy: .slotGit, status: .done, deliveryState: .delivered,
                createdAt: now - 1200, updatedAt: now - 600),
            // Active / needsApproval / pendingDelivery -> strictly protected
            RunRecord(
                runId: "r-active-done", conversationId: "c_mixed_active",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 7200, updatedAt: now - 7200),
            RunRecord(
                runId: "r-active-run", conversationId: "c_mixed_active",
                mode: .ask, strategy: .ask, status: .running, deliveryState: .running,
                createdAt: now - 10, updatedAt: now - 10),
            RunRecord(
                runId: "r-approval", conversationId: "c_approval",
                mode: .task, strategy: .slotPack, status: .needsApproval, deliveryState: .running,
                createdAt: now - 7200, updatedAt: now - 7200),
            RunRecord(
                runId: "r-pending-deliv", conversationId: "c_pending_deliv",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery,
                createdAt: now - 7200, updatedAt: now - 7200),
            // Already cleaned -> skipped to avoid retry loop
            RunRecord(
                runId: "r-cleaned", conversationId: "c_already_cleaned",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 7200, updatedAt: now - 7200,
                sidebarCleanedAt: now - 100, sidebarCleanupState: "deleted"),
            // Non-managed / temp / pending IDs -> ignored
            RunRecord(
                runId: "r-pending-id", conversationId: "pending-abc",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 7200, updatedAt: now - 7200),
            RunRecord(
                runId: "r-temp", conversationId: "c_temp_ignore",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                isTemporary: true, createdAt: now - 7200, updatedAt: now - 7200),
        ]

        // Seed 17 old (>24h) ask_image conversations: newest 15 MUST stay protected, oldest 2 eligible!
        for i in 1...17 {
            let age = 90_000.0 + Double(i) * 100.0
            runs.append(
                RunRecord(
                    runId: "r-img-\(i)", conversationId: String(format: "c_img_%02d", i),
                    mode: .ask, strategy: .askImage, status: .done, deliveryState: .delivered,
                    createdAt: now - age, updatedAt: now - age))
        }
        // Add a fresh text followup onto the oldest image conv (c_img_17): refreshes cooldown + keeps image class!
        runs.append(
            RunRecord(
                runId: "r-img-17-followup", conversationId: "c_img_17",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 300, updatedAt: now - 300))

        let cfg = SidebarGCConfig()
        let autoPlan = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg, request: SidebarGCRequest(), isBackgroundAuto: true)
        // Newest-eligible-first (DESC, matching Gemini.app top-down sidebar), capped at 3:
        // c_img_17 became newest due to followup -> newest 15 (c_img_17 + c_img_01..14) protected,
        // leaving 4 eligible: c_ask_old (-1900s), c_task_old (-2400s), c_img_15 (-91500s), c_img_16 (-91600s).
        #expect(autoPlan.candidates.map(\.conversationId) == ["c_ask_old", "c_task_old", "c_img_15"])
        #expect(autoPlan.totalEligibleBeforeLimit == 4)
        #expect(autoPlan.skippedActiveCount == 2)
        #expect(autoPlan.skippedPendingDeliveryCount == 1)
        #expect(autoPlan.skippedProtectedImageCount == 15)
        #expect(autoPlan.skippedWithinTTLCount == 1)
        #expect(autoPlan.alreadyCleanedCount == 1)

        // GDD_AUTO_GC=0 disables background auto-GC, while manual gdd gc still sees candidates.
        let disabledCfg = SidebarGCConfig.fromEnvironment(["GDD_AUTO_GC": "0"])
        #expect(disabledCfg.enabled == false)
        let disabledAuto = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: disabledCfg, request: SidebarGCRequest(), isBackgroundAuto: true)
        #expect(disabledAuto.candidates.isEmpty)
        let manualWhileDisabled = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: disabledCfg, request: SidebarGCRequest(), isBackgroundAuto: false)
        #expect(manualWhileDisabled.candidates.count == 4)

        // Legacy GDD_AUTO_DELETE_MANAGED_ASK=1 maps ask TTL to 0s without reducing task/image TTL.
        let legacyCfg = SidebarGCConfig.fromEnvironment(["GDD_AUTO_DELETE_MANAGED_ASK": "1"])
        #expect(legacyCfg.askTTLSeconds == 0)
        #expect(legacyCfg.taskTTLSeconds == 1800)
        #expect(legacyCfg.imageTTLSeconds == 86_400)

        // Manual --older-than 0s WITHOUT --include-images STILL protects ask_image 24h + latest 15!
        let manualZeroNoImg = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg,
            request: SidebarGCRequest(olderThanSeconds: 0, includeImages: false), isBackgroundAuto: false)
        #expect(manualZeroNoImg.candidates.contains(where: { $0.conversationId == "c_task_fresh" }))
        #expect(!manualZeroNoImg.candidates.contains(where: { $0.conversationId == "c_img_01" }))
        #expect(manualZeroNoImg.skippedProtectedImageCount == 15)

        // Manual --older-than 0s WITH --include-images unlocks eligible images (still protecting active/pending).
        let manualZeroWithImg = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg,
            request: SidebarGCRequest(olderThanSeconds: 0, includeImages: true), isBackgroundAuto: false)
        #expect(manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_img_01" }))
        #expect(manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_img_17" }))
        #expect(!manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_mixed_active" }))
        #expect(!manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_pending_deliv" }))
    }

    @Test("Duration parser and gdd gc CLI parser validate all flags and reject malformed input")
    func cliAndDurationParser() throws {
        #expect(SidebarGCPlanner.parseDuration("0s") == 0)
        #expect(SidebarGCPlanner.parseDuration("30m") == 1800)
        #expect(SidebarGCPlanner.parseDuration("2h") == 7200)
        #expect(SidebarGCPlanner.parseDuration("24h") == 86_400)
        #expect(SidebarGCPlanner.parseDuration("7d") == 604_800)
        #expect(SidebarGCPlanner.parseDuration("-5m") == nil)
        #expect(SidebarGCPlanner.parseDuration("abc") == nil)
        #expect(SidebarGCPlanner.parseDuration("10w") == nil)

        let parsed = try SidebarGCCLIParser.parse(args: [
            "--dry-run", "--older-than", "2h", "--include-images", "--limit=12",
            "--state-dir=/tmp/gdd-custom", "--socket", "/tmp/gdd-custom.sock", "--json",
        ])
        #expect(parsed.request.dryRun == true)
        #expect(parsed.request.olderThanSeconds == 7200)
        #expect(parsed.request.includeImages == true)
        #expect(parsed.request.limit == 12)
        #expect(parsed.stateDirPath == "/tmp/gdd-custom")
        #expect(parsed.socketPath == "/tmp/gdd-custom.sock")
        #expect(parsed.resolvedStateDirURL?.path == "/tmp/gdd-custom")
        #expect(parsed.json == true)
        #expect(parsed.help == false)

        let sockOnly = try SidebarGCCLIParser.parse(args: ["--dry-run", "--socket", "/var/gdd-alt/gdd.sock"])
        #expect(sockOnly.resolvedStateDirURL?.path == "/var/gdd-alt")

        #expect(throws: Error.self) { _ = try SidebarGCCLIParser.parse(args: ["--older-than", "bad"]) }
        #expect(throws: Error.self) { _ = try SidebarGCCLIParser.parse(args: ["--limit", "0"]) }
        #expect(throws: Error.self) { _ = try SidebarGCCLIParser.parse(args: ["--unknown"]) }
    }

    @Test(
        "Keeper rate-limits auto-GC <=3/tick, preserves updatedAt, handles notVisibleInSidebar, and dry-run does 0 AX"
    )
    func keeperExecutionDryRunAndDaemonRPC() async throws {
        let root = try makeTempDir("gdd-sidebar-gc-exec")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let driver = GCMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let baseNow = Date().timeIntervalSince1970
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws,
            profileStateDir: stateDir, slotsRoot: slotsRoot)
        let pipeline = exec.pipeline
        let engine = GDDEngine(executor: exec)
        let client = DaemonClient.inMemory(engine: engine)

        // Seed 5 expired managed runs + 1 out-of-viewport + 1 absent-from-full-sidebar.
        for i in 1...5 {
            let ts = baseNow - 5000.0 + Double(i) * 10.0
            try ledger.upsertRun(
                RunRecord(
                    runId: "job-gc-\(i)", conversationId: "c_gc_\(i)", title: "Task \(i)",
                    mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                    createdAt: ts, updatedAt: ts))
        }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-gc-notvis", conversationId: "c_gc_notvis",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: baseNow - 8000, updatedAt: baseNow - 8000))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-gc-missing", conversationId: "c_gc_missing",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: baseNow - 7000, updatedAt: baseNow - 7000))
        await driver.setOutcomes([
            "c_gc_notvis": .notVisibleInSidebar,
            "c_gc_missing": .absentFromFullSidebar,
        ])

        // 1. DaemonClient dry-run performs ZERO AX calls and mutates ZERO records.
        let dryOut = await client.gc(SidebarGCRequest(dryRun: true))
        #expect(dryOut.isError == false)
        #expect(dryOut.payload["dry_run"]?.boolValue == true)
        #expect(dryOut.payload["candidate_count"]?.intValue == 7)
        #expect(dryOut.payload["personal_chats_untouched"]?.boolValue == true)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 2. Guardrail yield: when user is active in Gemini, background auto-GC deletes 0.
        await driver.setDeferBackgroundCleanup(true)
        let yieldTick = await pipeline.tickBackgroundKeeper(now: baseNow)
        #expect(yieldTick.gcDeletedIds.isEmpty)
        #expect(await driver.recordedDeleteCalls().isEmpty)
        await driver.setDeferBackgroundCleanup(false)

        // 3. First active tick processes newest 3 eligible candidates (top-down sidebar order):
        //    c_gc_5, c_gc_4, c_gc_3 (deleted -> marked "deleted", updatedAt preserved!).
        let tick1 = await pipeline.tickBackgroundKeeper(now: baseNow)
        #expect(tick1.shortCircuited == false)
        #expect(tick1.gcDeletedIds == ["c_gc_5", "c_gc_4", "c_gc_3"])
        let rec5 = try #require(ledger.getRun("job-gc-5"))
        #expect(rec5.sidebarCleanupState == "deleted")
        #expect(rec5.updatedAt == baseNow - 5000.0 + 50.0)

        // 4. Second tick processes next 3: c_gc_2, c_gc_1 (deleted) and c_gc_missing (marked "missing").
        let tick2 = await pipeline.tickBackgroundKeeper(now: baseNow + 60)
        #expect(tick2.gcDeletedIds == ["c_gc_2", "c_gc_1"])
        let recMissing = try #require(ledger.getRun("job-gc-missing"))
        #expect(recMissing.sidebarCleanupState == "missing")

        // 5. Third tick hits c_gc_notvis (notVisible -> NOT marked cleaned, 15m backoff).
        let tick3 = await pipeline.tickBackgroundKeeper(now: baseNow + 120)
        #expect(tick3.gcDeletedIds.isEmpty)
        let recNotVis = try #require(ledger.getRun("job-gc-notvis"))
        #expect(recNotVis.sidebarCleanedAt == nil)

        // 6. Fourth tick short-circuits with ZERO extra AX calls (c_gc_notvis still backed off!).
        let beforeIdleCalls = await driver.recordedDeleteCalls().count
        let tick4 = await pipeline.tickBackgroundKeeper(now: baseNow + 180)
        #expect(tick4.shortCircuited == true)
        #expect(await driver.recordedDeleteCalls().count == beforeIdleCalls)

        // 7. Manual gdd gc RPC honestly reports c_gc_notvis in not_visible_in_sidebar without fabricating deletion.
        let manualOut = await client.gc(SidebarGCRequest(dryRun: false))
        #expect(manualOut.isError == false)
        #expect(manualOut.payload["not_visible_in_sidebar_count"]?.intValue == 1)
        #expect(manualOut.payload["deleted_count"]?.intValue == 0)
        #expect(ledger.getRun("job-gc-notvis")?.sidebarCleanedAt == nil)

        // 8. Verify MCP tool surface stays strictly 3 tools and < 7.5KB.
        #expect(Tools.definitions.count == 3)
        let schemaBytes = try JSONEncoder().encode(Tools.definitions).count
        #expect(schemaBytes < 7500)
    }

    @Test("R5 P1-1 & P2-3: failed/cancelled runs pass GC safety without starving done runs, and GLOB excludes conv-*")
    func failedCancelledGCNoStarvationAndGlobFilter() async throws {
        let root = try makeTempDir("gdd-gc-r5-p11")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let driver = GCMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let now = Date().timeIntervalSince1970
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws,
            profileStateDir: stateDir, slotsRoot: slotsRoot)
        let pipeline = exec.pipeline

        // Seed 3 expired failed/cancelled chats older than 1 expired done chat, plus a non-c_ row.
        for i in 1...3 {
            let st: RunStatus = (i == 2) ? .cancelled : .failed
            try ledger.upsertRun(
                RunRecord(
                    runId: "job-term-\(i)", conversationId: "c_term_\(i)",
                    mode: .ask, strategy: .ask, status: st, deliveryState: .running,
                    createdAt: now - 6000 + Double(i), updatedAt: now - 6000 + Double(i)))
        }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-done-after", conversationId: "c_done_after",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: now - 4000, updatedAt: now - 4000))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-non-c", conversationId: "conv-not-managed",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 9000, updatedAt: now - 9000))

        #expect(ledger.isManagedConversationSafeForGC("c_term_1") == true)
        #expect(ledger.isManagedConversationSafeForGC("c_term_2") == true)
        #expect(!ledger.listAllManagedSidebarRuns().contains(where: { $0.conversationId == "conv-not-managed" }))

        let tick1 = await pipeline.tickBackgroundKeeper(now: now)
        #expect(tick1.gcDeletedIds == ["c_done_after", "c_term_3", "c_term_2"])
        let tick2 = await pipeline.tickBackgroundKeeper(now: now + 60)
        #expect(tick2.gcDeletedIds == ["c_term_1"])
        let tick3 = await pipeline.tickBackgroundKeeper(now: now + 120)
        #expect(tick3.shortCircuited == true)
    }
}
