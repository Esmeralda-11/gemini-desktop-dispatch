import Foundation
import Testing
import os

@testable import GDDCore


@Suite("v5.8.2 Batch 1 Core Safety: UTF-8 Boundary Patch Truncation & Sidebar GC 7-Day Saved File Guard")
struct V582Batch1CoreSafetyTests {
    @Test("formatUTF8SafeReviewPatch preserves multibyte CJK/Emoji boundaries at 40KB and prepends changedFiles")
    func utf8BoundarySafeTruncationAt40KBWithChangedFilesBanner() {
        let changedFiles = [
            "Sources/GDDCore/SlotRunCoordinator.swift",
            "Sources/GeminiAX/ClipboardGuard.swift",
        ]

        // 1. Patches <= 40,000 bytes pass through untouched without a truncation banner.
        let smallPatch = Data("diff --git a/Foo.swift b/Foo.swift\n+let ok = 1\n".utf8)
        let smallOut = ExecutionPipeline.formatUTF8SafeReviewPatch(
            smallPatch, changedFiles: changedFiles, maxBytes: 40_000
        )
        #expect(!smallOut.contains("[TRUNCATED:"))
        #expect(smallOut.contains("+let ok = 1"))

        // 2. 3-byte CJK character ('中' = E4 B8 AD) straddling byte 40,000 (starts at offset 39,998 or 39,999).
        for prefixASCIIBytes in [39_998, 39_999] {
            var cjkPatch = Data(repeating: UInt8(ascii: "a"), count: prefixASCIIBytes)
            cjkPatch.append(Data("中文补丁尾部内容超过四万字节".utf8))
            #expect(cjkPatch.count > 40_000)

            let slice = ExecutionPipeline.utf8BoundarySafePrefix(of: cjkPatch, maxBytes: 40_000)
            #expect(slice.count == prefixASCIIBytes)
            #expect(String(data: slice, encoding: .utf8) != nil)

            let formatted = ExecutionPipeline.formatUTF8SafeReviewPatch(
                cjkPatch, changedFiles: changedFiles, maxBytes: 40_000
            )
            #expect(!formatted.contains("\u{FFFD}"))
            #expect(
                formatted.contains(
                    "[TRUNCATED: original \(cjkPatch.count) bytes, showing first \(prefixASCIIBytes) UTF-8-safe bytes]"
                )
            )
            #expect(
                formatted.contains(
                    "Changed files (2): Sources/GDDCore/SlotRunCoordinator.swift, "
                        + "Sources/GeminiAX/ClipboardGuard.swift"
                )
            )
        }

        // 3. 4-byte Emoji ('🚀' = F0 9F 9A 80) straddling byte 40,000 across all 3 mid-character cut offsets.
        for prefixASCIIBytes in [39_997, 39_998, 39_999] {
            var emojiPatch = Data(repeating: UInt8(ascii: "x"), count: prefixASCIIBytes)
            emojiPatch.append(Data("🚀🔥🧩trailing-diff-lines".utf8))
            #expect(emojiPatch.count > 40_000)

            let slice = ExecutionPipeline.utf8BoundarySafePrefix(of: emojiPatch, maxBytes: 40_000)
            #expect(slice.count == prefixASCIIBytes)
            #expect(String(data: slice, encoding: .utf8) != nil)

            let formatted = ExecutionPipeline.formatUTF8SafeReviewPatch(
                emojiPatch, changedFiles: changedFiles, maxBytes: 40_000
            )
            #expect(!formatted.contains("\u{FFFD}"))
            let expectedBanner =
                "[TRUNCATED: original \(emojiPatch.count) bytes, showing first \(prefixASCIIBytes) UTF-8-safe bytes]"
            #expect(formatted.contains(expectedBanner))
        }
    }

    @Test(
        "SidebarGCPlanner protects missing or empty savedTo within 7d grace and releases past 7d or includeImages"
    )
    func sidebarGCSavedImageSevenDayFilePresenceGuard() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-gc-img-guard-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let missingPath = tmpDir.appendingPathComponent("missing.png").path
        let emptyFileURL = tmpDir.appendingPathComponent("empty.png")
        try Data().write(to: emptyFileURL)
        let validFileURL = tmpDir.appendingPathComponent("valid.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: validFileURL)

        #expect(SidebarGCPlanner.defaultIsSavedImageFilePresentAndNonEmpty(missingPath) == false)
        #expect(SidebarGCPlanner.defaultIsSavedImageFilePresentAndNonEmpty(emptyFileURL.path) == false)
        #expect(SidebarGCPlanner.defaultIsSavedImageFilePresentAndNonEmpty(validFileURL.path) == true)

        let now: Double = 2_000_000_000
        let zeroKeepConfig = SidebarGCConfig(
            enabled: true,
            askKeepCount: 0,
            askGraceSeconds: 60,
            imageMinKeepCount: 0,
            imageGraceSeconds: 600,
            failedSlotGraceSeconds: 1800
        )

        func makeImageRun(id: String, convId: String, ageSeconds: Double, savedTo: String?) -> RunRecord {
            let ts = now - ageSeconds
            return RunRecord(
                runId: id,
                conversationId: convId,
                mode: .ask,
                strategy: .askImage,
                model: "hydrogen",
                status: .done,
                deliveryState: .delivered,
                savedTo: savedTo,
                createdAt: ts,
                updatedAt: ts,
                imageGenerated: true
            )
        }

        // 1. Within 7-day grace (e.g. 2 hours old), default GC protects missing and 0-byte savedTo files,
        //    while allowing cleanup of verified non-empty savedTo files (when past imageGraceSeconds & keepCount).
        let withinGraceRuns = [
            makeImageRun(id: "r_missing", convId: "c_img_missing", ageSeconds: 7_200, savedTo: missingPath),
            makeImageRun(id: "r_empty", convId: "c_img_empty", ageSeconds: 7_200, savedTo: emptyFileURL.path),
            makeImageRun(id: "r_valid", convId: "c_img_valid", ageSeconds: 7_200, savedTo: validFileURL.path),
        ]
        let defaultPlan = SidebarGCPlanner.selectCandidates(
            runs: withinGraceRuns,
            now: now,
            config: zeroKeepConfig,
            request: SidebarGCRequest()
        )
        #expect(defaultPlan.candidates.map(\.conversationId) == ["c_img_valid"])
        #expect(defaultPlan.protectedCounts.protectedImages == 2)

        // 2. Past 7-day grace (>= 7 * 86_400s), moved/deleted `savedTo` files are released so temporary paths
        //    never become permanent zombie conversations, while `savedTo == nil` remains protected.
        let eightDays: Double = 8 * 86_400
        let expiredGraceRuns = [
            makeImageRun(id: "r_old_moved", convId: "c_old_moved", ageSeconds: eightDays, savedTo: missingPath),
            makeImageRun(id: "r_old_empty", convId: "c_old_empty", ageSeconds: eightDays, savedTo: emptyFileURL.path),
            makeImageRun(id: "r_old_unsaved", convId: "c_old_unsaved", ageSeconds: eightDays, savedTo: nil),
        ]
        let expiredPlan = SidebarGCPlanner.selectCandidates(
            runs: expiredGraceRuns,
            now: now,
            config: zeroKeepConfig,
            request: SidebarGCRequest()
        )
        #expect(Set(expiredPlan.candidates.map(\.conversationId)) == ["c_old_moved", "c_old_empty"])
        #expect(expiredPlan.protectedCounts.protectedImages == 1)

        // 3. Explicit `--include-images` within 7 days releases non-empty `savedTo` paths even if moved on disk,
        //    while still protecting genuinely unsaved (`savedTo == nil`) generated images.
        let includeImagesRuns = [
            makeImageRun(id: "r_inc_moved", convId: "c_inc_moved", ageSeconds: 3_600, savedTo: missingPath),
            makeImageRun(id: "r_inc_unsaved", convId: "c_inc_unsaved", ageSeconds: 3_600, savedTo: nil),
        ]
        let includePlan = SidebarGCPlanner.selectCandidates(
            runs: includeImagesRuns,
            now: now,
            config: zeroKeepConfig,
            request: SidebarGCRequest(includeImages: true)
        )
        #expect(includePlan.candidates.map(\.conversationId) == ["c_inc_moved"])
        #expect(includePlan.protectedCounts.protectedImages == 1)
    }
}


@Suite("v5.8.2 Batch 2 Core Regressions: Beacon-First Transient Settlement, Nonce Normalization & Retry Cap")
struct V582Batch2CoreTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(10).lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeBeaconJSON(
        at slotPath: String,
        runNonce: String,
        status: String,
        summary: String,
        outputs: [String] = []
    ) throws {
        let payload: [String: Any] = [
            "schema": "gdd-slot-pack/v1",
            "run_nonce": runNonce,
            "status": status,
            "summary": summary,
            "outputs": outputs,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let url = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        try data.write(to: url, options: .atomic)
    }

    @Test("StatusBeacon normalizes run_nonce case/whitespace and rejects empty or mismatched nonces")
    func statusBeaconNonceNormalizationAndEmptyRejection() throws {
        let canonical = "b0804ce5-f00b-4cb0-82aa-ed3f63d97954"
        let upperPadded = "  \n B0804CE5-F00B-4CB0-82AA-ED3F63D97954 \t "
        #expect(StatusBeacon.normalizeNonce(upperPadded) == canonical)
        #expect(StatusBeacon.matchesNormalizedNonce(canonical, candidate: upperPadded) == true)
        #expect(StatusBeacon.matchesNormalizedNonce(upperPadded, candidate: canonical) == true)
        #expect(StatusBeacon.matchesNormalizedNonce("", candidate: "") == false)
        #expect(StatusBeacon.matchesNormalizedNonce("   ", candidate: "\n\t") == false)
        #expect(StatusBeacon.matchesNormalizedNonce(nil, candidate: canonical) == false)
        #expect(
            StatusBeacon.matchesNormalizedNonce(
                canonical, candidate: "e6edaa9c-e63b-4561-af40-af898b181b72"
            ) == false
        )

        let root = try makeTempDir("gdd-b2-nonce")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("state", isDirectory: true)
        )
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true)
        )
        let slotURL = root.appendingPathComponent("slot-norm", isDirectory: true)
        try FileManager.default.createDirectory(at: slotURL, withIntermediateDirectories: true)
        try writeBeaconJSON(at: slotURL.path, runNonce: upperPadded, status: "done", summary: "Normalized match")

        let matched = ws.readValidBeacon(slotPath: slotURL.path, expectedNonce: canonical)
        #expect(matched?.status == "done")
        #expect(ws.readValidBeacon(slotPath: slotURL.path, expectedNonce: "   ") == nil)
        #expect(
            ws.readValidBeacon(
                slotPath: slotURL.path, expectedNonce: "00000000-0000-0000-0000-000000000000"
            ) == nil
        )
    }

    @Test("handleDriverReadFailure settles valid STATUS.json before entering recoverable transient_retry")
    func beaconSettlesBeforeTransientRetryOnDriverReadFailure() async throws {
        let root = try makeTempDir("gdd-b2-beacon-first")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = SharedMockGeminiDriver(conversationPrefix: "c_b2_slot")
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let slots = try ws.initSlots(count: 1)
        let slotPath = try #require(slots.first?.path)
        let authFolders = [AuthorizedFolderEntry(path: slotPath, name: "slot-1")]
        await driver.setAuthorizedFolders(authFolders)

        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            shouldAutoDrainProvider: { false }
        )

        let targetNonce = UUID().uuidString.lowercased()
        let acq = try await ws.acquireSlot(
            mode: "pack",
            runId: "run_b2_done_race",
            runNonce: targetNonce,
            brief: "# Brief\nComplete task.",
            authorizedFolders: authFolders
        )
        let now = Date().timeIntervalSince1970
        let running = RunRecord(
            runId: "run_b2_done_race",
            conversationId: "c_b2_slot_1",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .running,
            deliveryState: .running,
            slotId: acq.slotId,
            leaseId: acq.leaseId,
            folder: acq.slotPath,
            runNonce: acq.runNonce,
            createdAt: now - 25,
            updatedAt: now - 5,
            lastProgressAt: now - 20
        )
        try ledger.upsertRun(running)

        // Simulate STATUS.json arriving (with uppercase + padded run_nonce) right as `driver.read` throws
        // recoverable `DriverError.transientWindowLost` (e.g. background sidebar 0-selected-row race).
        let outDir = URL(fileURLWithPath: acq.slotPath, isDirectory: true)
            .appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        try Data("# Done\n".utf8).write(to: outDir.appendingPathComponent("REPORT.md"), options: .atomic)
        let upperPaddedNonce = "  \(acq.runNonce.uppercased())\n"

        await driver.setReadHook { _ in
            try? self.writeBeaconJSON(
                at: acq.slotPath,
                runNonce: upperPaddedNonce,
                status: "done",
                summary: "Completed just as sidebar read failed",
                outputs: ["outputs/REPORT.md"]
            )
            throw DriverError.transientWindowLost(
                "Target conversation 'c_b2_slot_1' could not be confirmed selected in Gemini.app sidebar."
            )
        }

        let settled = try await pipeline.pollSingleRunOnce(
            running, verifyProfile: .none, checkAXNow: true, autoDrain: false
        )
        #expect(settled.status == RunStatus.done)
        #expect(settled.consecutiveTransientCount == 0)
        #expect(!(settled.note ?? "").contains("transient_retry"))
        #expect(settled.markdown?.contains("# Done") == true)
        #expect(settled.harvestJSON?.contains("Completed just as sidebar read failed") == true)
    }

    @Test("recordTransientRetry never refreshes lastProgressAt, resets on healthy read, and caps at 6 failures")
    func transientRetryPreservesProgressAnchorResetsOnRecoveryAndStopsInfiniteRenewal() async throws {
        let root = try makeTempDir("gdd-b2-transient-cap")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = SharedMockGeminiDriver(conversationPrefix: "c_b2_cap")
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let slots = try ws.initSlots(count: 1)
        let slotPath = try #require(slots.first?.path)
        let authFolders = [AuthorizedFolderEntry(path: slotPath, name: "slot-1")]
        await driver.setAuthorizedFolders(authFolders)

        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            maxConsecutiveTransientFailures: 6,
            shouldAutoDrainProvider: { false }
        )

        // 1. Non-slot run: 1~3 short transient failures stay `.running` WITHOUT refreshing `lastProgressAt`;
        //    a healthy `.running` poll resets `consecutiveTransientCount` to 0; exceeding 6 fails explicitly.
        let fixedProgressAnchor = Date().timeIntervalSince1970 - 120.0
        var askRun = RunRecord(
            runId: "run_b2_ask_cap",
            conversationId: "c_b2_ask_1",
            mode: .ask,
            strategy: .ask,
            model: "carbon",
            status: .running,
            deliveryState: .running,
            runNonce: "11111111-2222-3333-4444-555555555555",
            createdAt: fixedProgressAnchor - 10,
            updatedAt: fixedProgressAnchor,
            lastProgressAt: fixedProgressAnchor
        )
        try ledger.upsertRun(askRun)

        await driver.setReadHook { _ in
            throw DriverError.transientWindowLost("Simulated transient sidebar loss")
        }

        for expectedCount in 1...3 {
            askRun = try await pipeline.pollSingleRunOnce(
                askRun, verifyProfile: .none, checkAXNow: true, autoDrain: false
            )
            #expect(askRun.status == RunStatus.running)
            #expect(askRun.consecutiveTransientCount == expectedCount)
            #expect(askRun.lastProgressAt == fixedProgressAnchor)
            #expect(askRun.note?.contains("transient_retry (\(expectedCount)/6)") == true)
        }

        // Healthy `.running` read clears `consecutiveTransientCount` back to 0 and refreshes `lastProgressAt`.
        await driver.setReadHook { _ in .running(elapsed: 15.0) }
        askRun = try await pipeline.pollSingleRunOnce(
            askRun, verifyProfile: .none, checkAXNow: true, autoDrain: false
        )
        #expect(askRun.status == RunStatus.running)
        #expect(askRun.consecutiveTransientCount == 0)
        #expect((askRun.lastProgressAt ?? 0) > fixedProgressAnchor)
        #expect(askRun.note == nil)

        // Now 6 consecutive transient failures stay `.running` (without bumping `lastProgressAt`),
        // and the 7th (`> maxConsecutiveTransientFailures`) escalates out of silent retry into `.failed`.
        let postRecoveryProgress = try #require(askRun.lastProgressAt)
        await driver.setReadHook { _ in
            throw DriverError.transientWindowLost("Persistent unrecoverable selection loop")
        }
        for expectedCount in 1...6 {
            askRun = try await pipeline.pollSingleRunOnce(
                askRun, verifyProfile: .none, checkAXNow: true, autoDrain: false
            )
            #expect(askRun.status == RunStatus.running)
            #expect(askRun.consecutiveTransientCount == expectedCount)
            #expect(askRun.lastProgressAt == postRecoveryProgress)
        }
        let exhaustedAsk = try await pipeline.pollSingleRunOnce(
            askRun, verifyProfile: .none, checkAXNow: true, autoDrain: false
        )
        #expect(exhaustedAsk.status == RunStatus.failed)
        #expect(exhaustedAsk.errorReason?.contains("transient_recovery_exhausted") == true)

        // 2. Slot run with exhausted auto-resume budget (`autoResumeCount == 2`): exceeding 6 consecutive
        //    transient failures stops silent lease renewal and fails/releases the slot cleanly.
        let acq = try await ws.acquireSlot(
            mode: "pack",
            runId: "run_b2_slot_exhausted",
            runNonce: UUID().uuidString.lowercased(),
            brief: "# Brief\nSlot cap check.",
            authorizedFolders: authFolders
        )
        let slotAnchor = Date().timeIntervalSince1970 - 300.0
        var slotRun = RunRecord(
            runId: "run_b2_slot_exhausted",
            conversationId: "c_b2_slot_cap",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .running,
            deliveryState: .running,
            slotId: acq.slotId,
            leaseId: acq.leaseId,
            folder: acq.slotPath,
            runNonce: acq.runNonce,
            createdAt: slotAnchor,
            updatedAt: slotAnchor,
            autoResumeCount: 2,
            lastProgressAt: slotAnchor,
            consecutiveTransientCount: 6
        )
        try ledger.upsertRun(slotRun)

        slotRun = try await pipeline.pollSingleRunOnce(
            slotRun, verifyProfile: .none, checkAXNow: true, autoDrain: false
        )
        #expect(slotRun.status == RunStatus.failed)
        #expect(slotRun.lastProgressAt == slotAnchor)
        #expect(slotRun.errorReason?.contains("transient_recovery_exhausted") == true)
    }

    @Test("P0-3.4.3: reserveEligibleSlot never sweeps <10800s active running slots & atomically cancels >=10800s")
    func p0ReserveEligibleSlotProtectsActiveRunningAndAtomicallyCancelsExpired() async throws {
        let root = try makeTempDir("gdd-p0-reserve-atomic")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let wallClock = OSAllocatedUnfairLock<Double>(initialState: 1_800_000_000.0)
        let monoClock = OSAllocatedUnfairLock<Double>(initialState: 30_000.0)

        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { wallClock.withLock { $0 } },
            uptimeProvider: { monoClock.withLock { $0 } },
            monotonicLeaseStore: MonotonicLeaseStore()
        )
        let slots = try ws.initSlots(count: 2)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }

        let t0 = wallClock.withLock { $0 }
        let acq1 = try await ws.acquireSlot(
            mode: "pack", runId: "job-active-slot1", runNonce: String.lowerUUID(),
            brief: "Active <3h slot", preferredSlot: "slot-1", ttlSec: 1800, authorizedFolders: auth
        )
        let marker1 = URL(fileURLWithPath: acq1.slotPath).appendingPathComponent("outputs/keep.md")
        try Data("must survive sibling acquire".utf8).write(to: marker1, options: .atomic)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-active-slot1", conversationId: "c_act_1", mode: .task, strategy: .slotPack,
                status: .running, slotId: "slot-1", leaseId: acq1.leaseId, folder: acq1.slotPath,
                runNonce: acq1.runNonce, createdAt: t0, updatedAt: t0, lastProgressAt: t0
            )
        )

        // Advance +2500s (> 1800s TTL, < 10_800s active cap): acquiring slot-2 MUST NOT sweep slot-1!
        let t2500 = t0 + 2_500.0
        wallClock.withLock { $0 = t2500 }
        monoClock.withLock { $0 = 32_500.0 }
        let slot1Snap = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(ws.isSlotClaimable(slot1Snap, at: t2500) == false)

        let acq2 = try await ws.acquireSlot(
            mode: "pack", runId: "job-slot2-long", runNonce: String.lowerUUID(),
            brief: "Slot 2 task", ttlSec: 1800, authorizedFolders: auth
        )
        #expect(acq2.slotId == "slot-2")
        let slot1AfterSibling = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slot1AfterSibling.status == "leased" && slot1AfterSibling.leaseId == acq1.leaseId)
        #expect(FileManager.default.fileExists(atPath: marker1.path) == true)
        #expect(ledger.getRun("job-active-slot1")?.status == .running)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-slot2-long", conversationId: "c_long_2", mode: .task, strategy: .slotPack,
                status: .running, slotId: "slot-2", leaseId: acq2.leaseId, folder: acq2.slotPath,
                runNonce: acq2.runNonce, createdAt: t2500, updatedAt: t2500, lastProgressAt: t2500
            )
        )

        // With both slots < 10_800s and .running, a 3rd acquire throws all-slots-busy without hijacking!
        await #expect(throws: SecurityError.self) {
            _ = try await ws.acquireSlot(
                mode: "pack", runId: "job-blocked-3", runNonce: String.lowerUUID(),
                brief: "Should fail busy", ttlSec: 1800, authorizedFolders: auth
            )
        }

        // Advance slot-1 past 10_800s active cap (keep slot-2 fresh): reclaiming slot-1 atomically cancels
        // `job-active-slot1` inside the same SQLite transaction with "Slot lease expired and reclaimed."!
        let t11000 = t0 + 11_000.0
        wallClock.withLock { $0 = t11000 }
        monoClock.withLock { $0 = 41_000.0 }
        _ = ws.renewSlotLease(slotId: "slot-2", expectedLeaseId: acq2.leaseId, ttlSec: 1800, now: t11000)
        // Reset slot-2 accumulatedActiveSeconds below 10_800s (`t11000 - t2500 == 8_500s < 10_800s`).
        #expect(
            ws.isSlotClaimable(
                try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" }), at: t11000
            ) == true
        )
        let reclaimed = try await ws.acquireSlot(
            mode: "pack", runId: "job-reclaimer", runNonce: String.lowerUUID(),
            brief: "Reclaim >3h expired slot-1", ttlSec: 1800, authorizedFolders: auth
        )
        #expect(reclaimed.slotId == "slot-1")
        let oldCancelled = try #require(ledger.getRun("job-active-slot1"))
        #expect(oldCancelled.status == RunStatus.cancelled)
        #expect(oldCancelled.errorReason == "Slot lease expired and reclaimed.")
        #expect(oldCancelled.elapsedSeconds >= 11_000.0)
        #expect(ledger.getRun("job-slot2-long")?.status == RunStatus.running)
    }

    @Test("P0-3.4.4: inspect(scope: slots, slot_action: release) atomically cancels owner without reassigned error")
    func p0ManualSlotReleaseAtomicallyCancelsOwnerAndAvoidsReassignedError() async throws {
        let root = try makeTempDir("gdd-p0-manual-release")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let clock = OSAllocatedUnfairLock<Double>(initialState: 1_805_000_000.0)

        let driver = SharedMockGeminiDriver(
            conversationPrefix: "c_p0_rel", defaultTurnState: .running(elapsed: 2.0)
        )
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } },
            monotonicLeaseStore: MonotonicLeaseStore()
        )
        let slots = try ws.initSlots(count: 1)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })
        let executor = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir, slotsRoot: slotsRoot, nowProvider: { clock.withLock { $0 } }
        )

        let disp = await executor.execute(
            name: "dispatch",
            arguments: .object(["prompt": "Long slot job", "slot_mode": "pack", "detach": true])
        )
        let jobId = try #require(disp.payload["job_id"]?.stringValue)
        #expect(ledger.getRun(jobId)?.status == RunStatus.running)

        clock.withLock { $0 += 95.0 }
        let relOut = await executor.execute(
            name: "inspect",
            arguments: .object(["scope": "slots", "slot_action": "release", "slot": "slot-1"])
        )
        #expect(relOut.isError == false)
        #expect(ledger.loadAllSlots().first { $0.slotId == "slot-1" }?.status == "idle")
        let cancelled = try #require(ledger.getRun(jobId))
        #expect(cancelled.status == RunStatus.cancelled)
        #expect(cancelled.errorReason == "Cancelled by manual slot release.")
        #expect(cancelled.slotId == nil && cancelled.leaseId == nil)
        #expect(cancelled.elapsedSeconds >= 94.0)

        clock.withLock { $0 += 10.0 }
        let keeperRep = await executor.pipeline.tickBackgroundKeeper(now: clock.withLock { $0 })
        #expect(keeperRep.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun(jobId)?.errorReason == "Cancelled by manual slot release.")
    }

    @Test("P0-3.4.5: harvested VerifyGate protection, 4 resubmit fences, no bare revival & post-submit quarantine")
    func p0HarvestedVerifyProtectionFourResubmitFencesAndPostSubmitQuarantine() async throws {
        let root = try makeTempDir("gdd-p0-fences")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let wallClock = OSAllocatedUnfairLock<Double>(initialState: 1_810_000_000.0)
        let monoClock = OSAllocatedUnfairLock<Double>(initialState: 50_000.0)

        let driver = SharedMockGeminiDriver(
            conversationPrefix: "c_p0_fence", defaultTurnState: .running(elapsed: 1.0)
        )
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { wallClock.withLock { $0 } },
            uptimeProvider: { monoClock.withLock { $0 } },
            monotonicLeaseStore: MonotonicLeaseStore()
        )
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000,
            nowProvider: { wallClock.withLock { $0 } }, shouldAutoDrainProvider: { false }
        )

        // 1. Harvest sets status="harvested", renews lease, and keeps slot unclaimable while owner is .running!
        let t0 = wallClock.withLock { $0 }
        let staleNonce = String.lowerUUID()
        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-stale-owner", runNonce: staleNonce,
            brief: "Build HTML page", preferredSlot: "slot-1", ttlSec: 600, authorizedFolders: auth
        )
        let staleRun = RunRecord(
            runId: "job-stale-owner", conversationId: "c_stale_conv", mode: .task, strategy: .slotPack,
            model: "carbon", status: .running, deliveryState: .running, maxRework: 2,
            slotId: "slot-1", leaseId: acq.leaseId, folder: acq.slotPath, workDir: acq.workDir,
            runNonce: staleNonce, requestedVerifyProfile: VerifyProfile.htmlCheck.rawValue,
            createdAt: t0, updatedAt: t0, lastProgressAt: t0
        )
        try ledger.upsertRun(staleRun)
        let brokenURL = URL(fileURLWithPath: acq.slotPath).appendingPathComponent("outputs/index.html")
        try Data("<html><body>no doctype</body></html>".utf8).write(to: brokenURL, options: .atomic)
        try writeBeaconJSON(
            at: acq.slotPath, runNonce: staleNonce, status: "done", summary: "Draft",
            outputs: ["outputs/index.html"]
        )

        wallClock.withLock { $0 = t0 + 500 }
        monoClock.withLock { $0 = 50_500 }
        _ = try await ws.harvest(
            slotPath: acq.slotPath, slotId: "slot-1", mode: "pack", sourceRepo: nil, baseCommit: nil,
            branch: nil, runId: staleRun.runId, expectedNonce: staleNonce, expectedLeaseId: acq.leaseId
        )
        let harvestedSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(harvestedSlot.status == "harvested")
        #expect((harvestedSlot.expiresAt ?? 0) >= t0 + 500 + 1800)
        #expect(ws.isMonotonicLeaseActive(for: harvestedSlot, at: t0 + 700) == true)
        #expect(ws.isSlotClaimable(harvestedSlot, at: t0 + 700) == false)

        // 2. Forcibly release slot-1 (atomically cancelling `job-stale-owner`) and assign slot-1 to a new owner!
        _ = try ws.releaseSlot(
            "slot-1", force: true, cancelOwnerReason: "Cancelled by manual slot release."
        )
        #expect(
            ws.renewSlotLease(slotId: "slot-1", expectedLeaseId: acq.leaseId, now: t0 + 710) == false
        )
        let foreignNonce = String.lowerUUID()
        let foreignAcq = try await ws.acquireSlot(
            mode: "pack", runId: "job-foreign-owner", runNonce: foreignNonce,
            brief: "Foreign active job", preferredSlot: "slot-1", ttlSec: 1800, authorizedFolders: auth
        )
        try Data("<html><body>broken foreign</body></html>".utf8).write(
            to: URL(fileURLWithPath: foreignAcq.slotPath).appendingPathComponent("outputs/index.html"),
            options: .atomic
        )
        try writeBeaconJSON(
            at: foreignAcq.slotPath, runNonce: foreignNonce, status: "done", summary: "Foreign beacon",
            outputs: ["outputs/index.html"]
        )
        let briefURL = URL(fileURLWithPath: foreignAcq.slotPath).appendingPathComponent("BRIEF.md")
        let beaconURL = URL(fileURLWithPath: foreignAcq.slotPath).appendingPathComponent("STATUS.json")
        let foreignBriefBefore = try Data(contentsOf: briefURL)
        let foreignBeaconBefore = try Data(contentsOf: beaconURL)
        #expect(
            ws.renewSlotLease(slotId: "slot-1", expectedLeaseId: acq.leaseId, now: t0 + 720) == false
        )

        // Exercise all 4 resubmit paths against the pre-cancellation `staleRun` value:
        // (a) Same-conversation auto-resume
        let outSame = try await pipeline.handleSlotInterruptionFailure(
            staleRun, reason: "mid_turn_stop", forceNewConversation: false, wallElapsed: 720,
            autoDrain: false
        )
        // (b) Relay new-conversation auto-resume
        let outRelay = try await pipeline.handleSlotInterruptionFailure(
            staleRun, reason: "mid_turn_stop", forceNewConversation: true, wallElapsed: 720,
            autoDrain: false
        )
        // (c) VerifyGate rework inside `finalizeSlotRunClaimed` (also test deferred-rework entry!)
        var deferredStale = staleRun
        deferredStale.note = ExecutionPipeline.deferredVerifyReworkNote(for: staleNonce)
        deferredStale.verifyJSON = VerifyOutcome(
            profile: "html_check", passed: false, summary: "Missing doctype", issues: ["no doctype"]
        ).toJSON().prettyPrintedJSONString()
        let outRework = try await pipeline.finalizeSlotRunClaimed(
            deferredStale, beaconMarkdown: nil, verifyProfile: .htmlCheck, wallElapsed: 720,
            autoDrain: false
        )
        // (d) Slot followup
        await #expect(throws: SecurityError.self) {
            _ = try await pipeline.followup(
                runId: staleRun.runId, conversationId: nil, prompt: "Late followup",
                approveButton: nil, noWait: true
            )
        }

        // Assert zero `driver.submit` calls, zero file corruption on foreign slot, and zero RunRecord revival!
        #expect((await driver.getSubmittedRequests()).isEmpty)
        #expect(outSame.status == RunStatus.cancelled)
        #expect(outRelay.status == RunStatus.cancelled)
        #expect(outRework.status == RunStatus.cancelled)
        #expect(ledger.getRun(staleRun.runId)?.status == RunStatus.cancelled)
        #expect(try Data(contentsOf: briefURL) == foreignBriefBefore)
        #expect(try Data(contentsOf: beaconURL) == foreignBeaconBefore)
        let foreignSlotAfter = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(foreignSlotAfter.status == "leased" && foreignSlotAfter.leaseId == foreignAcq.leaseId)

        // 3. Post-submit `onSubmitted` failure in `submitBoundSlotRequest` quarantines slot instead of releasing!
        struct SimulatedLedgerWriteFailure: Error {}
        await #expect(throws: SimulatedLedgerWriteFailure.self) {
            _ = try await pipeline.submitBoundSlotRequest(
                SubmitRequest(prompt: "Ignite", mode: .task, model: "carbon", folder: foreignAcq.slotPath),
                workspace: foreignAcq
            ) { _ in
                throw SimulatedLedgerWriteFailure()
            }
        }
        let quarantinedAfterThrow = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(quarantinedAfterThrow.status == "quarantined")
        #expect(quarantinedAfterThrow.convId == "c_p0_fence-1")
    }

    @Test("Blind-review P0: reserveEligibleSlot never deadlocks on harvested+running slot with empty monotonic cache")
    func blindReviewP0HarvestedRunningSlotAcquireNoDeadlock() async throws {
        let root = try makeTempDir("gdd-br-p0-harvest-tx")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("state", isDirectory: true))
        let clock = OSAllocatedUnfairLock<Double>(initialState: 7_500_000.0)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } },
            monotonicLeaseStore: MonotonicLeaseStore())
        let slots = try ws.initSlots(count: 2)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        let acq1 = try await ws.acquireSlot(
            mode: "pack", runId: "job-harv-1", runNonce: "nonce-harv-1", brief: "verify",
            preferredSlot: "slot-1", ttlSec: 1800, authorizedFolders: auth)
        let t0 = clock.withLock { $0 }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-harv-1", conversationId: "c_harv_1", mode: .task, strategy: .slotPack,
                status: .running, deliveryState: .running, slotId: acq1.slotId, leaseId: acq1.leaseId,
                folder: acq1.slotPath, workDir: acq1.workDir, runNonce: acq1.runNonce,
                createdAt: t0, updatedAt: t0, lastProgressAt: t0))
        // Simulate harvested verifying slot with expired wall TTL and empty monotonic/persisted cache:
        ws.clearMonotonicLease(slotId: "slot-1")
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.status = "harvested"
            map["slot-1"]?.expiresAt = t0 - 100
            map["slot-1"]?.accumulatedActiveSeconds = nil
        }
        clock.withLock { $0 += 200 }
        let acq2 = try await ws.acquireSlot(
            mode: "pack", runId: "job-harv-2", runNonce: "nonce-harv-2", brief: "second",
            preferredSlot: nil, ttlSec: 1800, authorizedFolders: auth)
        #expect(acq2.slotId == "slot-2")
        let slot1After = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slot1After.status == "harvested" && slot1After.runId == "job-harv-1")
    }
}
