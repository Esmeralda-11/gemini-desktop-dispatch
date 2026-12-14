import Darwin
import Foundation
import os
import Testing
@testable import GDDCore

private actor AuditMockDriver: GeminiDriving {
    var submittedRequests: [SubmitRequest] = []
    var readOutcomesByConv: [String: [Result<TurnState, Error>]] = [:]
    var extractErrorsByConv: [String: [Error]] = [:]
    var submitHook: (@Sendable (SubmitRequest, Int) async throws -> SubmitResult?)?
    var readHook: (@Sendable (ConversationRef) async throws -> TurnState?)?
    var pendingResolveHook: (@Sendable (ConversationRef) async throws -> ConversationRef?)?
    var extractCalls: Int = 0
    var authorizedFolders: [AuthorizedFolderEntry] = []
    private var seq: Int = 0

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) { authorizedFolders = folders }
    func setReadOutcomes(for convId: String, _ outcomes: [Result<TurnState, Error>]) {
        readOutcomesByConv[convId] = outcomes
    }
    func setExtractErrors(for convId: String, _ errors: [Error]) { extractErrorsByConv[convId] = errors }
    func setSubmitHook(_ hook: (@Sendable (SubmitRequest, Int) async throws -> SubmitResult?)?) { submitHook = hook }
    func setReadHook(_ hook: (@Sendable (ConversationRef) async throws -> TurnState?)?) { readHook = hook }
    func setPendingResolveHook(_ hook: (@Sendable (ConversationRef) async throws -> ConversationRef?)?) {
        pendingResolveHook = hook
    }
    func getSubmittedRequests() -> [SubmitRequest] { submittedRequests }
    func getExtractCalls() -> Int { extractCalls }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            authorizedFolders: includeFolders ? authorizedFolders : [])
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        let idx = seq
        seq += 1
        if let hook = submitHook, let custom = try await hook(req, idx) {
            submittedRequests.append(req)
            return custom
        }
        submittedRequests.append(req)
        let cid = req.conversation?.id ?? "c_audit_\(idx + 1)"
        return SubmitResult(
            conversation: ConversationRef(id: cid, title: "Audit \(idx + 1)"),
            appliedModel: req.model, appliedLevel: req.mode == .task ? nil : req.level,
            appliedMode: req.mode, appliedFolder: req.folder,
            beforeImageCardCount: req.imageGen != nil ? 0 : nil)
    }

    func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>)
        async throws -> ConversationRef?
    {
        try Task.checkCancellation()
        if let hook = pendingResolveHook { return try await hook(conv) }
        return nil
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        if let hook = readHook, let custom = try await hook(conv) { return custom }
        if var queue = readOutcomesByConv[conv.id], !queue.isEmpty {
            let next = queue.removeFirst()
            readOutcomesByConv[conv.id] = queue
            return try next.get()
        }
        return .running(elapsed: 1.0)
    }

    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }

    func extractLatestImage(
        _ conv: ConversationRef, beforeCardCount: Int, outputPath: String, minShortEdge: Int
    ) async throws -> ExtractedImageResult {
        extractCalls += 1
        if var errs = extractErrorsByConv[conv.id], !errs.isEmpty {
            let nextErr = errs.removeFirst()
            extractErrorsByConv[conv.id] = errs
            throw nextErr
        }
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        let url = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pngHeader.write(to: url, options: .atomic)
        return ExtractedImageResult(
            savedTo: url.standardizedFileURL.path, width: 1408, height: 1024,
            byteCount: pngHeader.count, sha256Prefix: "abcdef0123456789")
    }
}

@Suite("v5.4.0 Audit Core Bug Fixes: Claiming Recovery, Cancel Lease Release, FIFO Fairness & Cancellation")
struct AuditBugFixesTests {
    private func makeTempRoot(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSlotTrack(_ label: String, prompt: String = "Slot build") -> CompiledTrack {
        CompiledTrack(
            roleLabel: label, prompt: prompt, strategy: .slotPack, mode: .task, model: "carbon",
            level: nil, attachDiff: false, downgradeBlocked: false)
    }

    @Test("CancellationError in read, extractLatestImage, auto_resume, pending timeout, or rework preserves state")
    func cancellationErrorPreservesRunningTasksSlotsRunNonceAndReworkBeacon() async throws {
        let root = try makeTempRoot("gdd-audit-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 2)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 5_000_000, relayRetryDelayNanoseconds: 5_000_000,
            pendingConversationTimeoutSeconds: 0.05)

        let (launchedSlot, _) = try await pipeline.launchPlan(
            tracks: [makeSlotTrack("Slot In-Flight")], detach: true, authorizedFolders: auth)
        let slotRun = try #require(launchedSlot.first)
        let origNonce = slotRun.runNonce
        let slotPath = try #require(slotRun.folder)
        let slotId = try #require(slotRun.slotId)

        // 1. driver.read throws CancellationError -> keeps .running & slot leased.
        await driver.setReadOutcomes(for: slotRun.conversationId, [.failure(CancellationError())])
        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.pollSingleRunOnce(slotRun, verifyProfile: .none, checkAXNow: true)
        }
        let afterReadCancel = try #require(ledger.getRun(slotRun.runId))
        #expect(afterReadCancel.status == .running)
        #expect(afterReadCancel.runNonce == origNonce)
        #expect(ws.slotStatus().first(where: { $0.slotId == slotId })?.status == "leased")

        // 2. auto_resume same-conv & relay submit CancellationError rolls back BRIEF.md nonce.
        for cancelOnRelay in [false, true] {
            await driver.setSubmitHook { req, _ in
                if !cancelOnRelay { throw CancellationError() }
                if req.conversation != nil { throw DriverError.unavailable("Same conversation gone") }
                throw CancellationError()
            }
            await driver.setReadOutcomes(
                for: slotRun.conversationId, [.success(.failed(reason: "Transient renderer crash"))])
            await #expect(throws: CancellationError.self) {
                _ = try await pipeline.pollSingleRunOnce(slotRun, verifyProfile: .none, checkAXNow: true)
            }
            let afterResumeCancel = try #require(ledger.getRun(slotRun.runId))
            #expect(afterResumeCancel.status == .running)
            #expect(afterResumeCancel.autoResumeCount == 0)
            #expect(afterResumeCancel.runNonce == origNonce)
            let briefText = try String(
                contentsOf: URL(fileURLWithPath: slotPath).appendingPathComponent("BRIEF.md"), encoding: .utf8)
            #expect(briefText.contains(origNonce))
        }
        await driver.setSubmitHook(nil)

        // 3. [P2-4] finalizeSlotRun VerifyGate rework backs up STATUS.json and atomically restores it on cancel!
        try "<div>missing doctype</div>".write(
            to: URL(fileURLWithPath: slotPath).appendingPathComponent("outputs/index.html"),
            atomically: true, encoding: .utf8)
        let beaconURL = URL(fileURLWithPath: slotPath).appendingPathComponent("STATUS.json")
        let originalBeacon =
            #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(origNonce)","status":"done","summary":"Built v1","#
            + #""outputs":["outputs/index.html"]}"#
        try originalBeacon.write(to: beaconURL, atomically: true, encoding: .utf8)
        await driver.setSubmitHook { _, _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.pollSingleRunOnce(slotRun, verifyProfile: .htmlCheck, checkAXNow: false)
        }
        await driver.setSubmitHook(nil)
        #expect(FileManager.default.fileExists(atPath: beaconURL.path))
        let restoredBeaconText = try String(contentsOf: beaconURL, encoding: .utf8)
        #expect(restoredBeaconText == originalBeacon)
        let restoredBrief = try String(
            contentsOf: URL(fileURLWithPath: slotPath).appendingPathComponent("BRIEF.md"), encoding: .utf8)
        #expect(restoredBrief.contains(origNonce))
        #expect(ledger.getRun(slotRun.runId)?.reworkCount == 0)
        // Next non-cancelled poll sees the restored STATUS.json and dispatches rework round 1 cleanly!
        let reworked = try await pipeline.pollSingleRunOnce(slotRun, verifyProfile: .htmlCheck, checkAXNow: false)
        #expect(reworked.status == .running)
        #expect(reworked.reworkCount == 1)
        #expect(reworked.runNonce != origNonce)

        // 4. [P1-2] Overdue pending-* conversation cancelled mid-resolve throws CancellationError instead of failing!
        let overduePending = RunRecord(
            runId: "job-overdue-pend", conversationId: "pending-overdue-1", mode: .ask, strategy: .ask,
            model: "carbon", status: .running, createdAt: Date().timeIntervalSince1970 - 30)
        try ledger.upsertRun(overduePending)
        let cancelledPollTask = Task {
            try await withTaskCancellationHandler {
                try await Task.sleep(nanoseconds: 30_000_000)
                return try await pipeline.pollSingleRunOnce(overduePending, verifyProfile: .none, checkAXNow: true)
            } onCancel: {}
        }
        cancelledPollTask.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelledPollTask.value }
        #expect(ledger.getRun("job-overdue-pend")?.status == .running)

        // 5. askImage extractLatestImage CancellationError keeps .running.
        let (launchedImg, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Image In-Flight", prompt: "Draw mountain", strategy: .askImage, mode: .ask,
                    model: "neon", level: "low", attachDiff: false, downgradeBlocked: false)
            ],
            detach: true)
        let imgRun = try #require(launchedImg.first)
        await driver.setReadOutcomes(
            for: imgRun.conversationId, [.success(.done(markdown: "", steps: [], imageCardCount: 1))])
        await driver.setExtractErrors(for: imgRun.conversationId, [CancellationError()])
        await #expect(throws: CancellationError.self) {
            _ = try await pipeline.pollSingleRunOnce(imgRun, verifyProfile: .none, checkAXNow: true)
        }
        #expect(ledger.getRun(imgRun.runId)?.status == .running)
    }

    @Test("askImage cross-poll bounded extraction retry recovers empty clipboard, missing menu, and thumbnailTooSmall")
    func askImageCrossPollBoundedExtractionRetryIncludingThumbnail() async throws {
        let root = try makeTempRoot("gdd-audit-img-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 5_000_000, maxIgnoredDomDoneChecks: 3)

        let outA = root.appendingPathComponent("recovered-a.png").path
        let (launchedA, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Recoverable Image", prompt: "Draw cat A", strategy: .askImage, mode: .ask,
                    model: "neon", level: "low", attachDiff: false, downgradeBlocked: false, outputFile: outA)
            ],
            detach: true)
        let runA = try #require(launchedA.first)
        await driver.setReadOutcomes(
            for: runA.conversationId,
            Array(repeating: .success(.done(markdown: "", steps: [], imageCardCount: 1)), count: 5))
        await driver.setExtractErrors(
            for: runA.conversationId,
            [
                DriverError.submissionFailed("Clipboard did not receive image data after copy action."),
                DriverError.submissionFailed("Copy image menu item not found in generated image context menu."),
                DriverError.submissionFailed("Copied image (512x512) is smaller than minimum short edge 1024px."),
            ])

        let poll1 = try await pipeline.pollSingleRunOnce(runA, verifyProfile: .none, checkAXNow: true)
        #expect(poll1.status == .running && poll1.ignoredDomDoneCount == 1)
        let poll2 = try await pipeline.pollSingleRunOnce(poll1, verifyProfile: .none, checkAXNow: true)
        #expect(poll2.status == .running && poll2.ignoredDomDoneCount == 2)
        let poll3 = try await pipeline.pollSingleRunOnce(poll2, verifyProfile: .none, checkAXNow: true)
        #expect(poll3.status == .running && poll3.ignoredDomDoneCount == 3)
        let poll4 = try await pipeline.pollSingleRunOnce(poll3, verifyProfile: .none, checkAXNow: true)
        #expect(poll4.status == .done && poll4.imageGenerated == true && poll4.ignoredDomDoneCount == 0)
        #expect(FileManager.default.fileExists(atPath: outA))

        let (launchedB, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Exhausted Image", prompt: "Draw cat B", strategy: .askImage, mode: .ask,
                    model: "neon", level: "low", attachDiff: false, downgradeBlocked: false)
            ],
            detach: true)
        let runB = try #require(launchedB.first)
        await driver.setReadOutcomes(
            for: runB.conversationId,
            Array(repeating: .success(.done(markdown: "", steps: [], imageCardCount: 1)), count: 5))
        await driver.setExtractErrors(
            for: runB.conversationId,
            Array(
                repeating: DriverError.submissionFailed(
                    "Copied image (256x256) is smaller than minimum short edge 1024px."),
                count: 5))
        let waitedB = try await pipeline.awaitRuns(runIds: [runB.runId], waitMode: "all", waitSeconds: 15)
        let finalB = try #require(waitedB.runs.first)
        #expect(finalB.status == .failed)
        #expect(finalB.errorReason?.contains("image_extract_failed:") == true)
        #expect(finalB.ignoredDomDoneCount == 3)
    }

    @Test("Slot run encountering DriverError.emptyResponse settles directly from valid disk STATUS.json")
    func slotEmptyResponseSettlesFromDiskBeacon() async throws {
        let root = try makeTempRoot("gdd-audit-empty-beacon")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 3)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000)

        let (launched, _) = try await pipeline.launchPlan(
            tracks: [makeSlotTrack("Done"), makeSlotTrack("Approval"), makeSlotTrack("Failed")],
            detach: true, authorizedFolders: auth)
        let (runDone, runAppr, runFail) = (launched[0], launched[1], launched[2])
        let submitsBefore = await driver.getSubmittedRequests().count

        await driver.setReadHook { conv in
            if conv.id == runDone.conversationId, let folder = runDone.folder {
                try "# Final Report\nAll green.\n".write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("outputs/REPORT.md"),
                    atomically: true, encoding: .utf8)
                let b =
                    #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(runDone.runNonce)","status":"done","#
                    + #""summary":"Completed cleanly","outputs":["outputs/REPORT.md"]}"#
                try b.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("STATUS.json"),
                    atomically: true, encoding: .utf8)
                throw DriverError.emptyResponse("Empty AX output.")
            }
            if conv.id == runAppr.conversationId, let folder = runAppr.folder {
                let b =
                    #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(runAppr.runNonce)","status":"needs_approval","#
                    + #""summary":"Need production DB confirmation","blocking_issues":["Approve","Reject"]}"#
                try b.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("STATUS.json"),
                    atomically: true, encoding: .utf8)
                throw DriverError.emptyResponse("Empty AX output.")
            }
            if conv.id == runFail.conversationId, let folder = runFail.folder {
                let b =
                    #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(runFail.runNonce)","status":"failed","#
                    + #""summary":"Missing required fixture dataset in inputs/"}"#
                try b.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("STATUS.json"),
                    atomically: true, encoding: .utf8)
                throw DriverError.emptyResponse("Empty AX output.")
            }
            return nil
        }

        let settledDone = try await pipeline.pollSingleRunOnce(runDone, verifyProfile: .none, checkAXNow: true)
        #expect(settledDone.status == .done && settledDone.autoResumeCount == 0)
        #expect(settledDone.markdown?.contains("All green.") == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == runDone.slotId })?.status == "idle")

        let settledAppr = try await pipeline.pollSingleRunOnce(runAppr, verifyProfile: .none, checkAXNow: true)
        #expect(settledAppr.status == .needsApproval && settledAppr.approvalPrompt == "Need production DB confirmation")

        let settledFail = try await pipeline.pollSingleRunOnce(runFail, verifyProfile: .none, checkAXNow: true)
        #expect(settledFail.status == .failed)
        #expect(settledFail.errorReason == "Missing required fixture dataset in inputs/")
        #expect(await driver.getSubmittedRequests().count == submitsBefore)
    }

    @Test("[P0-1] Stale claiming zombie recovers expired or >180s leased slot while protecting in-flight claiming")
    func p01StaleClaimingZombieRecoveryAndInFlightProtection() async throws {
        let root = try makeTempRoot("gdd-p01-claiming")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let clockBox = OSAllocatedUnfairLock<Double>(initialState: 10_000.0)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 5_000_000, nowProvider: { clockBox.withLock { $0 } })

        // Case A: Crashed claiming run with EXPIRED status="leased" slot (even < 180s old) recovers & drains!
        let specA = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(prompt: "Zombie A", slotMode: "pack", strategy: .slotPack))
        try ledger.withSlotTransaction { map in
            var s = map["slot-1"]!
            (s.status, s.leaseId, s.runId, s.acquiredAt, s.expiresAt) =
                ("leased", "lease-zombie-a", "job-zombie-a", 9_000.0, 9_950.0)
            map["slot-1"] = s
        }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-zombie-a", mode: .task, strategy: .slotPack, status: .queued,
                slotId: "claiming", leaseId: "lease-zombie-a", createdAt: 9_980.0, updatedAt: 9_980.0,
                queuedSpecJSON: specA))
        // Manually adjust updatedAt in DB via clock or test expired lease directly:
        // Note upsertRun keeps provided updatedAt (9_980.0), so now(10_000) - updatedAt(9_980) == 20s (< 180s)!
        let drainedA = await pipeline.drainQueueCore(authorizedFolders: auth)
        #expect(drainedA.map(\.runId) == ["job-zombie-a"])
        #expect(ledger.getRun("job-zombie-a")?.status == .running)
        #expect(ledger.getRun("job-zombie-a")?.slotId == "slot-1")
        _ = try await pipeline.cancelRunAndDrain("job-zombie-a")

        // Case B: Crashed claiming run (>180s old) holding an UNEXPIRED status="leased" slot force-releases & drains!
        let nowReal = Date().timeIntervalSince1970
        clockBox.withLock { $0 = nowReal }
        let specB = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(prompt: "Zombie B", slotMode: "pack", strategy: .slotPack))
        try ledger.withSlotTransaction { map in
            var s = map["slot-1"]!
            (s.status, s.leaseId, s.runId, s.acquiredAt, s.expiresAt) =
                ("leased", "lease-zombie-b", "job-zombie-b", nowReal - 250, nowReal + 1500)
            map["slot-1"] = s
        }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-zombie-b", mode: .task, strategy: .slotPack, status: .queued,
                slotId: "claiming", leaseId: "lease-zombie-b",
                createdAt: nowReal - 250, updatedAt: nowReal - 250, queuedSpecJSON: specB))
        // Case C alongside B: An actively in-flight claiming run MUST NOT be reset even if >180s old!
        let specC = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(prompt: "InFlight C", slotMode: "pack", strategy: .slotPack))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-inflight-c", mode: .task, strategy: .slotPack, status: .queued,
                slotId: "claiming", createdAt: nowReal - 300, updatedAt: nowReal - 300, queuedSpecJSON: specC))
        pipeline.markClaimingInFlight("job-inflight-c")
        defer { pipeline.unmarkClaimingInFlight("job-inflight-c") }

        let drainedB = await pipeline.drainQueueIfPossible()
        #expect(drainedB.map(\.runId) == ["job-zombie-b"])
        #expect(ledger.getRun("job-zombie-b")?.status == .running)
        #expect(ledger.getRun("job-inflight-c")?.slotId == "claiming")
        #expect(ledger.getRun("job-inflight-c")?.status == .queued)
    }

    @Test("[P0-2 + P2-3 + P2-2] cancelRun during claiming frees slot without revival and launchPlan obeys FIFO")
    func p02CancelDuringClaimingNoRevivalBatchRollbackAndFIFOFairness() async throws {
        let root = try makeTempRoot("gdd-p02-fifo")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true))
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000)

        // 1. Mid-submit cancelRun while run is still slotId == "claiming":
        //    cancelRun immediately frees slot-1 & clears slotId/leaseId, and launchPlan MUST NOT revive to .running!
        let midSubmitCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        await driver.setSubmitHook { _, _ in
            if let leased = ledger.loadAllSlots().first(where: { $0.status != "idle" }),
                let rid = leased.runId,
                let row = ledger.getRun(rid),
                row.slotId == "claiming"
            {
                let cancelled = try pipeline.cancelRun(rid)
                if cancelled.status == .cancelled && cancelled.slotId == nil && cancelled.leaseId == nil
                    && ws.slotStatus().first?.status == "idle"
                {
                    midSubmitCancelled.withLock { $0 = true }
                }
            }
            return nil
        }
        let (launched1, _) = try await pipeline.launchPlan(
            tracks: [makeSlotTrack("Cancelled Mid-Submit")], detach: true, authorizedFolders: auth)
        await driver.setSubmitHook(nil)
        #expect(midSubmitCancelled.withLock { $0 } == true)
        let final1 = try #require(launched1.first)
        #expect(final1.status == .cancelled)
        #expect(ledger.getRun(final1.runId)?.status == .cancelled)
        #expect(ledger.getRun(final1.runId)?.slotId == nil)
        #expect(ledger.getRun(final1.runId)?.leaseId == nil)
        let slot1AfterCancel = try #require(ws.slotStatus().first)
        #expect(slot1AfterCancel.status == "idle")
        #expect(slot1AfterCancel.convId == nil)

        // 2. [P2-2] FIFO fairness: when an older slot task is already queued (slotId == nil), a new launchPlan
        //    MUST NOT jump the queue to steal the idle slot, and draining starts the older task FIRST!
        pipeline.setShouldAutoDrainProvider { false }
        let olderSpec = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(prompt: "Older FIFO Task", slotMode: "pack", roleLabel: "Older", strategy: .slotPack))
        let baseEpoch = Date().timeIntervalSince1970 - 50
        try ledger.upsertRun(
            RunRecord(
                runId: "job-fifo-older", title: "Older", roleLabel: "Older", mode: .task, strategy: .slotPack,
                status: .queued, createdAt: baseEpoch, updatedAt: baseEpoch, queuedSpecJSON: olderSpec))
        let (launchedNewer, _) = try await pipeline.launchPlan(
            tracks: [makeSlotTrack("Newer")], detach: true, authorizedFolders: auth)
        let newerRun = try #require(launchedNewer.first)
        #expect(newerRun.status == .queued)
        #expect(newerRun.slotId == nil)
        #expect(ws.slotStatus().first?.status == "idle")

        pipeline.setShouldAutoDrainProvider { true }
        let drainedFIFO = await pipeline.drainQueueIfPossible()
        #expect(drainedFIFO.map(\.runId) == ["job-fifo-older"])
        #expect(ledger.getRun("job-fifo-older")?.status == .running)
        #expect(ledger.getRun(newerRun.runId)?.status == .queued)
        _ = try? pipeline.cancelRun(newerRun.runId)
        _ = try? await pipeline.cancelRunAndDrain("job-fifo-older")

        // 3. Batch rollback on Track 2 failure releases Track 1's slot lease and clears slotId/leaseId.
        let twoSlots = try ws.initSlots(count: 2)
        let authTwo = twoSlots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authTwo)
        let callCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        await driver.setSubmitHook { _, _ in
            let n = callCounter.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 2 { throw DriverError.unavailable("Track 2 submit failed") }
            return nil
        }
        await #expect(throws: DriverError.self) {
            _ = try await pipeline.launchPlan(
                tracks: [makeSlotTrack("Batch 1"), makeSlotTrack("Batch 2")],
                detach: true, authorizedFolders: authTwo)
        }
        #expect(ws.slotStatus().allSatisfy { $0.status == "idle" })
        #expect(ledger.listActiveSlotRuns().isEmpty)
        #expect(ledger.queuedRunCount() == 0)
    }
}
