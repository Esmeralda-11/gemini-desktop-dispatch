import Darwin
import Foundation
import Testing
@testable import GDDCore

private actor AffinityAndRecallMockDriver: GeminiDriving {
    var submittedRequests: [SubmitRequest] = []
    var turnStatesByConvId: [String: [TurnState]] = [:]
    var authorizedFoldersOverride: [AuthorizedFolderEntry] = []
    var attachedFolderHintOverride: String? = nil
    var foregroundActiveOverride: Bool = false
    var parkCallCount: Int = 0
    var recallReasons: [String] = []
    var releasedHoldReasons: [String?] = []
    var rescueCallCount: Int = 0
    private var nextId: Int = 0

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) {
        authorizedFoldersOverride = folders
    }

    func setAttachedFolderHint(_ hint: String?) {
        attachedFolderHintOverride = hint
    }

    func setForegroundActive(_ active: Bool) {
        foregroundActiveOverride = active
    }

    func setTurnStates(for convId: String, states: [TurnState]) {
        turnStatesByConvId[convId] = states
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            availableLevelsByModel: includeModels ? [
                "auto": [],
                "hydrogen": ["low", "medium", "high"],
                "neon": ["low", "medium", "high"],
                "carbon": ["low", "medium", "high"],
            ] : [:],
            authorizedFolders: includeFolders ? authorizedFoldersOverride : [],
            notes: []
        )
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        submittedRequests.append(req)
        nextId += 1
        let convId = req.conversation?.id ?? "conv-aff-\(nextId)"
        let ref = ConversationRef(
            id: convId,
            title: "Mock \(nextId)"
        )
        return SubmitResult(
            conversation: ref,
            appliedModel: req.model,
            appliedLevel: req.mode == .task ? nil : req.level,
            appliedMode: req.mode,
            appliedFolder: req.folder
        )
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        if var seq = turnStatesByConvId[conv.id], !seq.isEmpty {
            let next = seq.removeFirst()
            if !seq.isEmpty {
                turnStatesByConvId[conv.id] = seq
            }
            return next
        }
        return .running(elapsed: 0.2)
    }

    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }

    func currentAttachedFolderHint() async -> String? {
        attachedFolderHintOverride
    }

    func isUserActivelyUsingGeminiForeground() async -> Bool {
        foregroundActiveOverride
    }

    func recallWindowToMainDisplay(reason: String) async {
        recallReasons.append(reason)
    }

    func releaseRecallHold(reason: String?) async {
        releasedHoldReasons.append(reason)
    }

    func parkWindowOnStageIfEnabled() async {
        parkCallCount += 1
    }

    func rescueWindowIfOffscreen() async {
        rescueCallCount += 1
    }

    func getRecallReasons() -> [String] { recallReasons }
    func getReleasedHoldReasons() -> [String?] { releasedHoldReasons }
    func getParkCallCount() -> Int { parkCallCount }
    func getSubmittedCount() -> Int { submittedRequests.count }
}

@Suite("Wave 2: Slot Affinity Scheduling, Queue/Snapshot Propagation & Approval Main-Display Recall")
struct SlotAffinityAndRecallTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePackTrack(_ prompt: String, role: String = "Slot Task") -> CompiledTrack {
        CompiledTrack(
            roleLabel: role,
            prompt: prompt,
            strategy: .slotPack,
            mode: .task,
            model: "carbon",
            level: nil,
            attachDiff: false,
            downgradeBlocked: false
        )
    }

    @Test("WorkspaceEngine.slotId(matchingFolderHint:authorizedFolders:) enforces path normalization, slot-1..6 root bounds, and strict whitelist")
    func workspaceSlotIdMatchingNormalizationBoundsAndWhitelist() throws {
        let root = try makeTempDir("gdd-slot-hint")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)

        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)

        // Works read-only even before initSlots() is invoked on disk.
        let preInitSlot3 = slotsRoot.appendingPathComponent("slot-3").path
        #expect(ws.slotId(matchingFolderHint: preInitSlot3 + "///", authorizedFolders: nil) == "slot-3")

        // Initialize 8 slots to verify out-of-range slot-7/slot-8 are rejected (strictly slot-1..slot-6).
        let allSlots = try ws.initSlots(count: 8)
        let authOneTwoThree = allSlots.prefix(3).map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }

        // Case-insensitive + trailing slash normalization matches slot-3.
        let mixedCaseHint = allSlots[2].path.replacingOccurrences(of: "slot-3", with: "SLOT-3") + "//"
        #expect(ws.slotId(matchingFolderHint: mixedCaseHint, authorizedFolders: authOneTwoThree) == "slot-3")

        // Rejects nil, empty, bare basename, parent directory, child workspace directory, and slot-7.
        #expect(ws.slotId(matchingFolderHint: nil, authorizedFolders: authOneTwoThree) == nil)
        #expect(ws.slotId(matchingFolderHint: "   ", authorizedFolders: authOneTwoThree) == nil)
        #expect(ws.slotId(matchingFolderHint: "slot-3", authorizedFolders: authOneTwoThree) == nil)
        #expect(ws.slotId(matchingFolderHint: slotsRoot.path, authorizedFolders: authOneTwoThree) == nil)
        #expect(ws.slotId(matchingFolderHint: allSlots[2].path + "/workspace", authorizedFolders: authOneTwoThree) == nil)
        let slot7Auth = [AuthorizedFolderEntry(path: allSlots[6].path, name: "slot-7")]
        #expect(ws.slotId(matchingFolderHint: allSlots[6].path, authorizedFolders: slot7Auth) == nil)
        #expect(ws.slotId(matchingFolderHint: allSlots[6].path, authorizedFolders: nil) == nil)

        // Rejects leaf symlink masquerading as a slot path.
        let symlinkURL = root.appendingPathComponent("slot-3-link")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: allSlots[2].path)
        #expect(ws.slotId(matchingFolderHint: symlinkURL.path, authorizedFolders: nil) == nil)

        // Strict whitelist enforcement: slot-4 is NOT in authOneTwoThree -> MUST return nil!
        #expect(ws.slotId(matchingFolderHint: allSlots[3].path, authorizedFolders: authOneTwoThree) == nil)
        // Empty whitelist [] or non-slot-only whitelist also strictly rejects slot-3!
        #expect(ws.slotId(matchingFolderHint: allSlots[2].path, authorizedFolders: []) == nil)
        let nonSlotDir = root.appendingPathComponent("ExternalProject", isDirectory: true)
        try FileManager.default.createDirectory(at: nonSlotDir, withIntermediateDirectories: true)
        let nonSlotOnlyAuth = [AuthorizedFolderEntry(path: nonSlotDir.path, name: "ExternalProject")]
        #expect(ws.slotId(matchingFolderHint: allSlots[2].path, authorizedFolders: nonSlotOnlyAuth) == nil)
        #expect(ws.slotId(matchingFolderHint: nonSlotDir.path, authorizedFolders: nonSlotOnlyAuth) == nil)
    }

    @Test("Three-tier slot affinity: Priority 1 hot attached slot-3 > Priority 2 sticky lastSlotId > Priority 3 sequential fallback, with strict whitelist guard")
    func threeTierSlotAffinityAndUnauthorizedHintGuard() async throws {
        let root = try makeTempDir("gdd-affinity-tiers")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)

        let driver = AffinityAndRecallMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        // Initialize 4 physical slots; authorize ONLY slot-1, slot-2, slot-3 (slot-4 intentionally unauthorized).
        let slots = try ws.initSlots(count: 4)
        let authorizedThree = Array(slots.prefix(3)).map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authorizedThree)

        // Seed sticky session pointing to slot-2 while live attached hint points to slot-3.
        try ledger.upsertStickySession(SessionStickyRecord(
            conversationId: "sess-tier-test",
            stickyActive: true,
            lastRunId: "job-prev",
            lastSlotId: "slot-2",
            lastDigest: nil,
            lastStopDigest: nil,
            phase: "build",
            midTurnKey: nil,
            updatedAt: Date().timeIntervalSince1970
        ))
        await driver.setAttachedFolderHint(slots[2].path + "/") // hot slot-3

        // 1. Priority 1 wins: slot-3 (hot attached) is selected over slot-2 (sticky) and slot-1 (sequential)!
        let (runs1, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Tier 1 hot slot task")],
            sessionId: "sess-tier-test",
            detach: true
        )
        let r1 = try #require(runs1.first)
        #expect(r1.slotId == "slot-3")
        #expect(await driver.getParkCallCount() == 1)

        // 2. Priority 2 wins: keep slot-3 busy, re-seed sticky session to idle slot-2 while hot hint still points to busy slot-3 -> picks slot-2 over slot-1!
        try ledger.upsertStickySession(SessionStickyRecord(
            conversationId: "sess-tier-2",
            stickyActive: true,
            lastRunId: "job-prev-2",
            lastSlotId: "slot-2",
            lastDigest: nil,
            lastStopDigest: nil,
            phase: "build",
            midTurnKey: nil,
            updatedAt: Date().timeIntervalSince1970
        ))
        let (runs2, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Tier 2 sticky slot task")],
            sessionId: "sess-tier-2",
            detach: true
        )
        let r2 = try #require(runs2.first)
        #expect(r2.slotId == "slot-2")
        #expect(await driver.getParkCallCount() == 2)

        // 3. Priority 3 fallback: both hot slot-3 AND sticky slot-2 are now leased -> falls back sequentially to slot-1!
        let (runs3, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Tier 3 fallback task")],
            sessionId: "sess-tier-2",
            detach: true
        )
        let r3 = try #require(runs3.first)
        #expect(r3.slotId == "slot-1")

        // Release all 3 leased slots and verify unauthorized hints/sticky records NEVER bypass authorizedFolders whitelist.
        _ = try pipeline.cancelRun(r1.runId)
        _ = try pipeline.cancelRun(r2.runId)
        _ = try pipeline.cancelRun(r3.runId)
        #expect(ws.idleSlotCount(authorizedFolders: authorizedThree) == 3)

        await driver.setAttachedFolderHint(slots[3].path) // slot-4 exists & is idle, but UNAUTHORIZED!
        try ledger.upsertStickySession(SessionStickyRecord(
            conversationId: "sess-unauthed",
            stickyActive: true,
            lastRunId: "job-unauth",
            lastSlotId: "slot-4", // also UNAUTHORIZED!
            lastDigest: nil,
            lastStopDigest: nil,
            phase: "build",
            midTurnKey: nil,
            updatedAt: Date().timeIntervalSince1970
        ))
        let (runs4, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Whitelist enforcement task")],
            sessionId: "sess-unauthed",
            detach: true
        )
        let r4 = try #require(runs4.first)
        #expect(r4.slotId == "slot-1")
        #expect(r4.slotId != "slot-4")
    }

    @Test("Queue dequeue (drainQueueCore) and breakpoint partial-snapshot restore (acquireSlotFromPartialSnapshot & resumeRun) propagate slot affinity")
    func queueDrainAndPartialSnapshotResumePropagateSlotAffinity() async throws {
        let root = try makeTempDir("gdd-queue-snap-aff")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)

        let driver = AffinityAndRecallMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        // Authorize slot-1..slot-3 (slot-4 unauthorized).
        let slots = try ws.initSlots(count: 4)
        let authThree = Array(slots.prefix(3)).map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authThree)

        // 1. Occupy all 3 authorized slots, queueing the 4th task under `sess-queue`.
        let (initialRuns, _) = try await pipeline.launchPlan(
            tracks: [
                makePackTrack("Occupy 1"),
                makePackTrack("Occupy 2"),
                makePackTrack("Occupy 3"),
                makePackTrack("Queued 4"),
            ],
            sessionId: "sess-queue",
            detach: true
        )
        #expect(initialRuns.count == 4)
        #expect(initialRuns[3].status == .queued)
        let queuedJobId = initialRuns[3].runId

        // Release all 3 active slots directly (without auto-draining yet), set hot hint to slot-3, then drain!
        for active in initialRuns.prefix(3) {
            _ = try pipeline.cancelRun(active.runId)
        }
        await driver.setAttachedFolderHint(slots[2].path) // prefer slot-3 on dequeue!
        let drained = await pipeline.drainQueueIfPossible()
        #expect(drained.map(\.runId) == [queuedJobId])
        #expect(drained.first?.slotId == "slot-3")
        _ = try pipeline.cancelRun(queuedJobId)

        // 2. Direct `acquireSlotFromPartialSnapshot` honors `preferredSlot` and blocks unauthorized `preferredSlot`.
        let seedAcq = try await ws.acquireSlot(
            mode: "pack",
            runId: "job-snap-seed",
            runNonce: "nonce-seed",
            brief: "Build partial checkpoint",
            authorizedFolders: authThree
        )
        try "checkpoint data\n".write(
            to: URL(fileURLWithPath: seedAcq.slotPath).appendingPathComponent("outputs/part.md"),
            atomically: true,
            encoding: .utf8
        )
        let savedSnapPath = try await ws.snapshotPartial(slotPath: seedAcq.slotPath, runId: "job-snap-seed", tag: "final")
        _ = try ws.releaseSlot(seedAcq.leaseId)

        let restoredPreferred = try await ws.acquireSlotFromPartialSnapshot(
            snapshotPath: savedSnapPath,
            mode: "pack",
            runId: "job-snap-pref3",
            oldNonce: "nonce-seed",
            newNonce: "nonce-new-3",
            fallbackBrief: "Resume",
            preferredSlot: "slot-3",
            authorizedFolders: authThree
        )
        #expect(restoredPreferred.slotId == "slot-3")
        _ = try ws.releaseSlot(restoredPreferred.leaseId)

        // Unauthorized preferredSlot ("slot-4") MUST NOT bypass authThree -> falls back to slot-1.
        let restoredBlocked = try await ws.acquireSlotFromPartialSnapshot(
            snapshotPath: savedSnapPath,
            mode: "pack",
            runId: "job-snap-unauth4",
            oldNonce: "nonce-seed",
            newNonce: "nonce-new-1",
            fallbackBrief: "Resume",
            preferredSlot: "slot-4",
            authorizedFolders: authThree
        )
        #expect(restoredBlocked.slotId == "slot-1")
        _ = try ws.releaseSlot(restoredBlocked.leaseId)

        // 3. `pipeline.resumeRun` (immediate) AND `drainQueueCore` (queued snapshot restore) both propagate slot affinity!
        try ledger.upsertStickySession(SessionStickyRecord(
            conversationId: "sess-resume",
            stickyActive: true,
            lastRunId: "job-failed-resume",
            lastSlotId: "slot-2",
            lastDigest: nil,
            lastStopDigest: nil,
            phase: "build",
            midTurnKey: nil,
            updatedAt: Date().timeIntervalSince1970
        ))
        try ledger.upsertRun(RunRecord(
            runId: "job-failed-resume",
            conversationId: "conv-old",
            sessionId: "sess-resume",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .failed,
            errorReason: "Interrupted mid-flight",
            partialSnapshotPath: savedSnapPath
        ))
        await driver.setAttachedFolderHint(nil) // falls through to Priority 2 sticky lastSlotId == "slot-2"
        let resumedImmediate = try await pipeline.resumeRun(runId: "job-failed-resume", noWait: true)
        #expect(resumedImmediate.status == .running)
        #expect(resumedImmediate.slotId == "slot-2")
        _ = try pipeline.cancelRun(resumedImmediate.runId)

        // Also test queued snapshot restore via `drainQueueCore`: fill all 3 slots, call resumeRun -> queues, then free slots with hot hint = slot-3!
        let (fillers, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("F1"), makePackTrack("F2"), makePackTrack("F3")],
            detach: true
        )
        try ledger.upsertRun(RunRecord(
            runId: "job-queued-snap-restore",
            conversationId: "conv-old-2",
            sessionId: "sess-resume",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .failed,
            errorReason: "Interrupted before queue",
            partialSnapshotPath: savedSnapPath
        ))
        let queuedSnapRun = try await pipeline.resumeRun(runId: "job-queued-snap-restore", noWait: true)
        #expect(queuedSnapRun.status == .queued)

        for filler in fillers {
            _ = try pipeline.cancelRun(filler.runId)
        }
        await driver.setAttachedFolderHint(slots[2].path) // hot slot-3 beats sticky slot-2!
        let drainedSnap = await pipeline.drainQueueIfPossible()
        #expect(drainedSnap.map(\.runId) == ["job-queued-snap-restore"])
        #expect(drainedSnap.first?.slotId == "slot-3")
    }

    @Test("Normal File Bus/AX approvals suspend silently without recall, while browser/OAuth recalls main display")
    func approvalRecallOnFileBusAndAXPreservesLeaseAndNeverAutoApproves() async throws {
        let root = try makeTempDir("gdd-approval-recall")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)

        let driver = AffinityAndRecallMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 5.0
        )

        let slots = try ws.initSlots(count: 4)
        let authAll = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authAll)

        // 1. File Bus `STATUS.json` -> `"status": "needs_approval"` (normal confirmation: silent, 0 recall!)
        let (launched1, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("File bus approval task")],
            detach: true
        )
        let fileBusRun = try #require(launched1.first)
        let slot1Folder = try #require(fileBusRun.folder)
        let beaconJSON = """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(fileBusRun.runNonce)",
          "status": "needs_approval",
          "summary": "Need confirmation to overwrite schema",
          "blocking_issues": ["Approve overwrite", "Cancel"]
        }
        """
        try beaconJSON.write(
            to: URL(fileURLWithPath: slot1Folder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )

        let wait1 = try await pipeline.awaitRuns(runIds: [fileBusRun.runId], waitMode: "all", waitSeconds: 15)
        let settled1 = try #require(wait1.runs.first)
        #expect(settled1.status == .needsApproval)
        #expect(settled1.approvalButtons == ["Approve overwrite", "Cancel"])
        #expect(await driver.getRecallReasons().isEmpty)
        // Slot MUST stay leased (never released, never auto-approved!).
        let slot1Lease = try #require(ws.slotStatus().first(where: { $0.slotId == fileBusRun.slotId }))
        #expect(slot1Lease.status == "leased")
        #expect(await driver.getSubmittedCount() == 1)

        // 2. File Bus `STATUS.json` -> `"status": "blocked"` (normal block: silent, 0 recall!)
        let (launched2, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("File bus blocked task")],
            detach: true
        )
        let blockedRun = try #require(launched2.first)
        let slot2Folder = try #require(blockedRun.folder)
        let blockedJSON = """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(blockedRun.runNonce)",
          "status": "blocked",
          "summary": "Waiting for user decision"
        }
        """
        try blockedJSON.write(
            to: URL(fileURLWithPath: slot2Folder).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )

        let wait2 = try await pipeline.awaitRuns(runIds: [blockedRun.runId], waitMode: "all", waitSeconds: 15)
        #expect(wait2.runs.first?.status == .needsApproval)
        #expect(await driver.getRecallReasons().isEmpty)
        let slot2Lease = try #require(ws.slotStatus().first(where: { $0.slotId == blockedRun.slotId }))
        #expect(slot2Lease.status == "leased")
        #expect(await driver.getSubmittedCount() == 2)

        // 3. Accessibility `.needsApproval` normal tool approval card -> silent (0 recall!)
        let (launched3, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("AX approval card task")],
            detach: true
        )
        let axApprovalRun = try #require(launched3.first)
        await driver.setTurnStates(
            for: axApprovalRun.conversationId,
            states: [.needsApproval(prompt: "Allow command execution?", buttons: ["Allow", "Deny"])]
        )

        let wait3 = try await pipeline.awaitRuns(runIds: [axApprovalRun.runId], waitMode: "all", waitSeconds: 15)
        let settled3 = try #require(wait3.runs.first)
        #expect(settled3.status == .needsApproval)
        #expect(settled3.approvalPrompt == "Allow command execution?")
        #expect(settled3.approvalButtons == ["Allow", "Deny"])
        #expect(await driver.getRecallReasons().isEmpty)
        let slot3Lease = try #require(ws.slotStatus().first(where: { $0.slotId == axApprovalRun.slotId }))
        #expect(slot3Lease.status == "leased")
        #expect(await driver.getSubmittedCount() == 3)

        // 4. External browser handoff / OAuth login approval -> recalls main display on demand!
        let (launched4, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Browser handoff approval task")],
            detach: true
        )
        let browserRun = try #require(launched4.first)
        await driver.setTurnStates(
            for: browserRun.conversationId,
            states: [.needsApproval(prompt: "此功能需在浏览器中完成 OAuth 登录授权。", buttons: ["在浏览器中打开"])]
        )
        let wait4 = try await pipeline.awaitRuns(runIds: [browserRun.runId], waitMode: "all", waitSeconds: 15)
        #expect(wait4.runs.first?.status == .needsApproval)
        #expect(await driver.getRecallReasons() == ["needs_approval"])
        #expect(await driver.getSubmittedCount() == 4)

        // 5. While ANY run is `.needsApproval`, empty/background queue draining
        // and sibling launches MUST NOT re-park the recalled Gemini.app window back onto the hidden virtual stage!
        let parksBeforeApprovalWait = await driver.parkCallCount
        _ = await pipeline.drainQueueIfPossible()
        #expect(await driver.parkCallCount == parksBeforeApprovalWait)
        _ = try await pipeline.launchPlan(tracks: [makePackTrack("Sibling while approval pending")], detach: true)
        #expect(await driver.parkCallCount == parksBeforeApprovalWait)
    }

    @Test("drainQueueIfPossible yields gracefully (0 submit, 0 park, task stays .queued) while user is actively using Gemini.app in foreground, and drains immediately once user switches away")
    func queueDrainYieldsWhileUserActivelyUsingGeminiForeground() async throws {
        let root = try makeTempDir("gdd-fg-yield")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)

        let driver = AffinityAndRecallMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        let slots = try ws.initSlots(count: 1)
        let authOne = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authOne)

        // Occupy slot-1 and enqueue task #2.
        let (initial, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Active Task 1"), makePackTrack("Queued Task 2")],
            detach: true
        )
        #expect(initial.count == 2)
        let runningId = initial[0].runId
        let queuedId = initial[1].runId
        #expect(initial[1].status == .queued)

        // Free slot-1 without auto-draining, then mark user actively typing in Gemini.app foreground.
        _ = try pipeline.cancelRun(runningId)
        #expect(ws.idleSlotCount(authorizedFolders: authOne) == 1)

        let submitsBeforeDrain = await driver.getSubmittedCount()
        let parksBeforeDrain = await driver.getParkCallCount()
        await driver.setForegroundActive(true)

        let yieldedDrain = await pipeline.drainQueueIfPossible()
        #expect(yieldedDrain.isEmpty)
        #expect(await driver.getSubmittedCount() == submitsBeforeDrain)
        #expect(await driver.getParkCallCount() == parksBeforeDrain)
        let stillQueued = try #require(ledger.getRun(queuedId))
        #expect(stillQueued.status == .queued)
        #expect(stillQueued.slotId == nil)
        #expect(ws.idleSlotCount(authorizedFolders: authOne) == 1)

        // User switches focus away from Gemini.app -> next drainQueueIfPossible immediately starts the queued task!
        await driver.setForegroundActive(false)
        let resumedDrain = await pipeline.drainQueueIfPossible()
        #expect(resumedDrain.map(\.runId) == [queuedId])
        #expect(resumedDrain.first?.status == .running)
        #expect(resumedDrain.first?.slotId == "slot-1")
        #expect(await driver.getSubmittedCount() == submitsBeforeDrain + 1)
        #expect(await driver.getParkCallCount() == parksBeforeDrain + 1)
    }

    @Test("Approval auto-release loop invokes releaseRecallHold(reason: 'needs_approval') once last pending .needsApproval clears via followup or polling")
    func approvalHoldAutoReleasedAfterFollowupOrPollingClearsLastPendingApproval() async throws {
        let root = try makeTempDir("gdd-approval-autorelease")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)

        let driver = AffinityAndRecallMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot, runsRoot: runsRoot)
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000,
            deadlineOverrideSeconds: 1.5
        )

        let slots = try ws.initSlots(count: 2)
        await driver.setAuthorizedFolders(slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) })

        // Put two concurrent runs into .needsApproval (Run 1 via AX approval card, Run 2 via File Bus STATUS.json).
        let (launched, _) = try await pipeline.launchPlan(
            tracks: [makePackTrack("Approval Run 1"), makePackTrack("Approval Run 2")],
            detach: true
        )
        let run1 = launched[0]
        let run2 = launched[1]

        await driver.setTurnStates(
            for: run1.conversationId,
            states: [.needsApproval(prompt: "Allow shell command?", buttons: ["Allow", "Deny"])]
        )
        let slot2Dir = try #require(run2.folder)
        try """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(run2.runNonce)",
          "status": "needs_approval",
          "summary": "Confirm migration"
        }
        """.write(
            to: URL(fileURLWithPath: slot2Dir).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )

        let waitBoth = try await pipeline.awaitRuns(runIds: [run1.runId, run2.runId], waitMode: "all", waitSeconds: 15)
        #expect(waitBoth.approvalRuns.count == 2)
        #expect(await driver.getReleasedHoldReasons().isEmpty)

        // 1. Human approves Run 1 via `followup(..., approveButton: "Allow", noWait: true)`,
        //    but Run 2 is STILL `.needsApproval` -> hold MUST remain active!
        let approvedRun1 = try await pipeline.followup(
            runId: run1.runId,
            conversationId: nil,
            prompt: nil,
            approveButton: "Allow",
            noWait: true
        )
        #expect(approvedRun1.status == .running)
        #expect(await driver.getReleasedHoldReasons().isEmpty)

        // 2. Run 2 completes in Gemini.app and writes `STATUS.json` = "done" -> polling clears last `.needsApproval`
        //    and automatically calls `releaseRecallHold(reason: "needs_approval")`!
        try "Hello output".write(
            to: URL(fileURLWithPath: slot2Dir).appendingPathComponent("outputs/result.md"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(run2.runNonce)",
          "status": "done",
          "summary": "Migration completed",
          "outputs": ["outputs/result.md"]
        }
        """.write(
            to: URL(fileURLWithPath: slot2Dir).appendingPathComponent("STATUS.json"),
            atomically: true,
            encoding: .utf8
        )

        let waitRun2Done = try await pipeline.awaitRuns(runIds: [run2.runId], waitMode: "all", waitSeconds: 15)
        #expect(waitRun2Done.runs.first?.status == .done)
        #expect(await driver.getReleasedHoldReasons() == ["needs_approval"])

        // 3. Single-run `followup` approval immediately releases hold when no other `.needsApproval` remains!
        await driver.setTurnStates(
            for: run1.conversationId,
            states: [.needsApproval(prompt: "Second confirmation?", buttons: ["Allow"])]
        )
        let waitRun1Again = try await pipeline.awaitRuns(runIds: [run1.runId], waitMode: "all", waitSeconds: 15)
        #expect(waitRun1Again.runs.first?.status == .needsApproval)

        let approvedSingle = try await pipeline.followup(
            runId: run1.runId,
            conversationId: nil,
            prompt: nil,
            approveButton: "Allow",
            noWait: true
        )
        #expect(approvedSingle.status == .running)
        #expect(await driver.getReleasedHoldReasons() == ["needs_approval", "needs_approval"])
    }
}
