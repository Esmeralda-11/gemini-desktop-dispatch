import Darwin
import Foundation
import Testing
import os

@testable import GDDCore


private final class Batch3MockCoreDriver: GeminiDriving, @unchecked Sendable {
    struct Mutable: Sendable {
        var sessionState: SessionInteractiveState = .active
        var frontmost = false
        var submitCalls = 0
        var readCalls = 0
        var resolvePendingCalls = 0
        var sidebarScanCalls = 0
        var stopTurnCalls = 0
        var liveSmokeCalls = 0
        var failNextSubmitWithError: Error?
        var lockSessionDuringSubmit = false
        var resolvedPendingId: String?
        var liveSmokeResult = LiveSmokeReport(
            ok: true,
            skipped: false,
            exitCode: 0,
            sessionState: .active,
            initialFrontmostPID: 4242,
            finalFrontmostPID: 4242,
            focusStolen: false,
            clipboardRestored: true,
            sendClicked: false,
            steps: [
                LiveSmokeStepResult(name: "clipboard_image_paste_and_restore", ok: true),
                LiveSmokeStepResult(name: "image_tool_and_aspect_ratio_16x9", ok: true),
                LiveSmokeStepResult(name: "blank_draft_cleanup_and_sidebar_scan", ok: true),
                LiveSmokeStepResult(name: "virtual_stage_and_session_health", ok: true),
            ]
        )
        var authorizedFolders: [AuthorizedFolderEntry] = []
    }

    let state = OSAllocatedUnfairLock<Mutable>(initialState: Mutable())

    func sessionInteractiveState() async -> SessionInteractiveState {
        state.withLock { $0.sessionState }
    }

    func isGeminiWindowFrontmost() async -> Bool {
        state.withLock { $0.frontmost }
    }

    func isUserActivelyUsingGeminiForeground() async -> Bool {
        state.withLock { $0.frontmost }
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        _ = includeModels
        let folders = includeFolders ? state.withLock { $0.authorizedFolders } : []
        let st = state.withLock { $0.sessionState }
        let notes =
            st == .active
            ? [] : ["Session interactive state: \(st.rawValue) (UI automation paused)."]
        return DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true,
            authorizedFolders: folders, notes: notes)
    }

    func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        state.withLock { $0.authorizedFolders }
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        try state.withLock { s in
            s.submitCalls += 1
            if s.lockSessionDuringSubmit {
                s.sessionState = .screenLocked
            }
            if let err = s.failNextSubmitWithError {
                s.failNextSubmitWithError = nil
                throw err
            }
            return SubmitResult(
                conversation: ConversationRef(id: "conv-\(s.submitCalls)", title: "Mock"),
                appliedModel: req.model,
                appliedLevel: req.level,
                appliedMode: req.mode,
                appliedFolder: req.folder
            )
        }
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        _ = conv
        state.withLock { $0.readCalls += 1 }
        return .running(elapsed: 1.0)
    }

    func resolvePendingConversation(
        _ conv: ConversationRef,
        knownExistingConversationIds: Set<String>
    ) async throws -> ConversationRef? {
        _ = (conv, knownExistingConversationIds)
        return state.withLock { s in
            s.resolvePendingCalls += 1
            return s.resolvedPendingId.map { ConversationRef(id: $0, title: "Resolved") }
        }
    }

    func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        state.withLock { $0.sidebarScanCalls += 1 }
        return SidebarReadySnapshot()
    }

    func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        _ = (conversationId, allowUnminimize)
        state.withLock { $0.stopTurnCalls += 1 }
        return true
    }

    func runLiveSmoke() async -> LiveSmokeReport {
        state.withLock { s in
            s.liveSmokeCalls += 1
            return s.liveSmokeResult
        }
    }
}

@Suite("v5.8.2 Batch 3 Core Regressions: Session Tri-State Gate, Lease Renewal, Live Smoke & 25-Key Snapshot")
struct V582Batch3CoreTests {
    @Test(
        "DisplayRole.classify exempts sleeping physical/remote human viewers while keeping !isActive &..."
    )
    func displayRoleSleepExemptionAndOfflineDummyPreservation() {
        let validFrame = StageRect(x: 0, y: 0, width: 2560, height: 1440)
        let smallDummyFrame = StageRect(x: 0, y: 0, width: 600, height: 400)

        let sleepingPhysical = DisplayRole.classify(
            id: 2,
            frame: validFrame,
            isMain: true,
            isBuiltin: false,
            isActive: false,
            isAsleep: true,
            isClamshellClosed: false,
            hasPhysicalFramebuffer: true,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B3
        )
        #expect(sleepingPhysical == .physicalViewer)

        let sleepingRemoteViewer = DisplayRole.classify(
            id: 3,
            frame: StageRect(x: 0, y: 0, width: 1280, height: 720),
            isMain: false,
            isBuiltin: false,
            isActive: false,
            isAsleep: true,
            isClamshellClosed: false,
            hasPhysicalFramebuffer: false,
            vendorNumber: 0,
            modelNumber: 0
        )
        #expect(sleepingRemoteViewer == .externalVirtualViewer)

        let offlineDummy = DisplayRole.classify(
            id: 4,
            frame: validFrame,
            isMain: true,
            isBuiltin: false,
            isActive: false,
            isAsleep: false,
            isClamshellClosed: false,
            hasPhysicalFramebuffer: true,
            vendorNumber: 0x10AC,
            modelNumber: 0xD0B3
        )
        #expect(offlineDummy == .inactiveOrDummy)

        let sleepingUndersizedDummy = DisplayRole.classify(
            id: 5,
            frame: smallDummyFrame,
            isMain: true,
            isBuiltin: false,
            isActive: false,
            isAsleep: true,
            isClamshellClosed: false,
            hasPhysicalFramebuffer: false,
            vendorNumber: 0,
            modelNumber: 0
        )
        #expect(sleepingUndersizedDummy == .inactiveOrDummy)

        let closedClamshellAsleep = DisplayRole.classify(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            isBuiltin: true,
            isActive: false,
            isAsleep: true,
            isClamshellClosed: true,
            hasPhysicalFramebuffer: true,
            vendorNumber: 0x0610,
            modelNumber: 0xA050
        )
        #expect(closedClamshellAsleep == .inactiveOrDummy)

        // StageAutomationState retains idle-release handlers after dead beginHandlers removal:
        let gate = StageAutomationState()
        let fired = OSAllocatedUnfairLock<Int>(initialState: 0)
        let id = gate.registerIdleReleaseHandler { fired.withLock { $0 += 1 } }
        gate.begin(nowMs: 1_000)
        gate.end(nowMs: 1_100)
        #expect(fired.withLock { $0 } == 1)
        gate.unregisterIdleReleaseHandler(id)
        gate.begin(nowMs: 2_000)
        gate.end(nowMs: 2_100)
        #expect(fired.withLock { $0 } == 1)
    }

    @Test(
        "StageStatusSnapshot preserves exact 25 JSON field keys for gdd-daily-audit compatibility"
    )
    func stageStatusSnapshotExact25JSONKeysContract() throws {
        let hostDisp = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Main"
        )
        let stageDisp = DisplayInfo(
            id: 99,
            frame: StageRect(x: 1920, y: 108, width: 1360, height: 864),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.gddVendorID,
            modelNumber: StageDisplayConstants.gddStageProductID,
            ownedStageIDs: [99]
        )
        let snapshot = StageStatusSnapshot(
            daemonRunning: true,
            daemonPID: 777,
            virtualDisplayAvailable: true,
            activeMode: .virtualStage,
            isHeadless: false,
            reusedExternalDisplay: false,
            mainDisplay: hostDisp,
            stageDisplay: stageDisp,
            geminiWindowFrame: StageRect(x: 1960, y: 148, width: 1280, height: 800),
            isGeminiParked: true,
            recallHoldReason: "needs_approval",
            degradedReason: "manual_stage_off",
            onlineDisplayCount: 2,
            windowState: .cloakedOnStage,
            lastMainScreenFrame: StageRect(x: 120, y: 80, width: 1280, height: 800),
            attachedEdge: .right,
            hostDisplayID: 1,
            cornerMargins: StageCornerMargins(top: 108, bottom: 108),
            cursorWallBackend: .cgeventtap,
            cursorWallActive: true,
            cursorWallTripped: false,
            dockOrientation: .bottom,
            hotCorners: .allEnabled,
            stagePrefs: StageUserPrefs(updatedAtMs: 123),
            axTrusted: true
        )
        let raw = try JSONEncoder().encode(snapshot)
        let obj = try #require(
            try JSONSerialization.jsonObject(with: raw) as? [String: Any]
        )
        let expected25Keys: Set<String> = [
            "daemonRunning", "daemonPID", "virtualDisplayAvailable", "activeMode", "isHeadless",
            "reusedExternalDisplay", "mainDisplay", "stageDisplay", "geminiWindowFrame",
            "isGeminiParked", "recallHoldReason", "degradedReason", "onlineDisplayCount",
            "windowState", "lastMainScreenFrame", "attachedEdge", "hostDisplayID", "cornerMargins",
            "cursorWallBackend", "cursorWallActive", "cursorWallTripped", "dockOrientation",
            "hotCorners", "stagePrefs", "axTrusted",
        ]
        #expect(obj.keys.count == 25)
        #expect(Set(obj.keys) == expected25Keys)
    }

    @Test(
        "BackgroundKeeper renews active leases, skips orphan/stale kills, blocks queue drain, and harv..."
    )
    func keeperRenewsLeasesHarvestsDiskBeaconAndBlocksUIWhileSessionInactive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-b3-keeper-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (1_000_000.0, 1_000.0))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: runsRoot,
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let slots = try ws.initSlots(count: 2)
        let driver = Batch3MockCoreDriver()
        driver.state.withLock {
            $0.authorizedFolders = slots.map { AuthorizedFolderEntry(path: $0.path) }
        }
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pendingConversationTimeoutSeconds: 20.0,
            nowProvider: { clock.withLock { $0.wall } }
        )

        // Acquire slot-1 (running, will stay running across 2-hour lock) & slot-2 (running, will finish via
        // STATUS.json while locked):
        let nonce1 = UUID().uuidString.lowercased()
        let acq1 = try await ws.acquireSlot(
            mode: "pack", runId: "job-running1", runNonce: nonce1, brief: "Long slot 1",
            preferredSlot: "slot-1", authorizedFolders: slots.map { AuthorizedFolderEntry(path: $0.path) })
        let run1 = RunRecord(
            runId: "job-running1", conversationId: "conv-slot1", mode: .task, strategy: .slotPack,
            model: "carbon", status: .running, slotId: acq1.slotId, leaseId: acq1.leaseId,
            folder: acq1.slotPath, workDir: acq1.workDir, runNonce: nonce1,
            createdAt: 1_000_000, updatedAt: 1_000_000, lastProgressAt: 1_000_000
        )
        try ledger.upsertRun(run1)

        let nonce2 = UUID().uuidString.lowercased()
        let acq2 = try await ws.acquireSlot(
            mode: "pack", runId: "job-done2", runNonce: nonce2, brief: "Offline finish + reviewGate",
            preferredSlot: "slot-2", authorizedFolders: slots.map { AuthorizedFolderEntry(path: $0.path) })
        let run2 = RunRecord(
            runId: "job-done2", conversationId: "conv-slot2", mode: .task, strategy: .slotPack,
            model: "carbon", status: .running, stage: "build", reviewGate: true,
            slotId: acq2.slotId, leaseId: acq2.leaseId, folder: acq2.slotPath, workDir: acq2.workDir,
            runNonce: nonce2, createdAt: 1_000_000, updatedAt: 1_000_000, lastProgressAt: 1_000_000
        )
        try ledger.upsertRun(run2)

        // Seed a stale Ask run (> 1h old) + a queued Ask run:
        let staleAsk = RunRecord(
            runId: "job-staleask", conversationId: "conv-stale", mode: .ask, strategy: .ask,
            model: "hydrogen", status: .running, detach: true,
            createdAt: 990_000, updatedAt: 990_000, lastProgressAt: 990_000
        )
        try ledger.upsertRun(staleAsk)

        let queuedSpec = try JSONEncoder().encode(
            QueuedTaskSpec(
                prompt: "Queued while locked", slotMode: "none", model: "hydrogen",
                mode: .ask, strategy: .ask))
        let queuedAsk = RunRecord(
            runId: "job-queued1", conversationId: "", mode: .ask, strategy: .ask,
            model: "hydrogen", status: .queued,
            createdAt: 1_000_000, updatedAt: 1_000_000,
            queuedSpecJSON: String(decoding: queuedSpec, as: UTF8.self)
        )
        try ledger.upsertRun(queuedAsk)

        // Lock screen and advance clock past 1800s lease TTL + 600s grace (7_200s later!):
        driver.state.withLock { $0.sessionState = .screenLocked }
        clock.withLock {
            $0.wall += 7_200
            $0.up += 7_200
        }

        // Write valid STATUS.json + deliverable into slot-2 while screen is locked:
        let outFile = URL(fileURLWithPath: acq2.slotPath, isDirectory: true)
            .appendingPathComponent("outputs/RESULT.md")
        try Data("# Offline Deliverable\nCompleted while screen locked.\n".utf8).write(to: outFile)
        let beaconJSON = """
            {
              "schema": "gdd-slot-pack/v1",
              "run_nonce": "\(nonce2)",
              "status": "done",
              "summary": "Finished offline during screen lock.",
              "outputs": ["outputs/RESULT.md"]
            }
            """
        try Data(beaconJSON.utf8).write(
            to: URL(fileURLWithPath: acq2.slotPath, isDirectory: true)
                .appendingPathComponent("STATUS.json")
        )

        // 0. While `.screenLocked`, even pure-disk STATUS.json harvest is frozen; leases renew with 0 UI calls:
        let lockedTick = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        #expect(lockedTick.harvestedIds.isEmpty)
        #expect(ledger.getRun("job-done2")?.status == .running)
        #expect(lockedTick.reapedOrphanIds.isEmpty)
        #expect(lockedTick.dequeuedIds.isEmpty)

        // 1. Under `.displayAsleepUnlocked` (unparked), Slot-2 pure-disk STATUS.json harvests zero-UI,
        //    slot-2 releases, and reviewGate queues instead of bare UI submit!
        driver.state.withLock { $0.sessionState = .displayAsleepUnlocked }
        let tickReport = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })

        #expect(tickReport.harvestedIds == ["job-done2"])
        let harvested2 = try #require(ledger.getRun("job-done2"))
        #expect(harvested2.status == .done)
        #expect(harvested2.deliveryState == .pendingDelivery)
        #expect(harvested2.reviewJSON?.contains("\"status\" : \"queued\"") == true)
        #expect(driver.state.withLock { $0.submitCalls } == 0)

        // 2. Slot-1 was NOT reaped as orphan despite 7200s elapsed, and its monotonic lease was actively renewed!
        #expect(tickReport.reapedOrphanIds.isEmpty)
        let kept1 = try #require(ledger.getRun("job-running1"))
        #expect(kept1.status == .running)
        let slot1After = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(ws.isMonotonicLeaseActive(for: slot1After, at: clock.withLock { $0.wall }) == true)

        // 3. Stale Ask run was NOT killed, sidebar was NOT scanned, stopTurn was NOT called, and queued runs stayed
        // .queued:
        #expect(ledger.getRun("job-staleask")?.status == .running)
        #expect(ledger.getRun("job-queued1")?.status == .queued)
        #expect(tickReport.dequeuedIds.isEmpty)
        #expect(driver.state.withLock { $0.sidebarScanCalls } == 0)
        #expect(driver.state.withLock { $0.stopTurnCalls } == 0)
        #expect(driver.state.withLock { $0.readCalls } == 0)
    }

    @Test(
        "QueueCoordinator prevents failClaimed on mid-drain lock and RunPollingCoordinator pauses pend..."
    )
    func queueDrainLockRollbackAndPendingBindPauseAcrossSleepLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-b3-queue-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let ledger = try LedgerStore.persistent(stateDir: root)
        let nowBox = OSAllocatedUnfairLock<Double>(initialState: 2_000_000.0)
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { nowBox.withLock { $0 } },
            uptimeProvider: { nowBox.withLock { $0 } }
        )
        let driver = Batch3MockCoreDriver()
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            pendingConversationTimeoutSeconds: 20.0,
            nowProvider: { nowBox.withLock { $0 } }
        )

        // 1. Mid-drain screen lock during driver.submit rolls back claim instead of killing `.queued` run via
        // failClaimed:
        let specData = try JSONEncoder().encode(
            QueuedTaskSpec(
                prompt: "Survive lock mid-submit", slotMode: "none", model: "hydrogen",
                mode: .ask, strategy: .ask))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-midlock", conversationId: "", mode: .ask, strategy: .ask,
                model: "hydrogen", status: .queued,
                createdAt: 2_000_000, updatedAt: 2_000_000,
                queuedSpecJSON: String(decoding: specData, as: UTF8.self)
            ))
        driver.state.withLock {
            $0.sessionState = .active
            $0.lockSessionDuringSubmit = true
            $0.failNextSubmitWithError = DriverError.submissionFailed("AX locked mid-submit")
        }
        let drainedLocked = await pipeline.drainQueueIfPossible()
        #expect(drainedLocked.isEmpty)
        let survived = try #require(ledger.getRun("job-midlock"))
        #expect(survived.status == .queued)
        #expect(survived.slotId == nil)
        #expect(survived.queuedSpecJSON != nil)

        // Unlock -> drains cleanly to .running!
        driver.state.withLock {
            $0.lockSessionDuringSubmit = false
            $0.sessionState = .active
        }
        let drainedUnlocked = await pipeline.drainQueueIfPossible()
        #expect(drainedUnlocked.map(\.runId) == ["job-midlock"])
        #expect(ledger.getRun("job-midlock")?.status == .running)

        // 2. `pending-` 20s bind timeout pauses while session is `.displayAsleepUnlocked` / `.screenLocked`:
        let pendingRun = RunRecord(
            runId: "job-pending1", conversationId: "pending-abc", mode: .ask, strategy: .ask,
            model: "hydrogen", status: .running,
            createdAt: 2_000_000, updatedAt: 2_000_000, lastProgressAt: 2_000_000
        )
        try ledger.upsertRun(pendingRun)

        // Active at t = +5s -> 5s active elapsed (< 20s):
        nowBox.withLock { $0 = 2_000_005 }
        let p1 = try await pipeline.pollSingleRunOnce(
            pendingRun, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(p1.status == .running)
        #expect(driver.state.withLock { $0.resolvePendingCalls } == 1)

        // Display sleeps for 120s (`t = +125s`) -> zero UI calls, bind timer paused at 5s!
        driver.state.withLock { $0.sessionState = .displayAsleepUnlocked }
        nowBox.withLock { $0 = 2_000_125 }
        let p2 = try await pipeline.pollSingleRunOnce(
            p1, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(p2.status == .running)
        #expect(driver.state.withLock { $0.resolvePendingCalls } == 1)

        // Display wakes at `t = +135s` (only 5s active + 0s since wake-end, or 130s paused -> 5s active < 20s!):
        driver.state.withLock { $0.sessionState = .active }
        nowBox.withLock { $0 = 2_000_135 }
        let p3 = try await pipeline.pollSingleRunOnce(
            p2, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(p3.status == .running)
        #expect(p3.conversationId == "pending-abc")

        // Now advance +16s while continuously `.active` (`5s + 16s = 21s >= 20s`) -> times out deterministically!
        nowBox.withLock { $0 = 2_000_151 }
        let p4 = try await pipeline.pollSingleRunOnce(
            p3, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(p4.status == .failed)
        #expect(p4.errorReason?.contains("pending_conversation_bind_timeout") == true)
    }

    @Test(
        "inspect(scope: doctor, live_smoke: true) enforces exitCode 2 preflight gates (busy_slots, use..."
    )
    func toolSurfaceDoctorLiveSmokePreflightGatesAndIdlePass() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-b3-smoke-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let driver = Batch3MockCoreDriver()
        let exec = try ToolExecutor(
            driver: driver,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true)
        )

        // 1. Screen locked -> skipped_session_inactive (exit_code = 2, 0 liveSmoke UI calls):
        driver.state.withLock { $0.sessionState = .screenLocked }
        let lockedOut = await exec.execute(
            name: "inspect",
            arguments: .object(["scope": .string("doctor"), "live_smoke": .bool(true)])
        )
        #expect(lockedOut.isError == false)
        #expect(lockedOut.payload["skipped"]?.boolValue == true)
        #expect(lockedOut.payload["skip_reason"]?.stringValue == "skipped_session_inactive")
        #expect(lockedOut.payload["exit_code"]?.intValue == 2)
        #expect(driver.state.withLock { $0.liveSmokeCalls } == 0)

        // 2. Gemini frontmost -> skipped_user_frontmost (exit_code = 2, 0 liveSmoke UI calls):
        driver.state.withLock {
            $0.sessionState = .active
            $0.frontmost = true
        }
        let frontOut = await exec.execute(
            name: "inspect",
            arguments: .object(["scope": .string("doctor"), "live_smoke": .bool(true)])
        )
        #expect(frontOut.payload["skipped"]?.boolValue == true)
        #expect(frontOut.payload["skip_reason"]?.stringValue == "skipped_user_frontmost")
        #expect(frontOut.payload["exit_code"]?.intValue == 2)
        #expect(driver.state.withLock { $0.liveSmokeCalls } == 0)

        // 3. Active queued run -> skipped_busy_slots (exit_code = 2, 0 liveSmoke UI calls):
        driver.state.withLock { $0.frontmost = false }
        try exec.pipeline.ledger.upsertRun(
            RunRecord(
                runId: "job-busy1", conversationId: "", mode: .ask, strategy: .ask,
                model: "hydrogen", status: .queued))
        let busyOut = await exec.execute(
            name: "inspect",
            arguments: .object(["scope": .string("doctor"), "live_smoke": .bool(true)])
        )
        #expect(busyOut.payload["skipped"]?.boolValue == true)
        #expect(busyOut.payload["skip_reason"]?.stringValue == "skipped_busy_slots")
        #expect(busyOut.payload["exit_code"]?.intValue == 2)
        #expect(driver.state.withLock { $0.liveSmokeCalls } == 0)

        // 4. Cancel queued run -> completely idle & active -> runs 4-step live smoke (exit_code = 0):
        _ = try exec.pipeline.cancelRun("job-busy1")
        let passOut = await exec.execute(
            name: "inspect",
            arguments: .object(["scope": .string("doctor"), "live_smoke": .bool(true)])
        )
        #expect(passOut.isError == false)
        #expect(passOut.payload["ok"]?.boolValue == true)
        #expect(passOut.payload["skipped"]?.boolValue == false)
        #expect(passOut.payload["exit_code"]?.intValue == 0)
        #expect(passOut.payload["focus_stolen"]?.boolValue == false)
        #expect(passOut.payload["clipboard_restored"]?.boolValue == true)
        #expect(passOut.payload["send_clicked"]?.boolValue == false)
        #expect(passOut.payload["steps"]?.arrayValue?.count == 4)
        #expect(driver.state.withLock { $0.liveSmokeCalls } == 1)
    }
}


private final class ClosureMockCoreDriver: GeminiDriving, @unchecked Sendable {
    struct Mutable: Sendable {
        var sessionState: SessionInteractiveState = .active
        var frontmost = false
        var submitRequests: [SubmitRequest] = []
        var readySidebarIds: Set<String> = []
        var turnStatesByConvId: [String: TurnState] = [:]
        var authorizedFolders: [AuthorizedFolderEntry] = []
    }

    let state = OSAllocatedUnfairLock<Mutable>(initialState: Mutable())

    func sessionInteractiveState() async -> SessionInteractiveState {
        state.withLock { $0.sessionState }
    }

    func isGeminiWindowFrontmost() async -> Bool {
        state.withLock { $0.frontmost }
    }

    func isUserActivelyUsingGeminiForeground() async -> Bool {
        state.withLock { $0.frontmost }
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        _ = includeModels
        let folders = includeFolders ? state.withLock { $0.authorizedFolders } : []
        return DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true,
            authorizedFolders: folders, notes: [])
    }

    func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        state.withLock { $0.authorizedFolders }
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        state.withLock { s in
            s.submitRequests.append(req)
            let convId = req.conversation?.id ?? "conv-sub-\(s.submitRequests.count)"
            return SubmitResult(
                conversation: ConversationRef(id: convId, title: "Mock"),
                appliedModel: req.model,
                appliedLevel: req.level,
                appliedMode: req.mode,
                appliedFolder: req.folder
            )
        }
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        state.withLock { s in
            s.turnStatesByConvId[conv.id] ?? .running(elapsed: 1.0)
        }
    }

    func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        let ready = state.withLock { $0.readySidebarIds }
        return SidebarReadySnapshot(readyIds: ready)
    }

    func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        _ = (conversationId, allowUnminimize)
        return true
    }
}

@Suite("v5.8.2 Dual-Model Blind Review Closure (GDDCore: P0-3, P1-5, P1-6, P2-1..2 & Version 5.8.2)")
struct V582BlindReviewClosureCoreTests {
    @Test("Version Single Source of Truth: Tools.version and DoctorReport default version equal 5.9.0")
    func versionSingleSourceOfTruthIs590() {
        #expect(Tools.version == "5.9.0")
        let doc = DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
        #expect(doc.version == "5.9.0")
    }

    @Test("P0-3: Lock-screen VerifyGate rework runs harvest & VerifyGate once, keeps slot leased, dispatches on unlock")
    func p0_3_lockScreenVerifyGateReworkExecutesOncePreservesLeaseAndDispatchesOnUnlock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p0-3-rework-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let runsRoot = root.appendingPathComponent("runs", isDirectory: true)
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (3_000_000.0, 10_000.0))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: slotsRoot,
            runsRoot: runsRoot,
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path) }
        let driver = ClosureMockCoreDriver()
        driver.state.withLock { $0.authorizedFolders = auth }
        let pipeline = ExecutionPipeline(
            driver: driver,
            ledger: ledger,
            workspace: ws,
            nowProvider: { clock.withLock { $0.wall } },
            shouldAutoDrainProvider: { false }
        )

        let initialNonce = UUID().uuidString.lowercased()
        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-rework-lock", runNonce: initialNonce,
            brief: "Generate valid HTML prototype", preferredSlot: "slot-1", authorizedFolders: auth)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-rework-lock", conversationId: "conv-rework-1", mode: .task,
                strategy: .slotPack, model: "carbon", status: .running, stage: "build",
                maxRework: 2, slotId: acq.slotId, leaseId: acq.leaseId, folder: acq.slotPath,
                workDir: acq.workDir, runNonce: initialNonce,
                requestedVerifyProfile: VerifyProfile.htmlCheck.rawValue,
                createdAt: 3_000_000, updatedAt: 3_000_000, lastProgressAt: 3_000_000
            ))

        // Write broken HTML (missing <!DOCTYPE html>) + STATUS.json == "done" while screen is locked!
        let brokenHTMLURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true)
            .appendingPathComponent("outputs/index.html")
        try Data("<html><body>broken without doctype</body></html>".utf8).write(to: brokenHTMLURL)
        let beaconURL = URL(fileURLWithPath: acq.slotPath, isDirectory: true)
            .appendingPathComponent("STATUS.json")
        let beaconJSON = """
            {
              "schema": "gdd-slot-pack/v1",
              "run_nonce": "\(initialNonce)",
              "status": "done",
              "summary": "Drafted HTML",
              "outputs": ["outputs/index.html"]
            }
            """
        try Data(beaconJSON.utf8).write(to: beaconURL)

        // Phase 0: `.screenLocked` freezes even File Bus harvest while keeping slot leased and 0 UI submits.
        driver.state.withLock { $0.sessionState = .screenLocked }
        clock.withLock {
            $0.wall += 5
            $0.up += 5
        }
        _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        let afterLockedTick = try #require(ledger.getRun("job-rework-lock"))
        #expect(afterLockedTick.status == .running)
        #expect(afterLockedTick.verifyJSON == nil)
        #expect(afterLockedTick.note == nil)
        #expect(driver.state.withLock { $0.submitRequests.count } == 0)

        // Phase 1: `.displayAsleepUnlocked` (unparked) allows File Bus harvest & VerifyGate ONCE,
        // restores slot to "leased" (not "harvested"!), and records `note = "verify_rework_deferred:<nonce>"`.
        driver.state.withLock { $0.sessionState = .displayAsleepUnlocked }
        clock.withLock {
            $0.wall += 5
            $0.up += 5
        }
        _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })

        let afterTick1 = try #require(ledger.getRun("job-rework-lock"))
        #expect(afterTick1.status == .running)
        #expect(afterTick1.reworkCount == 0)
        #expect(afterTick1.note == "verify_rework_deferred:\(initialNonce)")
        #expect(afterTick1.verifyJSON != nil)
        let slotAfterTick1 = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slotAfterTick1.status == "leased")
        #expect(ws.isSlotClaimable(slotAfterTick1, at: clock.withLock { $0.wall }) == false)
        #expect(driver.state.withLock { $0.submitRequests.count } == 0)

        // Mutate outputs/index.html on disk AFTER Tick #1 to prove Ticks #2, #3, #4 (and pollSingleRunOnce)
        // NEVER re-run `harvest` or `VerifyGate` while locked!
        let runSnapshotOutURL = runsRoot.appendingPathComponent(
            "job-rework-lock/outputs/index.html")
        let firstHarvestedContent = try String(contentsOf: runSnapshotOutURL, encoding: .utf8)
        try Data("<!DOCTYPE html><html><body>mutated-during-lock</body></html>".utf8)
            .write(to: brokenHTMLURL)

        for _ in 0..<3 {
            clock.withLock {
                $0.wall += 600
                $0.up += 600
            }
            _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
            _ = try await pipeline.pollSingleRunOnce(
                try #require(ledger.getRun("job-rework-lock")),
                verifyProfile: .htmlCheck, checkAXNow: true, autoDrain: false)
        }

        // Verify `runs/<runId>/outputs/index.html` was NOT overwritten (0 duplicate harvests!),
        // slot is STILL `"leased"` and unclaimable even after 1805s, and activeLeaseElapsedSeconds == 0!
        let postLockHarvestedContent = try String(contentsOf: runSnapshotOutURL, encoding: .utf8)
        #expect(postLockHarvestedContent == firstHarvestedContent)
        let slotDuringLock = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(slotDuringLock.status == "leased")
        #expect(ws.isSlotClaimable(slotDuringLock, at: clock.withLock { $0.wall }) == false)
        #expect(driver.state.withLock { $0.submitRequests.count } == 0)

        // Unlock session (`.active`): next keeper tick dispatches cached rework prompt ONCE without re-harvesting!
        driver.state.withLock { $0.sessionState = .active }
        clock.withLock {
            $0.wall += 5
            $0.up += 5
        }
        _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })

        let afterUnlock = try #require(ledger.getRun("job-rework-lock"))
        #expect(afterUnlock.status == .running)
        #expect(afterUnlock.reworkCount == 1)
        #expect(afterUnlock.runNonce != initialNonce)
        #expect(afterUnlock.note?.contains("auto_rework_verify round 1/2") == true)
        #expect(driver.state.withLock { $0.submitRequests.count } == 1)
        #expect(try String(contentsOf: runSnapshotOutURL, encoding: .utf8) == firstHarvestedContent)
    }

    @Test("P1-5: Post-unlock keeper harvests detached Ask / blind-review before reapStaleRuns & gates ToolSurface")
    func p1_5_unlockHarvestsDetachedAskBeforeStaleReapAndGatesToolSurfaceReap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p1-5-reap-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let clock = OSAllocatedUnfairLock<Double>(initialState: 4_000_000.0)
        let driver = ClosureMockCoreDriver()
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0 } },
            uptimeProvider: { clock.withLock { $0 } }
        )
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 10_000_000, deadlineOverrideSeconds: 0.05,
            profileStateDir: stateDir, slotsRoot: slotsRoot,
            nowProvider: { clock.withLock { $0 } }
        )
        exec.pipeline.setShouldAutoDrainProvider { false }

        try ledger.upsertRun(
            RunRecord(
                runId: "job-blind-review-1",
                conversationId: "conv-review-ready",
                title: "Independent Blind Review",
                mode: .ask,
                strategy: .ask,
                model: "neon",
                status: .running,
                deliveryState: .running,
                stage: "blind_review",
                detach: true,
                createdAt: 4_000_000,
                updatedAt: 4_000_000,
                lastProgressAt: 4_000_000
            ))

        // Lock screen for 2 hours (`7,200s > 3,600s` staleAskSeconds!), and verify neither `inspect(summary)`
        // nor `continue(tick)` reaps the run while locked:
        driver.state.withLock {
            $0.sessionState = .screenLocked
            $0.readySidebarIds = ["conv-review-ready"]
            $0.turnStatesByConvId["conv-review-ready"] = .done(
                markdown: "{\"verdict\":\"pass\",\"blocking_issues\":[]}",
                steps: [],
                imageCardCount: 0)
        }
        clock.withLock { $0 += 7_200 }

        _ = await exec.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        _ = await exec.execute(name: "continue", arguments: .object(["action": .string("tick")]))
        #expect(ledger.getRun("job-blind-review-1")?.status == .running)

        // Reset timestamps to pre-sleep (`4_000_000`, 7,200s old) to directly exercise zero-tick deep sleep
        // -> immediate unlock: `tickBackgroundKeeper` MUST harvest ready sidebar runs BEFORE `reapStaleRuns`!
        var preWakeRecord = try #require(ledger.getRun("job-blind-review-1"))
        preWakeRecord.updatedAt = 4_000_000
        preWakeRecord.lastProgressAt = 4_000_000
        try ledger.upsertRun(preWakeRecord)

        driver.state.withLock { $0.sessionState = .active }
        let unlockReport = await exec.pipeline.tickBackgroundKeeper(now: clock.withLock { $0 })
        #expect(unlockReport.harvestedIds.contains("job-blind-review-1"))
        let harvestedReview = try #require(ledger.getRun("job-blind-review-1"))
        #expect(harvestedReview.status == .done)
        #expect(harvestedReview.markdown?.contains("\"verdict\":\"pass\"") == true)
    }

    @Test("P1-6, P2-1 & P2-2: Non-accruing lock-screen lease renewal & >256 selective pendingBindPauses eviction")
    func p1_6_and_p2_nonAccruingLockLeaseRenewalAndSelectivePendingBindEviction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "gdd-p1-6-lease-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = root.appendingPathComponent("slots", isDirectory: true)
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (5_000_000.0, 50_000.0))
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slotsRoot,
            runsRoot: stateDir.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } }
        )
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path) }
        let driver = ClosureMockCoreDriver()
        driver.state.withLock { $0.authorizedFolders = auth }
        let pipeline = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            nowProvider: { clock.withLock { $0.wall } },
            shouldAutoDrainProvider: { false }
        )

        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-long-lock", runNonce: UUID().uuidString.lowercased(),
            brief: "Active 10m then 4h lock", preferredSlot: "slot-1", authorizedFolders: auth)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-long-lock", conversationId: "conv-long-lock", mode: .task,
                strategy: .slotPack, model: "carbon", status: .running,
                slotId: acq.slotId, leaseId: acq.leaseId, folder: acq.slotPath, workDir: acq.workDir,
                runNonce: acq.runNonce, createdAt: 5_000_000, updatedAt: 5_000_000,
                lastProgressAt: 5_000_000
            ))

        // 1. Run active for 600s (10 minutes) and renew with `accrueActiveTime: true`:
        clock.withLock {
            $0.wall += 600
            $0.up += 600
        }
        ws.renewSlotLease(
            slotId: "slot-1", accrueActiveTime: true, expectedLeaseId: acq.leaseId,
            now: clock.withLock { $0.wall })

        // 2. Lock screen for 4 hours (`14,400s` > `10,800s` 3h active cap!), renewing every 15 minutes
        //    with `accrueActiveTime: false`:
        driver.state.withLock { $0.sessionState = .screenLocked }
        for _ in 0..<16 {
            clock.withLock {
                $0.wall += 900
                $0.up += 900
            }
            _ = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        }

        // Total wall/uptime elapsed is 15,000s (> 10,800s!), yet `activeLeaseElapsedSeconds` stayed ~600s!
        let slotAfter4hLock = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        let activeElapsed = ws.activeLeaseElapsedSeconds(
            for: slotAfter4hLock, wallNow: clock.withLock { $0.wall }, fallbackCreatedAt: 5_000_000)
        #expect(activeElapsed >= 599.0 && activeElapsed <= 605.0)

        // Unlock and run an active keeper tick: slot MUST NOT be reaped as a 3-hour orphan!
        driver.state.withLock { $0.sessionState = .active }
        clock.withLock {
            $0.wall += 2
            $0.up += 2
        }
        let postUnlockTick = await pipeline.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        #expect(postUnlockTick.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun("job-long-lock")?.status == .running)

        // 3. P2-2: `observePendingBindElapsed` with >256 entries evicts ONLY >3600s stale entries,
        //    preserving recent paused lock-screen accumulators!
        let baseNow = 6_000_000.0
        for idx in 0..<140 {
            _ = pipeline.observePendingBindElapsed(
                runId: "stale-\(idx)", createdAt: baseNow - 5_000, now: baseNow - 4_000, isActive: true)
        }
        // Recent paused run started at `baseNow - 130`, active for 5s, then paused across 120s lock:
        _ = pipeline.observePendingBindElapsed(
            runId: "live-paused-bind", createdAt: baseNow - 130, now: baseNow - 125, isActive: true)
        _ = pipeline.observePendingBindElapsed(
            runId: "live-paused-bind", createdAt: baseNow - 130, now: baseNow - 5, isActive: false)

        // Insert 130 more recent entries to push count > 256 and trigger selective pruning:
        for idx in 0..<130 {
            _ = pipeline.observePendingBindElapsed(
                runId: "recent-\(idx)", createdAt: baseNow - 20, now: baseNow - 2, isActive: true)
        }

        // Resume `live-paused-bind` at `baseNow`: active elapsed must stay ~5s (125s paused preserved!).
        let resumedBindElapsed = pipeline.observePendingBindElapsed(
            runId: "live-paused-bind", createdAt: baseNow - 130, now: baseNow, isActive: true)
        #expect(resumedBindElapsed >= 4.9 && resumedBindElapsed <= 5.1)
    }
}

private final class BatchBExecutableCoreDriver: GeminiDriving, @unchecked Sendable {
    struct Mutable: Sendable {
        var capability = SessionExecutionCapability(interactiveState: .active)
        var frontmost = false
        var submitCalls = 0
        var readCalls = 0
        var parkCalls = 0
        var probeResult: ConversationGenerationProbe = .notGenerating
        var readResult: TurnState = .done(markdown: "Asleep-parked AX reply", steps: [])
        var authorizedFolders: [AuthorizedFolderEntry] = []
    }

    let state = OSAllocatedUnfairLock<Mutable>(initialState: Mutable())

    func sessionExecutionCapability() async -> SessionExecutionCapability {
        state.withLock { $0.capability }
    }

    func sessionInteractiveState() async -> SessionInteractiveState {
        state.withLock { $0.capability.interactiveState }
    }

    func isGeminiWindowFrontmost() async -> Bool { state.withLock { $0.frontmost } }
    func isUserActivelyUsingGeminiForeground() async -> Bool { state.withLock { $0.frontmost } }
    func parkWindowOnStageIfEnabled() async { state.withLock { $0.parkCalls += 1 } }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        _ = includeModels
        let folders = includeFolders ? state.withLock { $0.authorizedFolders } : []
        return DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true,
            authorizedFolders: folders, notes: [])
    }

    func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        state.withLock { $0.authorizedFolders }
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        let count = state.withLock { s -> Int in
            s.submitCalls += 1
            return s.submitCalls
        }
        return SubmitResult(
            conversation: ConversationRef(id: req.conversation?.id ?? "c_batchb_\(count)", title: "Batch B"),
            appliedModel: req.model, appliedLevel: req.level, appliedMode: req.mode, appliedFolder: req.folder)
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        _ = conv
        return state.withLock { s in
            s.readCalls += 1
            return s.readResult
        }
    }

    func probeConversationGeneration(_ conversationId: String) async -> ConversationGenerationProbe {
        _ = conversationId
        return state.withLock { $0.probeResult }
    }

    func readSidebarReadySnapshot() async -> SidebarReadySnapshot { SidebarReadySnapshot() }
    func stopTurn(_ conversationId: String) async -> Bool { _ = conversationId; return true }
    func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        _ = (conversationId, allowUnminimize)
        return true
    }
}

@Suite("v5.9.0 Batch B Core: Unlocked Display-Sleep Continuation, DarkWake/Lock Freeze & Capability Gating")
struct V590BatchBCoreCapabilityTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(String.lowerUUID(prefix: 8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("SessionExecutionCapability truth table covers active, display-asleep parked/unparked, locked, and DarkWake")
    func sessionExecutionCapabilityMatrix() {
        let active = SessionExecutionCapability(
            interactiveState: .active, isSystemSleepingOrDarkWake: false, isStageParkedForHeadlessOrAsleepUI: false)
        #expect(active.allowsFileBusHarvest == true)
        #expect(active.allowsUIAutomation == true)
        #expect(active.allowsDisplayTopologyMutation == true)
        #expect(active.allowsStaleReap == true)
        #expect(active.allowsLiveSmoke == true)

        let asleepParked = SessionExecutionCapability(
            interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: false,
            isStageParkedForHeadlessOrAsleepUI: true)
        #expect(asleepParked.allowsFileBusHarvest == true)
        #expect(asleepParked.allowsUIAutomation == true)
        #expect(asleepParked.allowsDisplayTopologyMutation == false)
        #expect(asleepParked.allowsStaleReap == false)
        #expect(asleepParked.allowsLiveSmoke == false)

        let asleepUnparked = SessionExecutionCapability(
            interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: false,
            isStageParkedForHeadlessOrAsleepUI: false)
        #expect(asleepUnparked.allowsFileBusHarvest == true)
        #expect(asleepUnparked.allowsUIAutomation == false)
        #expect(asleepUnparked.allowsDisplayTopologyMutation == false)
        #expect(asleepUnparked.allowsStaleReap == false)
        #expect(asleepUnparked.allowsLiveSmoke == false)

        let lockedEvenIfParked = SessionExecutionCapability(
            interactiveState: .screenLocked, isSystemSleepingOrDarkWake: false,
            isStageParkedForHeadlessOrAsleepUI: true)
        #expect(lockedEvenIfParked.allowsFileBusHarvest == false)
        #expect(lockedEvenIfParked.allowsUIAutomation == false)
        #expect(lockedEvenIfParked.allowsDisplayTopologyMutation == false)
        #expect(lockedEvenIfParked.allowsStaleReap == false)
        #expect(lockedEvenIfParked.allowsLiveSmoke == false)

        let darkWakeEvenIfActiveParked = SessionExecutionCapability(
            interactiveState: .active, isSystemSleepingOrDarkWake: true,
            isStageParkedForHeadlessOrAsleepUI: true)
        #expect(darkWakeEvenIfActiveParked.allowsFileBusHarvest == false)
        #expect(darkWakeEvenIfActiveParked.allowsUIAutomation == false)
        #expect(darkWakeEvenIfActiveParked.allowsDisplayTopologyMutation == false)
        #expect(darkWakeEvenIfActiveParked.allowsStaleReap == false)
        #expect(darkWakeEvenIfActiveParked.allowsLiveSmoke == false)
    }

    @Test(
        "BackgroundKeeper drains queue & harvests under parked display-sleep with zero park/reap, freezes on DarkWake"
    )
    func backgroundKeeperParkedDisplaySleepAndFreeze() async throws {
        let root = try makeTempDir("gdd-batchb-keeper")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(stateDir: root.appendingPathComponent("state", isDirectory: true))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true))
        _ = try ws.initSlots(count: 2)
        let driver = BatchBExecutableCoreDriver()
        driver.state.withLock {
            $0.authorizedFolders = [
                AuthorizedFolderEntry(path: ws.slotsRoot.appendingPathComponent("slot-1").path, name: "slot-1"),
                AuthorizedFolderEntry(path: ws.slotsRoot.appendingPathComponent("slot-2").path, name: "slot-2"),
            ]
        }
        let clock = OSAllocatedUnfairLock<Double>(initialState: Date.nowUnix)
        let pipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000,
            nowProvider: { clock.withLock { $0 } })

        // Seed a queued Ask run first to verify DarkWake does not drain it.
        let now = clock.withLock { $0 }
        let queuedSpec = try ExecutionPipeline.encodeSpec(
            QueuedTaskSpec(prompt: "Queued Ask during display sleep", slotMode: "none", mode: .ask, strategy: .ask))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-queued-asleep", conversationId: "", mode: .ask, strategy: .ask,
                status: .queued, deliveryState: .running, createdAt: now - 10, updatedAt: now - 10,
                queuedSpecJSON: queuedSpec, lastProgressAt: now - 10))

        // 1. DarkWake (`isSystemSleepingOrDarkWake = true`) must NOT drain or submit anything.
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: true,
                isStageParkedForHeadlessOrAsleepUI: true)
        }
        let darkRep = await pipe.tickBackgroundKeeper(now: now)
        #expect(darkRep.dequeuedIds.isEmpty)
        #expect(driver.state.withLock { $0.submitCalls } == 0)
        #expect(ledger.getRun("job-queued-asleep")?.status == .queued)

        // Seed a stale Ask run (2h old) after DarkWake so DarkWake freeze doesn't refresh its timer.
        let staleAsk = RunRecord(
            runId: "job-stale-asleep", conversationId: "c_stale_asleep", mode: .ask, strategy: .ask,
            status: .running, deliveryState: .running, createdAt: now - 7200, updatedAt: now - 7200,
            lastProgressAt: now - 7200)
        try ledger.upsertRun(staleAsk)

        // 2. Display asleep unlocked + parked on virtual stage: MUST drain queue without calling
        //    `parkWindowOnStageIfEnabled` and MUST NOT reap `job-stale-asleep` (`allowsStaleReap == false`).
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: false,
                isStageParkedForHeadlessOrAsleepUI: true)
        }
        let asleepRep = await pipe.tickBackgroundKeeper(now: now)
        #expect(asleepRep.dequeuedIds.contains("job-queued-asleep"))
        #expect(asleepRep.reapedOrphanIds.isEmpty)
        #expect(driver.state.withLock { $0.parkCalls } == 0)
        #expect(ledger.getRun("job-stale-asleep")?.status == .running)

        // 3. ToolSurface `reapStaleRunsIfAllowed` also respects `allowsStaleReap == false` while asleep,
        //    and reaps once `.active` returns.
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws,
            profileStateDir: root.appendingPathComponent("state", isDirectory: true),
            nowProvider: { clock.withLock { $0 } })
        await exec.reapStaleRunsIfAllowed()
        #expect(ledger.getRun("job-stale-asleep")?.status == .running)

        driver.state.withLock {
            $0.capability = SessionExecutionCapability(interactiveState: .active)
        }
        await exec.reapStaleRunsIfAllowed()
        #expect(ledger.getRun("job-stale-asleep")?.status == .cancelled)
    }

    @Test(
        "pollSingleRunBody, resumeRun & FollowupCoordinator honor lock freeze, asleep unparked & parked continuation"
    )
    func pollResumeAndFollowupCapabilityGating() async throws {
        let root = try makeTempDir("gdd-batchb-poll")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(stateDir: root.appendingPathComponent("state", isDirectory: true))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true))
        _ = try ws.initSlots(count: 1)
        let slotDir = ws.slotsRoot.appendingPathComponent("slot-1", isDirectory: true)
        let driver = BatchBExecutableCoreDriver()
        let now = 7_100_000.0
        let pipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000,
            nowProvider: { now })

        // Seed a running slot with completed STATUS.json beacon.
        let nonce = "11111111-2222-3333-4444-555555555555"
        let slotRun = RunRecord(
            runId: "job-slot-poll", conversationId: "c_slot_poll", mode: .task, strategy: .slotPack,
            status: .running, deliveryState: .running, slotId: "slot-1", leaseId: "lease-1",
            folder: slotDir.path, workDir: slotDir.path, runNonce: nonce,
            createdAt: now - 30, updatedAt: now - 30, lastProgressAt: now - 30)
        try ledger.upsertRun(slotRun)
        try ledger.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(
                slotId: "slot-1", path: slotDir.path, status: "leased", leaseId: "lease-1",
                runId: "job-slot-poll", convId: "c_slot_poll", acquiredAt: now - 30, expiresAt: now + 60)
        }
        let beaconJSON = #"{"schema":"gdd-slot-pack/v1","run_nonce":"\#(nonce)","status":"done","summary":"Done"}"#
        try Data(beaconJSON.utf8).write(to: slotDir.appendingPathComponent("STATUS.json"), options: .atomic)

        // 1. `.screenLocked`: pollSingleRunOnce MUST NOT harvest File Bus beacon or read AX.
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(interactiveState: .screenLocked)
        }
        let lockedPolled = try await pipe.pollSingleRunOnce(
            slotRun, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(lockedPolled.status == .running)
        #expect(driver.state.withLock { $0.readCalls } == 0)

        // 2. `.displayAsleepUnlocked` unparked: pollSingleRunOnce MUST harvest File Bus beacon with 0 AX reads.
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isStageParkedForHeadlessOrAsleepUI: false)
        }
        let unparkedPolled = try await pipe.pollSingleRunOnce(
            slotRun, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        #expect(unparkedPolled.status == .done)
        #expect(driver.state.withLock { $0.readCalls } == 0)

        // 3. `FollowupCoordinator.followup`: screenLocked -> `.sessionScreenLocked` (recoverable),
        //    displayAsleepUnlocked unparked -> `.sessionDisplayAsleepUnparked` (recoverable),
        //    displayAsleepUnlocked parked -> succeeds!
        let askRun = RunRecord(
            runId: "job-ask-followup", conversationId: "c_ask_followup", mode: .ask, strategy: .ask,
            status: .done, deliveryState: .delivered, createdAt: now - 20, updatedAt: now - 20)
        try ledger.upsertRun(askRun)

        driver.state.withLock {
            $0.capability = SessionExecutionCapability(interactiveState: .screenLocked)
        }
        do {
            _ = try await pipe.followup(
                runId: askRun.runId, conversationId: nil, prompt: "hi", approveButton: nil, noWait: true)
            Issue.record("Expected sessionScreenLocked error")
        } catch let err as DriverError {
            #expect(err.errorCode == "SESSION_SCREEN_LOCKED")
            #expect(err.isRecoverableSessionPause == true)
            #expect(ToolCallOutcome.fromError(err).payload["recoverable"]?.boolValue == true)
        }

        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isStageParkedForHeadlessOrAsleepUI: false)
        }
        do {
            _ = try await pipe.followup(
                runId: askRun.runId, conversationId: nil, prompt: "hi", approveButton: nil, noWait: true)
            Issue.record("Expected sessionDisplayAsleepUnparked error")
        } catch let err as DriverError {
            #expect(err.errorCode == "SESSION_DISPLAY_ASLEEP_UNPARKED")
            #expect(err.isRecoverableSessionPause == true)
            #expect(ToolCallOutcome.fromError(err).payload["recoverable"]?.boolValue == true)
        }

        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isStageParkedForHeadlessOrAsleepUI: true)
        }
        let followed = try await pipe.followup(
            runId: askRun.runId, conversationId: nil, prompt: "continue while parked", approveButton: nil, noWait: true)
        #expect(followed.status == .running)

        // 4. `SlotRunCoordinator.resumeRun`: auto-queues cleanly when UI automation is paused.
        let snapDir = root.appendingPathComponent("partial-snap", isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        let failedSlot = RunRecord(
            runId: "job-resume-asleep", conversationId: "c_resume_asleep", mode: .task, strategy: .slotPack,
            status: .failed, deliveryState: .running, createdAt: now - 40, updatedAt: now - 40,
            partialSnapshotPath: snapDir.path)
        try ledger.upsertRun(failedSlot)

        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isStageParkedForHeadlessOrAsleepUI: false)
        }
        let resumed = try await pipe.resumeRun(runId: failedSlot.runId, prompt: "finish", noWait: true)
        #expect(resumed.status == .queued)
        #expect(resumed.note?.contains("waiting for active UI session") == true)
    }

    @Test("BackgroundKeeper asleep orphan guard requires 2 consecutive notGenerating ticks before cancelling")
    func asleepOrphanRequiresTwoConsecutiveNotGeneratingTicks() async throws {
        let root = try makeTempDir("gdd-batchb-orphan")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(stateDir: root.appendingPathComponent("state", isDirectory: true))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true))
        _ = try ws.initSlots(count: 1)
        let slotDir = ws.slotsRoot.appendingPathComponent("slot-1", isDirectory: true)
        let driver = BatchBExecutableCoreDriver()
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(
                interactiveState: .displayAsleepUnlocked, isStageParkedForHeadlessOrAsleepUI: true)
            $0.probeResult = .notGenerating
            $0.readResult = .running(elapsed: 1.0)
        }
        let now = 8_000_000.0
        let pipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws, pollIntervalNanoseconds: 5_000_000,
            nowProvider: { now })

        // Expired > 600s ago with no recent disk activity.
        let run = RunRecord(
            runId: "job-asleep-orphan", conversationId: "c_asleep_orphan", mode: .task, strategy: .slotPack,
            status: .running, deliveryState: .running, slotId: "slot-1", leaseId: "lease-orphan",
            folder: slotDir.path, workDir: slotDir.path, createdAt: now - 2500, updatedAt: now - 2500,
            lastProgressAt: now - 2500)
        try ledger.upsertRun(run)
        try ledger.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(
                slotId: "slot-1", path: slotDir.path, status: "leased", leaseId: "lease-orphan",
                runId: "job-asleep-orphan", convId: "c_asleep_orphan",
                acquiredAt: now - 2500, expiresAt: now - 700)
        }

        // Tick 1: first `.notGenerating` under `.displayAsleepUnlocked` renews lease for 300s, does NOT cancel!
        let rep1 = await pipe.tickBackgroundKeeper(now: now)
        #expect(rep1.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun("job-asleep-orphan")?.status == .running)

        // Push slot back past grace window (> expiresAt + 600) and run Tick 2: now cancels cleanly.
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.expiresAt = now - 700
        }
        let rep2 = await pipe.tickBackgroundKeeper(now: now)
        #expect(rep2.reapedOrphanIds.contains("job-asleep-orphan"))
        #expect(ledger.getRun("job-asleep-orphan")?.status == .cancelled)
    }

    @Test(
        "P1-3.4.7: +7200s sleep wall jump preserves pending bind, converge/await, Ask reap & 600s grace"
    )
    func p1SleepWallJumpPreservesMonotonicBudgetsAndGrace() async throws {
        let root = try makeTempDir("gdd-p1-sleep-mono")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("state", isDirectory: true))
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (wall: 9_000_000.0, up: 1_000.0))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } },
            monotonicLeaseStore: MonotonicLeaseStore())
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        let driver = BatchBExecutableCoreDriver()
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(interactiveState: .active)
            $0.probeResult = .notGenerating
            $0.readResult = .running(elapsed: 1.0)
        }
        let pipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 5_000_000, pendingConversationTimeoutSeconds: 20.0,
            nowProvider: { clock.withLock { $0.wall } })

        // 1. `observePendingBindElapsed`: +7200s sleep wall jump with +2s uptime stays well under 20s timeout,
        //    and explicit lock-screen `isActive: false` pause still deducts cleanly.
        let t0 = clock.withLock { $0.wall }
        let e1 = pipe.observePendingBindElapsed(
            runId: "job-p1-bind", createdAt: t0 - 3, now: t0, isActive: true)
        #expect(e1 >= 2.9 && e1 <= 3.1)
        clock.withLock {
            $0.wall += 7_200.0
            $0.up += 2.0
        }
        let e2 = pipe.observePendingBindElapsed(
            runId: "job-p1-bind", createdAt: t0 - 3, now: clock.withLock { $0.wall }, isActive: true)
        #expect(e2 >= 4.9 && e2 <= 5.1)
        clock.withLock {
            $0.wall += 60.0
            $0.up += 60.0
        }
        _ = pipe.observePendingBindElapsed(
            runId: "job-p1-bind", createdAt: t0 - 3, now: clock.withLock { $0.wall }, isActive: false)
        clock.withLock {
            $0.wall += 100.0
            $0.up += 100.0
        }
        let e3 = pipe.observePendingBindElapsed(
            runId: "job-p1-bind", createdAt: t0 - 3, now: clock.withLock { $0.wall }, isActive: true)
        #expect(e3 >= 4.9 && e3 <= 5.1)

        // 2. `reapStaleRuns`: live Ask run created via `upsertAndReturn` survives +7200s wall sleep (+2s awake),
        //    and is only reaped once awake uptime actually passes `staleAskSeconds`.
        let askStartWall = clock.withLock { $0.wall }
        let askRun = try pipe.upsertAndReturn(
            RunRecord(
                runId: "job-p1-ask", conversationId: "c_p1_ask", mode: .ask, strategy: .ask,
                status: .running, createdAt: askStartWall, updatedAt: askStartWall,
                lastProgressAt: askStartWall))
        clock.withLock {
            $0.wall += 7_200.0
            $0.up += 2.0
        }
        let reapedAfterSleep = pipe.reapStaleRuns(
            staleAskSeconds: 3600, now: clock.withLock { $0.wall })
        #expect(reapedAfterSleep.isEmpty)
        #expect(ledger.getRun(askRun.runId)?.status == .running)
        clock.withLock {
            $0.wall += 3_605.0
            $0.up += 3_605.0
        }
        let reapedAfterAwake = pipe.reapStaleRuns(
            staleAskSeconds: 3600, now: clock.withLock { $0.wall })
        #expect(reapedAfterAwake.map(\.runId) == [askRun.runId])

        // 3. Monotonic 600s post-expiry grace survives lid-close sleep at expiry edge,
        //    and missing monotonic entry after restart stays bounded to defaultTTLSeconds.
        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-p1-slot", runNonce: "nonce-p1-slot", brief: "sleep grace",
            preferredSlot: "slot-1", ttlSec: 1800, authorizedFolders: auth)
        let slotStartWall = clock.withLock { $0.wall }
        let slotRun = RunRecord(
            runId: "job-p1-slot", conversationId: "c_p1_slot", mode: .task, strategy: .slotPack,
            status: .running, deliveryState: .running, slotId: acq.slotId, leaseId: acq.leaseId,
            folder: acq.slotPath, workDir: acq.workDir, runNonce: acq.runNonce,
            createdAt: slotStartWall, updatedAt: slotStartWall, lastProgressAt: slotStartWall)
        try ledger.upsertRun(slotRun)
        // Advance to 10s past 1800s TTL (inside 600s awake grace), then sleep +7200s wall / +2s uptime.
        clock.withLock {
            $0.wall += 1_810.0
            $0.up += 1_810.0
        }
        clock.withLock {
            $0.wall += 7_200.0
            $0.up += 2.0
        }
        let liveSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(ws.isWithinMonotonicPostExpiryGrace(for: liveSlot, graceSeconds: 600, at: clock.withLock { $0.wall }))
        let graceTick = await pipe.tickBackgroundKeeper(now: clock.withLock { $0.wall })
        #expect(graceTick.reapedOrphanIds.isEmpty)
        #expect(ledger.getRun("job-p1-slot")?.status == .running)

        // Clear monotonic table & persisted accumulatedActiveSeconds to simulate legacy restart + wall jump:
        ws.clearMonotonicLease(slotId: "slot-1")
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.accumulatedActiveSeconds = nil
        }
        let unseededSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        let boundedElapsed = ws.activeLeaseElapsedSeconds(
            for: unseededSlot, wallNow: clock.withLock { $0.wall } + 20_000.0,
            fallbackCreatedAt: slotStartWall)
        #expect(boundedElapsed <= WorkspaceEngine.defaultTTLSeconds)

        // 4. `convergePendingConversationBeforeNextTrack` & `awaitRuns` rely on `uptimeProvider`,
        //    so a +7200s wall-clock jump with steady uptime never prematurely exhausts their budget.
        let convPending = RunRecord(
            runId: "job-p1-conv", conversationId: "pending-p1", mode: .ask, strategy: .ask,
            status: .running, createdAt: clock.withLock { $0.wall },
            updatedAt: clock.withLock { $0.wall })
        try ledger.upsertRun(convPending)
        clock.withLock { $0.wall += 7_200.0 }
        let awaitPipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 5_000_000, deadlineOverrideSeconds: 0.05,
            pendingConversationTimeoutSeconds: 0.05,
            nowProvider: { clock.withLock { $0.wall } },
            loopUptimeProvider: { clock.withLock { $0.up } })
        Task {
            try? await Task.sleep(nanoseconds: 15_000_000)
            clock.withLock { $0.up += 0.1 }
        }
        let awaited = try await awaitPipe.awaitRuns(runIds: [convPending.runId], waitSeconds: 15)
        #expect(awaited.runs.count == 1)
        let startConvUp = clock.withLock { $0.up }
        Task {
            try? await Task.sleep(nanoseconds: 15_000_000)
            clock.withLock { $0.up += 0.1 }
        }
        let converged = await awaitPipe.convergePendingConversationBeforeNextTrack(convPending)
        #expect(clock.withLock { $0.up } > startConvUp)
        #expect(converged.runId == convPending.runId)
    }

    @Test("Blind-review P1: legacy elapsed read keeps startup seed intact & refreshGrace never loops stuck slots")
    func blindReviewP1StartupSeedAndBoundedGraceRefresh() async throws {
        let root = try makeTempDir("gdd-br-p1-grace")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try LedgerStore.persistent(
            stateDir: root.appendingPathComponent("state", isDirectory: true))
        let clock = OSAllocatedUnfairLock<(wall: Double, up: Double)>(
            initialState: (wall: 9_500_000.0, up: 500.0))
        let ws = WorkspaceEngine(
            ledger: ledger,
            slotsRoot: root.appendingPathComponent("slots", isDirectory: true),
            runsRoot: root.appendingPathComponent("runs", isDirectory: true),
            wallNowProvider: { clock.withLock { $0.wall } },
            uptimeProvider: { clock.withLock { $0.up } },
            monotonicLeaseStore: MonotonicLeaseStore())
        let slots = try ws.initSlots(count: 1)
        let auth = slots.map { AuthorizedFolderEntry(path: $0.path, name: $0.slotId) }
        let driver = BatchBExecutableCoreDriver()
        driver.state.withLock {
            $0.capability = SessionExecutionCapability(interactiveState: .active)
        }
        let pipe = ExecutionPipeline(
            driver: driver, ledger: ledger, workspace: ws,
            pollIntervalNanoseconds: 5_000_000, nowProvider: { clock.withLock { $0.wall } })

        // 1. Legacy restart after long sleep: calling `activeLeaseElapsedSeconds` first MUST stay read-only
        //    so `seedStartupLeaseProtection` still seeds the 300s window and keeps grace valid.
        let acq = try await ws.acquireSlot(
            mode: "pack", runId: "job-br-seed", runNonce: "nonce-br-seed", brief: "seed",
            preferredSlot: "slot-1", ttlSec: 1800, authorizedFolders: auth)
        let t0 = clock.withLock { $0.wall }
        try ledger.upsertRun(
            RunRecord(
                runId: "job-br-seed", conversationId: "c_br_seed", mode: .task, strategy: .slotPack,
                status: .running, deliveryState: .running, slotId: acq.slotId, leaseId: acq.leaseId,
                folder: acq.slotPath, workDir: acq.workDir, runNonce: acq.runNonce,
                createdAt: t0, updatedAt: t0, lastProgressAt: t0))
        ws.clearMonotonicLease(slotId: "slot-1")
        try ledger.withSlotTransaction { map in
            map["slot-1"]?.accumulatedActiveSeconds = nil
        }
        clock.withLock {
            $0.wall += 20_000.0
            $0.up += 5.0
        }
        let preSeedSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        let elapsedBeforeSeed = ws.activeLeaseElapsedSeconds(
            for: preSeedSlot, wallNow: clock.withLock { $0.wall }, fallbackCreatedAt: t0)
        #expect(elapsedBeforeSeed <= WorkspaceEngine.defaultTTLSeconds)
        let seeded = ws.seedStartupLeaseProtection(now: clock.withLock { $0.wall }, graceSeconds: 300)
        #expect(seeded == 1)
        let postSeedSlot = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" })
        #expect(ws.isWithinMonotonicPostExpiryGrace(for: postSeedSlot, at: clock.withLock { $0.wall }))

        // 2. Stuck zero-progress slot across cycles: `refreshGraceProtectedLeases` MUST stop renewing
        //    once `idleAge > defaultTTLSeconds + 600` instead of infinitely renewing every 1800s.
        let stuckBase = clock.withLock { $0.wall }
        try ledger.mutateRun("job-br-seed") {
            $0.lastProgressAt = stuckBase - 3_000.0
        }
        _ = ws.renewSlotLease(
            slotId: "slot-1", expectedLeaseId: acq.leaseId, ttlSec: 1800, now: stuckBase)
        clock.withLock {
            $0.wall += 1_900.0
            $0.up += 1_900.0
        }
        let expBefore = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" }?.expiresAt)
        pipe.refreshGraceProtectedLeases(now: clock.withLock { $0.wall })
        let expAfter = try #require(ledger.loadAllSlots().first { $0.slotId == "slot-1" }?.expiresAt)
        #expect(expAfter == expBefore)
    }
}
