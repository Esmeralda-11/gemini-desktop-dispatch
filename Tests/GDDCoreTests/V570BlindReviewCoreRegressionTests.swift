import Darwin
import Foundation
import Testing
import os

@testable import GDDCore

private actor AffinityHintDriver: GeminiDriving {
    var hotFolderHint: String?
    var openBlockingModal = false
    var recallHoldActive = false
    var submitted: [SubmitRequest] = []
    var turnByConvId: [String: TurnState] = [:]
    var probeByConvId: [String: ConversationGenerationProbe] = [:]
    var authorizedFolders: [AuthorizedFolderEntry] = []
    private var seq = 0

    func setHotFolderHint(_ hint: String?) { hotFolderHint = hint }
    func setOpenBlockingModal(_ blocked: Bool) { openBlockingModal = blocked }
    func setRecallHoldActive(_ active: Bool) { recallHoldActive = active }
    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) { authorizedFolders = folders }
    func setTurnState(_ state: TurnState, for convId: String) { turnByConvId[convId] = state }
    func setProbe(_ probe: ConversationGenerationProbe, for convId: String) {
        probeByConvId[convId] = probe
    }
    func getSubmittedCount() -> Int { submitted.count }

    func currentAttachedFolderHint() async -> String? { hotFolderHint }
    func hasOpenBlockingWindowModal() async -> Bool { openBlockingModal }
    func hasRecallHold() async -> Bool { recallHoldActive }
    func readAuthorizedFolders() async -> [AuthorizedFolderEntry] { authorizedFolders }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(
            ok: true,
            appInstalled: true,
            appRunning: true,
            axTrusted: true,
            focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            availableLevelsByModel: includeModels
                ? [
                    "auto": [],
                    "hydrogen": ["low", "medium", "high"],
                    "neon": ["low", "medium", "high"],
                    "carbon": ["low", "medium", "high"],
                ]
                : [:],
            authorizedFolders: includeFolders ? authorizedFolders : []
        )
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        submitted.append(request)
        seq += 1
        let convId = request.conversation?.id ?? "c_v57_core_\(seq)"
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: "Core \(seq)"),
            appliedModel: request.model,
            appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode,
            appliedFolder: request.folder
        )
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        turnByConvId[conversation.id] ?? .done(markdown: "ok", steps: [], imageCardCount: 0)
    }

    func probeConversationGeneration(_ conversationId: String) async
        -> ConversationGenerationProbe
    {
        probeByConvId[conversationId] ?? .notGenerating
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }
}

@Suite("v5.8 Dual Blind-Review Core Regressions: Modal/Recall Queue Gate & Monotonic Lease Durability")
struct V570BlindReviewCoreRegressionTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent(
                "\(prefix)-\(UUID().uuidString.prefix(10).lowercased())",
                isDirectory: true
            )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test(
        "Group 1: window modal & recall hold pause auto-drain, queue slot/non-slot jobs, and count needsApproval"
    )
    func group1WindowModalAndRecallHoldQueueGateAndNeedsApprovalCap() async throws {
        let root = try makeTempDir("gdd-v57-grp1")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)

        let driver = SharedMockGeminiDriver(conversationPrefix: "c_modal_gate")
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true)
        )
        let slots = try ws.initSlots(count: 3)
        let authFolders = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver.setAuthorizedFolders(authFolders)

        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pollIntervalNanoseconds: 5_000_000
        )

        // 1. Open window modal blocks immediate UI submission for BOTH slot and non-slot tracks:
        //    zero driver.submit calls, zero mass failClaimed, all jobs safely queued.
        await driver.setOpenBlockingModal(true)
        let (slotQueuedOnModal, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Slot Under Modal",
                    prompt: "Write pack deliverable",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authFolders
        )
        let slotJob = try #require(slotQueuedOnModal.first)
        #expect(slotJob.status == .queued)
        #expect(slotJob.slotId == nil)
        #expect(slotJob.note?.contains("queued_waiting_for_window_unblock") == true)
        #expect(await driver.getSubmittedRequests().isEmpty)
        #expect(ws.idleSlotCount(authorizedFolders: authFolders) == 3)

        let (askQueuedOnModal, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "ConnectedApp Under Modal",
                    prompt: "Summarize Workspace docs",
                    strategy: .ask,
                    mode: .ask,
                    model: "carbon",
                    level: "high",
                    attachDiff: false,
                    downgradeBlocked: false,
                    connectedApp: "Google Workspace"
                )
            ],
            detach: true,
            authorizedFolders: authFolders
        )
        let askJob = try #require(askQueuedOnModal.first)
        #expect(askJob.status == .queued)
        #expect(askJob.note?.contains("queued_waiting_for_window_unblock") == true)
        #expect(await driver.getSubmittedRequests().isEmpty)

        // Background drain MUST remain paused while either modal or recall hold is active.
        let drainedUnderModal = await pipeline.drainQueueIfPossible()
        #expect(drainedUnderModal.isEmpty)
        #expect(ledger.getRun(slotJob.runId)?.status == .queued)
        #expect(ledger.getRun(askJob.runId)?.status == .queued)

        await driver.setOpenBlockingModal(false)
        await driver.setRecallHoldActive(true)
        let (imgQueuedOnRecall, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Image Under Recall",
                    prompt: "Draw minimalist icon",
                    strategy: .askImage,
                    mode: .ask,
                    model: "carbon",
                    attachDiff: false,
                    downgradeBlocked: false,
                    aspectRatio: "1:1"
                )
            ],
            detach: true,
            authorizedFolders: authFolders
        )
        let imgJob = try #require(imgQueuedOnRecall.first)
        #expect(imgJob.status == .queued)
        #expect(imgJob.note?.contains("queued_waiting_for_window_unblock") == true)
        #expect(await pipeline.drainQueueIfPossible().isEmpty)
        #expect(await driver.getSubmittedRequests().isEmpty)

        // 2. Clearing recall hold allows drainQueueIfPossible to start all 3 queued jobs cleanly.
        await driver.setRecallHoldActive(false)
        let startedAfterUnblock = await pipeline.drainQueueIfPossible()
        #expect(startedAfterUnblock.count == 3)
        #expect(ledger.getRun(slotJob.runId)?.status == .running)
        #expect(ledger.getRun(askJob.runId)?.status == .running)
        #expect(ledger.getRun(imgJob.runId)?.status == .running)
        #expect(await driver.getSubmittedRequests().count == 3)

        // 3. LedgerStore.activeAndClaimingCount counts .needsApproval runs toward the 6-track Ask cap.
        for idx in 1...5 {
            try ledger.upsertRun(
                RunRecord(
                    runId: "job-needs-approval-\(idx)",
                    conversationId: "c_na_\(idx)",
                    mode: .ask,
                    strategy: .ask,
                    status: .needsApproval,
                    approvalPrompt: "Approve?",
                    approvalButtons: ["Allow"]
                )
            )
        }
        // askJob is already .running (1 running + 5 needsApproval = 6 active non-slot Ask runs).
        #expect(ledger.activeAndClaimingCount(strategy: .ask) >= ExecutionPipeline.maxConcurrentDesktopAskRuns)
        let (seventhAsk, _) = try await pipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Seventh ConnectedApp",
                    prompt: "Check Drive quota",
                    strategy: .ask,
                    mode: .ask,
                    model: "carbon",
                    attachDiff: false,
                    downgradeBlocked: false,
                    connectedApp: "Google Drive"
                )
            ],
            detach: true,
            authorizedFolders: authFolders
        )
        #expect(seventhAsk.first?.status == .queued)
    }

    @Test(
        "Group 5: accumulatedActiveSeconds 3h cap across restarts, 300s startup seed, and affinity claimable check"
    )
    func group5AccumulatedActiveSecondsAcrossRestartStartupSeedAndAffinityGuard() async throws {
        let root = try makeTempDir("gdd-v57-grp5")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)

        let wallClock = OSAllocatedUnfairLock<Double>(
            initialState: Date().timeIntervalSince1970 + 1_000.0
        )
        let monoUptime = OSAllocatedUnfairLock<Double>(initialState: 1_000.0)

        let driver1 = AffinityHintDriver()
        let ledger1 = try LedgerStore.persistent(stateDir: stateDir)
        let ws1 = WorkspaceEngine(
            ledger: ledger1,
            slotsRoot: slotsRoot,
            runsRoot: runsRoot,
            wallNowProvider: { wallClock.withLock { $0 } },
            uptimeProvider: { monoUptime.withLock { $0 } }
        )
        let slots1 = try ws1.initSlots(count: 3)
        let authFolders = slots1.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        await driver1.setAuthorizedFolders(authFolders)

        // 1. Acquire slot-1 for an active .running job and advance 10,700s of genuine active uptime
        //    PLUS an 8-hour wall-clock sleep jump where uptime stayed paused.
        let acq = try await ws1.acquireSlot(
            mode: "pack",
            runId: "job-long-active",
            runNonce: "11111111-2222-3333-4444-555555555555",
            brief: "Long task",
            preferredSlot: "slot-1",
            ttlSec: 1800,
            authorizedFolders: authFolders
        )
        ws1.bindConversation(slotId: "slot-1", convId: "c_long_active")
        try ledger1.upsertRun(
            RunRecord(
                runId: "job-long-active",
                conversationId: "c_long_active",
                sessionId: "sess-affinity",
                mode: .task,
                strategy: .slotPack,
                status: .running,
                slotId: "slot-1",
                leaseId: acq.leaseId,
                folder: acq.slotPath,
                workDir: acq.workDir,
                runNonce: acq.runNonce,
                createdAt: wallClock.withLock { $0 },
                updatedAt: wallClock.withLock { $0 },
                lastProgressAt: wallClock.withLock { $0 }
            )
        )
        // Write a sentinel artifact inside slot-1 to verify post-sleep restart NEVER wipes it.
        let sentinelURL = URL(fileURLWithPath: acq.slotPath)
            .appendingPathComponent("outputs/STAGE_CHECKPOINT.md")
        try "in-flight progress".write(to: sentinelURL, atomically: true, encoding: .utf8)

        // First: simulate 8h lid-close sleep (wall +28,800s, uptime +120s only):
        // healWallClockLeaseIfNeeded heals wall expiry without tripping 3h cap (active is only 120s).
        wallClock.withLock { $0 += 28_800.0 }
        monoUptime.withLock { $0 += 120.0 }
        let slotBeforeHeal = try #require(ledger1.loadAllSlots().first { $0.slotId == "slot-1" })
        let healed = ws1.healWallClockLeaseIfNeeded(
            for: slotBeforeHeal,
            wallNow: wallClock.withLock { $0 }
        )
        #expect((healed.accumulatedActiveSeconds ?? 0) >= 119.0)
        #expect((healed.accumulatedActiveSeconds ?? 0) <= 125.0)
        #expect(
            ws1.activeLeaseElapsedSeconds(
                for: healed,
                wallNow: wallClock.withLock { $0 },
                fallbackCreatedAt: 0
            ) < 200.0
        )

        // Advance active uptime to 10,700s total and renew lease so accumulatedActiveSeconds persists to SQLite.
        wallClock.withLock { $0 += 10_580.0 }
        monoUptime.withLock { $0 += 10_580.0 }
        ws1.renewSlotLease(
            slotId: "slot-1",
            expectedLeaseId: acq.leaseId,
            ttlSec: 1800,
            now: wallClock.withLock { $0 }
        )
        let persistedBeforeRestart = try #require(
            ledger1.loadAllSlots().first { $0.slotId == "slot-1" }?.accumulatedActiveSeconds
        )
        #expect(abs(persistedBeforeRestart - 10_700.0) < 1.0)

        // 2. Simulate another overnight sleep (wall +14,400s so wall expiresAt is now expired!) AND
        //    a fresh daemon restart (new slotsRoot copy / fresh monotonic process uptime = 50.0s so
        //    in-memory monotonicLeaseTable has NO entry for the restarted workspace!).
        let restartedRoot = try makeTempDir("gdd-v57-restarted")
        defer { try? FileManager.default.removeItem(at: restartedRoot) }
        let restartedState = restartedRoot.appendingPathComponent("state", isDirectory: true)
        let restartedSlots = restartedRoot.appendingPathComponent("slots", isDirectory: true)
        try WorkspaceEngine.copyCoWSync(from: stateDir.path, to: restartedState.path)
        try WorkspaceEngine.copyCoWSync(from: slotsRoot.path, to: restartedSlots.path)

        let restartedSlot1Path = restartedSlots.appendingPathComponent("slot-1", isDirectory: true).path
        let ledger2 = try LedgerStore.persistent(stateDir: restartedState)
        try ledger2.withSlotTransaction { map in
            for idx in 1...3 {
                let sid = "slot-\(idx)"
                let p = restartedSlots.appendingPathComponent(sid, isDirectory: true).path
                map[sid]?.path = p
                map[sid]?.inode = WorkspaceEngine.inode(of: p)
                if sid == "slot-1" { map[sid]?.workDir = p }
            }
        }
        _ = try ledger2.mutateRun("job-long-active") {
            $0.folder = restartedSlot1Path
            $0.workDir = restartedSlot1Path
        }
        // Also insert a stuck-claiming queued run on slot-3 with expired wall lease to confirm Test 2D invariant:
        // seedStartupLeaseProtection MUST NOT protect .queued claiming runs.
        let pastNow = wallClock.withLock { $0 }
        try ledger2.upsertRun(
            RunRecord(
                runId: "job-stuck-claiming-restart",
                conversationId: "",
                mode: .task,
                strategy: .slotPack,
                status: .queued,
                slotId: "claiming",
                leaseId: "lease-stuck-3",
                createdAt: pastNow - 600,
                updatedAt: pastNow - 600
            )
        )
        try ledger2.withSlotTransaction { map in
            map["slot-3"]?.status = "leased"
            map["slot-3"]?.leaseId = "lease-stuck-3"
            map["slot-3"]?.runId = "job-stuck-claiming-restart"
            map["slot-3"]?.acquiredAt = pastNow - 600
            map["slot-3"]?.expiresAt = pastNow - 100
        }

        // Advance wall clock by 14,400s (wall lease on slot-1 is now expired by >12,000s!) and reboot uptime to 50s.
        wallClock.withLock { $0 += 14_400.0 }
        let rebootUptime = OSAllocatedUnfairLock<Double>(initialState: 50.0)
        let ws2 = WorkspaceEngine(
            ledger: ledger2,
            slotsRoot: restartedSlots,
            runsRoot: restartedState.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { wallClock.withLock { $0 } },
            uptimeProvider: { rebootUptime.withLock { $0 } }
        )
        let driver2 = AffinityHintDriver()
        let authFolders2 = (1...3).map { idx in
            let sid = "slot-\(idx)"
            return AuthorizedFolderEntry(
                path: restartedSlots.appendingPathComponent(sid, isDirectory: true).path,
                name: sid
            )
        }
        await driver2.setAuthorizedFolders(authFolders2)
        await driver2.setProbe(.indeterminate(reason: "window_unhydrated"), for: "c_long_active")

        let engine2 = try GDDEngine(
            driver: driver2,
            ledger: ledger2,
            workspace: ws2,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: restartedState,
            slotsRoot: restartedSlots
        )

        // Before seeding, wall-clock expiresAt on slot-1 is < now.
        let preSeedSlot1 = try #require(ledger2.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect((preSeedSlot1.expiresAt ?? 0) < wallClock.withLock { $0 })

        // Synchronous pre-socket startup seed protects slot-1 for 300s while leaving stuck-claiming slot-3 claimable!
        engine2.seedInFlightStateBeforeServing(now: wallClock.withLock { $0 })
        let postSeedSlot1 = try #require(ledger2.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(ws2.isSlotClaimable(postSeedSlot1, at: wallClock.withLock { $0 }) == false)
        let postSeedSlot3 = try #require(ledger2.loadAllSlots().first { $0.slotId == "slot-3" })
        #expect(ws2.isSlotClaimable(postSeedSlot3, at: wallClock.withLock { $0 }) == true)

        // 3. Test ExecutionPipeline.resolvePreferredSlotId:
        //    Make slot-1 the hot attached folder and slot-2 the session's sticky idle slot:
        //    resolvePreferredSlotId MUST skip non-claimable slot-1 and return slot-2.
        try ledger2.upsertStickySession(
            SessionStickyRecord(
                conversationId: "sess-affinity",
                stickyActive: true,
                lastRunId: "job-prev",
                lastSlotId: "slot-2",
                updatedAt: wallClock.withLock { $0 }
            )
        )
        try ledger2.withSlotTransaction { map in
            // Backdate SQLite wall expiresAt on pending-approval slot-1 to verify
            // resolvePreferredSlotId delegates to workspace.isSlotClaimable.
            map["slot-1"]?.expiresAt = wallClock.withLock { $0 } - 10.0
        }
        _ = try ledger2.mutateRun("job-long-active") { $0.status = .needsApproval }
        await driver2.setHotFolderHint(restartedSlot1Path)

        let pipeline2 = ExecutionPipeline(
            driver: driver2,
            ledger: ledger2,
            workspace: ws2,
            pollIntervalNanoseconds: 10_000_000,
            nowProvider: { wallClock.withLock { $0 } }
        )
        let preferred = await pipeline2.resolvePreferredSlotId(
            sessionId: "sess-affinity",
            authorizedFolders: authFolders2
        )
        #expect(preferred == "slot-2")
        #expect(
            FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: restartedSlot1Path)
                    .appendingPathComponent("outputs/STAGE_CHECKPOINT.md").path
            )
        )

        // 4. Restore job-long-active to .running and renew lease after restart (10,700s active),
        //    then advance 150s of post-restart active uptime -> total active reaches 10,850s (>= 10,800s 3h hard cap)
        //    and tickBackgroundKeeper reaps the orphan instead of renewing forever!
        _ = try ledger2.mutateRun("job-long-active") { $0.status = .running }
        ws2.renewSlotLease(
            slotId: "slot-1",
            expectedLeaseId: acq.leaseId,
            ttlSec: 1800,
            now: wallClock.withLock { $0 }
        )
        wallClock.withLock { $0 += 1_900.0 }
        rebootUptime.withLock { $0 += 150.0 }
        // Simulate wall expiry past 600s grace so tickBackgroundKeeper evaluates the 3h hard cap:
        try ledger2.withSlotTransaction { map in
            map["slot-1"]?.expiresAt = wallClock.withLock { $0 } - 700.0
        }
        let slotAtCap = try #require(ledger2.loadAllSlots().first { $0.slotId == "slot-1" })
        let totalActiveAtCap = ws2.activeLeaseElapsedSeconds(
            for: slotAtCap,
            wallNow: wallClock.withLock { $0 },
            fallbackCreatedAt: 0
        )
        #expect(totalActiveAtCap >= 10_849.0)

        let tickReport = await engine2.tickBackgroundKeeper(now: wallClock.withLock { $0 })
        #expect(tickReport.reapedOrphanIds.contains("job-long-active"))
        #expect(ledger2.getRun("job-long-active")?.status == .cancelled)
    }

    @Test(
        "v5.8 Slot B: strict monotonic uptime, startup TTL cap, slotId+leaseId approval & windowBlockedByModal"
    )
    func v58StrictMonotonicUptimeStartupCapLeaseIdApprovalAndTypedModalError() async throws {
        let root = try makeTempDir("gdd-v58-slotb")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = stateDir.appendingPathComponent("runs", isDirectory: true)

        // 1. Default-init WorkspaceEngine & custom-provider WorkspaceEngine strictly use uptimeProvider
        //    with ZERO >5s wall-clock delta backdoor on NTP jump or clock rollback.
        let defaultLedger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("default-state", isDirectory: true)
        )
        let defaultWS = WorkspaceEngine(
            ledger: defaultLedger,
            slotsRoot: root.appendingPathComponent("default-slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("default-runs", isDirectory: true)
        )
        let defaultSlots = try defaultWS.initSlots(count: 1)
        let defaultAuth = defaultSlots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        _ = try await defaultWS.acquireSlot(
            mode: "pack",
            runId: "job-default-mono",
            runNonce: "nonce-default-mono",
            brief: "Strict monotonic check",
            preferredSlot: "slot-1",
            ttlSec: 1800,
            authorizedFolders: defaultAuth
        )
        let liveSlot = try #require(defaultLedger.loadAllSlots().first { $0.slotId == "slot-1" })
        let realNow = Date().timeIntervalSince1970
        let remAtReal = try #require(
            defaultWS.remainingMonotonicLeaseSeconds(for: liveSlot, at: realNow)
        )
        let remForwardJump = try #require(
            defaultWS.remainingMonotonicLeaseSeconds(for: liveSlot, at: realNow + 7_200.0)
        )
        let remBackwardJump = try #require(
            defaultWS.remainingMonotonicLeaseSeconds(for: liveSlot, at: realNow - 7_200.0)
        )
        #expect(abs(remForwardJump - remAtReal) < 2.0)
        #expect(abs(remBackwardJump - remAtReal) < 2.0)
        let elapsedForwardJump = defaultWS.activeLeaseElapsedSeconds(
            for: liveSlot,
            wallNow: realNow + 7_200.0,
            fallbackCreatedAt: realNow
        )
        #expect(elapsedForwardJump < 5.0)

        // 2. seedStartupLeaseProtection caps targetMonoRemaining & expiresAt strictly to defaultTTLSeconds
        //    even if a pre-restart clock rollback left SQLite expiresAt 10 hours in the future.
        let wallClock = OSAllocatedUnfairLock<Double>(initialState: 1_760_000_000.0)
        let monoClock = OSAllocatedUnfairLock<Double>(initialState: 400.0)
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let wsSeed = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: runsRoot,
            wallNowProvider: { wallClock.withLock { $0 } },
            uptimeProvider: { monoClock.withLock { $0 } }
        )
        let slots = try wsSeed.initSlots(count: 2)
        let authFolders = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        let refNow = wallClock.withLock { $0 }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-clock-rollback",
                conversationId: "c_rollback",
                mode: .task,
                strategy: .slotPack,
                status: .running,
                slotId: "slot-1",
                leaseId: "lease-rollback-1",
                folder: slots[0].path,
                workDir: slots[0].path,
                runNonce: "nonce-rollback-1",
                createdAt: refNow - 60,
                updatedAt: refNow - 60
            )
        )
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.status = "leased"
            map["slot-1"]?.runId = "job-clock-rollback"
            map["slot-1"]?.leaseId = "lease-rollback-1"
            map["slot-1"]?.acquiredAt = refNow - 60
            map["slot-1"]?.expiresAt = refNow + 36_000.0
        }
        wsSeed.seedStartupLeaseProtection(now: refNow)
        let cappedSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(cappedSlot.expiresAt == refNow + WorkspaceEngine.defaultTTLSeconds)
        let cappedMonoRem = try #require(
            wsSeed.remainingMonotonicLeaseSeconds(for: cappedSlot, at: refNow)
        )
        #expect(abs(cappedMonoRem - WorkspaceEngine.defaultTTLSeconds) < 0.01)
        _ = try wsSeed.releaseSlot("lease-rollback-1")
        _ = try ledger.mutateRun("job-clock-rollback") { $0.status = .cancelled }

        // 3. reserveEligibleSlot matches slotId + leaseId atomically inside withSlotTransaction:
        //    - Active .needsApproval run with matching slotId + leaseId blocks reclamation after expiry.
        //    - Stale .needsApproval run with matching slotId & mismatched leaseId does NOT block reclaim.
        let acqProtected = try await wsSeed.acquireSlot(
            mode: "pack",
            runId: "job-approval-owner",
            runNonce: "nonce-appr-owner",
            brief: "Needs human approval",
            preferredSlot: "slot-1",
            ttlSec: 60,
            authorizedFolders: authFolders
        )
        try ledger.upsertRun(
            RunRecord(
                runId: "job-approval-owner",
                conversationId: "c_appr_owner",
                mode: .task,
                strategy: .slotPack,
                status: .needsApproval,
                slotId: "slot-1",
                leaseId: acqProtected.leaseId,
                folder: acqProtected.slotPath,
                runNonce: "nonce-appr-owner"
            )
        )
        try ledger.upsertRun(
            RunRecord(
                runId: "job-stale-old-approval",
                conversationId: "c_stale_appr",
                mode: .task,
                strategy: .slotPack,
                status: .needsApproval,
                slotId: "slot-2",
                leaseId: "lease-stale-old"
            )
        )
        let acqOther = try await wsSeed.acquireSlot(
            mode: "pack",
            runId: "job-other-expired",
            runNonce: "nonce-other-exp",
            brief: "Temporary owner",
            preferredSlot: "slot-2",
            ttlSec: 60,
            authorizedFolders: authFolders
        )
        #expect(acqOther.leaseId != "lease-stale-old")
        wallClock.withLock { $0 += 120.0 }
        monoClock.withLock { $0 += 120.0 }

        let slot1ExpiredAppr = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        let slot2MismatchedAppr = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-2" })
        #expect(wsSeed.isSlotClaimable(slot1ExpiredAppr, at: wallClock.withLock { $0 }) == false)
        #expect(wsSeed.isSlotClaimable(slot2MismatchedAppr, at: wallClock.withLock { $0 }) == true)

        let reclaimed = try await wsSeed.acquireSlot(
            mode: "pack",
            runId: "job-new-claimant",
            runNonce: "nonce-new-claimant",
            brief: "Must skip slot-1 and reclaim slot-2",
            preferredSlot: "slot-1",
            ttlSec: 1800,
            authorizedFolders: authFolders
        )
        #expect(reclaimed.slotId == "slot-2")
        #expect(ledger.loadAllSlots().first { $0.slotId == "slot-1" }?.runId == "job-approval-owner")

        // 4. DriverError.windowBlockedByModal strong-typed properties & mid-submit queueing.
        let modalMsg = "Gemini.app window is blocked by an open modal dialog."
        let modalErr = DriverError.windowBlockedByModal(modalMsg)
        #expect(modalErr.isRecoverableTransient == true)
        #expect(modalErr.errorCode == "WINDOW_BLOCKED_BY_MODAL")
        #expect(modalErr.errorDescription == modalMsg)
        #expect(modalErr.localizedDescription.contains("blocked by an open modal"))

        _ = try wsSeed.releaseSlot(reclaimed.leaseId)
        let raceDriver = SharedMockGeminiDriver(conversationPrefix: "c_modal_race")
        await raceDriver.setAuthorizedFolders(authFolders)
        await raceDriver.setOpenBlockingModal(false)
        await raceDriver.setSubmitHook { _, _ in
            throw DriverError.windowBlockedByModal(modalMsg)
        }
        let racePipeline = ExecutionPipeline(
            driver: raceDriver,
            ledger: ledger,
            workspace: wsSeed,
            pollIntervalNanoseconds: 5_000_000,
            nowProvider: { wallClock.withLock { $0 } }
        )
        let (slotRaceRuns, _) = try await racePipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Mid-Submit Modal Slot",
                    prompt: "Pack under modal race",
                    strategy: .slotPack,
                    mode: .task,
                    model: "carbon",
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authFolders
        )
        let slotRace = try #require(slotRaceRuns.first)
        #expect(slotRace.status == .queued)
        #expect(slotRace.slotId == nil)
        #expect(slotRace.leaseId == nil)
        #expect(slotRace.note?.contains("queued_waiting_for_window_unblock") == true)
        #expect(ledger.loadAllSlots().first { $0.slotId == "slot-2" }?.status == "idle")

        let (askRaceRuns, _) = try await racePipeline.launchPlan(
            tracks: [
                CompiledTrack(
                    roleLabel: "Mid-Submit Modal Ask",
                    prompt: "Ask under modal race",
                    strategy: .ask,
                    mode: .ask,
                    model: "carbon",
                    attachDiff: false,
                    downgradeBlocked: false
                )
            ],
            detach: true,
            authorizedFolders: authFolders
        )
        let askRace = try #require(askRaceRuns.first)
        #expect(askRace.status == .queued)
        #expect(askRace.note?.contains("queued_waiting_for_window_unblock") == true)
    }
}
