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
    var extractCalls: Int = 0
    var authorizedFolders: [AuthorizedFolderEntry] = []
    private var seq: Int = 0

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) {
        authorizedFolders = folders
    }

    func setReadOutcomes(for convId: String, _ outcomes: [Result<TurnState, Error>]) {
        readOutcomesByConv[convId] = outcomes
    }

    func setExtractErrors(for convId: String, _ errors: [Error]) {
        extractErrorsByConv[convId] = errors
    }

    func setSubmitHook(_ hook: (@Sendable (SubmitRequest, Int) async throws -> SubmitResult?)?) {
        submitHook = hook
    }

    func setReadHook(_ hook: (@Sendable (ConversationRef) async throws -> TurnState?)?) {
        readHook = hook
    }

    func getSubmittedRequests() -> [SubmitRequest] { submittedRequests }
    func getExtractCalls() -> Int { extractCalls }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            authorizedFolders: includeFolders ? authorizedFolders : []
        )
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
            appliedModel: req.model,
            appliedLevel: req.mode == .task ? nil : req.level,
            appliedMode: req.mode,
            appliedFolder: req.folder,
            beforeImageCardCount: req.imageGen != nil ? 0 : nil
        )
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        if let hook = readHook, let custom = try await hook(conv) {
            return custom
        }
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
        _ conv: ConversationRef,
        beforeCardCount: Int,
        outputPath: String,
        minShortEdge: Int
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
            savedTo: url.standardizedFileURL.path,
            width: 1408,
            height: 1024,
            byteCount: pngHeader.count,
            sha256Prefix: "abcdef0123456789"
        )
    }
}

@Suite("v5.4.0 Daily Audit Core Bug Fixes: CancellationError Protection, Cross-Poll Image Retry, EmptyResponse Beacon & Slot Lease Ordering")
struct AuditBugFixesTests {
    private func makeTempRoot(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Defect 1: CancellationError in driver.read, driver.extractLatestImage, or auto_resume relay submit NEVER kills running tasks, NEVER releases slots, and rolls back run_nonce")
    func cancellationErrorPreservesRunningTasksSlotsAndRunNonce() async throws {
        let root = try makeTempRoot("gdd-audit-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let slots = try ws.initSlots(count: 2)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            relayRetryDelayNanoseconds: 5_000_000
        )

        // 1. Slot run: driver.read throws CancellationError -> rethrows CancellationError, keeps .running & slot leased!
        let (launchedSlot, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Slot In-Flight",
                    prompt: "Long slot build",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: auth
        )
        let slotRun = try #require(launchedSlot.first)
        let origNonce = slotRun.runNonce
        let slotPath = try #require(slotRun.folder)
        let slotId = try #require(slotRun.slotId)

        await driver.setReadOutcomes(for: slotRun.conversationId, [.failure(CancellationError())])
        do {
            _ = try await pipeline.pollSingleRunOnce(slotRun, verifyProfile: .none, checkAXNow: true)
            Issue.record("Expected CancellationError from pollSingleRunOnce on driver.read")
        } catch is CancellationError {
            // Expected
        }
        let afterReadCancel = try #require(ledger.getRun(slotRun.runId))
        #expect(afterReadCancel.status == .running)
        #expect(afterReadCancel.autoResumeCount == 0)
        #expect(afterReadCancel.runNonce == origNonce)
        #expect(await driver.getSubmittedRequests().count == 1)
        #expect(ws.slotStatus().first(where: { $0.slotId == slotId })?.status == "leased")

        // 2. Slot run auto_resume: real turn failure triggers handleSlotInterruptionFailure, then CancellationError
        //    during same-conv submit OR relay submit rolls back BRIEF.md run_nonce and keeps slot leased & .running!
        for cancelOnRelay in [false, true] {
            await driver.setSubmitHook { req, _ in
                if !cancelOnRelay {
                    // Cancel immediately on same-conversation auto_resume submit
                    throw CancellationError()
                }
                if req.conversation != nil {
                    // Fail same-conversation submit with normal error to enter relay branch, then cancel on relay!
                    throw DriverError.unavailable("Same conversation gone")
                }
                throw CancellationError()
            }
            await driver.setReadOutcomes(
                for: slotRun.conversationId,
                [.success(.failed(reason: "Transient renderer crash"))]
            )
            do {
                _ = try await pipeline.pollSingleRunOnce(slotRun, verifyProfile: .none, checkAXNow: true)
                Issue.record("Expected CancellationError during auto_resume (cancelOnRelay=\(cancelOnRelay))")
            } catch is CancellationError {
                // Expected
            }
            let afterResumeCancel = try #require(ledger.getRun(slotRun.runId))
            #expect(afterResumeCancel.status == .running)
            #expect(afterResumeCancel.errorReason == nil)
            #expect(afterResumeCancel.autoResumeCount == 0)
            #expect(afterResumeCancel.runNonce == origNonce)
            #expect(ws.slotStatus().first(where: { $0.slotId == slotId })?.status == "leased")
            let briefText = try String(
                contentsOf: URL(fileURLWithPath: slotPath).appendingPathComponent("BRIEF.md"),
                encoding: .utf8
            )
            #expect(briefText.contains(origNonce))
        }
        await driver.setSubmitHook(nil)

        // 3. askImage run: driver.extractLatestImage throws CancellationError -> keeps .running, not .failed!
        let (launchedImg, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Image In-Flight",
                    prompt: "Draw mountain",
                    strategy: .askImage,
                    mode: .ask,
                    model: "neon",
                    level: "low",
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true
        )
        let imgRun = try #require(launchedImg.first)
        await driver.setReadOutcomes(
            for: imgRun.conversationId,
            [.success(.done(markdown: "", steps: [], imageCardCount: 1))]
        )
        await driver.setExtractErrors(for: imgRun.conversationId, [CancellationError()])
        do {
            _ = try await pipeline.pollSingleRunOnce(imgRun, verifyProfile: .none, checkAXNow: true)
            Issue.record("Expected CancellationError from extractLatestImage")
        } catch is CancellationError {
            // Expected
        }
        let afterImgCancel = try #require(ledger.getRun(imgRun.runId))
        #expect(afterImgCancel.status == .running)
        #expect(afterImgCancel.errorReason == nil)
    }

    @Test("Defect 2.3: askImage cross-poll bounded extraction retry recovers on retry #1~#3 and fails only after >3 consecutive failures")
    func askImageCrossPollBoundedExtractionRetry() async throws {
        let root = try makeTempRoot("gdd-audit-img-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            maxIgnoredDomDoneChecks: 3
        )

        // Case A: Fails twice across polls (empty clipboard + missing copy menu item), succeeds on 3rd poll!
        let outA = root.appendingPathComponent("recovered-a.png").path
        let (launchedA, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Recoverable Image",
                    prompt: "Draw cat A",
                    strategy: .askImage,
                    mode: .ask,
                    model: "neon",
                    level: "low",
                    attachDiff: false,
                    downgradeBlocked: false,
                    outputFile: outA
                )
            ],
            detach: true
        )
        let runA = try #require(launchedA.first)
        await driver.setReadOutcomes(
            for: runA.conversationId,
            Array(repeating: .success(.done(markdown: "", steps: [], imageCardCount: 1)), count: 4)
        )
        await driver.setExtractErrors(
            for: runA.conversationId,
            [
                DriverError.submissionFailed("Clipboard did not receive image data after copy action."),
                DriverError.submissionFailed("Copy image menu item not found in generated image context menu."),
            ]
        )

        let poll1 = try await pipeline.pollSingleRunOnce(runA, verifyProfile: .none, checkAXNow: true)
        #expect(poll1.status == .running)
        #expect(poll1.ignoredDomDoneCount == 1)
        #expect(poll1.note?.contains("image_extract_retry (1/3)") == true)

        let poll2 = try await pipeline.pollSingleRunOnce(poll1, verifyProfile: .none, checkAXNow: true)
        #expect(poll2.status == .running)
        #expect(poll2.ignoredDomDoneCount == 2)
        #expect(poll2.note?.contains("image_extract_retry (2/3)") == true)

        let poll3 = try await pipeline.pollSingleRunOnce(poll2, verifyProfile: .none, checkAXNow: true)
        #expect(poll3.status == .done)
        #expect(poll3.imageGenerated == true)
        #expect(poll3.ignoredDomDoneCount == 0)
        #expect(FileManager.default.fileExists(atPath: outA))

        // Case B: Fails 4 consecutive times (exceeding 3 cross-poll retries) -> transitions to .failed!
        let (launchedB, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Exhausted Image",
                    prompt: "Draw cat B",
                    strategy: .askImage,
                    mode: .ask,
                    model: "neon",
                    level: "low",
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true
        )
        let runB = try #require(launchedB.first)
        await driver.setReadOutcomes(
            for: runB.conversationId,
            Array(repeating: .success(.done(markdown: "", steps: [], imageCardCount: 1)), count: 5)
        )
        await driver.setExtractErrors(
            for: runB.conversationId,
            Array(
                repeating: DriverError.submissionFailed("Clipboard did not receive image data after copy action."),
                count: 5
            )
        )
        let waitedB = try await pipeline.awaitRuns(runIds: [runB.runId], waitMode: "all", waitSeconds: 15)
        let finalB = try #require(waitedB.runs.first)
        #expect(finalB.status == .failed)
        #expect(finalB.errorReason?.contains("image_extract_failed:") == true)
        #expect(finalB.ignoredDomDoneCount == 3)
    }

    @Test("Defect 3.2: Slot run encountering DriverError.emptyResponse settles directly from valid disk STATUS.json without false failure or auto_resume")
    func slotEmptyResponseSettlesFromDiskBeacon() async throws {
        let root = try makeTempRoot("gdd-audit-empty-beacon")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let slots = try ws.initSlots(count: 3)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        // Launch 3 slot runs to verify "done", "needs_approval", and "failed" beacons written DURING driver.read
        //right before driver.read throws DriverError.emptyResponse!
        let (launched, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Slot Done Beacon",
                    prompt: "Task 1",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                ),
                CompiledTrack(
                    roleLabel: "Slot Approval Beacon",
                    prompt: "Task 2",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                ),
                CompiledTrack(
                    roleLabel: "Slot Failed Beacon",
                    prompt: "Task 3",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                ),
            ],
            detach: true,
            authorizedFolders: auth
        )
        #expect(launched.count == 3)
        let runDone = launched[0]
        let runAppr = launched[1]
        let runFail = launched[2]
        let submitsBefore = await driver.getSubmittedRequests().count

        await driver.setReadHook { conv in
            if conv.id == runDone.conversationId, let folder = runDone.folder {
                try "# Final Report\nAll green.\n".write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("outputs/REPORT.md"),
                    atomically: true,
                    encoding: .utf8
                )
                let b = """
                {"schema":"gdd-slot-pack/v1","run_nonce":"\(runDone.runNonce)","status":"done","summary":"Completed cleanly","outputs":["outputs/REPORT.md"]}
                """
                try b.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("STATUS.json"),
                    atomically: true,
                    encoding: .utf8
                )
                throw DriverError.emptyResponse(
                    "Gemini.app completed turn with empty extracted content (refusing to fabricate success).")
            }
            if conv.id == runAppr.conversationId, let folder = runAppr.folder {
                let b = """
                {"schema":"gdd-slot-pack/v1","run_nonce":"\(runAppr.runNonce)","status":"needs_approval","summary":"Need production DB confirmation","blocking_issues":["Approve","Reject"]}
                """
                try b.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("STATUS.json"),
                    atomically: true,
                    encoding: .utf8
                )
                throw DriverError.emptyResponse(
                    "Gemini.app completed turn with empty extracted content (refusing to fabricate success).")
            }
            if conv.id == runFail.conversationId, let folder = runFail.folder {
                let b = """
                {"schema":"gdd-slot-pack/v1","run_nonce":"\(runFail.runNonce)","status":"failed","summary":"Missing required fixture dataset in inputs/"}
                """
                try b.write(
                    to: URL(fileURLWithPath: folder).appendingPathComponent("STATUS.json"),
                    atomically: true,
                    encoding: .utf8
                )
                throw DriverError.emptyResponse(
                    "Gemini.app completed turn with empty extracted content (refusing to fabricate success).")
            }
            return nil
        }

        let settledDone = try await pipeline.pollSingleRunOnce(runDone, verifyProfile: .none, checkAXNow: true)
        #expect(settledDone.status == .done)
        #expect(settledDone.autoResumeCount == 0)
        #expect(settledDone.markdown?.contains("All green.") == true)
        #expect(ws.slotStatus().first(where: { $0.slotId == runDone.slotId })?.status == "idle")

        let settledAppr = try await pipeline.pollSingleRunOnce(runAppr, verifyProfile: .none, checkAXNow: true)
        #expect(settledAppr.status == .needsApproval)
        #expect(settledAppr.autoResumeCount == 0)
        #expect(settledAppr.approvalPrompt == "Need production DB confirmation")

        let settledFail = try await pipeline.pollSingleRunOnce(runFail, verifyProfile: .none, checkAXNow: true)
        #expect(settledFail.status == .failed)
        #expect(settledFail.autoResumeCount == 0)
        #expect(settledFail.errorReason == "Missing required fixture dataset in inputs/")
        #expect(ws.slotStatus().first(where: { $0.slotId == runFail.slotId })?.status == "idle")

        // Zero spurious auto_resume submissions triggered!
        #expect(await driver.getSubmittedRequests().count == submitsBefore)
    }

    @Test("Defect 4: launchPlan pre-inserts claiming RunRecord before acquireSlot so slot_leases never points to a missing runs row, and rolls back cleanly on submit failure")
    func slotLeaseAndRunsOrderingZeroOrphanWindow() async throws {
        let root = try makeTempRoot("gdd-audit-lease-order")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = AuditMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(auth)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        // 1. Inspect SQLite ledger mid-submit while slot-1 is leased: runs row MUST already exist with matching leaseId!
        let midSubmitVerified = OSAllocatedUnfairLock<Bool>(initialState: false)
        await driver.setSubmitHook { _, _ in
            let leasedSlots = ledger.loadAllSlots().filter { $0.status != "idle" }
            if let leased = leasedSlots.first,
                let rid = leased.runId,
                let runRow = ledger.getRun(rid),
                runRow.leaseId == leased.leaseId,
                runRow.slotId == "claiming"
            {
                midSubmitVerified.withLock { $0 = true }
            }
            return nil
        }

        let (launched, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Ordered Slot Launch",
                    prompt: "Verify lease ordering",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    level: nil,
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: auth
        )
        #expect(midSubmitVerified.withLock { $0 } == true)
        let activeRun = try #require(launched.first)
        #expect(activeRun.status == .running)
        #expect(activeRun.slotId == "slot-1")
        #expect(activeRun.queuedSpecJSON == nil)
        _ = try await pipeline.cancelRunAndDrain(activeRun.runId)

        // 2. When driver.submit throws an error, slot lease releases to idle AND pre-inserted runs row rolls back to .cancelled!
        await driver.setSubmitHook { _, _ in
            throw DriverError.unavailable("Simulated submit failure")
        }
        do {
            _ = try await pipeline.launchPlan(
                tracks: [
                    CompiledTrack(
                        roleLabel: "Failing Slot Launch",
                        prompt: "Should rollback cleanly",
                        strategy: .slotPack,
                        mode: .task,
                        model: "carbon",
                        level: nil,
                        attachDiff: false,
                        downgradeBlocked: false
                    )
                ],
                detach: true,
                authorizedFolders: auth
            )
            Issue.record("Expected launchPlan to throw simulated submit failure")
        } catch is DriverError {
            // Expected
        }
        #expect(ws.slotStatus().first(where: { $0.slotId == "slot-1" })?.status == "idle")
        #expect(ledger.queuedRunCount() == 0)
        #expect(ledger.listActiveSlotRuns().isEmpty)
    }
}
