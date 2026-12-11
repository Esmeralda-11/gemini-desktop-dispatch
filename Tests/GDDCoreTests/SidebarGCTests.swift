import Foundation
import GDDCore
import Testing

private actor GCMockDriver: GeminiDriving {
    var outcomesByConvId: [String: SidebarDeletionOutcome] = [:]
    var deletedCalls: [String] = []
    var markedReadCalls: [String] = []
    var sidebarDescriptions: [String: String] = [:]
    var deferBackgroundCleanup = false
    var frontmost = false
    var hidIdleSeconds: Double? = 600.0
    var unparkedOnMainWithStage = false
    var deleteDelayNanoseconds: UInt64 = 0

    func setOutcomes(_ map: [String: SidebarDeletionOutcome]) { outcomesByConvId = map }
    func setSidebarDescriptions(_ map: [String: String]) { sidebarDescriptions = map }
    func setDeferBackgroundCleanup(_ flag: Bool) { deferBackgroundCleanup = flag }
    func setFrontmost(_ flag: Bool) { frontmost = flag }
    func setHIDIdleSeconds(_ val: Double?) { hidIdleSeconds = val }
    func setUnparkedOnMainWithStage(_ flag: Bool) { unparkedOnMainWithStage = flag }
    func setDeleteDelayNanoseconds(_ ns: UInt64) { deleteDelayNanoseconds = ns }
    func recordedDeleteCalls() -> [String] { deletedCalls }
    func recordedMarkReadCalls() -> [String] { markedReadCalls }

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
    func systemHIDIdleSeconds() async -> Double? { hidIdleSeconds }
    func isWindowUnparkedOnMainWithStageEnabled() async -> Bool { unparkedOnMainWithStage }
    func shouldDeferBackgroundSidebarCleanup() async -> Bool { deferBackgroundCleanup }

    func readSidebarConversationDescription(_ convId: String) async -> String? {
        sidebarDescriptions[convId]
    }

    func listUnreadSidebarConversationIds() async -> [String] {
        sidebarDescriptions.filter { UnreadSidebarInspector.hasUnreadReadySuffix($0.value) }.map(\.key).sorted()
    }

    func markSidebarConversationAsRead(_ convId: String) async -> Bool {
        await markSidebarConversationAsRead(convId, shouldAbort: nil)
    }

    func markSidebarConversationAsRead(
        _ convId: String, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        if let shouldAbort, await shouldAbort() { return false }
        markedReadCalls.append(convId)
        if let desc = sidebarDescriptions[convId] {
            sidebarDescriptions[convId] = desc.replacingOccurrences(of: "，准备就绪", with: "")
        }
        return true
    }

    func deleteManagedConversation(_ convId: String) async -> Bool {
        await deleteManagedConversationDetailed(convId, shouldAbort: nil) == .deleted
    }

    func deleteManagedConversationDetailed(_ convId: String) async -> SidebarDeletionOutcome {
        await deleteManagedConversationDetailed(convId, shouldAbort: nil)
    }

    func deleteManagedConversationDetailed(
        _ convId: String, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarDeletionOutcome {
        if deleteDelayNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: deleteDelayNanoseconds)
            } catch {
                return .yieldedOrFailed
            }
        }
        if Task.isCancelled { return .yieldedOrFailed }
        if let shouldAbort, await shouldAbort() { return .yieldedOrFailed }
        deletedCalls.append(convId)
        return outcomesByConvId[convId] ?? .deleted
    }
}

@Suite("Unified Auto-GC: Disk Snapshots, Slow-Drip Idle Sidebar Flow, Preemption & CLI")
struct SidebarGCTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let url = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeSizedDir(
        at url: URL, fileName: String = "blob.bin", bytes: Int, mtime: Double
    ) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let fileURL = url.appendingPathComponent(fileName)
        try Data(repeating: 0x5A, count: bytes).write(to: fileURL)
        let date = Date(timeIntervalSince1970: mtime)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test(
        "Pure SidebarGCPlanner enforces 30m TTL, 24h+15 image shield, 1/tick slow-drip default, and env overrides"
    )
    func purePolicyTruthTable() {
        let now: Double = 1_800_000_000
        var runs: [RunRecord] = [
            RunRecord(
                runId: "r-task-old", conversationId: "c_task_old", title: "Old Task",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: now - 3600, updatedAt: now - 2400),
            RunRecord(
                runId: "r-ask-old", conversationId: "c_ask_old", title: "Old Ask",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 2000, updatedAt: now - 1900),
            RunRecord(
                runId: "r-task-fresh", conversationId: "c_task_fresh",
                mode: .task, strategy: .slotGit, status: .done, deliveryState: .delivered,
                createdAt: now - 1200, updatedAt: now - 600),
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
            RunRecord(
                runId: "r-cleaned", conversationId: "c_already_cleaned",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 7200, updatedAt: now - 7200,
                sidebarCleanedAt: now - 100, sidebarCleanupState: "deleted"),
            RunRecord(
                runId: "r-pending-id", conversationId: "pending-abc",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 7200, updatedAt: now - 7200),
            RunRecord(
                runId: "r-non-c-prefix", conversationId: "legacy-old-id",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 7200, updatedAt: now - 7200),
        ]

        for i in 1...17 {
            let age = 90_000.0 + Double(i) * 100.0
            runs.append(
                RunRecord(
                    runId: "r-img-\(i)", conversationId: String(format: "c_img_%02d", i),
                    mode: .ask, strategy: .askImage, status: .done, deliveryState: .delivered,
                    createdAt: now - age, updatedAt: now - age))
        }
        runs.append(
            RunRecord(
                runId: "r-img-17-followup", conversationId: "c_img_17",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 300, updatedAt: now - 300))

        let cfg = SidebarGCConfig()
        #expect(cfg.backgroundMaxDeletesPerTick == 1)
        #expect(cfg.backgroundIdleSeconds == 300)
        #expect(cfg.backgroundCooldownSeconds == 60)
        #expect(cfg.unreadClearIdleSeconds == 10)

        let autoPlan = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg, request: SidebarGCRequest(), isBackgroundAuto: true)
        // Constant slow-drip faucet: strictly 1 candidate per background tick (newest-eligible-first).
        #expect(autoPlan.candidates.map(\.conversationId) == ["c_ask_old"])
        #expect(autoPlan.totalEligibleBeforeLimit == 4)
        #expect(autoPlan.skippedActiveCount == 2)
        #expect(autoPlan.skippedPendingDeliveryCount == 1)
        #expect(autoPlan.skippedProtectedImageCount == 15)
        #expect(autoPlan.skippedWithinTTLCount == 1)
        #expect(autoPlan.alreadyCleanedCount == 1)

        // Disabled background auto-GC config still allows manual `gdd gc` to see all 4 candidates.
        let disabledCfg = SidebarGCConfig(enabled: false)
        #expect(disabledCfg.enabled == false)
        let disabledAuto = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: disabledCfg, request: SidebarGCRequest(), isBackgroundAuto: true)
        #expect(disabledAuto.candidates.isEmpty)
        let manualWhileDisabled = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: disabledCfg, request: SidebarGCRequest(), isBackgroundAuto: false)
        #expect(manualWhileDisabled.candidates.map(\.conversationId) == [
            "c_ask_old", "c_task_old", "c_img_15", "c_img_16",
        ])

        // JSON decode of partial `SidebarGCConfig` honors tuned overrides and fills omitted defaults.
        let tunedJSON = Data(
            #"{"idle_seconds":600,"cooldown_seconds":45,"unread_clear_idle_seconds":15,"ask_ttl_seconds":0}"#.utf8)
        let tunedCfg = (try? JSONDecoder().decode(SidebarGCConfig.self, from: tunedJSON)) ?? SidebarGCConfig()
        #expect(tunedCfg.backgroundIdleSeconds == 600)
        #expect(tunedCfg.backgroundCooldownSeconds == 45)
        #expect(tunedCfg.unreadClearIdleSeconds == 15)
        #expect(tunedCfg.askTTLSeconds == 0)
        #expect(tunedCfg.taskTTLSeconds == 1800)
        #expect(tunedCfg.imageTTLSeconds == 86_400)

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

    @Test("Duration parser, gdd gc CLI parser, and dynamic RPC timeout scaling validate inputs")
    func cliAndDurationParser() throws {
        #expect(SidebarGCPlanner.parseDuration("0s") == 0)
        #expect(SidebarGCPlanner.parseDuration("30m") == 1800)
        #expect(SidebarGCPlanner.parseDuration("2h") == 7200)
        #expect(SidebarGCPlanner.parseDuration("24h") == 86_400)
        #expect(SidebarGCPlanner.parseDuration("7d") == 604_800)
        #expect(SidebarGCPlanner.parseDuration("-5m") == nil)
        #expect(SidebarGCPlanner.parseDuration("abc") == nil)
        #expect(SidebarGCPlanner.parseDuration("10w") == nil)

        #expect(RunSnapshotGCConfig.parseByteSize("4GB") == 4_294_967_296)
        #expect(RunSnapshotGCConfig.parseByteSize("512MB") == 536_870_912)
        #expect(RunSnapshotGCConfig.parseByteSize("2048") == 2048)
        #expect(RunSnapshotGCConfig.parseByteSize("bad") == nil)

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

        // Dynamic timeout scaling for large manual batches (e.g. --limit 50 >= 430s).
        let t50 = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .gc, toolName: "gc", arguments: SidebarGCRequest(dryRun: false, limit: 50).toJSON(),
            baseTimeoutMs: 10_000)
        #expect(t50 == 430_000)
        let tDry = DaemonClient.resolveEffectiveTimeoutMilliseconds(
            method: .gc, toolName: "gc", arguments: SidebarGCRequest(dryRun: true, limit: 50).toJSON(),
            baseTimeoutMs: 10_000)
        #expect(tDry == 30_000)
    }

    @Test("RunSnapshotGC enforces 24h completed TTL, 72h partial TTL, 4GB cap, active protection, and symlink safety")
    func diskSnapshotGCEngine() throws {
        let root = try makeTempDir("gdd-disk-snap-gc")
        defer { try? FileManager.default.removeItem(at: root) }
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside-secret", isDirectory: true)
        try FileManager.default.createDirectory(at: runsRoot, withIntermediateDirectories: true)
        try writeSizedDir(at: outsideDir, fileName: "keep.txt", bytes: 2048, mtime: 1_700_000_000)

        let now: Double = 1_800_000_000
        let age25h = now - 90_000
        let age48h = now - 172_800
        let age75h = now - 270_000
        let age5h = now - 18_000
        let age2h = now - 7_200
        let age10m = now - 600

        // 1. Completed run > 24h: heavy `primary/` & `build/` MUST be deleted; `outputs/` & `changes.patch` MUST stay!
        let doneDir = runsRoot.appendingPathComponent("job-done-old", isDirectory: true)
        try writeSizedDir(at: doneDir.appendingPathComponent("primary"), bytes: 32_768, mtime: age25h)
        try writeSizedDir(at: doneDir.appendingPathComponent("build"), bytes: 16_384, mtime: age25h)
        try writeSizedDir(
            at: doneDir.appendingPathComponent("outputs"), fileName: "REPORT.md", bytes: 512, mtime: age25h)
        try Data("diff --git".utf8).write(to: doneDir.appendingPathComponent("changes.patch"))

        // 2. Failed resumable run at 48h (< 72h): `partial-attempt-1` MUST stay!
        let fail48Dir = runsRoot.appendingPathComponent("job-fail-48h", isDirectory: true)
        try writeSizedDir(at: fail48Dir.appendingPathComponent("partial-attempt-1"), bytes: 32_768, mtime: age48h)

        // 3. Failed resumable run at 75h (>= 72h): `partial-attempt-1` MUST be deleted!
        let fail75Dir = runsRoot.appendingPathComponent("job-fail-75h", isDirectory: true)
        try writeSizedDir(at: fail75Dir.appendingPathComponent("partial-attempt-1"), bytes: 32_768, mtime: age75h)

        // 4. Active running run (> 72h old mtime): MUST NEVER be deleted!
        let activeDir = runsRoot.appendingPathComponent("job-active", isDirectory: true)
        try writeSizedDir(at: activeDir.appendingPathComponent("primary"), bytes: 32_768, mtime: age75h)

        // 5. Recent completed runs (5h & 2h & 10m) to test capacity cap eviction order + 1h minProtectAge!
        let capOldDir = runsRoot.appendingPathComponent("job-cap-5h", isDirectory: true)
        try writeSizedDir(at: capOldDir.appendingPathComponent("primary"), bytes: 65_536, mtime: age5h)
        let capMidDir = runsRoot.appendingPathComponent("job-cap-2h", isDirectory: true)
        try writeSizedDir(at: capMidDir.appendingPathComponent("primary"), bytes: 65_536, mtime: age2h)
        let freshDir = runsRoot.appendingPathComponent("job-fresh-10m", isDirectory: true)
        try writeSizedDir(at: freshDir.appendingPathComponent("primary"), bytes: 65_536, mtime: age10m)

        // 6. Symlink trap inside runs/<runId>/primary pointing outside runsRoot: MUST NEVER be followed or deleted!
        let symRunDir = runsRoot.appendingPathComponent("job-symlink-trap", isDirectory: true)
        try FileManager.default.createDirectory(at: symRunDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symRunDir.appendingPathComponent("primary"), withDestinationURL: outsideDir)

        let runsById: [String: RunRecord] = [
            "job-done-old": RunRecord(
                runId: "job-done-old", conversationId: "c_1", mode: .task, strategy: .slotGit,
                status: .done, deliveryState: .delivered, createdAt: age25h, updatedAt: age25h),
            "job-fail-48h": RunRecord(
                runId: "job-fail-48h", conversationId: "c_2", mode: .task, strategy: .slotGit,
                status: .failed, deliveryState: .running, createdAt: age48h, updatedAt: age48h),
            "job-fail-75h": RunRecord(
                runId: "job-fail-75h", conversationId: "c_3", mode: .task, strategy: .slotGit,
                status: .failed, deliveryState: .running, createdAt: age75h, updatedAt: age75h),
            "job-active": RunRecord(
                runId: "job-active", conversationId: "c_4", mode: .task, strategy: .slotGit,
                status: .running, deliveryState: .running, createdAt: age75h, updatedAt: age75h),
            "job-cap-5h": RunRecord(
                runId: "job-cap-5h", conversationId: "c_5", mode: .task, strategy: .slotPack,
                status: .done, deliveryState: .delivered, createdAt: age5h, updatedAt: age5h),
            "job-cap-2h": RunRecord(
                runId: "job-cap-2h", conversationId: "c_6", mode: .task, strategy: .slotPack,
                status: .done, deliveryState: .delivered, createdAt: age2h, updatedAt: age2h),
            "job-fresh-10m": RunRecord(
                runId: "job-fresh-10m", conversationId: "c_7", mode: .task, strategy: .slotPack,
                status: .done, deliveryState: .delivered, createdAt: age10m, updatedAt: age10m),
        ]

        // Cap set tight enough to force eviction of job-cap-5h (oldest completed > 1h) while keeping
        // job-active, job-fresh-10m (< 1h protect), and job-fail-48h (resumable partial lower eviction priority).
        let cfg = RunSnapshotGCConfig(
            enabled: true, completedTTLSeconds: 86_400, partialTTLSeconds: 259_200,
            maxTotalBytes: 150_000, minProtectAgeSeconds: 3_600)

        let dryRes = RunSnapshotGC.execute(
            runsRoot: runsRoot, runsById: runsById, now: now, config: cfg, dryRun: true)
        #expect(dryRes.dryRun == true)
        #expect(dryRes.deletedCount == 0)
        #expect(dryRes.ttlExpiredCount == 3) // done/primary, done/build, fail-75h/partial-attempt-1
        #expect(dryRes.capacityCapCount >= 1)
        #expect(dryRes.protectedActiveCount == 1)
        #expect(FileManager.default.fileExists(atPath: doneDir.appendingPathComponent("primary").path))

        let liveRes = RunSnapshotGC.execute(
            runsRoot: runsRoot, runsById: runsById, now: now, config: cfg, dryRun: false)
        #expect(liveRes.dryRun == false)
        #expect(liveRes.failedCount == 0)
        #expect(liveRes.deletedCount == liveRes.candidateCount)
        #expect(liveRes.reclaimedBytes > 0)

        // Verify exact disk state:
        #expect(!FileManager.default.fileExists(atPath: doneDir.appendingPathComponent("primary").path))
        #expect(!FileManager.default.fileExists(atPath: doneDir.appendingPathComponent("build").path))
        #expect(FileManager.default.fileExists(atPath: doneDir.appendingPathComponent("outputs/REPORT.md").path))
        #expect(FileManager.default.fileExists(atPath: doneDir.appendingPathComponent("changes.patch").path))
        #expect(FileManager.default.fileExists(atPath: fail48Dir.appendingPathComponent("partial-attempt-1").path))
        #expect(!FileManager.default.fileExists(atPath: fail75Dir.appendingPathComponent("partial-attempt-1").path))
        #expect(FileManager.default.fileExists(atPath: activeDir.appendingPathComponent("primary").path))
        #expect(!FileManager.default.fileExists(atPath: capOldDir.appendingPathComponent("primary").path))
        #expect(FileManager.default.fileExists(atPath: freshDir.appendingPathComponent("primary").path))
        #expect(FileManager.default.fileExists(atPath: outsideDir.appendingPathComponent("keep.txt").path))
    }

    @Test(
        "Slow-drip idle auto-GC enforces 5m HID idle, fail-closed nil HID, 1/tick + 60s cooldown, and 10m disk GC"
    )
    func keeperSlowDripIdleAndCooldownFlow() async throws {
        let root = try makeTempDir("gdd-sidebar-gc-slowdrip")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)
        let driver = GCMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let baseNow = Date().timeIntervalSince1970
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws,
            profileStateDir: stateDir, slotsRoot: slotsRoot)
        let pipeline = exec.pipeline
        let engine = GDDEngine(executor: exec)
        let client = DaemonClient.inMemory(engine: engine)

        for i in 1...3 {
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

        // Seed 1 expired disk snapshot (> 24h) to verify pure-file disk GC runs EVEN while user is actively typing!
        let snapDir = runsRoot.appendingPathComponent("job-disk-old/primary", isDirectory: true)
        try writeSizedDir(at: snapDir, bytes: 16_384, mtime: baseNow - 90_000)

        // 1. Dry-run via DaemonClient does 0 AX calls and previews BOTH sidebar and disk snapshots.
        let dryOut = await client.gc(SidebarGCRequest(dryRun: true))
        #expect(dryOut.isError == false)
        #expect(dryOut.payload["candidate_count"]?.intValue == 5)
        #expect(dryOut.payload["disk_snapshots"]?["candidate_count"]?.intValue == 1)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 2. Active user typing (HID idle = 2s < 300s): disk snapshot GC STILL cleans silently (zero UI!),
        //    while sidebar auto-GC does ZERO AX calls!
        await driver.setHIDIdleSeconds(2.0)
        let activeTick = await pipeline.tickBackgroundKeeper(now: baseNow)
        #expect(activeTick.diskSnapshotDeletedCount == 1)
        #expect(activeTick.gcDeletedIds.isEmpty)
        #expect(await driver.recordedDeleteCalls().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: snapDir.path))

        // 3. Fail-closed nil HID idle: sidebar auto-GC STILL does ZERO AX calls!
        await driver.setHIDIdleSeconds(nil)
        let nilTick = await pipeline.tickBackgroundKeeper(now: baseNow + 10)
        #expect(nilTick.shortCircuited == true)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 4. User away >= 5 min (305s): Tick 1 deletes STRICTLY 1 newest-eligible conversation (`c_gc_3`),
        //    preserving original `updatedAt`!
        await driver.setHIDIdleSeconds(305.0)
        let tick1 = await pipeline.tickBackgroundKeeper(now: baseNow + 20)
        #expect(tick1.shortCircuited == false)
        #expect(tick1.gcDeletedIds == ["c_gc_3"])
        let rec3 = try #require(ledger.getRun("job-gc-3"))
        #expect(rec3.sidebarCleanupState == "deleted")
        #expect(rec3.updatedAt == baseNow - 5000.0 + 30.0)

        // 5. Forced 60s cooldown: tick 15s later MUST short-circuit with 0 deletes!
        let cooldownTick = await pipeline.tickBackgroundKeeper(now: baseNow + 35)
        #expect(cooldownTick.shortCircuited == true)
        #expect(cooldownTick.gcDeletedIds.isEmpty)
        #expect(await driver.recordedDeleteCalls() == ["c_gc_3"])

        // 6. After 60s cooldown (+85s): deletes next 1 (`c_gc_2`).
        let tick2 = await pipeline.tickBackgroundKeeper(now: baseNow + 85)
        #expect(tick2.gcDeletedIds == ["c_gc_2"])

        // 7. Manual gdd gc ignores HID idle (runs immediately when user explicitly invokes it)
        //    and honestly reports `c_gc_notvis` without fabricating deletion.
        await driver.setHIDIdleSeconds(0.5)
        let manualOut = await client.gc(SidebarGCRequest(dryRun: false))
        #expect(manualOut.isError == false)
        #expect(manualOut.payload["deleted_count"]?.intValue == 1) // c_gc_1
        #expect(manualOut.payload["already_missing_count"]?.intValue == 1) // c_gc_missing
        #expect(manualOut.payload["not_visible_in_sidebar_count"]?.intValue == 1) // c_gc_notvis
        #expect(ledger.getRun("job-gc-notvis")?.sidebarCleanedAt == nil)

        // 8. MCP tool surface stays strictly 3 tools and < 7.5KB.
        #expect(Tools.definitions.count == 3)
        let schemaBytes = try JSONEncoder().encode(Tools.definitions).count
        #expect(schemaBytes < 7500)
    }

    @Test("Unread-dot clearing obeys 10s HID idle + unparked-main deferral, and Dock summon preempts in-flight GC")
    func unreadIdleGateAndInstantDockPreemption() async throws {
        let root = try makeTempDir("gdd-gc-preempt")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let driver = GCMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot, runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let autoState = StageAutomationState()
        let now = Date().timeIntervalSince1970
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, automationState: autoState,
            unreadVerifyDelayNanoseconds: 0)

        // 1. Unread-dot 10s HID idle gate + unparked-main deferral:
        try ledger.upsertRun(
            RunRecord(
                runId: "job-unread-1", conversationId: "c_unread_1",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 30, updatedAt: now - 30))
        await driver.setSidebarDescriptions(["c_unread_1": "Test Chat，准备就绪"])
        await driver.setHIDIdleSeconds(3.0) // User actively typing (< 10s)
        await pipeline.clearUnreadDot("c_unread_1")
        #expect(await driver.recordedMarkReadCalls().isEmpty)

        // User pauses 12s, but Gemini.app is sitting unparked on main display after user viewed it -> still defer!
        await driver.setHIDIdleSeconds(12.0)
        await driver.setUnparkedOnMainWithStage(true)
        await pipeline.flushPendingUnreadDotsIfIdle(now: now + 15)
        #expect(await driver.recordedMarkReadCalls().isEmpty)

        // Once parked back on virtual stage (and HID idle >= 10s), keeper drains deferred unread dot cleanly!
        await driver.setUnparkedOnMainWithStage(false)
        _ = await pipeline.tickBackgroundKeeper(now: now + 20)
        #expect(await driver.recordedMarkReadCalls() == ["c_unread_1"])

        // 2. Instant Dock summon preemption cancels in-flight background auto-GC immediately!
        try ledger.upsertRun(
            RunRecord(
                runId: "job-preempt-1", conversationId: "c_preempt_1",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: now - 5000, updatedAt: now - 5000))
        await driver.setHIDIdleSeconds(400.0)
        await driver.setDeleteDelayNanoseconds(3_000_000_000) // 3s simulated AX delete
        let startNs = DispatchTime.now().uptimeNanoseconds
        let gcTask = Task {
            await pipeline.runSidebarGC(SidebarGCRequest(), now: now + 100, isBackgroundAuto: true)
        }
        try await Task.sleep(nanoseconds: 80_000_000) // Let GC enter deleteManagedConversationDetailed
        autoState.recordHumanSummon() // Simulates user clicking Gemini.app in Dock!
        let res = await gcTask.value
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        #expect(res.deletedIds.isEmpty)
        #expect(await driver.recordedDeleteCalls().isEmpty)
        #expect(elapsedMs < 1_000.0) // Aborted immediately instead of waiting 3s!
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

        for i in 1...2 {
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
        #expect(tick1.gcDeletedIds == ["c_done_after"])
        let tick2 = await pipeline.tickBackgroundKeeper(now: now + 65)
        #expect(tick2.gcDeletedIds == ["c_term_2"])
        let tick3 = await pipeline.tickBackgroundKeeper(now: now + 130)
        #expect(tick3.gcDeletedIds == ["c_term_1"])
        let tick4 = await pipeline.tickBackgroundKeeper(now: now + 195)
        #expect(tick4.shortCircuited == true)
    }

    @Test("R9 closures: unparked-main GC yield, TOCTOU preserve, gen race, bg-only flag, snapshot off, and reconcile")
    func r9BlindReviewRegressions() async throws {
        let root = try makeTempDir("gdd-r9-closures")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)
        let driver = GCMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let autoState = StageAutomationState()
        let now: Double = 1_800_000_000

        // 1. [R9 P1-1] Unparked main-screen Gemini window defers background sidebar auto-GC even at HID idle >= 300s!
        try ledger.upsertRun(
            RunRecord(
                runId: "job-r9-main", conversationId: "c_r9_main",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: now - 5000, updatedAt: now - 5000))
        let pipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, automationState: autoState,
            unreadVerifyDelayNanoseconds: 0)
        await driver.setHIDIdleSeconds(600.0)
        await driver.setUnparkedOnMainWithStage(true)
        let unparkedTick = await pipe.tickBackgroundKeeper(now: now)
        #expect(unparkedTick.gcDeletedIds.isEmpty)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 2. [R9 P1-2] Live TOCTOU re-check preserves snapshot if run becomes busy right before deletion,
        //    and orphan partial-* stays in 72h resumablePartial bucket!
        let toctouDir = runsRoot.appendingPathComponent("job-toctou/partial-attempt-1", isDirectory: true)
        try writeSizedDir(at: toctouDir, bytes: 8192, mtime: now - 300_000)
        let orphanPartial48h = runsRoot.appendingPathComponent("job-orphan/partial-attempt-1", isDirectory: true)
        try writeSizedDir(at: orphanPartial48h, bytes: 8192, mtime: now - 172_800)
        #expect(RunSnapshotGC.classifyBucket(subdirName: "partial-attempt-1", run: nil) == .resumablePartial)
        let toctouRes = RunSnapshotGC.execute(
            runsRoot: runsRoot, runsById: [:], now: now,
            config: RunSnapshotGCConfig(), dryRun: false,
            shouldPreserveRunNow: { $0 == "job-toctou" })
        #expect(toctouRes.deletedCount == 0)
        #expect(FileManager.default.fileExists(atPath: toctouDir.path))
        #expect(FileManager.default.fileExists(atPath: orphanPartial48h.path))

        // 3. [R9 P2-2] Disabling snapshotGC in config.json skips disk snapshot GC even on manual runSidebarGC!
        try GDDConfigStore.update(stateDir: stateDir) { $0.snapshotGC.enabled = false }
        let disabledSnapPipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, automationState: autoState)
        let manualWithSnapOff = await disabledSnapPipe.runSidebarGC(
            SidebarGCRequest(dryRun: true), now: now, isBackgroundAuto: false)
        #expect(manualWithSnapOff.diskSnapshots == nil)
        try GDDConfigStore.update(stateDir: stateDir) { $0.snapshotGC.enabled = true }

        // 4. [R9 P1-3] Generation-guarded registration rejects stale generation atomically, and
        //    isOnlyBackgroundMaintenanceActive separates background cleanup from foreground dispatches!
        let genBefore = autoState.currentBackgroundPreemptGeneration()
        autoState.recordHumanSummon()
        #expect(autoState.latestHumanSummonMs() != nil)
        let rejectedReg = autoState.registerBackgroundCleanupCancelHandler(expectedGeneration: genBefore) {}
        #expect(rejectedReg == nil)
        autoState.begin(isBackgroundMaintenance: true)
        #expect(autoState.isOnlyBackgroundMaintenanceActive() == true)
        autoState.begin(isBackgroundMaintenance: false)
        #expect(autoState.isOnlyBackgroundMaintenanceActive() == false)
        autoState.end(isBackgroundMaintenance: false)
        #expect(autoState.isOnlyBackgroundMaintenanceActive() == true)
        autoState.end(isBackgroundMaintenance: true)
        #expect(autoState.isOnlyBackgroundMaintenanceActive() == false)

        // 5. [R9 P2-1] Empty in-memory queue still triggers periodic unread reconcile on keeper tick once idle >= 10s!
        try ledger.upsertRun(
            RunRecord(
                runId: "job-r9-reconcile", conversationId: "c_r9_reconcile",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 100, updatedAt: now - 100))
        await driver.setSidebarDescriptions(["c_r9_reconcile": "Restarted Chat，准备就绪"])
        await driver.setUnparkedOnMainWithStage(false)
        await driver.setHIDIdleSeconds(15.0)
        _ = await pipe.tickBackgroundKeeper(now: now + 10)
        #expect(await driver.recordedMarkReadCalls() == ["c_r9_reconcile"])
    }
}
