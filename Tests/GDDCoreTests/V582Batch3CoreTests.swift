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
