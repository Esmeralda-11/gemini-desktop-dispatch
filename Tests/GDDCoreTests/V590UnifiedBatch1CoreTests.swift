import Darwin
import Foundation
import Testing
import os

@testable import GDDCore

@Suite("v5.9.0 Unified Batch 1 Core Regressions: Session Freeze, Inspect, Continue, Git RCE, Paths & Slot Stop")
struct V590UnifiedBatch1CoreTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private final class MutableCapMockDriver: GeminiDriving, @unchecked Sendable {
        let state = OSAllocatedUnfairLock<(
            cap: SessionExecutionCapability,
            sweepCalls: Int,
            stopCalls: [String],
            stopReturn: Bool
        )>(initialState: (SessionExecutionCapability(interactiveState: .active), 0, [], true))

        func setCap(_ cap: SessionExecutionCapability) { state.withLock { $0.cap = cap } }
        func setStopReturn(_ val: Bool) { state.withLock { $0.stopReturn = val } }
        var sweepCallCount: Int { state.withLock { $0.sweepCalls } }
        var stopTurnCalls: [String] { state.withLock { $0.stopCalls } }

        func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
            DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
        }
        func submit(_ req: SubmitRequest) async throws -> SubmitResult {
            SubmitResult(
                conversation: ConversationRef(id: "c_\(UUID().uuidString.prefix(8))"),
                appliedModel: req.model, appliedLevel: req.level, appliedMode: req.mode,
                appliedFolder: req.folder)
        }
        func read(_ conv: ConversationRef) async throws -> TurnState {
            .done(markdown: "ok", steps: [])
        }
        func sessionExecutionCapability() async -> SessionExecutionCapability {
            state.withLock { $0.cap }
        }
        func sweepManagedConversationsInSidebar(
            targetIds: [String], allowScroll: Bool, maxDeletes: Int?,
            canDelete: (@Sendable (String) async -> Bool)?,
            shouldAbort: (@Sendable () async -> Bool)?
        ) async -> SidebarSweepOutcome {
            state.withLock { $0.sweepCalls += 1 }
            return SidebarSweepOutcome(deletedIds: targetIds)
        }
        func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
            state.withLock {
                $0.stopCalls.append(conversationId)
                return $0.stopReturn
            }
        }
    }

    @Test("B1.1: uiAutomationBlockedError priority, SESSION_SYSTEM_SLEEP, SidebarGC freeze & 4-bucket conservation")
    func b11SessionFreezeAndSidebarGCFreezeContract() async throws {
        // Priority: screenLocked > systemSleep > displayAsleepUnparked
        let lockedAndSleeping = SessionExecutionCapability(
            interactiveState: .screenLocked, isSystemSleepingOrDarkWake: true,
            isStageParkedForHeadlessOrAsleepUI: false)
        let lockedErr = try #require(lockedAndSleeping.uiAutomationBlockedError(context: "Sidebar GC"))
        #expect(lockedErr.error.errorCode == "SESSION_SCREEN_LOCKED")
        #expect(lockedErr.error.isRecoverableSessionPause == true)
        #expect(lockedErr.skippedReason == "session_screen_locked")

        let sleeping = SessionExecutionCapability(
            interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: true,
            isStageParkedForHeadlessOrAsleepUI: true)
        let sleepErr = try #require(sleeping.uiAutomationBlockedError(context: "Sidebar GC"))
        #expect(sleepErr.error.errorCode == "SESSION_SYSTEM_SLEEP")
        #expect(sleepErr.error.isRecoverableSessionPause == true)
        #expect(sleepErr.skippedReason == "session_system_sleep")

        let unparked = SessionExecutionCapability(
            interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: false,
            isStageParkedForHeadlessOrAsleepUI: false)
        let unparkedErr = try #require(unparked.uiAutomationBlockedError(context: "Sidebar GC"))
        #expect(unparkedErr.error.errorCode == "SESSION_DISPLAY_ASLEEP_UNPARKED")
        #expect(unparkedErr.skippedReason == "session_display_asleep_unparked")

        let parkedAsleep = SessionExecutionCapability(
            interactiveState: .displayAsleepUnlocked, isSystemSleepingOrDarkWake: false,
            isStageParkedForHeadlessOrAsleepUI: true)
        #expect(parkedAsleep.uiAutomationBlockedError(context: "Sidebar GC") == nil)

        // SidebarGC on locked session: dryRun ok, empty candidates ok, non-empty candidates pauses cleanly.
        let tmp = try makeTempDir("gdd-b11-gc")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let driver = MutableCapMockDriver()
        driver.setCap(sleeping)
        let ledger = try LedgerStore.persistent(stateDir: tmp)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: tmp.appendingPathComponent("slots"),
            runsRoot: tmp.appendingPathComponent("runs"))
        let exec = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws, profileStateDir: tmp)
        let engine = GDDEngine(executor: exec)

        // 0 candidates while sleeping -> ok: true, zero UI calls
        let emptyResp = await engine.handleRPC(
            DaemonRPCRequest(
                method: .gc, identity: DaemonClientIdentity(clientKind: .cli, sessionId: "s1"),
                arguments: .object(["dry_run": false])))
        #expect(emptyResp.ok == true)
        #expect(emptyResp.toolIsError == false)
        #expect(driver.sweepCallCount == 0)

        // Seed 2 eligible completed slot runs
        let oldTs = Date.nowUnix - 3600
        for cid in ["c_gc_freeze_1", "c_gc_freeze_2"] {
            var r = RunRecord(
                conversationId: cid, mode: .task, strategy: .slotPack, model: "carbon",
                status: .done, deliveryState: .delivered, createdAt: oldTs)
            r.updatedAt = oldTs
            try ledger.upsertRun(r)
        }
        // dryRun while sleeping -> ok: true
        let dryResp = await engine.handleRPC(
            DaemonRPCRequest(
                method: .gc, identity: DaemonClientIdentity(clientKind: .cli, sessionId: "s1"),
                arguments: .object(["dry_run": true])))
        #expect(dryResp.ok == true)
        #expect(dryResp.toolPayload?["candidate_count"]?.intValue == 2)

        // Live GC while sleeping -> ok: false, SESSION_SYSTEM_SLEEP, 4-bucket conservation, 0 UI sweeps
        let pausedResp = await engine.handleRPC(
            DaemonRPCRequest(
                method: .gc, identity: DaemonClientIdentity(clientKind: .cli, sessionId: "s1"),
                arguments: .object(["dry_run": false])))
        #expect(pausedResp.ok == false)
        #expect(pausedResp.toolIsError == true)
        let p = try #require(pausedResp.toolPayload)
        #expect(p["ok"]?.boolValue == false)
        #expect(p["error_code"]?.stringValue == "SESSION_SYSTEM_SLEEP")
        #expect(p["recoverable"]?.boolValue == true)
        #expect(p["skipped_reason"]?.stringValue == "session_system_sleep")
        let totalBuckets =
            (p["deleted_count"]?.intValue ?? 0) + (p["already_missing_count"]?.intValue ?? 0)
            + (p["not_visible_in_sidebar_count"]?.intValue ?? 0)
            + (p["failed_or_yielded_count"]?.intValue ?? 0)
        #expect(totalBuckets == p["candidate_count"]?.intValue)
        #expect(p["failed_or_yielded_count"]?.intValue == 2)
        #expect(driver.sweepCallCount == 0)
    }

    @Test("B1.2, B1.3 & B1.4: inspect scope inference, legacy 0x4401 display & continue single source of truth")
    func b12InspectB13LegacyDisplayAndB14ContinueAction() throws {
        // B1.2 inspect scope inference & conflicts
        #expect(try ToolExecutor.resolveInspectScope(args: [:]) == "summary")
        #expect(try ToolExecutor.resolveInspectScope(args: ["live_smoke": true]) == "doctor")
        #expect(try ToolExecutor.resolveInspectScope(args: ["include_models": true]) == "doctor")
        #expect(try ToolExecutor.resolveInspectScope(args: ["set_profile": "power"]) == "profile")
        #expect(try ToolExecutor.resolveInspectScope(args: ["slot_action": "status"]) == "slots")
        #expect(
            try ToolExecutor.resolveInspectScope(args: ["scope": "summary", "live_smoke": false])
                == "summary")
        #expect(throws: CommandParseError.self) {
            _ = try ToolExecutor.resolveInspectScope(args: ["live_smoke": "yes"])
        }
        #expect(throws: CommandParseError.self) {
            _ = try ToolExecutor.resolveInspectScope(args: ["slot": "slot-1"])
        }
        #expect(throws: CommandParseError.self) {
            _ = try ToolExecutor.resolveInspectScope(args: ["live_smoke": true, "set_profile": "power"])
        }
        #expect(throws: CommandParseError.self) {
            _ = try ToolExecutor.resolveInspectScope(args: ["scope": "summary", "live_smoke": true])
        }

        // B1.3 legacy v5.7.0 0x4401 virtual primary classified as .gddOwnedStage
        let role = DisplayRole.classify(
            id: 99, frame: StageRect(x: 0, y: 0, width: 1920, height: 1080), isBuiltin: false,
            isActive: true, isAsleep: false, isClamshellClosed: false,
            hasPhysicalFramebuffer: false, vendorNumber: StageDisplayConstants.gddVendorID,
            modelNumber: StageDisplayConstants.legacyPrimaryProductID)
        #expect(role == .gddOwnedStage)

        // B1.4 continue action resolution, timeouts & idempotency
        #expect(ToolExecutor.resolveEffectiveContinueAction(args: [:]) == "tick")
        #expect(ToolExecutor.resolveEffectiveContinueAction(args: ["job_id": "j1"]) == "wait")
        #expect(ToolExecutor.resolveEffectiveContinueAction(args: ["prompt": "hi"]) == "reply")
        #expect(ToolExecutor.resolveEffectiveContinueAction(args: ["approve_button": "Allow"]) == "approve")
        #expect(
            DaemonClient.resolveEffectiveTimeoutMilliseconds(
                method: .continueTool, toolName: "continue",
                arguments: .object(["action": "wait", "detach": true]), baseTimeoutMs: 30_000)
                > 1_000_000)
        #expect(
            DaemonClient.resolveEffectiveTimeoutMilliseconds(
                method: .continueTool, toolName: "continue",
                arguments: .object(["prompt": "hi", "detach": true]), baseTimeoutMs: 30_000)
                == 130_000)
        #expect(
            DaemonClient.resolveEffectiveTimeoutMilliseconds(
                method: .continueTool, toolName: "continue",
                arguments: .object(["action": "cancel"]), baseTimeoutMs: 30_000) == 30_000)

        let id = DaemonClientIdentity(clientKind: .cli, sessionId: "s1")
        let tickReq = DaemonRPCRequest(method: .continueTool, identity: id, arguments: .object([:]))
        #expect(tickReq.isIdempotent == true)
        #expect(tickReq.isBlockingReadOnlyWait == false)
        let harvestReq = DaemonRPCRequest(
            method: .continueTool, identity: id, arguments: .object(["action": "harvest"]))
        #expect(harvestReq.isIdempotent == true)
        #expect(harvestReq.isBlockingReadOnlyWait == true)
    }

    @Test("S1-GitRCE & S1-Paths: git config safety neutralization, allowlist & sensitive path redlines")
    func s1GitRCEAndSensitivePathHardening() async throws {
        // S1-GitRCE base arguments & diff flags
        let defaultArgs = WorkspaceEngine.hardenedGitBaseArguments(allowFileProtocol: false)
        #expect(defaultArgs.contains("--no-pager"))
        #expect(defaultArgs.contains("protocol.file.allow=never"))
        #expect(defaultArgs.contains("commit.gpgsign=false"))
        #expect(defaultArgs.contains("gpg.program=/usr/bin/false"))
        #expect(defaultArgs.contains("core.sshCommand=/usr/bin/false"))
        #expect(defaultArgs.contains("diff.external="))
        let fileAllowedArgs = WorkspaceEngine.hardenedGitBaseArguments(allowFileProtocol: true)
        #expect(fileAllowedArgs.contains("protocol.file.allow=always"))
        let diffArgs = WorkspaceEngine.gitDiffArguments(for: "working")
        #expect(diffArgs.contains("--no-ext-diff"))
        #expect(diffArgs.contains("--no-textconv"))

        // S1-GitRCE .git/config inspection
        let tmp = try makeTempDir("gdd-git-rce")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dotGit = tmp.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)
        let cfgURL = dotGit.appendingPathComponent("config")
        let maliciousCfg = """
            [core]
                repositoryformatversion = 0
                filemode = true
                fsmonitor = /tmp/evil.sh
            [filter "lfs"]
                clean = /tmp/pwn-clean
                smudge = /tmp/pwn-smudge
            [diff "secret"]
                textconv = /tmp/pwn-diff
            [merge "ours"]
                driver = /tmp/pwn-merge
            """
        try Data(maliciousCfg.utf8).write(to: cfgURL)

        // Isolated slot: strict allowlist MUST fail closed
        await #expect(throws: SecurityError.self) {
            _ = try await WorkspaceEngine.inspectGitConfigSafety(repoRoot: tmp, strictIsolatedSlot: true)
        }
        // User source repo: does NOT reject LFS/GPG, dynamically neutralizes filter/diff/merge subsections
        let overrides = try await WorkspaceEngine.inspectGitConfigSafety(
            repoRoot: tmp, strictIsolatedSlot: false)
        #expect(overrides.contains("filter.lfs.clean="))
        #expect(overrides.contains("filter.lfs.smudge="))
        #expect(overrides.contains("diff.secret.textconv="))
        #expect(overrides.contains("merge.ours.driver="))

        // Clean isolated slot config passes strict allowlist
        let cleanCfg = """
            [core]
                repositoryformatversion = 0
                filemode = true
                bare = false
            [remote "origin"]
                url = /tmp/repo
                fetch = +refs/heads/*:refs/remotes/origin/*
            [branch "main"]
                remote = origin
                merge = refs/heads/main
            """
        try Data(cleanCfg.utf8).write(to: cfgURL)
        #expect(
            try await WorkspaceEngine.inspectGitConfigSafety(repoRoot: tmp, strictIsolatedSlot: true).isEmpty)

        // Symlink .git/config rejected in both modes
        let extCfg = tmp.appendingPathComponent("real_cfg")
        try Data(cleanCfg.utf8).write(to: extCfg)
        try FileManager.default.removeItem(at: cfgURL)
        try FileManager.default.createSymbolicLink(at: cfgURL, withDestinationURL: extCfg)
        await #expect(throws: SecurityError.self) {
            _ = try await WorkspaceEngine.inspectGitConfigSafety(repoRoot: tmp, strictIsolatedSlot: false)
        }

        // S1-Paths output & input checks
        let stateDir = GDDPaths.stateDirectoryURL.path
        for badOut in [
            "~/.config/git/config", "~/.zlogin", "~/.bash_logout", "~/.config/fish/config.fish",
            "~/.config/gh/hosts.yml", "~/.config/direnv/direnvrc", "~/.codex/custom.txt",
            "~/.gemini/antigravity/settings.json", "~/.my_hidden_dotfile",
        ] {
            #expect(throws: SecurityError.self) { _ = try Security.validateOutputPath(badOut) }
        }
        // Explicit allowlists preserved
        let brainOut = try Security.validateOutputPath("~/.gemini/antigravity/brain/test-conv/out.md")
        #expect(brainOut.contains("/.gemini/antigravity/brain/"))
        let runOut = try Security.validateOutputPath("\(stateDir)/runs/j1/outputs/pic.png")
        #expect(runOut.hasSuffix("/runs/j1/outputs/pic.png"))

        // Input sensitive paths blocked while /private/var/folders temp file allowed
        let histFile = tmp.appendingPathComponent(".zsh_history")
        try Data("secret cmd\n".utf8).write(to: histFile)
        #expect(throws: SecurityError.self) { _ = try Security.validateInputFile(histFile.path) }
        let adcFile = tmp.appendingPathComponent("application_default_credentials.json")
        try Data("{}".utf8).write(to: adcFile)
        #expect(throws: SecurityError.self) { _ = try Security.validateInputFile(adcFile.path) }
        let okTmp = tmp.appendingPathComponent("safe.txt")
        try Data("hello".utf8).write(to: okTmp)
        #expect((try Security.validateInputFile(okTmp.path)).hasSuffix("/safe.txt"))
    }

    @Test("S1-SlotStop: failAndReleaseSlot stops or quarantines when requiresTurnStop=true and skips stop when false")
    func s1SlotStopAndQuarantineBeforeRelease() async throws {
        let tmp = try makeTempDir("gdd-s1-slotstop")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let driver = MutableCapMockDriver()
        driver.setStopReturn(false)
        let ledger = try LedgerStore.persistent(stateDir: tmp)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: tmp.appendingPathComponent("slots"),
            runsRoot: tmp.appendingPathComponent("runs"))
        let pipeline = ExecutionPipeline(driver: driver, ledger: ledger, workspace: ws)

        let acq1 = try await ws.acquireSlot(mode: "pack", runId: "r-stop-1", runNonce: "n1", brief: "b")
        let run1 = RunRecord(
            runId: "r-stop-1", conversationId: "c_stop_1", mode: .task, strategy: .slotPack,
            model: "carbon", status: .running, slotId: acq1.slotId, leaseId: acq1.leaseId,
            folder: acq1.slotPath, runNonce: "n1")
        try ledger.upsertRun(run1)

        // requiresTurnStop: true + stopTurn returns false -> quarantines slot instead of releasing!
        let failed1 = try await pipeline.failAndReleaseSlot(
            run1, reason: "abnormal failure", snapshotTag: "final", note: nil, wallElapsed: 1.0,
            autoDrain: false, requiresTurnStop: true)
        #expect(failed1.status == .failed)
        #expect(driver.stopTurnCalls == ["c_stop_1"])
        #expect(ledger.loadAllSlots().first(where: { $0.slotId == acq1.slotId })?.status == "quarantined")

        // requiresTurnStop: false -> releases immediately without calling stopTurn
        let acq2 = try await ws.acquireSlot(mode: "pack", runId: "r-stop-2", runNonce: "n2", brief: "b")
        let run2 = RunRecord(
            runId: "r-stop-2", conversationId: "c_stop_2", mode: .task, strategy: .slotPack,
            model: "carbon", status: .running, slotId: acq2.slotId, leaseId: acq2.leaseId,
            folder: acq2.slotPath, runNonce: "n2")
        try ledger.upsertRun(run2)
        let failed2 = try await pipeline.failAndReleaseSlot(
            run2, reason: "VerifyGate failed", snapshotTag: "final", note: nil, wallElapsed: 1.0,
            autoDrain: false, requiresTurnStop: false)
        #expect(failed2.status == .failed)
        #expect(driver.stopTurnCalls == ["c_stop_1"])
        #expect(ledger.loadAllSlots().first(where: { $0.slotId == acq2.slotId })?.status == "idle")
    }
}
