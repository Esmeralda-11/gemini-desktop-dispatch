import Foundation
import Testing

@testable import GDDCore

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
