import Foundation
import Testing
import os

@testable import GDDCore

private enum MockSweepDisposition: Sendable {
    case deleted
    case absentFromFullSidebar
    case notVisibleInSidebar
    case yieldedOrFailed
}

private actor GCMockDriver: GeminiDriving {
    var outcomesByConvId: [String: MockSweepDisposition] = [:]
    var deletedCalls: [String] = []
    var sweepScrollFlags: [Bool] = []
    var authorizedFolders: [AuthorizedFolderEntry] = []
    var deleteDelayNanoseconds: UInt64 = 0

    func setOutcomes(_ map: [String: MockSweepDisposition]) { outcomesByConvId = map }
    func setAuthorizedFolders(_ list: [AuthorizedFolderEntry]) { authorizedFolders = list }
    func setDeleteDelayNanoseconds(_ ns: UInt64) { deleteDelayNanoseconds = ns }
    func recordedDeleteCalls() -> [String] { deletedCalls }
    func recordedSweepScrollFlags() -> [Bool] { sweepScrollFlags }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true,
            authorizedFolders: includeFolders ? authorizedFolders : [])
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        SubmitResult(
            conversation: ConversationRef(id: "c_gc_mock"), appliedModel: request.model, appliedLevel: request.level)
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        .done(markdown: "ok", steps: [])
    }

    func sweepManagedConversationsInSidebar(
        targetIds: [String], allowScroll: Bool, maxDeletes: Int?,
        canDelete: (@Sendable (String) async -> Bool)?, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarSweepOutcome {
        sweepScrollFlags.append(allowScroll)
        var deleted: [String] = []
        var missing: [String] = []
        var notVisible: [String] = []
        var yielded: [String] = []
        var aborted = false
        for idx in targetIds.indices {
            let convId = targetIds[idx]
            if let maxDeletes, deleted.count >= maxDeletes {
                notVisible.append(convId)
                continue
            }
            if deleteDelayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: deleteDelayNanoseconds)
                } catch {
                    aborted = true
                }
            }
            if !aborted && !Task.isCancelled { aborted = (await shouldAbort?()) == true }
            if aborted || Task.isCancelled {
                aborted = true
                yielded.append(contentsOf: targetIds[idx...])
                break
            }
            if let canDelete, !(await canDelete(convId)) {
                yielded.append(convId)
                continue
            }
            deletedCalls.append(convId)
            switch outcomesByConvId[convId] ?? .deleted {
            case .deleted:
                deleted.append(convId)
            case .absentFromFullSidebar:
                if allowScroll && maxDeletes == nil { missing.append(convId) } else { notVisible.append(convId) }
            case .notVisibleInSidebar:
                notVisible.append(convId)
            case .yieldedOrFailed:
                yielded.append(convId)
            }
        }
        return SidebarSweepOutcome(
            deletedIds: deleted, alreadyMissingIds: missing,
            notVisibleInSidebarIds: notVisible, failedOrYieldedIds: yielded)
    }
}

@Suite("Manual Sidebar GC, Zero-UI Disk Snapshot GC, Reclaimable Count & Guardrails")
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
        "v5.7 SidebarGCPlanner enforces 0s done-slot, 30m failed-slot, 10+5m ask, 15+10m image, pending_delivery decoupling & legacy config silent ignore"
    )
    func purePolicyTruthTable() throws {
        let now: Double = 1_800_000_000
        var runs: [RunRecord] = [
            RunRecord(
                runId: "r-slot-done", conversationId: "c_slot_done_fresh", title: "Done Slot",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: now - 30, updatedAt: now - 10),
            RunRecord(
                runId: "r-slot-pending", conversationId: "c_pending_deliv", title: "Done Slot Pending Delivery",
                mode: .task, strategy: .slotGit, status: .done, deliveryState: .pendingDelivery,
                createdAt: now - 120, updatedAt: now - 60),
            RunRecord(
                runId: "r-slot-fail-fresh", conversationId: "c_slot_fail_fresh",
                mode: .task, strategy: .slotGit, status: .failed, deliveryState: .running,
                createdAt: now - 1200, updatedAt: now - 600),
            RunRecord(
                runId: "r-slot-fail-old", conversationId: "c_slot_fail_old",
                mode: .task, strategy: .slotPack, status: .cancelled, deliveryState: .running,
                createdAt: now - 3600, updatedAt: now - 2400),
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

        // Seed 12 ask runs: 10 newest stay in hot pool (`askKeepCount = 10`), 2 oldest (> 5m) become eligible.
        for i in 1...12 {
            let age = 400.0 + Double(i) * 50.0
            runs.append(
                RunRecord(
                    runId: "r-ask-\(i)", conversationId: String(format: "c_ask_%02d", i),
                    mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                    createdAt: now - age, updatedAt: now - age))
        }

        // Seed 17 saved ask_image runs + 1 unsaved generated ask_image:
        for i in 1...17 {
            let age = 1_200.0 + Double(i) * 100.0
            runs.append(
                RunRecord(
                    runId: "r-img-\(i)", conversationId: String(format: "c_img_%02d", i),
                    mode: .ask, strategy: .askImage, status: .done, deliveryState: .delivered,
                    savedTo: "/tmp/img-\(i).png", createdAt: now - age, updatedAt: now - age, imageGenerated: true))
        }
        runs.append(
            RunRecord(
                runId: "r-img-17-followup", conversationId: "c_img_17",
                mode: .ask, strategy: .ask, status: .done, deliveryState: .delivered,
                createdAt: now - 200, updatedAt: now - 200))
        runs.append(
            RunRecord(
                runId: "r-img-unsaved", conversationId: "c_img_unsaved",
                mode: .ask, strategy: .askImage, status: .done, deliveryState: .delivered,
                savedTo: nil, createdAt: now - 90_000, updatedAt: now - 90_000, imageGenerated: true))

        let cfg = SidebarGCConfig()
        #expect(cfg.askKeepCount == 10)
        #expect(cfg.askGraceSeconds == 300)
        #expect(cfg.imageMinKeepCount == 15)
        #expect(cfg.imageGraceSeconds == 600)
        #expect(cfg.failedSlotGraceSeconds == 1800)

        let plan = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg, request: SidebarGCRequest(),
            isSavedFilePresentAndNonEmpty: { _ in true })
        #expect(
            plan.candidates.map(\.conversationId) == [
                "c_slot_done_fresh", "c_pending_deliv", "c_ask_11", "c_ask_12",
                "c_slot_fail_old", "c_img_15", "c_img_16",
            ])
        #expect(plan.totalEligibleBeforeLimit == 7)
        #expect(plan.protectedCounts.active == 2)
        #expect(plan.protectedCounts.protectedImages == 16)  // 15 kept + 1 unsaved
        #expect(plan.protectedCounts.withinTTL == 11)  // 10 kept asks + 1 fresh failed slot
        #expect(plan.protectedCounts.alreadyCleaned == 1)

        // Disabled sidebarGC config still allows explicit manual `gdd gc` to inspect and sweep all 7 candidates.
        let disabledCfg = SidebarGCConfig(enabled: false)
        #expect(disabledCfg.enabled == false)
        let manualWhileDisabled = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: disabledCfg, request: SidebarGCRequest(),
            isSavedFilePresentAndNonEmpty: { _ in true })
        #expect(manualWhileDisabled.candidates.count == 7)

        // Legacy `config.json` with retired drip & unread keys decodes silently without throwing!
        let legacyConfigJSON = Data(
            """
            {
              "profile": "power",
              "keep_unread_dot": true,
              "sidebar_gc": {
                "enabled": true,
                "idle_seconds": 600,
                "cooldown_seconds": 45,
                "max_per_tick": 3,
                "unread_clear_idle_seconds": 15,
                "ask_ttl_seconds": 1800,
                "image_ttl_seconds": 86400
              }
            }
            """.utf8)
        let decodedFull = try JSONDecoder().decode(GDDConfig.self, from: legacyConfigJSON)
        #expect(decodedFull.profile == .power)
        #expect(decodedFull.sidebarGC.askKeepCount == 10)
        #expect(decodedFull.sidebarGC.askGraceSeconds == 300)
        #expect(decodedFull.sidebarGC.imageMinKeepCount == 15)
        #expect(decodedFull.sidebarGC.imageGraceSeconds == 600)
        #expect(decodedFull.sidebarGC.failedSlotGraceSeconds == 1800)

        let v57CustomJSON = Data(
            #"{"ask_keep_count":5,"ask_grace_seconds":120,"image_min_keep":8,"image_grace_seconds":240,"failed_slot_grace_seconds":900}"#
                .utf8)
        let customCfg = try JSONDecoder().decode(SidebarGCConfig.self, from: v57CustomJSON)
        #expect(customCfg.askKeepCount == 5)
        #expect(customCfg.askGraceSeconds == 120)
        #expect(customCfg.imageMinKeepCount == 8)
        #expect(customCfg.imageGraceSeconds == 240)
        #expect(customCfg.failedSlotGraceSeconds == 900)

        // Manual --older-than 0s WITHOUT --include-images overrides ask/failed-slot windows while protecting images!
        let manualZeroNoImg = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg,
            request: SidebarGCRequest(olderThanSeconds: 0, includeImages: false),
            isSavedFilePresentAndNonEmpty: { _ in true })
        #expect(manualZeroNoImg.candidates.contains(where: { $0.conversationId == "c_slot_fail_fresh" }))
        #expect(manualZeroNoImg.candidates.contains(where: { $0.conversationId == "c_ask_01" }))
        #expect(!manualZeroNoImg.candidates.contains(where: { $0.conversationId == "c_img_01" }))
        #expect(manualZeroNoImg.protectedCounts.protectedImages == 16)

        // Manual --older-than 0s WITH --include-images unlocks saved images while STILL protecting active & unsaved images!
        let manualZeroWithImg = SidebarGCPlanner.selectCandidates(
            runs: runs, now: now, config: cfg,
            request: SidebarGCRequest(olderThanSeconds: 0, includeImages: true))
        #expect(manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_img_01" }))
        #expect(manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_img_17" }))
        #expect(manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_pending_deliv" }))
        #expect(!manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_img_unsaved" }))
        #expect(!manualZeroWithImg.candidates.contains(where: { $0.conversationId == "c_mixed_active" }))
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

    @Test("RunSnapshotGC enforces 24h completed TTL, 72h partial TTL, 4GB cap, active/TOCTOU protection, and symlink safety")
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

        let doneDir = runsRoot.appendingPathComponent("job-done-old", isDirectory: true)
        try writeSizedDir(at: doneDir.appendingPathComponent("primary"), bytes: 32_768, mtime: age25h)
        try writeSizedDir(at: doneDir.appendingPathComponent("build"), bytes: 16_384, mtime: age25h)
        try writeSizedDir(
            at: doneDir.appendingPathComponent("outputs"), fileName: "REPORT.md", bytes: 512, mtime: age25h)
        try Data("diff --git".utf8).write(to: doneDir.appendingPathComponent("changes.patch"))

        let fail48Dir = runsRoot.appendingPathComponent("job-fail-48h", isDirectory: true)
        try writeSizedDir(at: fail48Dir.appendingPathComponent("partial-attempt-1"), bytes: 32_768, mtime: age48h)

        let fail75Dir = runsRoot.appendingPathComponent("job-fail-75h", isDirectory: true)
        try writeSizedDir(at: fail75Dir.appendingPathComponent("partial-attempt-1"), bytes: 32_768, mtime: age75h)

        let activeDir = runsRoot.appendingPathComponent("job-active", isDirectory: true)
        try writeSizedDir(at: activeDir.appendingPathComponent("primary"), bytes: 32_768, mtime: age75h)

        let capOldDir = runsRoot.appendingPathComponent("job-cap-5h", isDirectory: true)
        try writeSizedDir(at: capOldDir.appendingPathComponent("primary"), bytes: 65_536, mtime: age5h)
        let capMidDir = runsRoot.appendingPathComponent("job-cap-2h", isDirectory: true)
        try writeSizedDir(at: capMidDir.appendingPathComponent("primary"), bytes: 65_536, mtime: age2h)
        let freshDir = runsRoot.appendingPathComponent("job-fresh-10m", isDirectory: true)
        try writeSizedDir(at: freshDir.appendingPathComponent("primary"), bytes: 65_536, mtime: age10m)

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

        let cfg = RunSnapshotGCConfig(
            enabled: true, completedTTLSeconds: 86_400, partialTTLSeconds: 259_200,
            maxTotalBytes: 150_000, minProtectAgeSeconds: 3_600)

        let dryRes = RunSnapshotGC.execute(
            runsRoot: runsRoot, runsById: runsById, now: now, config: cfg, dryRun: true)
        #expect(dryRes.dryRun == true)
        #expect(dryRes.deletedCount == 0)
        #expect(dryRes.ttlExpiredCount == 3)
        #expect(dryRes.capacityCapCount >= 1)
        #expect(dryRes.protectedActiveCount == 1)
        #expect(FileManager.default.fileExists(atPath: doneDir.appendingPathComponent("primary").path))

        let liveRes = RunSnapshotGC.execute(
            runsRoot: runsRoot, runsById: runsById, now: now, config: cfg, dryRun: false)
        #expect(liveRes.dryRun == false)
        #expect(liveRes.failedCount == 0)
        #expect(liveRes.deletedCount == liveRes.candidateCount)
        #expect(liveRes.reclaimedBytes > 0)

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

        // Live TOCTOU re-check preserves snapshot if run becomes busy right before deletion.
        let toctouDir = runsRoot.appendingPathComponent("job-toctou/partial-attempt-1", isDirectory: true)
        try writeSizedDir(at: toctouDir, bytes: 8192, mtime: now - 300_000)
        #expect(RunSnapshotGC.classifyBucket(subdirName: "partial-attempt-1", run: nil) == .resumablePartial)
        let toctouRes = RunSnapshotGC.execute(
            runsRoot: runsRoot, runsById: runsById, now: now,
            config: RunSnapshotGCConfig(), dryRun: false,
            shouldPreserveRunNow: { $0 == "job-toctou" })
        #expect(toctouRes.deletedCount == 0)
        #expect(FileManager.default.fileExists(atPath: toctouDir.path))
    }

    @Test(
        "5s BackgroundKeeper performs ZERO UI sidebar writes while keeping 10m disk GC, reclaimable_sidebar_chats, and manual gdd gc"
    )
    func keeperZeroUISidebarWritesReclaimableSummaryAndManualGCFlow() async throws {
        let root = try makeTempDir("gdd-sidebar-gc-manual")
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
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: baseNow - 8000, updatedAt: baseNow - 8000))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-gc-missing", conversationId: "c_gc_missing",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                createdAt: baseNow - 7000, updatedAt: baseNow - 7000))
        await driver.setOutcomes([
            "c_gc_notvis": .notVisibleInSidebar,
            "c_gc_missing": .absentFromFullSidebar,
        ])

        let snapDir = runsRoot.appendingPathComponent("job-disk-old/primary", isDirectory: true)
        try writeSizedDir(at: snapDir, bytes: 16_384, mtime: baseNow - 90_000)

        // 1. `inspect(scope: "summary")` computes `reclaimable_sidebar_chats == 5` purely offline with ZERO AX calls!
        let sumBefore = await exec.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(sumBefore.isError == false)
        #expect(sumBefore.payload["reclaimable_sidebar_chats"]?.intValue == 5)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 2. Dry-run via DaemonClient does 0 AX calls, omits retired `pending_delivery` key in skipped, and previews both sidebar & disk snapshots.
        let dryOut = await client.gc(SidebarGCRequest(dryRun: true))
        #expect(dryOut.isError == false)
        #expect(dryOut.payload["candidate_count"]?.intValue == 5)
        #expect(dryOut.payload["skipped"]?["pending_delivery"] == nil)
        #expect(dryOut.payload["disk_snapshots"]?["candidate_count"]?.intValue == 1)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 3. 5s BackgroundKeeper tick cleans expired disk snapshots (10m cadence) while performing ZERO sidebar UI deletes!
        let bgTick1 = await pipeline.tickBackgroundKeeper(now: baseNow)
        #expect(bgTick1.diskSnapshotDeletedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: snapDir.path))
        #expect(await driver.recordedDeleteCalls().isEmpty)

        let bgTick2 = await pipeline.tickBackgroundKeeper(now: baseNow + 600)
        #expect(bgTick2.diskSnapshotDeletedCount == 0)
        #expect(await driver.recordedDeleteCalls().isEmpty)

        // 4. Explicit manual `gdd gc` sweeps with `allowScroll: true`, preserves `updatedAt`, and reports `not_visible` honestly.
        let manualOut = await client.gc(SidebarGCRequest(dryRun: false))
        #expect(manualOut.isError == false)
        #expect(await driver.recordedSweepScrollFlags() == [true])
        #expect(manualOut.payload["deleted_count"]?.intValue == 3)
        #expect(manualOut.payload["already_missing_count"]?.intValue == 1)
        #expect(manualOut.payload["not_visible_in_sidebar_count"]?.intValue == 1)
        #expect(ledger.getRun("job-gc-3")?.sidebarCleanupState == "deleted")
        #expect(ledger.getRun("job-gc-3")?.updatedAt == baseNow - 5000.0 + 30.0)
        #expect(ledger.getRun("job-gc-notvis")?.sidebarCleanedAt == nil)

        // After manual GC cleaned 4 of 5 (1 notVisible remains uncleaned), `reclaimable_sidebar_chats` updates to 1.
        let sumAfter = await exec.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(sumAfter.payload["reclaimable_sidebar_chats"]?.intValue == 1)

        // Disabling snapshotGC in config.json skips disk snapshot GC on manual runSidebarGC too.
        try GDDConfigStore.update(stateDir: stateDir) { $0.snapshotGC.enabled = false }
        let manualWithSnapOff = await pipeline.runSidebarGC(SidebarGCRequest(dryRun: true), now: baseNow + 700)
        #expect(manualWithSnapOff.diskSnapshots == nil)
    }

    @Test("Failed/cancelled runs pass GC safety without starving done runs, and GLOB excludes non-c_* IDs")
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

        try GDDConfigStore.update(stateDir: stateDir) { $0.sidebarGC.askKeepCount = 0 }
        for i in 1...2 {
            let st: RunStatus = (i == 2) ? .cancelled : .failed
            try ledger.upsertRun(
                RunRecord(
                    runId: "job-term-\(i)", conversationId: "c_term_\(i)",
                    mode: i == 1 ? .task : .ask, strategy: i == 1 ? .slotPack : .ask,
                    status: st, deliveryState: .running,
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

        let res = await exec.pipeline.runSidebarGC(SidebarGCRequest(dryRun: false), now: now)
        #expect(Set(res.deletedIds) == Set(["c_done_after", "c_term_2", "c_term_1"]))
    }

    @Test(
        "v5.7.0 closures: 4 guardrails, blind_review detach, offline dry-run, >7d strip/>30d anti-orphan, cooperative waiter handoff & A1-A3 fixes"
    )
    func v570GuardrailsDatabasePruneCooperativeWaiterAndRegressions() async throws {
        let root = try makeTempDir("gdd-v570-closures")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)
        let driver = GCMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path) })
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws, profileStateDir: stateDir, slotsRoot: slotsRoot)
        let pipe = exec.pipeline
        let now = Date().timeIntervalSince1970

        // 1. All 4 safety guardrails on `isManagedConversationSafeForGC`:
        try ledger.upsertRun(
            RunRecord(
                runId: "job-g-slot", conversationId: "c_guard_slot",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery))
        #expect(ledger.isManagedConversationSafeForGC("c_guard_slot") == true)
        #expect(ledger.isManagedConversationSafeForGC("c_guard_slot", inFlightHarvestRunIds: ["job-g-slot"]) == false)
        try ledger.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(
                slotId: "slot-1", path: slots[0].path, status: "leased", leaseId: "lease-g",
                runId: "job-g-slot", convId: "c_guard_slot", acquiredAt: now, expiresAt: now + 600)
        }
        #expect(ledger.isManagedConversationSafeForGC("c_guard_slot") == false)
        try ledger.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(slotId: "slot-1", path: slots[0].path, status: "idle")
        }
        #expect(ledger.isManagedConversationSafeForGC("c_guard_slot") == true)

        try ledger.upsertRun(
            RunRecord(
                runId: "job-g-img", conversationId: "c_guard_img",
                mode: .ask, strategy: .askImage, status: .done, deliveryState: .delivered,
                savedTo: nil, imageGenerated: true))
        #expect(ledger.isManagedConversationSafeForGC("c_guard_img") == false)
        _ = try ledger.mutateRun("job-g-img") { $0.savedTo = "/tmp/saved.png" }
        #expect(ledger.isManagedConversationSafeForGC("c_guard_img") == true)
        _ = ledger.markConversationSidebarCleaned("c_guard_slot", state: "deleted", at: now)
        _ = ledger.markConversationSidebarCleaned("c_guard_img", state: "deleted", at: now)

        // 2. Finalizing `.done` slot performs ZERO automatic sidebar delete (on-demand `gdd gc` owns it) + A2 (`blind_review` has `detach: true`):
        let leased = try await ws.acquireSlot(
            mode: "pack", runId: "job-slot-fast", runNonce: "nonce-v570", brief: "# Brief\n",
            authorizedFolders: slots.map { AuthorizedFolderEntry(path: $0.path) })
        let slotOutDir = URL(fileURLWithPath: leased.slotPath).appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: slotOutDir, withIntermediateDirectories: true)
        try "ok".write(to: slotOutDir.appendingPathComponent("REPORT.md"), atomically: true, encoding: .utf8)
        let beacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"nonce-v570","status":"done","summary":"Done","outputs":["outputs/REPORT.md"]}"#
        try beacon.write(
            to: URL(fileURLWithPath: leased.slotPath).appendingPathComponent("STATUS.json"),
            atomically: true, encoding: .utf8)
        let slotRec = RunRecord(
            runId: "job-slot-fast", conversationId: "c_slot_fast", mode: .task, strategy: .slotPack,
            status: .running, stage: "build", reviewGate: true, slotId: leased.slotId, leaseId: leased.leaseId,
            folder: leased.slotPath, runNonce: "nonce-v570", createdAt: now - 20, updatedAt: now - 20)
        try ledger.upsertRun(slotRec)
        let finalized = try await pipe.finalizeSlotRun(
            slotRec, beaconMarkdown: "Done", verifyProfile: .none, wallElapsed: 12, autoDrain: false)
        #expect(finalized.status == .done)
        #expect(await driver.recordedDeleteCalls().isEmpty)
        #expect(ledger.getRun("job-slot-fast")?.sidebarCleanedAt == nil)
        let blindReviewRun = try #require(
            ledger.listRuns(limit: 20).first { $0.stage == "blind_review" })
        #expect(blindReviewRun.detach == true)
        _ = try ledger.mutateRun(blindReviewRun.runId) { $0.status = .cancelled }
        _ = ledger.markConversationSidebarCleaned("c_slot_fast", state: "deleted", at: now)

        // 3. Offline `DaemonClient.gc(dryRun: true)` NEVER spawns daemon when socket is absent!
        let bootstrapCalls = OSAllocatedUnfairLock(initialState: 0)
        let offlineClient = DaemonClient(
            stateDir: stateDir,
            socketPath: root.appendingPathComponent("absent.sock").path,
            enableAutoBootstrap: true,
            bootstrapLauncher: { bootstrapCalls.withLock { $0 += 1 } })
        let offlinePreview = await offlineClient.gc(SidebarGCRequest(dryRun: true))
        #expect(offlinePreview.isError == false)
        #expect(offlinePreview.payload["dry_run"]?.boolValue == true)
        #expect(bootstrapCalls.withLock { $0 } == 0)

        // 4. Zero-tombstone >7d heavy-field stripping + >30d anti-orphan retention + disk dir reclaim:
        let fortyFiveDaysAgo = now - (45 * 86_400)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-45d-uncleaned", conversationId: "c_45d_uncleaned",
                mode: .task, strategy: .slotGit, status: .done, deliveryState: .pendingDelivery,
                markdown: String(repeating: "M", count: 4096), steps: ["step-1", "step-2"],
                verifyJSON: "{\"ok\":true}", reviewJSON: "{\"verdict\":\"pass\"}",
                harvestJSON: "{\"files\":3}", createdAt: fortyFiveDaysAgo, updatedAt: fortyFiveDaysAgo,
                queuedSpecJSON: "{\"prompt\":\"heavy\"}"))
        let old45Dir = runsRoot.appendingPathComponent("job-45d-uncleaned", isDirectory: true)
        try writeSizedDir(at: old45Dir, bytes: 1024, mtime: fortyFiveDaysAgo)
        let reclaimedDirs = ledger.pruneExpiredRunDirectories(runsRoot: runsRoot, now: now)
        #expect(reclaimedDirs == 1)
        #expect(!FileManager.default.fileExists(atPath: old45Dir.path))
        let stripped = try #require(ledger.getRun("job-45d-uncleaned"))
        #expect(stripped.markdown == nil)
        #expect(stripped.steps.isEmpty)
        #expect(stripped.queuedSpecJSON == nil)
        #expect(stripped.harvestJSON == nil)
        #expect(stripped.verifyJSON == nil)
        #expect(stripped.reviewJSON == nil)
        #expect(stripped.deliveryState == .delivered)
        #expect(stripped.updatedAt == fortyFiveDaysAgo)
        _ = ledger.markConversationSidebarCleaned("c_45d_uncleaned", state: "deleted", at: now)
        _ = ledger.pruneExpiredDatabaseRecords(now: now)
        #expect(ledger.getRun("job-45d-uncleaned") == nil)

        // 5. Cooperative `uiActor.hasPendingSerialWaiters()` handoff during manual `runSidebarGC`:
        for i in 1...4 {
            try ledger.upsertRun(
                RunRecord(
                    runId: "job-coop-\(i)", conversationId: "c_coop_\(i)",
                    mode: .task, strategy: .slotPack, status: .done, deliveryState: .delivered,
                    createdAt: now - Double(100 + i), updatedAt: now - Double(100 + i)))
        }
        await driver.setDeleteDelayNanoseconds(40_000_000)
        let waiterRanAtCount = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let manualTask = Task {
            await pipe.runSidebarGC(SidebarGCRequest(dryRun: false), now: now + 200)
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        try await pipe.uiActor.withSerialUI {
            let currentDeletes = await driver.recordedDeleteCalls().filter { $0.hasPrefix("c_coop_") }.count
            waiterRanAtCount.withLock { $0 = currentDeletes }
        }
        let manualRes = await manualTask.value
        await driver.setDeleteDelayNanoseconds(0)
        #expect((waiterRanAtCount.withLock { $0 } ?? 99) < 4)
        #expect(manualRes.deletedIds.count == 4)

        // 6. Bug fixes A1 (RouteCompiler slot_mode validation) & A3 (HookEngine harvest guidance):
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "review", profile: .balanced, sourceRepo: "/tmp/repo", slotMode: "pack"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "ask", profile: .balanced, sourceRepo: "/tmp/repo", slotMode: "none"))
        }
        #expect(throws: CommandParseError.self) {
            _ = try RouteCompiler.compile(RouteCompileRequest(
                prompt: "pack", profile: .balanced, repoDir: "/tmp/repo", slotMode: "pack",
                hasDiff: false, hasFiles: false))
        }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-hook-a3", conversationId: "c_hook_a3", sessionId: "sess-hook-a3",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery,
                createdAt: now, updatedAt: now))
        let stopOut = String(
            decoding: HookEngine.handleEvent(
                eventName: "Stop",
                stdinData: Data(#"{"hookEventName":"Stop","conversationId":"sess-hook-a3"}"#.utf8),
                stateDir: stateDir), as: UTF8.self)
        #expect(stopOut.contains("待交付验收"))
        #expect(stopOut.contains(#"continue(action: \"harvest\""#))

        // 7. Already-cleaned `.done` slot never resurrects when `continue(harvest)` bumps `updatedAt` > `sidebarCleanedAt`,
        //    and re-entering `.running` clears `sidebarCleanedAt`.
        try ledger.upsertRun(
            RunRecord(
                runId: "job-zomb-1", conversationId: "c_zomb_1",
                mode: .task, strategy: .slotPack, status: .done, deliveryState: .pendingDelivery,
                createdAt: now - 100, updatedAt: now - 100))
        _ = ledger.markConversationSidebarCleaned("c_zomb_1", state: "deleted", at: now - 90)
        _ = try ledger.mutateRun("job-zomb-1") { $0.deliveryState = .delivered }
        let afterHarvestPlan = SidebarGCPlanner.selectCandidates(
            runs: ledger.listAllManagedSidebarRuns(), now: now + 10, config: SidebarGCConfig(),
            request: SidebarGCRequest())
        #expect(!afterHarvestPlan.candidates.contains(where: { $0.conversationId == "c_zomb_1" }))
        #expect(ledger.getRun("job-zomb-1")?.sidebarCleanedAt != nil)

        let resumedRec = try ledger.mutateRun("job-zomb-1") {
            $0.status = .running
            $0.conversationId = "c_zomb_resumed"
        }
        #expect(resumedRec?.sidebarCleanedAt == nil)
        #expect(resumedRec?.sidebarCleanupState == nil)

        // Non-slot direct-folder task (`strategy == .ask, mode == .task`) stays in 10+5m ask pool, NOT 0s slot.
        let directFolderRun = RunRecord(
            runId: "job-direct-folder", conversationId: "c_direct_folder",
            mode: .task, strategy: .ask, status: .done, deliveryState: .delivered,
            createdAt: now - 60, updatedAt: now - 60)
        let directFolderPlan = SidebarGCPlanner.selectCandidates(
            runs: [directFolderRun], now: now, config: SidebarGCConfig(),
            request: SidebarGCRequest())
        #expect(directFolderPlan.candidates.isEmpty)

        // Manual `--older-than 24h` WITHOUT `--include-images` protects 2h-old overflow images.
        var imgRuns: [RunRecord] = []
        for idx in 1...17 {
            let age = 7200.0 + Double(idx) * 10.0
            imgRuns.append(
                RunRecord(
                    runId: "job-img-p23-\(idx)", conversationId: String(format: "c_img_p23_%02d", idx),
                    mode: .ask, strategy: .askImage, status: .done, deliveryState: .delivered,
                    savedTo: "/tmp/p23_\(idx).png", createdAt: now - age, updatedAt: now - age, imageGenerated: true))
        }
        let older24hNoImg = SidebarGCPlanner.selectCandidates(
            runs: imgRuns, now: now, config: SidebarGCConfig(),
            request: SidebarGCRequest(olderThanSeconds: 86_400, includeImages: false))
        #expect(older24hNoImg.candidates.isEmpty)
    }
}
