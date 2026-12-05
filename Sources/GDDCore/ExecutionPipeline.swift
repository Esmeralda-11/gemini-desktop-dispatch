import Foundation

public struct BatchWaitResult: Sendable, Equatable {
    public var runs: [RunRecord]
    public var completedIds: [String]
    public var stillRunningIds: [String]
    public var approvalRuns: [RunRecord]
}

/// Unified execution pipeline for Ask, Task, and isolated 4-slot runs:
/// - Serial UILock ignition -> parallel background execution across 1..4 slots
/// - Kernel `DispatchSource` File Bus watcher for slot tasks (zero AX polling) + `AXObserver` for Ask
/// - Batch event-driven waiting (`all` or `any` across multiple `job_ids`)
/// - Stage-leased build & review pipeline (`Carbon` build -> APFS snapshot & slot release -> Host VerifyGate -> Independent `Neon High` blind review)
public struct ExecutionPipeline: Sendable {
    public let driver: any GeminiDriving
    public let uiLock: UILock
    public let ledger: LedgerStore
    public let workspace: WorkspaceEngine
    public let apiClient: ApiMediaClient
    public let pollIntervalNanoseconds: UInt64
    public let deadlineOverrideSeconds: TimeInterval?

    public init(
        driver: any GeminiDriving,
        uiLock: UILock = UILock.persistent(),
        ledger: LedgerStore,
        workspace: WorkspaceEngine? = nil,
        apiClient: ApiMediaClient = ApiMediaClient(),
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil
    ) {
        self.driver = driver
        self.uiLock = uiLock
        self.ledger = ledger
        self.workspace = workspace ?? WorkspaceEngine(ledger: ledger)
        self.apiClient = apiClient
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
    }

    // MARK: - Launch Tracks (Serial Ignition, Parallel Execution)

    public func launchPlan(
        tracks: [CompiledTrack],
        files: [ContextFileSpec] = [],
        repoDir: String? = nil,
        diff: String? = nil,
        verifyProfile: VerifyProfile = .none,
        reviewGate: Bool = false,
        outputFile: String? = nil,
        sessionId: String? = nil,
        detach: Bool = false
    ) async throws -> (runs: [RunRecord], warnings: [String]) {
        // Security overlap guard across concurrent explicit folders
        if tracks.count > 1 {
            for i in 0..<tracks.count {
                guard let fI = tracks[i].folder else { continue }
                for j in (i + 1)..<tracks.count {
                    guard let fJ = tracks[j].folder else { continue }
                    if Security.pathsOverlap(fI, fJ) {
                        throw SecurityError.forbiddenMountPath("Concurrent tasks mount overlapping folders ('\(fI)' vs '\(fJ)').")
                    }
                }
            }
        }

        // Pre-acquire ALL required slots BEFORE igniting any Gemini.app conversation so a
        // mid-batch slot acquisition failure never leaves an orphaned chat writing into a released slot.
        let neededSlots = tracks.filter { $0.strategy.usesSlot }.count
        if neededSlots > 0 {
            let idleNow = workspace.idleSlotCount()
            if neededSlots > idleNow {
                throw SecurityError.invalidPath("Requested \(neededSlots) parallel slot(s), but only \(idleNow) slot(s) are idle.")
            }
        }

        var launched: [RunRecord] = []
        var warnings: [String] = []
        let batchId: String? = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
        let batchOut: String? = tracks.count > 1 ? outputFile : nil

        struct PreparedSlot {
            let runId: String
            let nonce: String
            let slotMode: String
            let acq: AcquiredWorkspace
        }
        var preparedSlots: [Int: PreparedSlot] = [:]

        func rollbackBatch() {
            for (_, prep) in preparedSlots {
                _ = try? workspace.releaseSlot(prep.acq.leaseId, force: true)
            }
            for prev in launched {
                if let lease = prev.leaseId ?? prev.slotId {
                    _ = try? workspace.releaseSlot(lease, force: true)
                }
                _ = try? ledger.mutateRun(prev.runId) {
                    $0.status = .cancelled
                    $0.errorReason = "Rolled back after sibling track launch failed."
                }
            }
        }

        do {
            for (idx, track) in tracks.enumerated() where track.strategy.usesSlot {
                let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                let nonce = UUID().uuidString.lowercased()
                let effectiveDiff = diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)
                let slotMode: String = (track.strategy == .slotGit) ? "git" : (track.strategy == .slotReadOnly ? "readonly" : "pack")
                let acq = try await workspace.acquireSlot(
                    mode: slotMode,
                    runId: runId,
                    runNonce: nonce,
                    brief: track.prompt,
                    sourceRepo: track.sourceRepo ?? repoDir,
                    inputFiles: files,
                    diff: effectiveDiff
                )
                warnings.append(contentsOf: acq.warnings)
                preparedSlots[idx] = PreparedSlot(runId: runId, nonce: nonce, slotMode: slotMode, acq: acq)
            }

            for (idx, track) in tracks.enumerated() {
                let singleOut = (tracks.count == 1) ? outputFile : nil
                let effectiveDiff = diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)

                if track.strategy.usesSlot, let prep = preparedSlots.removeValue(forKey: idx) {
                    let acq = prep.acq
                    let runId = prep.runId
                    let nonce = prep.nonce
                    let slotMode = prep.slotMode

                    let ignitionPrompt = """
                    请读取当前关联文件夹根目录的 `BRIEF.md`，严格按其中要求在隔离目录内完成任务（运行校验令牌 `run_nonce`: `\(nonce)`）。
                    所有交付产物请写入 `outputs/`（代码改动直接提交/写入 `workspace/`），最后一步务必原子写入包含相同 `run_nonce` 的 `STATUS.json`。
                    """
                    let req = SubmitRequest(
                        prompt: ignitionPrompt,
                        mode: .task,
                        model: track.model,
                        level: nil,
                        keepHistory: true,
                        folder: acq.slotPath
                    )
                    do {
                        let sub = try await uiLock.withLock { try await driver.submit(req) }
                        workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)

                        let note = [track.note, sub.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
                        let verifyRequestedJSON: String? = verifyProfile != .none
                            ? JSONValue.object(["requested": .string(verifyProfile.rawValue)]).prettyPrintedJSONString()
                            : nil
                        let rec = RunRecord(
                            runId: runId,
                            conversationId: sub.conversation.id,
                            sessionId: sessionId,
                            batchId: batchId,
                            batchOutputFile: batchOut,
                            title: track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))",
                            roleLabel: track.roleLabel,
                            mode: .task,
                            strategy: track.strategy,
                            model: sub.appliedModel,
                            level: nil,
                            status: .running,
                            stage: reviewGate ? "build" : "primary",
                            reworkCount: 0,
                            maxRework: 1,
                            reviewGate: reviewGate,
                            detach: detach,
                            keepHistory: true,
                            isTemporary: false,
                            slotId: acq.slotId,
                            leaseId: acq.leaseId,
                            branch: acq.branch,
                            folder: acq.slotPath,
                            sourceRepo: acq.sourceRepo,
                            workDir: acq.workDir,
                            outputFile: singleOut,
                            runNonce: nonce,
                            note: note.isEmpty ? nil : note,
                            requestedVerifyProfile: verifyProfile != .none ? verifyProfile.rawValue : nil,
                            verifyJSON: verifyRequestedJSON
                        )
                        try ledger.upsertRun(rec)
                        launched.append(rec)
                    } catch {
                        _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                        throw error
                    }
                } else {
                    let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                    let nonce = UUID().uuidString.lowercased()
                    // Ephemeral Ask or Explicit Folder Task
                    let packed = try await WorkspaceEngine.packSmallContext(
                        basePrompt: track.prompt,
                        files: files,
                        repoDir: repoDir,
                        diff: effectiveDiff
                    )
                    if let w = packed.warning { warnings.append(w) }

                    let req = SubmitRequest(
                        prompt: packed.prompt,
                        mode: track.mode,
                        model: track.model,
                        level: track.mode == .task ? nil : track.level,
                        keepHistory: track.keepHistory,
                        folder: track.folder
                    )
                    let sub = try await uiLock.withLock { try await driver.submit(req) }
                    let note = [track.note, sub.note, packed.warning].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
                    let rec = RunRecord(
                        runId: runId,
                        conversationId: sub.conversation.id,
                        sessionId: sessionId,
                        batchId: batchId,
                        batchOutputFile: batchOut,
                        title: track.roleLabel ?? (tracks.count > 1 ? "Track \(idx + 1)" : nil),
                        roleLabel: track.roleLabel,
                        mode: track.mode,
                        strategy: .ephemeralAsk,
                        model: sub.appliedModel,
                        level: track.mode == .task ? nil : sub.appliedLevel,
                        status: .running,
                        stage: "primary",
                        reviewGate: false,
                        detach: detach,
                        keepHistory: track.keepHistory,
                        isTemporary: sub.conversation.isTemporary,
                        folder: sub.appliedFolder ?? track.folder,
                        outputFile: singleOut,
                        runNonce: nonce,
                        note: note.isEmpty ? nil : note
                    )
                    try ledger.upsertRun(rec)
                    launched.append(rec)
                }
            }
        } catch {
            rollbackBatch()
            throw error
        }

        if let sessionId, let last = launched.last {
            let prev = ledger.getStickySession(sessionId)
            try? ledger.upsertStickySession(SessionStickyRecord(
                conversationId: sessionId,
                stickyActive: true,
                lastRunId: last.runId,
                lastSlotId: last.slotId ?? prev?.lastSlotId,
                lastDigest: prev?.lastDigest,
                lastStopDigest: prev?.lastStopDigest,
                phase: prev?.phase ?? "build",
                midTurnKey: prev?.midTurnKey,
                updatedAt: Date().timeIntervalSince1970
            ))
        }
        return (launched, warnings)
    }

    // MARK: - Event-Driven Single & Batch Wait (`all` | `any`)

    public func awaitRuns(
        runIds: [String],
        waitMode: String = "all", // all | any
        waitSeconds: Int = 100,
        verifyProfile: VerifyProfile = .none
    ) async throws -> BatchWaitResult {
        let clampedBudget = deadlineOverrideSeconds ?? TimeInterval(min(120, max(15, waitSeconds)))
        let deadline = Date().addingTimeInterval(clampedBudget)
        let stopOnAny = waitMode.lowercased() == "any"

        var states: [String: RunRecord] = [:]
        for id in runIds {
            guard let rec = ledger.getRun(id) else {
                throw SecurityError.invalidPath("Run/Job '\(id)' not found in ledger.")
            }
            states[id] = rec
        }

        let baseSec = max(0.01, Double(pollIntervalNanoseconds) / 1_000_000_000.0)
        var polls = 0

        while true {
            var anyTerminalOrApproval = false
            var allSettled = true

            for (idx, id) in runIds.enumerated() {
                guard let current = states[id] else { continue }
                if current.status.isTerminal {
                    anyTerminalOrApproval = true
                    continue
                }
                // Stagger low-frequency AX fallback probes across slots so concurrent runs rely primarily on
                // disk `STATUS.json` (avoiding repeated window unhides when Gemini.app is hidden via Cmd+H).
                let shouldProbeAX: Bool = current.strategy.usesSlot
                    ? (polls > 0 && (polls + idx) % 6 == 0)
                    : true
                let updated = try await pollSingleRunOnce(current, verifyProfile: verifyProfile, checkAXNow: shouldProbeAX)
                states[id] = updated
                if updated.status.isTerminal || updated.status == .needsApproval {
                    anyTerminalOrApproval = true
                } else {
                    allSettled = false
                }
            }

            if allSettled || (stopOnAny && anyTerminalOrApproval) || Date() >= deadline {
                break
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)

            // Watch all running slots simultaneously via multi-slot DispatchSource (up to 5s slice to minimize wakeups).
            let runningSlotTargets: [(slotPath: String, expectedNonce: String)] = runIds
                .compactMap { states[$0] }
                .compactMap { r in
                    guard r.status == .running, r.strategy.usesSlot, let f = r.folder else { return nil }
                    return (slotPath: f, expectedNonce: r.runNonce)
                }
            if !runningSlotTargets.isEmpty {
                let slotSlice = min(remaining, min(5.0, baseSec * Double(min(12, polls))))
                await workspace.waitForAnyBeaconEvent(slots: runningSlotTargets, maxWait: slotSlice)
            } else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: { $0.status == .running }) {
                let askSlice = min(remaining, min(2.0, baseSec * Double(min(3, polls))))
                await driver.waitForTurnSignal(runningAsk.conversationRef, maxWait: askSlice)
            } else {
                let waitSlice = min(remaining, min(2.0, baseSec * Double(min(3, polls))))
                try? await Task.sleep(nanoseconds: UInt64(waitSlice * 1_000_000_000))
            }
        }

        let ordered = runIds.compactMap { states[$0] }
        return BatchWaitResult(
            runs: ordered,
            completedIds: ordered.filter { $0.status == .done }.map(\.runId),
            stillRunningIds: ordered.filter { $0.status == .running || $0.status == .queued }.map(\.runId),
            approvalRuns: ordered.filter { $0.status == .needsApproval }
        )
    }

    // MARK: - Single Run Poll + File Bus Harvest + Bounded Deadlock-Free Flywheel

    private func pollSingleRunOnce(_ current: RunRecord, verifyProfile: VerifyProfile, checkAXNow: Bool) async throws -> RunRecord {
        let now = Date().timeIntervalSince1970
        let wallElapsed = max(0, now - current.createdAt)

        // 1. Slot File Bus fast-path: check STATUS.json with strict run_nonce match (ZERO AX touch!)
        if current.strategy.usesSlot, let slotPath = current.folder,
           let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: current.runNonce),
           let st = beacon.status?.lowercased() {
            if st == "done" {
                return try await finalizeSlotRun(current, beaconMarkdown: beacon.summary, verifyProfile: verifyProfile, wallElapsed: wallElapsed)
            } else if st == "failed" {
                let err = beacon.summary ?? "Slot task reported failed in STATUS.json."
                if let lease = current.leaseId ?? current.slotId { _ = try? workspace.releaseSlot(lease, force: true) }
                return try ledger.mutateRun(current.runId) {
                    $0.status = .failed; $0.errorReason = err; $0.elapsedSeconds = wallElapsed
                } ?? current
            } else if st == "needs_approval" || st == "blocked" {
                // Surface beacon-reported approval/blocked states immediately instead of busy-waiting.
                let promptText = Security.scrubSecrets(beacon.summary ?? "Slot task reported '\(st)' in STATUS.json.")
                if let sid = current.slotId { workspace.renewSlotLease(slotId: sid) }
                return try ledger.mutateRun(current.runId) {
                    $0.status = .needsApproval
                    $0.elapsedSeconds = wallElapsed
                    $0.approvalPrompt = promptText
                    $0.approvalButtons = beacon.blockingIssues ?? []
                    $0.notifiedStop = false
                } ?? current
            }
        }

        // 2. Skip redundant SQLite writes on unchanged slot ticks (update in-memory elapsedSeconds only).
        if current.strategy.usesSlot && !checkAXNow {
            var copy = current
            copy.elapsedSeconds = wallElapsed
            return copy
        }

        let turn: TurnState
        do {
            turn = try await uiLock.withLock { try await driver.read(current.conversationRef) }
        } catch let err as DriverError where err.isRecoverableTransient {
            // Do NOT fail slot immediately on transient glitch; surface note & keep running.
            return try ledger.mutateRun(current.runId) {
                $0.elapsedSeconds = wallElapsed
                $0.note = "transient_retry: \(err.localizedDescription)"
            } ?? current
        } catch {
            if current.strategy.usesSlot, let lease = current.leaseId ?? current.slotId {
                _ = try? workspace.releaseSlot(lease, force: true)
            }
            return try ledger.mutateRun(current.runId) {
                $0.status = .failed; $0.errorReason = error.localizedDescription; $0.elapsedSeconds = wallElapsed
            } ?? current
        }

        switch turn {
        case .running(let elapsed):
            // Keep active slot leases renewed so long (>30m) runs are never reclaimed mid-flight.
            if current.strategy.usesSlot, let sid = current.slotId, (now - current.updatedAt) >= 60 {
                workspace.renewSlotLease(slotId: sid)
                return try ledger.mutateRun(current.runId) {
                    $0.status = .running
                    $0.elapsedSeconds = max(elapsed, wallElapsed)
                    $0.approvalPrompt = nil; $0.approvalButtons = []
                } ?? current
            }
            if current.status != .running || current.approvalPrompt != nil {
                return try ledger.mutateRun(current.runId) {
                    $0.status = .running
                    $0.elapsedSeconds = max(elapsed, wallElapsed)
                    $0.approvalPrompt = nil; $0.approvalButtons = []
                } ?? current
            }
            var copy = current
            copy.elapsedSeconds = max(elapsed, wallElapsed)
            return copy

        case .needsApproval(let prompt, let buttons):
            // Hard-stop iron law: NEVER auto-approve, NEVER release slot, and renew TTL while awaiting user!
            if current.strategy.usesSlot, let sid = current.slotId {
                workspace.renewSlotLease(slotId: sid)
            }
            return try ledger.mutateRun(current.runId) {
                $0.status = .needsApproval
                $0.elapsedSeconds = wallElapsed
                $0.approvalPrompt = Security.scrubSecrets(prompt)
                $0.approvalButtons = buttons
                $0.notifiedStop = false
            } ?? current

        case .failed(let reason):
            if reason.lowercased().contains("rate limit") || reason.contains("限流") || reason.contains("额度") {
                ledger.setTierCooldown(tier: current.model, durationSeconds: 900, reason: reason)
            }
            if current.strategy.usesSlot, let lease = current.leaseId ?? current.slotId {
                _ = try? workspace.releaseSlot(lease, force: true)
            }
            return try ledger.mutateRun(current.runId) {
                $0.status = .failed; $0.errorReason = reason; $0.elapsedSeconds = wallElapsed
            } ?? current

        case .done(let markdown, let steps):
            if current.strategy.usesSlot {
                return try await finalizeSlotRun(current, beaconMarkdown: markdown, verifyProfile: verifyProfile, wallElapsed: wallElapsed)
            }
            // Never accept an empty Ask response as completed.
            let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty && steps.isEmpty {
                return try ledger.mutateRun(current.runId) {
                    $0.status = .failed
                    $0.errorReason = "empty_response_after_completion: Gemini.app finished with no readable output (retry safe)."
                    $0.elapsedSeconds = wallElapsed
                } ?? current
            }
            var savedTo = current.savedTo
            if let out = current.outputFile, !out.isEmpty, savedTo == nil {
                savedTo = try Security.writeExplicitOutput(to: out, content: cleaned)
            }
            return try ledger.mutateRun(current.runId) {
                $0.status = .done
                $0.markdown = cleaned
                $0.steps = steps
                $0.savedTo = savedTo
                $0.elapsedSeconds = wallElapsed
                $0.approvalPrompt = nil; $0.approvalButtons = []
            } ?? current
        }
    }

    /// Stage-leased harvest + Host VerifyGate + Deadlock-Free Quality Flywheel (`Carbon` -> `VerifyGate` -> `Neon High` Blind Review -> max-1 rework).
    private func finalizeSlotRun(
        _ current: RunRecord,
        beaconMarkdown: String?,
        verifyProfile: VerifyProfile,
        wallElapsed: Double
    ) async throws -> RunRecord {
        guard let slotPath = current.folder, let slotId = current.slotId else {
            return try ledger.mutateRun(current.runId) {
                $0.status = .done; $0.markdown = beaconMarkdown; $0.elapsedSeconds = wallElapsed; $0.harvested = true
            } ?? current
        }
        let slotMode = (current.strategy == .slotGit) ? "git" : (current.strategy == .slotReadOnly ? "readonly" : "pack")
        let slotBaseCommit = workspace.slotStatus().first(where: { $0.slotId == slotId })?.baseCommit
        let harvest = try await workspace.harvest(
            slotPath: slotPath, slotId: slotId, mode: slotMode,
            sourceRepo: current.sourceRepo, baseCommit: slotBaseCommit, branch: current.branch,
            runId: current.runId, expectedNonce: current.runNonce
        )
        let primaryMd = harvest.primaryMarkdown ?? beaconMarkdown ?? harvest.beacon?.summary ?? "Completed in \(slotId)."

        // Instant APFS stage snapshot BEFORE VerifyGate & slot release (prevents 4-slot flywheel deadlock!).
        let snapshotDir = try? await workspace.snapshotStage(slotPath: slotPath, runId: current.runId, stage: current.stage)

        // Read dedicated `requestedVerifyProfile` so round-1 failure details never overwrite the profile name.
        var effVerify = verifyProfile
        if effVerify == .none, let reqRaw = current.requestedVerifyProfile, let parsed = VerifyProfile(rawValue: reqRaw) {
            effVerify = parsed
        }
        if effVerify == .none, let vJSON = current.verifyJSON,
           let data = vJSON.data(using: .utf8),
           let val = try? JSONDecoder().decode(JSONValue.self, from: data),
           let reqStr = val["requested"]?.stringValue,
           let parsed = VerifyProfile(rawValue: reqStr) {
            effVerify = parsed
        }
        if effVerify == .none && current.reviewGate && current.strategy == .slotGit {
            effVerify = .auto
        }

        let verifyWorkDir = snapshotDir.map { current.strategy == .slotGit ? "\($0)/workspace" : $0 } ?? current.workDir
        let verifyOut = await VerifyGate.run(
            profile: effVerify,
            workDir: verifyWorkDir,
            outputFile: current.outputFile,
            inlineMarkdown: primaryMd,
            changedFiles: harvest.changedFiles
        )

        // If VerifyGate failed & rework budget remains -> 1-round surgical rework in the SAME hot slot before spending Neon!
        if !verifyOut.passed && !verifyOut.nonReworkable && current.reworkCount < current.maxRework {
            let nextRound = current.reworkCount + 1
            let newNonce = UUID().uuidString.lowercased()
            let reworkMsg = """
            宿主机本地质检未通过（第 \(nextRound) 轮定向修复，仅修以下报错，不要扩大范围）：
            - 校验项：\(verifyOut.profile)
            - 摘要：\(verifyOut.summary)
            - 问题列表：\(verifyOut.issues.joined(separator: "; "))
            - 输出尾部：
            \(verifyOut.outputTail ?? "(none)")

            修完后请重新落盘产物，并写入包含新令牌 `run_nonce`: `\(newNonce)` 的 `STATUS.json`。
            """
            let req = SubmitRequest(
                prompt: reworkMsg, mode: .task, model: current.model, level: nil,
                keepHistory: true, folder: slotPath, conversation: current.conversationRef
            )
            do {
                let sub = try await uiLock.withLock { try await driver.submit(req) }
                workspace.renewSlotLease(slotId: slotId)
                return try ledger.mutateRun(current.runId) {
                    $0.status = .running; $0.reworkCount = nextRound; $0.runNonce = newNonce
                    $0.conversationId = sub.conversation.id
                    $0.requestedVerifyProfile = effVerify.rawValue
                    $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                    $0.note = "auto_rework_verify round \(nextRound)/\(current.maxRework)"
                    $0.elapsedSeconds = wallElapsed
                } ?? current
            } catch {
                // Never mark failed verification as `.done` when rework submission fails.
                if let lease = current.leaseId ?? current.slotId {
                    _ = try? workspace.releaseSlot(lease, force: true)
                }
                return try ledger.mutateRun(current.runId) {
                    $0.status = .failed
                    $0.errorReason = "verify_rework_submit_failed: \(error.localizedDescription) (verify: \(verifyOut.summary))"
                    $0.markdown = primaryMd
                    $0.harvested = true
                    $0.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                    $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                    $0.elapsedSeconds = wallElapsed
                } ?? current
            }
        }

        // Release slot IMMEDIATELY after snapshot + harvest (Stage-Level Slot Leasing -> 0 deadlock!).
        if let lease = current.leaseId ?? current.slotId {
            _ = try? workspace.releaseSlot(lease, force: true)
        }

        // Stage 2: Optional independent blind review dispatch (Neon High, fallback to Carbon if Neon cooling down).
        // Runs asynchronously so the primary slot is released immediately and callers collect the verdict via `gdd wait` / `continue`.
        var reviewSummaryJSON: String? = current.reviewJSON
        if current.reviewGate && current.stage == "build" && verifyOut.passed {
            let reviewModel = ledger.isTierCoolingDown("neon") ? "carbon" : "neon"
            let patchText: String = {
                guard let p = harvest.patchPath, let d = try? Data(contentsOf: URL(fileURLWithPath: p)) else { return "" }
                return Security.scrubSecrets(String(decoding: d.prefix(40_000), as: UTF8.self))
            }()
            let reviewPrompt = """
            【独立无偏见盲审】请仅依据以下真实代码差异与宿主机测试日志，排查阻断级缺陷（崩溃、并发竞态、安全越界、核心需求遗漏）。
            请严格在结尾输出 JSON 块：`{"verdict":"pass|blocker","blocking_issues":[...]}`（仅命名或风格建议勿列入 blocking_issues）。

            ### 宿主机验证结果
            \(verifyOut.summary)

            ### 代码变更补丁
            ```diff
            \(patchText.isEmpty ? Security.scrubSecrets(String(primaryMd.prefix(24_000))) : patchText)
            ```
            """
            do {
                let sub = try await uiLock.withLock {
                    try await driver.submit(SubmitRequest(prompt: reviewPrompt, mode: .ask, model: reviewModel, level: "high", keepHistory: false))
                }
                let revRec = RunRecord(
                    conversationId: sub.conversation.id,
                    sessionId: current.sessionId,
                    title: "Independent Blind Review (\(current.runId))",
                    mode: .ask, strategy: .ephemeralAsk, model: sub.appliedModel, level: sub.appliedLevel,
                    status: .running, stage: "blind_review", keepHistory: false, isTemporary: true
                )
                try? ledger.upsertRun(revRec)
                // Use structured JSON serialization for review metadata.
                reviewSummaryJSON = JSONValue.object([
                    "review_run_id": .string(revRec.runId),
                    "review_model": .string(reviewModel),
                    "status": .string("dispatched"),
                    "next_action": .string("Call continue(wait, job_id: \"\(revRec.runId)\") or gdd wait --job-id \(revRec.runId) to collect blind review verdict."),
                ]).prettyPrintedJSONString()
            } catch {
                reviewSummaryJSON = JSONValue.object([
                    "review_model": .string(reviewModel),
                    "status": .string("dispatch_failed"),
                    "error": .string(Security.scrubSecrets(error.localizedDescription)),
                ]).prettyPrintedJSONString()
            }
        }

        // If verification was explicitly requested and still failed (rework exhausted or non-reworkable),
        // never mark `.done` or overwrite external `outputFile`.
        if effVerify != .none && !verifyOut.passed {
            return try ledger.mutateRun(current.runId) {
                $0.status = .failed
                $0.errorReason = "VerifyGate (\(verifyOut.profile)) failed: \(verifyOut.summary)"
                $0.markdown = primaryMd
                $0.harvested = true
                $0.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                $0.elapsedSeconds = wallElapsed
                $0.approvalPrompt = nil; $0.approvalButtons = []
            } ?? current
        }

        var savedTo = current.savedTo
        if let out = current.outputFile, !out.isEmpty, savedTo == nil {
            savedTo = try Security.writeExplicitOutput(to: out, content: primaryMd)
        }

        return try ledger.mutateRun(current.runId) {
            $0.status = .done
            $0.markdown = primaryMd
            $0.savedTo = savedTo
            $0.harvested = true
            $0.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
            $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
            $0.reviewJSON = reviewSummaryJSON
            $0.elapsedSeconds = wallElapsed
            $0.approvalPrompt = nil; $0.approvalButtons = []
        } ?? current
    }

    // MARK: - Follow-up Reply & Explicit Approval (NEVER Auto-Approves!)

    public func followup(
        runId: String?,
        conversationId: String?,
        prompt: String?,
        approveButton: String?,
        files: [ContextFileSpec] = [],
        repoDir: String? = nil,
        diff: String? = nil,
        outputFile: String? = nil,
        waitSeconds: Int = 100,
        noWait: Bool = false
    ) async throws -> RunRecord {
        let existing: RunRecord?
        if let runId, !runId.isEmpty {
            let valid = try Security.validateJobId(runId)
            guard let found = ledger.getRun(valid) else { throw SecurityError.invalidPath("Job '\(valid)' not found.") }
            existing = found
        } else if let conversationId, !conversationId.isEmpty {
            existing = ledger.findRun(byConversationId: conversationId)
        } else {
            throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.")
        }

        let convRef = existing?.conversationRef ?? ConversationRef(id: conversationId!, isTemporary: false)
        let mode = existing?.mode ?? .ask
        let model = existing?.model ?? "carbon"
        let level = (mode == .task) ? nil : existing?.level

        let detachReleasedSlot = existing.map { $0.strategy.usesSlot && ($0.harvested || $0.status.isTerminal) } ?? false
        let rotateNonce = (existing?.strategy.usesSlot ?? false) && !detachReleasedSlot && approveButton == nil
        let rotatedNonce: String? = rotateNonce ? UUID().uuidString.lowercased() : nil

        var finalPrompt: String
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPrompt = try await WorkspaceEngine.packSmallContext(basePrompt: prompt, files: files, repoDir: repoDir, diff: diff).prompt
        } else {
            finalPrompt = ""
        }
        // When rotating a live slot's `run_nonce`, sync BOTH `BRIEF.md` and the follow-up prompt so the
        // File Bus beacon contract stays unbroken across multi-turn slot replies.
        if let newNonce = rotatedNonce, let ex = existing {
            if let slotPath = ex.folder {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce)
            }
            if !finalPrompt.isEmpty {
                finalPrompt += "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` 并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）"
            }
        }

        let req = SubmitRequest(
            prompt: finalPrompt, mode: mode, model: model, level: level,
            keepHistory: existing?.keepHistory ?? !convRef.isTemporary,
            folder: nil, conversation: convRef, approvalButton: approveButton
        )
        let sub = try await uiLock.withLock { try await driver.submit(req) }

        let target: RunRecord
        if let ex = existing {
            // Detach already-harvested/released slot runs so follow-up never reads a reused slot;
            // for active slot non-approval follow-ups, persist the rotated `runNonce` and reset `harvested`.
            if ex.strategy.usesSlot, !detachReleasedSlot, let sid = ex.slotId {
                workspace.renewSlotLease(slotId: sid)
            }
            target = try ledger.mutateRun(ex.runId) {
                $0.status = .running
                $0.model = sub.appliedModel
                $0.level = (mode == .task) ? nil : sub.appliedLevel
                $0.approvalPrompt = nil; $0.approvalButtons = []
                $0.errorReason = nil
                // Preserve original `createdAt` when resuming via approval so elapsed time stays accurate.
                if approveButton == nil {
                    $0.elapsedSeconds = 0
                    $0.createdAt = Date().timeIntervalSince1970
                }
                if detachReleasedSlot {
                    $0.strategy = .ephemeralAsk
                    $0.slotId = nil; $0.leaseId = nil; $0.folder = nil; $0.workDir = nil
                } else if let newNonce = rotatedNonce {
                    $0.runNonce = newNonce
                    $0.harvested = false
                }
                if let outputFile { $0.outputFile = outputFile; $0.savedTo = nil }
            } ?? ex
        } else {
            let fresh = RunRecord(
                conversationId: sub.conversation.id, mode: sub.appliedMode, strategy: .ephemeralAsk,
                model: sub.appliedModel, level: sub.appliedLevel, status: .running,
                keepHistory: !sub.conversation.isTemporary, isTemporary: sub.conversation.isTemporary,
                outputFile: outputFile
            )
            try ledger.upsertRun(fresh)
            target = fresh
        }

        if noWait { return target }
        let res = try await awaitRuns(runIds: [target.runId], waitMode: "all", waitSeconds: waitSeconds)
        return res.runs.first ?? target
    }

    public func cancelRun(_ runId: String) throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if let lease = existing.leaseId ?? existing.slotId {
            _ = try? workspace.releaseSlot(lease, force: true)
        }
        return try ledger.mutateRun(valid) {
            $0.status = .cancelled; $0.errorReason = "Cancelled by user."
            $0.approvalPrompt = nil; $0.approvalButtons = []
        } ?? existing
    }
}
