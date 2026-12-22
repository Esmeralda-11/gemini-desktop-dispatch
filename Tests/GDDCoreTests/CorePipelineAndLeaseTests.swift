import Foundation
import Testing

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
}
