import Foundation

public struct BatchWaitResult: Sendable, Equatable {
    public var runs: [RunRecord]
    public var completedIds: [String]
    public var stillRunningIds: [String]
    public var approvalRuns: [RunRecord]
}

public struct BackgroundKeeperTickReport: Sendable, Equatable {
    public var shortCircuited: Bool
    public var unstuckFinalizingIds, harvestedIds, approvalIds, failedIds, reapedOrphanIds, dequeuedIds: [String]
    public init(shortCircuited: Bool = false, unstuckFinalizingIds: [String] = [], harvestedIds: [String] = [], approvalIds: [String] = [], failedIds: [String] = [], reapedOrphanIds: [String] = [], dequeuedIds: [String] = []) {
        self.shortCircuited = shortCircuited; self.unstuckFinalizingIds = unstuckFinalizingIds; self.harvestedIds = harvestedIds
        self.approvalIds = approvalIds; self.failedIds = failedIds; self.reapedOrphanIds = reapedOrphanIds; self.dequeuedIds = dequeuedIds
    }
}

/// Unified execution pipeline for Ask, Task, and isolated 6-slot runs:
/// - Batch focus guard (`driver.withBatchFocusScope`) + serial `UILock` ignition -> parallel execution across 1..6 authorized slots
/// - SQLite WAL persistent FIFO auto-queueing when slots are full (zero `"All slots are busy"` drops)
/// - Kernel `DispatchSource` File Bus watcher for slot tasks (zero AX polling) + `AXObserver` for Ask
/// - Tiered 2x auto-resume + APFS `partial-<tag>` CoW snapshots + 1h stale Ask reaper + manual `resume` recovery
/// - Stage-leased build & review pipeline (`Carbon` build -> APFS snapshot & slot release -> Host VerifyGate -> Independent `Neon High` blind review)
public struct ExecutionPipeline: Sendable {
    public let driver: any GeminiDriving
    public let uiLock: UILock
    public let ledger: LedgerStore
    public let workspace: WorkspaceEngine
    public let apiClient: ApiMediaClient
    public let pollIntervalNanoseconds: UInt64
    public let relayRetryDelayNanoseconds: UInt64
    public let deadlineOverrideSeconds: TimeInterval?
    public let progressHeartbeatSeconds: TimeInterval?
    public let staleFinalizingSeconds: TimeInterval
    public let maxIgnoredDomDoneChecks: Int
    public let pendingConversationTimeoutSeconds: TimeInterval

    public init(
        driver: any GeminiDriving,
        uiLock: UILock = UILock.persistent(),
        ledger: LedgerStore,
        workspace: WorkspaceEngine? = nil,
        apiClient: ApiMediaClient = ApiMediaClient(),
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        relayRetryDelayNanoseconds: UInt64 = 350_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil,
        staleFinalizingSeconds: TimeInterval = 900,
        maxIgnoredDomDoneChecks: Int = 3,
        pendingConversationTimeoutSeconds: TimeInterval = 20.0
    ) {
        self.driver = driver
        self.uiLock = uiLock
        self.ledger = ledger
        self.workspace = workspace ?? WorkspaceEngine(ledger: ledger)
        self.apiClient = apiClient
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.relayRetryDelayNanoseconds = relayRetryDelayNanoseconds
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
        self.progressHeartbeatSeconds = progressHeartbeatSeconds
        self.staleFinalizingSeconds = max(1, staleFinalizingSeconds)
        self.maxIgnoredDomDoneChecks = max(1, maxIgnoredDomDoneChecks)
        self.pendingConversationTimeoutSeconds = max(0.05, pendingConversationTimeoutSeconds)
    }

    public func currentAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        let doc = await driver.doctor(includeModels: false, includeFolders: true)
        return doc.authorizedFolders
    }

    private func resolvePreferredSlotId(
        sessionId: String?,
        authorizedFolders: [AuthorizedFolderEntry]
    ) async -> String? {
        let now = Date().timeIntervalSince1970
        let eligibleSlots = workspace.slotStatus(authorizedFolders: authorizedFolders)
        let idleEligibleIds = Set(
            eligibleSlots
                .filter { $0.status == "idle" || $0.isExpired(at: now) }
                .map(\.slotId)
        )
        guard !idleEligibleIds.isEmpty else { return nil }

        // Priority 1: Live hot slot attached in Gemini.app (0-NSMenu fast-skip path; strict whitelist).
        if let hint = await driver.currentAttachedFolderHint(),
           let hotSlotId = workspace.slotId(matchingFolderHint: hint, authorizedFolders: authorizedFolders),
           idleEligibleIds.contains(hotSlotId) {
            return hotSlotId
        }

        // Priority 2: Session sticky lastSlotId if currently idle and strictly passing the same
        // standard slot-1..6 + authorizedFolders whitelist guard as Priority 1.
        if let sessionId, !sessionId.isEmpty,
           let stickySlotId = ledger.getStickySession(sessionId)?.lastSlotId,
           idleEligibleIds.contains(stickySlotId) {
            let stickyPath = workspace.slotsRoot.appendingPathComponent(stickySlotId, isDirectory: true).path
            if workspace.slotId(matchingFolderHint: stickyPath, authorizedFolders: authorizedFolders) == stickySlotId {
                return stickySlotId
            }
        }

        // Priority 3: Fallback to sequential slot selection.
        return nil
    }

    private final class PollApprovalReleaseFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var didRelease = false

        func markReleasedIfFirst() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if didRelease { return false }
            didRelease = true
            return true
        }
    }

    @TaskLocal private static var currentPollApprovalReleaseFlag: PollApprovalReleaseFlag? = nil
    @TaskLocal private static var isBackgroundKeeperHarvest: Bool = false

    private func hasPendingApprovalRuns() -> Bool {
        ledger.summary().needsApprovalRuns > 0
    }

    private func releaseApprovalHoldIfCleared(wasNeedsApproval: Bool) async {
        guard wasNeedsApproval, !hasPendingApprovalRuns() else { return }
        if let flag = Self.currentPollApprovalReleaseFlag, !flag.markReleasedIfFirst() {
            return
        }
        await driver.releaseRecallHold(reason: "needs_approval")
    }

    private func parkStageUnlessApprovalPending() async {
        guard !hasPendingApprovalRuns() else { return }
        await driver.parkWindowOnStageIfEnabled()
    }

    public static func isQuotaOrRateLimitError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("rate limit")
            || lower.contains("rate_limit")
            || lower.contains("quota")
            || lower.contains("429")
            || message.contains("限流")
            || message.contains("额度")
    }

    // MARK: - Stale Unmonitored Ask Run Reaper

    /// Reaps orphaned non-slot Ask runs stuck in `.running` for >= `staleAskSeconds` (default 1 hour).
    /// Never touches slot runs, `.queued` tasks, or `.needsApproval` runs.
    @discardableResult
    public func reapStaleRuns(
        staleAskSeconds: TimeInterval = 3600,
        now: Double = Date().timeIntervalSince1970
    ) -> [RunRecord] {
        let cutoff = now - max(1, staleAskSeconds)
        let candidates = ledger.listStaleRunningAskRuns(olderThanCutoff: cutoff, limit: 100)
        var reaped: [RunRecord] = []
        for candidate in candidates {
            guard candidate.status == .running,
                  !candidate.strategy.usesSlot,
                  candidate.mode == .ask else {
                continue
            }
            let lastTouch = max(candidate.updatedAt, candidate.lastProgressAt ?? candidate.createdAt)
            guard lastTouch <= cutoff else { continue }
            if let updated = try? ledger.mutateRun(candidate.runId, { rec in
                guard rec.status == .running, !rec.strategy.usesSlot else { return }
                rec.status = .cancelled
                rec.errorReason = "Reaped stale unmonitored Ask run."
            }), updated.status == .cancelled {
                reaped.append(updated)
            }
        }
        return reaped
    }

    public static func hasRecentSlotDiskActivity(slotPath: String, withinSeconds: TimeInterval = 600, now: Double = Date().timeIntervalSince1970) -> Bool {
        let cutoff = now - max(1, withinSeconds), root = URL(fileURLWithPath: slotPath, isDirectory: true)
        let skip: Set<String> = [".git", ".build", ".swiftpm", "node_modules"]
        func statNonSymlink(_ path: String) -> (fmt: mode_t, mtime: Double)? {
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return nil }
            return (st.st_mode & S_IFMT, Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
        }
        for gitMeta in ["workspace/.git/index", "workspace/.git/logs/HEAD"] {
            if let info = statNonSymlink(root.appendingPathComponent(gitMeta).path), info.fmt == S_IFREG, info.mtime >= cutoff {
                return true
            }
        }
        func scan(_ dir: URL, _ depth: Int) -> Bool {
            guard depth <= 10, let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return false }
            for item in items where !skip.contains(item.lastPathComponent) {
                guard let info = statNonSymlink(item.path) else { continue }
                if (info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff { return true }
                if info.fmt == S_IFDIR && scan(item, depth + 1) { return true }
            }
            return false
        }
        return scan(root.appendingPathComponent("outputs", isDirectory: true), 1) || scan(root.appendingPathComponent("workspace", isDirectory: true), 1)
    }

    private func refreshGraceProtectedLeases(now: Double = Date().timeIntervalSince1970) {
        for slot in ledger.loadAllSlots() where slot.status == "leased" {
            guard let rid = slot.runId, let exp = slot.expiresAt, exp <= now,
                  let run = ledger.getRun(rid), run.status == .running,
                  run.slotId == slot.slotId, (run.leaseId == nil || run.leaseId == slot.leaseId) else {
                continue
            }
            let slotPath = run.folder ?? slot.path
            if now <= exp + 600 || Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now) {
                workspace.renewSlotLease(slotId: slot.slotId, now: now)
            }
        }
    }

    public func tickBackgroundKeeper(
        now: Double = Date().timeIntervalSince1970,
        staleFinalizingSeconds: TimeInterval? = nil
    ) async -> BackgroundKeeperTickReport {
        if Task.isCancelled { return BackgroundKeeperTickReport(shortCircuited: true) }
        let counts = ledger.activeRunningAndQueuedCounts()
        if counts.running == 0 && counts.queued == 0 { return BackgroundKeeperTickReport(shortCircuited: true) }
        let staleThreshold = max(1, staleFinalizingSeconds ?? self.staleFinalizingSeconds)
        var report = BackgroundKeeperTickReport()
        let activeSlots = ledger.listActiveSlotRuns(limit: 24)
        for run in activeSlots {
            guard !Task.isCancelled else { break }
            guard run.status == .running else { continue }
            if run.stage == "finalizing" {
                if (now - run.updatedAt) > staleThreshold {
                    let targetStage = run.reviewGate ? "build" : "primary"
                    if let h = try? ledger.mutateRun(run.runId, {
                        if $0.status == .running && $0.stage == "finalizing" {
                            $0.stage = $0.reviewGate ? "build" : "primary"
                        }
                    }), h.stage == targetStage {
                        report.unstuckFinalizingIds.append(h.runId)
                    }
                }
                continue
            }
            if let slotPath = run.folder, let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: run.runNonce),
               let st = beacon.status?.lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st) {
                if let u = try? await Self.$isBackgroundKeeperHarvest.withValue(true, operation: { try await pollSingleRunOnce(run, verifyProfile: .none, checkAXNow: false, autoDrain: false) }) {
                    if u.status == .done && u.backgroundCompleted { report.harvestedIds.append(run.runId) }
                    else if u.status == .needsApproval { report.approvalIds.append(run.runId) }
                    else if u.status == .failed { report.failedIds.append(run.runId) }
                }
                continue
            }
            guard let sid = run.slotId,
                  let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }) else { continue }
            if slot.runId != run.runId || (run.leaseId != nil && slot.leaseId != run.leaseId) {
                if let c = try? ledger.mutateRun(run.runId, {
                    guard $0.status == .running, $0.stage != "finalizing", $0.slotId == sid, $0.leaseId == run.leaseId else { return }
                    $0.status = .cancelled
                    $0.errorReason = "Reaped orphaned slot run (slot reassigned)."
                }), c.status == .cancelled {
                    report.reapedOrphanIds.append(run.runId)
                }
                continue
            }
            guard let expiresAt = slot.expiresAt else { continue }
            let slotPath = run.folder ?? slot.path
            if now <= expiresAt + 600 || Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now) {
                if expiresAt - now < 300 {
                    workspace.renewSlotLease(slotId: sid, now: now)
                }
                continue
            }
            guard let prevStage = claimSlotTransition(
                runId: run.runId,
                expectedSlotId: sid,
                expectedLeaseId: run.leaseId,
                now: now
            ) else { continue }
            guard let latestSlot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
                  latestSlot.runId == run.runId,
                  (run.leaseId == nil || latestSlot.leaseId == run.leaseId) else {
                if let c = try? ledger.mutateRun(run.runId, {
                    guard $0.status == .running, $0.slotId == sid, $0.leaseId == run.leaseId else { return }
                    $0.stage = prevStage
                    $0.status = .cancelled
                    $0.errorReason = "Reaped orphaned slot run (slot reassigned)."
                }), c.status == .cancelled {
                    report.reapedOrphanIds.append(run.runId)
                }
                continue
            }
            let wsExists = FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("workspace", isDirectory: true).path
            )
            let shouldSnap = (run.strategy == .slotGit && wsExists) || Self.slotOutputsContainAnyFile(slotPath: slotPath)
            let snap = shouldSnap
                ? ((try? await workspace.snapshotPartial(slotPath: slotPath, runId: run.runId, tag: "orphan")) ?? run.partialSnapshotPath)
                : run.partialSnapshotPath
            if let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
               rechecked.runId == run.runId,
               (run.leaseId == nil || rechecked.leaseId == run.leaseId),
               let releaseKey = rechecked.leaseId ?? run.leaseId {
                _ = try? workspace.releaseSlot(releaseKey, force: true)
            }
            if let c = try? ledger.mutateRun(run.runId, {
                guard $0.status == .running, $0.slotId == sid, $0.leaseId == run.leaseId else { return }
                $0.stage = prevStage
                $0.status = .cancelled
                $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                $0.errorReason = "Reaped orphaned slot run (lease expired & inactive)."
            }), c.status == .cancelled {
                report.reapedOrphanIds.append(run.runId)
            }
        }
        if !Task.isCancelled {
            report.reapedOrphanIds.append(contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
            if ledger.queuedRunCount() > 0 && !hasPendingApprovalRuns() {
                report.dequeuedIds = (await drainQueueIfPossible()).map(\.runId)
            }
        }
        return report
    }

    // MARK: - Launch Tracks (Batch Focus Scope, Auto-Queue Overflow, Parallel Execution)

    public func launchPlan(
        tracks: [CompiledTrack],
        files: [ContextFileSpec] = [],
        repoDir: String? = nil,
        diff: String? = nil,
        verifyProfile: VerifyProfile = .none,
        reviewGate: Bool = false,
        outputFile: String? = nil,
        sessionId: String? = nil,
        detach: Bool = false,
        authorizedFolders: [AuthorizedFolderEntry]? = nil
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

        // Pre-validate input paths & diff specs upfront so invalid/sensitive paths fail immediately even when queued.
        for f in files {
            _ = try Security.validateInputFile(f.path)
        }
        if let repoDir, !repoDir.isEmpty {
            _ = try Security.validateMountFolderPath(repoDir)
        }
        if let diff, !diff.isEmpty {
            _ = try Security.validateDiffSpec(diff)
        }
        for track in tracks {
            if let sr = track.sourceRepo, !sr.isEmpty {
                let validSR = try Security.validateMountFolderPath(sr)
                if track.strategy == .slotGit && !FileManager.default.fileExists(atPath: (validSR as NSString).appendingPathComponent(".git")) {
                    throw SecurityError.invalidPath("Not a git repo: \(validSR)")
                }
            }
            if let ef = track.folder, !ef.isEmpty {
                _ = try Security.validateMountFolderPath(ef)
            }
        }

        let authFolders: [AuthorizedFolderEntry]
        if let provided = authorizedFolders {
            authFolders = provided
        } else {
            authFolders = await currentAuthorizedFolders()
        }

        await parkStageUnlessApprovalPending()
        return try await driver.withBatchFocusScope {
            refreshGraceProtectedLeases()
            // Drain older FIFO queued runs first if idle authorized slots exist.
            _ = await drainQueueCore(authorizedFolders: authFolders)

            var launched: [RunRecord] = []
            var warnings: [String] = []
            var queuedCountInBatch = 0
            let batchId: String? = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
            let batchOut: String? = tracks.count > 1 ? outputFile : nil
            let baseNow = Date().timeIntervalSince1970

            func rollbackBatch() {
                for prev in launched {
                    if prev.status == .running, let lease = prev.leaseId ?? prev.slotId {
                        _ = try? workspace.releaseSlot(lease, force: true)
                    }
                    _ = try? ledger.mutateRun(prev.runId) {
                        $0.status = .cancelled
                        $0.errorReason = "Rolled back after sibling track launch failed."
                    }
                }
            }

            do {
                for (idx, track) in tracks.enumerated() {
                    let singleOut = (tracks.count == 1) ? outputFile : nil
                    let effectiveDiff = diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)
                    let verifyRequestedJSON: String? = verifyProfile != .none
                        ? JSONValue.object(["requested": .string(verifyProfile.rawValue)]).prettyPrintedJSONString()
                        : nil
                    let orderedCreatedAt = baseNow + Double(idx) * 0.0001

                    if track.strategy.usesSlot {
                        let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                        let nonce = UUID().uuidString.lowercased()
                        let slotMode: String = (track.strategy == .slotGit) ? "git" : (track.strategy == .slotReadOnly ? "readonly" : "pack")

                        var acquired: AcquiredWorkspace? = nil
                        if workspace.idleSlotCount(authorizedFolders: authFolders) > 0 {
                            let preferredSlot = await resolvePreferredSlotId(
                                sessionId: sessionId,
                                authorizedFolders: authFolders
                            )
                            do {
                                let acq = try await workspace.acquireSlot(
                                    mode: slotMode,
                                    runId: runId,
                                    runNonce: nonce,
                                    brief: track.prompt,
                                    sourceRepo: track.sourceRepo ?? repoDir,
                                    inputFiles: files,
                                    diff: effectiveDiff,
                                    preferredSlot: preferredSlot,
                                    authorizedFolders: authFolders
                                )
                                warnings.append(contentsOf: acq.warnings)
                                acquired = acq
                            } catch where WorkspaceEngine.isAllSlotsBusyError(error) {
                                acquired = nil
                            }
                        }

                        if let acq = acquired {
                            let ignitionPrompt = Self.buildSlotIgnitionPrompt(nonce: nonce)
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
                                    baseCommit: acq.baseCommit,
                                    folder: acq.slotPath,
                                    sourceRepo: acq.sourceRepo,
                                    workDir: acq.workDir,
                                    outputFile: singleOut,
                                    runNonce: nonce,
                                    note: note.isEmpty ? nil : note,
                                    requestedVerifyProfile: verifyProfile != .none ? verifyProfile.rawValue : nil,
                                    verifyJSON: verifyRequestedJSON,
                                    createdAt: orderedCreatedAt,
                                    updatedAt: orderedCreatedAt,
                                    lastProgressAt: orderedCreatedAt
                                )
                                try ledger.upsertRun(rec)
                                launched.append(rec)
                            } catch {
                                _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                                throw error
                            }
                        } else {
                            // Persist overflow task into SQLite WAL FIFO queue instead of failing with "All slots are busy"!
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(track.prompt),
                                files: files,
                                repoDir: repoDir,
                                sourceRepo: track.sourceRepo ?? repoDir,
                                diff: effectiveDiff,
                                slotMode: slotMode,
                                verifyProfile: verifyProfile.rawValue,
                                reviewGate: reviewGate,
                                roleLabel: track.roleLabel,
                                attachDiff: track.attachDiff,
                                model: track.model,
                                mode: .task,
                                strategy: track.strategy,
                                outputFile: singleOut,
                                note: track.note.map(Security.scrubSecrets),
                                restoreSnapshotPath: nil
                            )
                            let specJSON = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
                            let note = [track.note, "queued_waiting_for_slot"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
                            let queuedRec = RunRecord(
                                runId: runId,
                                conversationId: "",
                                sessionId: sessionId,
                                batchId: batchId,
                                batchOutputFile: batchOut,
                                title: track.roleLabel ?? "Queued Slot (\(slotMode))",
                                roleLabel: track.roleLabel,
                                mode: .task,
                                strategy: track.strategy,
                                model: track.model,
                                level: nil,
                                status: .queued,
                                stage: reviewGate ? "build" : "primary",
                                reworkCount: 0,
                                maxRework: 1,
                                reviewGate: reviewGate,
                                detach: detach,
                                keepHistory: true,
                                isTemporary: false,
                                sourceRepo: track.sourceRepo ?? repoDir,
                                outputFile: singleOut,
                                runNonce: nonce,
                                note: note.isEmpty ? nil : note,
                                requestedVerifyProfile: verifyProfile != .none ? verifyProfile.rawValue : nil,
                                verifyJSON: verifyRequestedJSON,
                                createdAt: orderedCreatedAt,
                                updatedAt: orderedCreatedAt,
                                queuedSpecJSON: specJSON,
                                lastProgressAt: orderedCreatedAt
                            )
                            try ledger.upsertRun(queuedRec)
                            launched.append(queuedRec)
                            queuedCountInBatch += 1
                        }
                    } else {
                        let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                        let nonce = UUID().uuidString.lowercased()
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
                            note: note.isEmpty ? nil : note,
                            createdAt: orderedCreatedAt,
                            updatedAt: orderedCreatedAt,
                            lastProgressAt: orderedCreatedAt
                        )
                        try ledger.upsertRun(rec)
                        launched.append(rec)
                    }
                }
            } catch {
                rollbackBatch()
                throw error
            }

            if queuedCountInBatch > 0 {
                warnings.append("Queued \(queuedCountInBatch) task(s) in SQLite WAL FIFO queue; they will start automatically as authorized slots become idle.")
            }

            if let sessionId, let last = launched.last {
                let prev = ledger.getStickySession(sessionId)
                try? ledger.upsertStickySession(SessionStickyRecord(
                    conversationId: sessionId,
                    stickyActive: true,
                    lastRunId: last.runId,
                    lastSlotId: last.slotId ?? prev?.lastSlotId,
                    lastDigest: prev?.lastDigest,
                    lastGlobalDigest: prev?.lastGlobalDigest,
                    lastStopDigest: prev?.lastStopDigest,
                    phase: prev?.phase ?? "build",
                    midTurnKey: prev?.midTurnKey,
                    updatedAt: Date().timeIntervalSince1970
                ))
            }
            return (launched, warnings)
        }
    }

    // MARK: - FIFO Queue Drain (`queued` -> `running`)

    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard ledger.queuedRunCount() > 0 else { return [] }

        // Zero-I/O fast-path FIRST: if every physical slot is busy AND no leased slot wrote a terminal
        // STATUS.json beacon, exit immediately without touching bookmarks or AX foreground probes.
        let now = Date().timeIntervalSince1970
        refreshGraceProtectedLeases(now: now)
        let allSlots = workspace.slotStatus()
        let hasAnyPhysicalIdle = allSlots.contains { $0.status == "idle" || $0.isExpired(at: now) }
        var readyToHarvest: [RunRecord] = []
        if !hasAnyPhysicalIdle {
            for slot in allSlots where slot.status == "leased" {
                guard let rid = slot.runId,
                      let runningRec = ledger.getRun(rid),
                      runningRec.status == .running,
                      let folder = runningRec.folder,
                      let beacon = workspace.readValidBeacon(slotPath: folder, expectedNonce: runningRec.runNonce),
                      let st = beacon.status?.lowercased(),
                      st == "done" || st == "failed" else {
                    continue
                }
                readyToHarvest.append(runningRec)
            }
            guard !readyToHarvest.isEmpty else { return [] }
        }

        // Harvest terminal beacons first with `autoDrain: false` so all dequeued tasks ignite
        // together inside a single outer `withBatchFocusScope`.
        for rec in readyToHarvest {
            _ = try? await pollSingleRunOnce(rec, verifyProfile: .none, checkAXNow: false, autoDrain: false)
        }

        // Human foreground yield (checked only once we actually have an idle slot ready to ignite).
        if await driver.isUserActivelyUsingGeminiForeground() {
            return []
        }

        guard ledger.queuedRunCount() > 0 else { return [] }
        let authFolders = await currentAuthorizedFolders()
        guard workspace.idleSlotCount(authorizedFolders: authFolders) > 0 else { return [] }
        await parkStageUnlessApprovalPending()
        return (try? await driver.withBatchFocusScope {
            await drainQueueCore(authorizedFolders: authFolders)
        }) ?? []
    }

    private func drainQueueCore(authorizedFolders: [AuthorizedFolderEntry]) async -> [RunRecord] {
        var started: [RunRecord] = []
        let candidates = ledger.listQueuedRuns(limit: 16)
        guard !candidates.isEmpty else { return [] }

        // Crash-recovery: unstick stale `"claiming"` rows (>180s old with no live slot lease).
        let now = Date().timeIntervalSince1970
        let activeLeaseRunIds = Set(workspace.slotStatus().compactMap { $0.status != "idle" ? $0.runId : nil })
        for candidate in candidates where candidate.slotId == "claiming"
            && (now - candidate.updatedAt) > 180
            && !activeLeaseRunIds.contains(candidate.runId) {
            _ = try? ledger.mutateRun(candidate.runId) { rec in
                if rec.status == .queued && rec.slotId == "claiming" {
                    rec.slotId = nil
                }
            }
        }

        for candidate in candidates {
            if Task.isCancelled { break }
            guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else { break }

            // Atomically claim this `.queued` run inside SQLite WAL so concurrent callers never double-launch it.
            var claimedSpec: QueuedTaskSpec? = nil
            _ = try? ledger.mutateRun(candidate.runId) { rec in
                guard rec.status == .queued,
                      rec.slotId == nil,
                      let raw = rec.queuedSpecJSON,
                      let data = raw.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data) else {
                    return
                }
                rec.slotId = "claiming"
                claimedSpec = decoded
            }
            guard let spec = claimedSpec else { continue }

            let nonce = UUID().uuidString.lowercased()
            let preferredSlot = await resolvePreferredSlotId(
                sessionId: candidate.sessionId,
                authorizedFolders: authorizedFolders
            )
            do {
                let acq: AcquiredWorkspace
                let ignitionPrompt: String
                if let snapPath = spec.restoreSnapshotPath, !snapPath.isEmpty {
                    acq = try await workspace.acquireSlotFromPartialSnapshot(
                        snapshotPath: snapPath,
                        mode: spec.slotMode,
                        runId: candidate.runId,
                        oldNonce: candidate.runNonce,
                        newNonce: nonce,
                        fallbackBrief: spec.prompt,
                        sourceRepo: spec.sourceRepo ?? candidate.sourceRepo,
                        baseCommit: candidate.baseCommit,
                        branch: candidate.branch,
                        preferredSlot: preferredSlot,
                        authorizedFolders: authorizedFolders
                    )
                    ignitionPrompt = Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt)
                } else {
                    acq = try await workspace.acquireSlot(
                        mode: spec.slotMode,
                        runId: candidate.runId,
                        runNonce: nonce,
                        brief: spec.prompt,
                        sourceRepo: spec.sourceRepo ?? spec.repoDir,
                        inputFiles: spec.files,
                        diff: spec.diff,
                        preferredSlot: preferredSlot,
                        authorizedFolders: authorizedFolders
                    )
                    ignitionPrompt = Self.buildSlotIgnitionPrompt(nonce: nonce)
                }

                let req = SubmitRequest(
                    prompt: ignitionPrompt,
                    mode: .task,
                    model: spec.model,
                    level: nil,
                    keepHistory: true,
                    folder: acq.slotPath
                )
                do {
                    let sub = try await uiLock.withLock { try await driver.submit(req) }
                    workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                    let startedAt = Date().timeIntervalSince1970
                    let noteParts = [spec.note, sub.note, "dequeued_to_\(acq.slotId)"].compactMap { $0 }.filter { !$0.isEmpty }
                    if let updated = try? ledger.mutateRun(candidate.runId, { rec in
                        rec.status = .running
                        rec.conversationId = sub.conversation.id
                        rec.model = sub.appliedModel
                        rec.title = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                        rec.slotId = acq.slotId
                        rec.leaseId = acq.leaseId
                        rec.branch = acq.branch
                        rec.baseCommit = acq.baseCommit ?? rec.baseCommit
                        rec.folder = acq.slotPath
                        rec.sourceRepo = acq.sourceRepo ?? rec.sourceRepo
                        rec.workDir = acq.workDir
                        rec.runNonce = nonce
                        rec.queuedSpecJSON = nil
                        rec.errorReason = nil
                        rec.createdAt = startedAt
                        rec.lastProgressAt = startedAt
                        rec.elapsedSeconds = 0
                        rec.note = noteParts.isEmpty ? nil : noteParts.joined(separator: "; ")
                    }) {
                        started.append(updated)
                    }
                } catch {
                    _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                    throw error
                }
            } catch is CancellationError {
                // Restore queued state cleanly on cancellation (never strand in `"claiming"` or mark `.failed`).
                _ = try? ledger.mutateRun(candidate.runId) { rec in
                    if rec.status == .queued && rec.slotId == "claiming" {
                        rec.slotId = nil
                    }
                }
                break
            } catch where WorkspaceEngine.isAllSlotsBusyError(error) {
                // Another process grabbed the slot first; return run cleanly to `.queued`.
                _ = try? ledger.mutateRun(candidate.runId) { rec in
                    if rec.status == .queued && rec.slotId == "claiming" {
                        rec.slotId = nil
                    }
                }
                break
            } catch {
                let safeReason = FailureReasonSanitizer.sanitize(
                    error.localizedDescription,
                    stage: "queue_drain_launch",
                    runId: candidate.runId,
                    slotId: candidate.slotId
                )
                _ = try? ledger.mutateRun(candidate.runId) { rec in
                    rec.status = .failed
                    rec.slotId = nil
                    rec.queuedSpecJSON = nil
                    rec.errorReason = safeReason
                }
            }
        }
        return started
    }

    // MARK: - Event-Driven Single & Batch Wait (`all` | `any`, Queued-Aware)

    public func awaitRuns(
        runIds: [String],
        waitMode: String = "all", // all | any
        waitSeconds: Int = 100,
        verifyProfile: VerifyProfile = .none
    ) async throws -> BatchWaitResult {
        let clampedBudget = deadlineOverrideSeconds ?? TimeInterval(min(1800, max(15, waitSeconds)))
        let waitStartedAt = Date()
        let deadline = waitStartedAt.addingTimeInterval(clampedBudget)
        let stopOnAny = waitMode.lowercased() == "any"
        var lastHeartbeatAt = waitStartedAt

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
            try Task.checkCancellation()
            // Drain FIFO queue whenever any slot may have freed up or expired.
            _ = await drainQueueIfPossible()
            try Task.checkCancellation()

            var anyTerminalOrApproval = false
            var allSettled = true

            for (idx, id) in runIds.enumerated() {
                // Always refresh queued/running records from ledger in case `drainQueueIfPossible()` promoted them.
                if let latest = ledger.getRun(id), (states[id]?.status == .queued || latest.status != states[id]?.status) {
                    states[id] = latest
                }
                guard let current = states[id] else { continue }
                if current.status.isTerminal {
                    anyTerminalOrApproval = true
                    continue
                }
                if current.status == .queued {
                    allSettled = false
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
            if let hbInterval = progressHeartbeatSeconds, hbInterval > 0 {
                let nowDate = Date()
                if nowDate.timeIntervalSince(lastHeartbeatAt) >= hbInterval {
                    lastHeartbeatAt = nowDate
                    let elapsedSec = Int(nowDate.timeIntervalSince(waitStartedAt))
                    let snapRuns = runIds.compactMap { states[$0] }
                    let termCount = snapRuns.filter { $0.status.isTerminal }.count
                    let activeParts = snapRuns
                        .filter { !$0.status.isTerminal }
                        .map { r in
                            let slotSuffix = r.slotId.map { ":\($0)" } ?? ""
                            return "\(r.runId)(\(r.status.rawValue)\(slotSuffix))"
                        }
                        .joined(separator: ", ")
                    StderrLog.write("[gdd wait] \(elapsedSec)s elapsed: \(termCount)/\(runIds.count) terminal; pending: \(activeParts)")
                }
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)

            // Watch all running slots simultaneously via multi-slot DispatchSource (including other active slots when waiting on queued tasks).
            var runningSlotTargets: [(slotPath: String, expectedNonce: String)] = runIds
                .compactMap { states[$0] }
                .compactMap { r in
                    guard r.status == .running, r.strategy.usesSlot, let f = r.folder else { return nil }
                    return (slotPath: f, expectedNonce: r.runNonce)
                }
            if runningSlotTargets.isEmpty && runIds.contains(where: { states[$0]?.status == .queued }) {
                runningSlotTargets = ledger.listRuns(limit: 12, activeOnly: true).compactMap { r in
                    guard r.status == .running, r.strategy.usesSlot, let f = r.folder else { return nil }
                    return (slotPath: f, expectedNonce: r.runNonce)
                }
            }

            if !runningSlotTargets.isEmpty {
                let slotSlice = min(remaining, min(5.0, baseSec * Double(min(12, polls))))
                await workspace.waitForAnyBeaconEvent(slots: runningSlotTargets, maxWait: slotSlice)
            } else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: { $0.status == .running && !$0.conversationId.isEmpty }) {
                let askSlice = min(remaining, min(2.0, baseSec * Double(min(3, polls))))
                await driver.waitForTurnSignal(runningAsk.conversationRef, maxWait: askSlice)
            } else {
                let waitSlice = min(remaining, min(1.0, baseSec * Double(min(3, polls))))
                try? await Task.sleep(nanoseconds: UInt64(waitSlice * 1_000_000_000))
            }
        }

        var ordered: [RunRecord] = []
        for id in runIds {
            guard var rec = ledger.getRun(id) ?? states[id] else { continue }
            if rec.status == .done && (rec.backgroundCompleted || !rec.notifiedStop) {
                if let cleared = try? ledger.mutateRun(rec.runId, {
                    $0.backgroundCompleted = false
                    $0.notifiedStop = true
                }) {
                    rec = cleared
                } else {
                    rec.backgroundCompleted = false
                    rec.notifiedStop = true
                }
            }
            ordered.append(rec)
        }
        return BatchWaitResult(
            runs: ordered,
            completedIds: ordered.filter { $0.status == .done }.map(\.runId),
            stillRunningIds: ordered.filter { $0.status == .running || $0.status == .queued }.map(\.runId),
            approvalRuns: ordered.filter { $0.status == .needsApproval }
        )
    }

    // MARK: - Single Run Poll + File Bus Harvest + Tiered 2x Auto-Resume + Quality Flywheel

    private func pollSingleRunOnce(
        _ current: RunRecord,
        verifyProfile: VerifyProfile,
        checkAXNow: Bool,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        let wasNeedsApproval = (current.status == .needsApproval)
        return try await Self.$currentPollApprovalReleaseFlag.withValue(PollApprovalReleaseFlag()) {
            let updated = try await pollSingleRunOnceCore(
                current,
                verifyProfile: verifyProfile,
                checkAXNow: checkAXNow,
                autoDrain: autoDrain
            )
            if wasNeedsApproval && updated.status != .needsApproval {
                await releaseApprovalHoldIfCleared(wasNeedsApproval: true)
            }
            return updated
        }
    }

    private func pollSingleRunOnceCore(
        _ current: RunRecord,
        verifyProfile: VerifyProfile,
        checkAXNow: Bool,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        let now = Date().timeIntervalSince1970
        let wallElapsed = max(0, now - current.createdAt)

        // 1. Slot File Bus fast-path: check STATUS.json with strict run_nonce match (ZERO AX touch!)
        if current.strategy.usesSlot, let slotPath = current.folder,
           let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: current.runNonce),
           let st = beacon.status?.lowercased() {
            if st == "done" {
                return try await finalizeSlotRun(
                    current,
                    beaconMarkdown: beacon.summary,
                    verifyProfile: verifyProfile,
                    wallElapsed: wallElapsed,
                    autoDrain: autoDrain
                )
            } else if st == "failed" {
                guard let previousStage = claimSlotTransition(runId: current.runId) else {
                    return ledger.getRun(current.runId) ?? current
                }
                let rawBeaconReason: String?
                if let summary = beacon.summary, !FailureReasonSanitizer.isVagueOrIconOnly(summary) {
                    rawBeaconReason = summary
                } else if let issues = beacon.blockingIssues?.filter({ !FailureReasonSanitizer.isVagueOrIconOnly($0) }), !issues.isEmpty {
                    rawBeaconReason = issues.joined(separator: "; ")
                } else {
                    rawBeaconReason = beacon.summary
                }
                let err = FailureReasonSanitizer.sanitize(
                    rawBeaconReason ?? "Slot task reported failed in STATUS.json.",
                    stage: "file_bus_beacon",
                    runId: current.runId,
                    slotId: current.slotId,
                    conversationId: current.conversationId
                )
                return try await failAndReleaseSlot(
                    current,
                    reason: err,
                    snapshotTag: "final",
                    restoreStage: previousStage,
                    note: nil,
                    wallElapsed: wallElapsed,
                    autoDrain: autoDrain
                )
            } else if st == "needs_approval" || st == "blocked" {
                // Hard-stop redline: NEVER auto-approve, NEVER release slot, renew TTL while awaiting human!
                let promptText = Security.scrubSecrets(beacon.summary ?? "Slot task reported '\(st)' in STATUS.json.")
                if let sid = current.slotId { workspace.renewSlotLease(slotId: sid) }
                if current.status != .needsApproval {
                    await driver.recallWindowToMainDisplay(reason: "needs_approval")
                }
                return try ledger.mutateRun(current.runId) {
                    $0.status = .needsApproval
                    $0.elapsedSeconds = wallElapsed
                    $0.lastProgressAt = now
                    $0.approvalPrompt = promptText
                    $0.approvalButtons = beacon.blockingIssues ?? []
                    $0.notifiedStop = false
                } ?? current
            }
        }

        // 2. Handle unconfirmed `"pending-..."` conversations with bounded sidebar diff re-binding,
        //    and skip redundant SQLite writes on non-AX slot ticks.
        var activeCurrent = current
        if activeCurrent.conversationId.hasPrefix("pending-") {
            var knownIds = Set(
                ledger.listRuns(limit: 100, activeOnly: false)
                    .filter { $0.runId != activeCurrent.runId }
                    .map(\.conversationId)
                    .filter { !$0.isEmpty && !$0.hasPrefix("pending-") && !$0.hasPrefix("ephemeral-") }
            )
            for slot in workspace.slotStatus() {
                if slot.runId != activeCurrent.runId,
                   let cid = slot.convId,
                   !cid.isEmpty,
                   !cid.hasPrefix("pending-") {
                    knownIds.insert(cid)
                }
            }
            let pendingConvRef = activeCurrent.conversationRef
            let snapshotKnownIds = knownIds
            if let resolvedConv = try? await uiLock.withLock({
                try await driver.resolvePendingConversation(
                    pendingConvRef,
                    knownExistingConversationIds: snapshotKnownIds
                )
            }),
               !resolvedConv.id.isEmpty,
               !resolvedConv.id.hasPrefix("pending-") {
                if let sid = activeCurrent.slotId {
                    workspace.bindConversation(slotId: sid, convId: resolvedConv.id)
                }
                activeCurrent = (try? ledger.mutateRun(activeCurrent.runId) {
                    $0.conversationId = resolvedConv.id
                    if let resolvedTitle = resolvedConv.title, ($0.title == nil || $0.title?.isEmpty == true) {
                        $0.title = resolvedTitle
                    }
                }) ?? {
                    var c = activeCurrent
                    c.conversationId = resolvedConv.id
                    return c
                }()
            }
            if activeCurrent.conversationId.hasPrefix("pending-") {
                if wallElapsed >= pendingConversationTimeoutSeconds {
                    let timeoutReason = "pending_conversation_bind_timeout: sidebar conversation ID ('\(activeCurrent.conversationId)') could not be resolved within \(Int(pendingConversationTimeoutSeconds.rounded()))s."
                    if activeCurrent.strategy.usesSlot {
                        return try await handleSlotInterruptionFailure(
                            activeCurrent,
                            reason: timeoutReason,
                            forceNewConversation: true,
                            wallElapsed: wallElapsed,
                            autoDrain: autoDrain
                        )
                    }
                    return try ledger.mutateRun(activeCurrent.runId) {
                        $0.status = .failed
                        $0.errorReason = timeoutReason
                        $0.elapsedSeconds = wallElapsed
                    } ?? activeCurrent
                }
                var copy = activeCurrent
                copy.elapsedSeconds = wallElapsed
                return copy
            }
        }

        if activeCurrent.strategy.usesSlot && (!checkAXNow || activeCurrent.conversationId.isEmpty) {
            var copy = activeCurrent
            copy.elapsedSeconds = wallElapsed
            return copy
        }

        let turn: TurnState
        let activeConvRef = activeCurrent.conversationRef
        do {
            turn = try await uiLock.withLock { try await driver.read(activeConvRef) }
        } catch let err as DriverError where err.isRecoverableTransient {
            // Do NOT fail slot immediately on transient/hidden-UI glitch; avoid redundant SQLite writes when unchanged.
            let nextNote = "transient_retry: \(err.localizedDescription)"
            if activeCurrent.note == nextNote && (now - activeCurrent.updatedAt) < 60 {
                var copy = activeCurrent
                copy.elapsedSeconds = wallElapsed
                return copy
            }
            if activeCurrent.strategy.usesSlot, let sid = activeCurrent.slotId, (now - activeCurrent.updatedAt) >= 60 {
                workspace.renewSlotLease(slotId: sid)
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = now
                $0.note = nextNote
            } ?? activeCurrent
        } catch let err as DriverError where activeCurrent.strategy.usesSlot {
            let reason = FailureReasonSanitizer.sanitize(
                err.localizedDescription,
                stage: "driver_read",
                runId: activeCurrent.runId,
                slotId: activeCurrent.slotId,
                conversationId: activeCurrent.conversationId,
                extraContext: "code=\(err.errorCode)"
            )
            if Self.isQuotaOrRateLimitError(reason) {
                return try await failSlotOnQuotaCooldown(activeCurrent, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            let forceNew: Bool
            switch err {
            case .conversationNotFound:
                forceNew = true
            default:
                forceNew = false
            }
            return try await handleSlotInterruptionFailure(
                activeCurrent,
                reason: reason,
                forceNewConversation: forceNew,
                wallElapsed: wallElapsed,
                autoDrain: autoDrain
            )
        } catch {
            let safeErrReason = FailureReasonSanitizer.sanitize(
                error.localizedDescription,
                stage: "driver_read",
                runId: activeCurrent.runId,
                slotId: activeCurrent.slotId,
                conversationId: activeCurrent.conversationId
            )
            if activeCurrent.strategy.usesSlot {
                if Self.isQuotaOrRateLimitError(safeErrReason) {
                    return try await failSlotOnQuotaCooldown(activeCurrent, reason: safeErrReason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
                return try await handleSlotInterruptionFailure(
                    activeCurrent,
                    reason: safeErrReason,
                    forceNewConversation: false,
                    wallElapsed: wallElapsed,
                    autoDrain: autoDrain
                )
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .failed; $0.errorReason = safeErrReason; $0.elapsedSeconds = wallElapsed
            } ?? activeCurrent
        }

        switch turn {
        case .running(let elapsed):
            // Keep active slot leases renewed so long (>30m) runs are never reclaimed mid-flight.
            if activeCurrent.strategy.usesSlot, let sid = activeCurrent.slotId, (now - activeCurrent.updatedAt) >= 60 {
                workspace.renewSlotLease(slotId: sid)
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .running
                    $0.elapsedSeconds = max(elapsed, wallElapsed)
                    $0.lastProgressAt = now
                    $0.ignoredDomDoneCount = 0
                    $0.approvalPrompt = nil; $0.approvalButtons = []
                } ?? activeCurrent
            }
            if activeCurrent.status != .running || activeCurrent.approvalPrompt != nil || activeCurrent.ignoredDomDoneCount > 0 {
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .running
                    $0.elapsedSeconds = max(elapsed, wallElapsed)
                    $0.lastProgressAt = now
                    $0.ignoredDomDoneCount = 0
                    $0.approvalPrompt = nil; $0.approvalButtons = []
                } ?? activeCurrent
            }
            var copy = activeCurrent
            copy.elapsedSeconds = max(elapsed, wallElapsed)
            return copy

        case .needsApproval(let prompt, let buttons):
            // Hard-stop iron law: NEVER auto-approve, NEVER release slot, and renew TTL while awaiting user!
            if activeCurrent.strategy.usesSlot, let sid = activeCurrent.slotId {
                workspace.renewSlotLease(slotId: sid)
            }
            if activeCurrent.status != .needsApproval {
                await driver.recallWindowToMainDisplay(reason: "needs_approval")
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .needsApproval
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = now
                $0.ignoredDomDoneCount = 0
                $0.approvalPrompt = Security.scrubSecrets(prompt)
                $0.approvalButtons = buttons
                $0.notifiedStop = false
            } ?? activeCurrent

        case .failed(let rawReason):
            let reason = FailureReasonSanitizer.sanitize(
                rawReason,
                stage: "ax_turn_failed",
                runId: activeCurrent.runId,
                slotId: activeCurrent.slotId,
                conversationId: activeCurrent.conversationId
            )
            if Self.isQuotaOrRateLimitError(reason) {
                if activeCurrent.strategy.usesSlot {
                    return try await failSlotOnQuotaCooldown(activeCurrent, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
                ledger.setTierCooldown(tier: activeCurrent.model, durationSeconds: 900, reason: reason)
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .failed; $0.errorReason = reason; $0.elapsedSeconds = wallElapsed
                } ?? activeCurrent
            }
            if activeCurrent.strategy.usesSlot {
                return try await handleSlotInterruptionFailure(
                    activeCurrent,
                    reason: reason,
                    forceNewConversation: false,
                    wallElapsed: wallElapsed,
                    autoDrain: autoDrain
                )
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .failed; $0.errorReason = reason; $0.elapsedSeconds = wallElapsed
            } ?? activeCurrent

        case .done(let markdown, let steps):
            let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if activeCurrent.strategy.usesSlot {
                let validBeacon = activeCurrent.folder.flatMap { workspace.readValidBeacon(slotPath: $0, expectedNonce: activeCurrent.runNonce) }
                if validBeacon == nil {
                    let hasDiskNonceMismatch = activeCurrent.folder.map {
                        Self.hasMismatchedBeaconOnDisk(slotPath: $0, expectedNonce: activeCurrent.runNonce)
                    } ?? false

                    // Read-only slot tasks (`slot_readonly`) do not write `STATUS.json` or `outputs/`;
                    // once `driver.read` confirms sidebar selection of `activeCurrent.conversationId`
                    // (and no foreign beacon sits on disk), harvest directly.
                    if activeCurrent.strategy == .slotReadOnly && !hasDiskNonceMismatch {
                        if cleaned.isEmpty && steps.isEmpty {
                            return try await handleSlotInterruptionFailure(
                                activeCurrent,
                                reason: "empty_response_after_completion: readonly slot turn ended without readable output.",
                                forceNewConversation: false,
                                wallElapsed: wallElapsed,
                                autoDrain: autoDrain
                            )
                        }
                        return try await finalizeSlotRun(
                            activeCurrent,
                            beaconMarkdown: markdown,
                            verifyProfile: verifyProfile,
                            wallElapsed: wallElapsed,
                            autoDrain: autoDrain
                        )
                    }

                    let hasOutputsFile = activeCurrent.folder.map { Self.slotOutputsContainAnyFile(slotPath: $0) } ?? false
                    let hasGitChanges: Bool
                    if activeCurrent.strategy == .slotGit, let slotPath = activeCurrent.folder {
                        hasGitChanges = await Self.slotGitHasAnyChanges(slotPath: slotPath, baseCommit: activeCurrent.baseCommit)
                    } else {
                        hasGitChanges = false
                    }
                    let hasDeliverableOnDisk = hasOutputsFile || hasGitChanges

                    // 1) Mismatched `run_nonce` guard:
                    //    - Only matches strict 36-char UUID tokens (never code identifiers like `nonce-wal-1`).
                    //    - When `slot_git` already has real repository changes (`hasGitChanges == true`) and no
                    //      foreign `STATUS.json` on disk, quoting an example UUID in prose does NOT block harvest.
                    //    - Never renews slot lease or refreshes `lastProgressAt`; escalates after bounded checks.
                    let hasTextUuidMismatch = !hasGitChanges && Self.containsMismatchedRunNonce(
                        in: markdown,
                        expectedNonce: activeCurrent.runNonce
                    )
                    if hasDiskNonceMismatch || hasTextUuidMismatch {
                        let nextIgnored = activeCurrent.ignoredDomDoneCount + 1
                        if nextIgnored > maxIgnoredDomDoneChecks {
                            return try await handleSlotInterruptionFailure(
                                activeCurrent,
                                reason: "mismatched_run_nonce_after_\(nextIgnored)_verified_polls: target conversation finished without matching STATUS.json.",
                                forceNewConversation: false,
                                wallElapsed: wallElapsed,
                                autoDrain: autoDrain
                            )
                        }
                        let guardNote = "ignored_cross_conversation_mismatched_run_nonce"
                        return try ledger.mutateRun(activeCurrent.runId) {
                            $0.status = .running
                            $0.elapsedSeconds = wallElapsed
                            $0.note = guardNote
                            $0.ignoredDomDoneCount = nextIgnored
                        } ?? activeCurrent
                    }

                    // 2) Missing `STATUS.json` + zero disk deliverables guard:
                    //    Tolerate at most `maxIgnoredDomDoneChecks` consecutive confirmed AX probes (never renewing
                    //    slot lease or resetting `lastProgressAt`), then transition into controlled interruption recovery.
                    if !hasDeliverableOnDisk {
                        if cleaned.isEmpty && steps.isEmpty {
                            return try await handleSlotInterruptionFailure(
                                activeCurrent,
                                reason: "empty_response_after_completion: slot turn ended without STATUS.json or readable output.",
                                forceNewConversation: false,
                                wallElapsed: wallElapsed,
                                autoDrain: autoDrain
                            )
                        }
                        let nextIgnored = activeCurrent.ignoredDomDoneCount + 1
                        if nextIgnored > maxIgnoredDomDoneChecks {
                            return try await handleSlotInterruptionFailure(
                                activeCurrent,
                                reason: "missing_status_beacon_after_dom_done: target slot conversation finished (\(nextIgnored) verified checks) without STATUS.json or disk deliverables.",
                                forceNewConversation: false,
                                wallElapsed: wallElapsed,
                                autoDrain: autoDrain
                            )
                        }
                        let guardNote = "ignored_dom_done_without_status_beacon"
                        return try ledger.mutateRun(activeCurrent.runId) {
                            $0.status = .running
                            $0.elapsedSeconds = wallElapsed
                            $0.note = guardNote
                            $0.ignoredDomDoneCount = nextIgnored
                        } ?? activeCurrent
                    }
                }
                return try await finalizeSlotRun(
                    activeCurrent,
                    beaconMarkdown: validBeacon?.summary ?? markdown,
                    verifyProfile: verifyProfile,
                    wallElapsed: wallElapsed,
                    autoDrain: autoDrain
                )
            }
            // Never accept an empty Ask response as completed.
            if cleaned.isEmpty && steps.isEmpty {
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .failed
                    $0.errorReason = "empty_response_after_completion: Gemini.app finished with no readable output (retry safe)."
                    $0.elapsedSeconds = wallElapsed
                } ?? activeCurrent
            }
            var savedTo = activeCurrent.savedTo
            if let out = activeCurrent.outputFile, !out.isEmpty, savedTo == nil {
                savedTo = try Security.writeExplicitOutput(to: out, content: cleaned)
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .done
                $0.markdown = cleaned
                $0.steps = steps
                $0.savedTo = savedTo
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = now
                $0.ignoredDomDoneCount = 0
                $0.approvalPrompt = nil; $0.approvalButtons = []
            } ?? activeCurrent
        }
    }

    /// Atomically claims exclusive ownership of a running slot's harvest/interruption transition in SQLite WAL
    /// so concurrent `gdd wait` and `gdd mcp` processes can never double-harvest or release a newly-dequeued slot.
    private func claimSlotTransition(
        runId: String,
        requireUnharvested: Bool = false,
        expectedSlotId: String? = nil,
        expectedLeaseId: String? = nil,
        now: Double = Date().timeIntervalSince1970
    ) -> String? {
        let staleThreshold = max(1, staleFinalizingSeconds)
        var previousStage: String? = nil
        _ = try? ledger.mutateRun(runId) { rec in
            guard rec.status == .running || rec.status == .needsApproval else { return }
            if let expectedSlotId, rec.slotId != expectedSlotId { return }
            if let expectedLeaseId, rec.leaseId != expectedLeaseId { return }
            if rec.stage == "finalizing" {
                guard (now - rec.updatedAt) > staleThreshold else { return }
                previousStage = rec.reviewGate ? "build" : "primary"
            } else {
                previousStage = rec.stage
            }
            if requireUnharvested && rec.harvested {
                previousStage = nil
                return
            }
            rec.status = .running
            rec.approvalPrompt = nil
            rec.approvalButtons = []
            rec.stage = "finalizing"
        }
        return previousStage
    }

    /// Shared slot-failure finalizer: captures APFS partial snapshot, releases the leased slot,
    /// optionally drains the FIFO queue, and persists failure metadata atomically.
    private func failAndReleaseSlot(
        _ current: RunRecord,
        reason: String,
        snapshotTag: String,
        fallbackSnapshot: String? = nil,
        restoreStage: String? = nil,
        note: String?,
        wallElapsed: Double,
        autoDrain: Bool,
        extraMutation: ((inout RunRecord) -> Void)? = nil
    ) async throws -> RunRecord {
        var snap: String? = fallbackSnapshot ?? current.partialSnapshotPath
        if let slotPath = current.folder {
            snap = (try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: snapshotTag)) ?? snap
        }
        if let lease = current.leaseId ?? current.slotId {
            _ = try? workspace.releaseSlot(lease, force: true)
        }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
        if autoDrain {
            _ = await drainQueueIfPossible()
        }
        let safeReason = FailureReasonSanitizer.sanitize(
            reason,
            stage: restoreStage ?? current.stage,
            runId: current.runId,
            slotId: current.slotId,
            conversationId: current.conversationId
        )
        return try ledger.mutateRun(current.runId) { rec in
            if let restoreStage { rec.stage = restoreStage }
            rec.status = .failed
            rec.errorReason = safeReason
            rec.partialSnapshotPath = snap ?? rec.partialSnapshotPath
            rec.elapsedSeconds = wallElapsed
            if let note { rec.note = note }
            extraMutation?(&rec)
        } ?? current
    }

    private func failSlotOnQuotaCooldown(
        _ current: RunRecord,
        reason: String,
        wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        guard let previousStage = claimSlotTransition(runId: current.runId) else {
            return ledger.getRun(current.runId) ?? current
        }
        ledger.setTierCooldown(tier: current.model, durationSeconds: 900, reason: reason)
        return try await failAndReleaseSlot(
            current,
            reason: reason,
            snapshotTag: "quota",
            restoreStage: previousStage,
            note: "quota_or_rate_limit_cooldown (partial snapshot saved)",
            wallElapsed: wallElapsed,
            autoDrain: autoDrain
        )
    }

    /// Tiered auto-resume (up to `maxAutoResume`, default 2) preserving the hot slot directory & APFS partial snapshot:
    /// - Same conversation first when conversation exists; falls back to opening a new Task conversation attached to the SAME `slotPath`!
    /// - Once `autoResumeCount >= maxAutoResume`, saves `partial-final` snapshot, releases slot, drains queue, and surfaces `partial_snapshot_path`.
    private static func isRetryableRelaySubmitError(_ error: Error) -> Bool {
        if error is CancellationError || error is SecurityError || error is PresetError {
            return false
        }
        if let drvErr = error as? DriverError, case .unauthorizedFolder = drvErr {
            return false
        }
        if isQuotaOrRateLimitError(error.localizedDescription) {
            return false
        }
        return true
    }

    private func handleSlotInterruptionFailure(
        _ current: RunRecord,
        reason: String,
        forceNewConversation: Bool,
        wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        let normalizedReason = FailureReasonSanitizer.sanitize(
            reason,
            stage: current.stage,
            runId: current.runId,
            slotId: current.slotId,
            conversationId: current.conversationId
        )
        guard let slotPath = current.folder, let slotId = current.slotId else {
            return try ledger.mutateRun(current.runId) {
                $0.status = .failed; $0.errorReason = normalizedReason; $0.elapsedSeconds = wallElapsed
            } ?? current
        }
        guard let previousStage = claimSlotTransition(runId: current.runId) else {
            return ledger.getRun(current.runId) ?? current
        }

        let maxAllowed = max(0, current.maxAutoResume)
        if current.autoResumeCount < maxAllowed {
            let attempt = current.autoResumeCount + 1
            let snap = try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: "attempt-\(attempt)")
            workspace.renewSlotLease(slotId: slotId)

            // Remove stale STATUS.json (if any) without touching workspace/ or outputs/!
            let staleStatus = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
            if !Security.isSymlink(staleStatus.path) {
                try? FileManager.default.removeItem(at: staleStatus)
            }

            let newNonce = UUID().uuidString.lowercased()
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
            let cleanReason = Security.scrubSecrets(normalizedReason)

            var resumedSub: SubmitResult? = nil
            var didRetryRelay = false
            if !forceNewConversation && !current.conversationId.isEmpty {
                let sameConvPrompt = """
                上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。
                """
                let sameReq = SubmitRequest(
                    prompt: sameConvPrompt,
                    mode: .task,
                    model: current.model,
                    level: nil,
                    keepHistory: true,
                    folder: nil,
                    conversation: current.conversationRef
                )
                resumedSub = try? await uiLock.withLock { try await driver.submit(sameReq) }
            }

            if resumedSub == nil {
                // Relay in a brand-new Task conversation mounted on the SAME preserved slotPath!
                let relayPrompt = """
                请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(newNonce)`）。
                上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查 `outputs/` 与 `workspace/` 中已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。
                """
                let relayReq = SubmitRequest(
                    prompt: relayPrompt,
                    mode: .task,
                    model: current.model,
                    level: nil,
                    keepHistory: true,
                    folder: slotPath,
                    conversation: nil
                )
                var lastRelayError: Error?
                do {
                    let sub = try await uiLock.withLock { try await driver.submit(relayReq) }
                    workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
                    resumedSub = sub
                } catch {
                    lastRelayError = error
                    if Self.isRetryableRelaySubmitError(error) {
                        do {
                            if relayRetryDelayNanoseconds > 0 {
                                try await Task.sleep(nanoseconds: relayRetryDelayNanoseconds)
                            }
                            try Task.checkCancellation()
                        } catch {
                            _ = try? ledger.mutateRun(current.runId) {
                                $0.stage = previousStage
                            }
                            throw error
                        }
                        didRetryRelay = true
                        do {
                            let sub = try await uiLock.withLock { try await driver.submit(relayReq) }
                            workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
                            resumedSub = sub
                            lastRelayError = nil
                        } catch {
                            lastRelayError = error
                        }
                    }
                }

                if resumedSub == nil, let relayError = lastRelayError {
                    let doc = await driver.doctor(includeModels: false, includeFolders: false)
                    let docNotes = doc.notes.isEmpty ? "none" : Security.scrubSecrets(doc.notes.joined(separator: " | "))
                    let prevConv = current.conversationId.isEmpty ? "none" : current.conversationId
                    let safeSubmitErr = Security.scrubSecrets(
                        FailureReasonSanitizer.sanitize(
                            relayError.localizedDescription,
                            stage: "auto_resume_relay_submit",
                            runId: current.runId,
                            slotId: slotId,
                            conversationId: current.conversationId
                        )
                    )
                    let diagSummary = "slot=\(slotId), attempt=\(attempt)/\(maxAllowed), prev_conv=\(prevConv), force_new=\(forceNewConversation), retried=\(didRetryRelay), app_running=\(doc.appRunning), ax_trusted=\(doc.axTrusted), doctor_notes=\(docNotes)"
                    return try await failAndReleaseSlot(
                        current,
                        reason: "auto_resume_submit_failed: \(safeSubmitErr) (cause: \(cleanReason); diag: \(diagSummary))",
                        snapshotTag: "final",
                        fallbackSnapshot: snap,
                        restoreStage: previousStage,
                        note: "auto_resume_relay_failed (\(attempt)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.",
                        wallElapsed: wallElapsed,
                        autoDrain: autoDrain
                    )
                }
            }

            if let sub = resumedSub {
                let now = Date().timeIntervalSince1970
                let resumeNote = didRetryRelay
                    ? "auto_resume \(attempt)/\(maxAllowed) (relay_retried)"
                    : "auto_resume \(attempt)/\(maxAllowed)"
                return try ledger.mutateRun(current.runId) {
                    $0.stage = previousStage
                    $0.status = .running
                    $0.conversationId = sub.conversation.id
                    $0.runNonce = newNonce
                    $0.autoResumeCount = attempt
                    $0.ignoredDomDoneCount = 0
                    $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                    $0.lastProgressAt = now
                    $0.errorReason = nil
                    $0.note = resumeNote
                    $0.elapsedSeconds = wallElapsed
                } ?? current
            }
        }

        // Auto-resume budget exhausted: capture final APFS snapshot BEFORE releasing slot!
        return try await failAndReleaseSlot(
            current,
            reason: normalizedReason,
            snapshotTag: "final",
            restoreStage: previousStage,
            note: "auto_resume_exhausted (\(current.autoResumeCount)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.",
            wallElapsed: wallElapsed,
            autoDrain: autoDrain
        )
    }

    private static func slotOutputsContainAnyFile(slotPath: String) -> Bool {
        let outURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("outputs", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: outURL.path) else { return false }
        return !items.filter { !$0.hasPrefix(".") }.isEmpty
    }

    /// Returns `true` when `workspace/` inside a `slot_git` directory has at least one commit ahead of `baseCommit`
    /// or any uncommitted/untracked working-tree modifications.
    internal static func slotGitHasAnyChanges(slotPath: String, baseCommit: String?) async -> Bool {
        let ws = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("workspace", isDirectory: true)
        guard FileManager.default.fileExists(atPath: ws.appendingPathComponent(".git").path) else {
            return false
        }
        let gitEnv = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "GIT_TERMINAL_PROMPT": "0"]
        let baseArgs = ["--no-optional-locks", "-c", "core.hooksPath=/dev/null"]
        if let base = baseCommit?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
           let headRes = try? await SubprocessRunner.run(
               executable: "/usr/bin/git",
               arguments: baseArgs + ["rev-parse", "HEAD"],
               currentDirectory: ws,
               environment: gitEnv,
               timeoutSeconds: 10
           ),
           headRes.exitCode == 0 {
            let head = headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head != base {
                return true
            }
        }
        if let statusRes = try? await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: baseArgs + ["status", "--porcelain=v1", "-unormal"],
            currentDirectory: ws,
            environment: gitEnv,
            timeoutSeconds: 10
        ), statusRes.exitCode == 0 {
            return !statusRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    /// Returns `true` when `STATUS.json` exists on disk with a non-empty `run_nonce` that does NOT match `expectedNonce`.
    public static func hasMismatchedBeaconOnDisk(slotPath: String, expectedNonce: String) -> Bool {
        let url = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              let beacon = try? JSONDecoder().decode(StatusBeacon.self, from: data),
              let diskNonce = beacon.runNonce?.trimmingCharacters(in: .whitespacesAndNewlines),
              !diskNonce.isEmpty else {
            return false
        }
        return diskNonce.lowercased() != expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Returns `true` when `text` explicitly mentions one or more standard UUID `run_nonce` tokens
    /// (e.g. from another historical slot conversation) and NONE of them matches `expectedNonce`.
    public static func containsMismatchedRunNonce(in text: String, expectedNonce: String) -> Bool {
        let cleanExpected = expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanExpected.isEmpty else { return false }
        let lowerText = text.lowercased()
        if lowerText.contains(cleanExpected) {
            return false
        }
        let uuidPattern = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        let patterns = [
            "run_nonce[`\"'\\s:=]+[`\"']?(\(uuidPattern))",
            "\\\"run_nonce\\\"\\s*:\\s*\\\"(\(uuidPattern))\\\"",
        ]
        var extracted: Set<String> = []
        let nsRange = NSRange(lowerText.startIndex..<lowerText.endIndex, in: lowerText)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: lowerText, range: nsRange) where match.numberOfRanges >= 2 {
                if let tokenRange = Range(match.range(at: 1), in: lowerText) {
                    extracted.insert(String(lowerText[tokenRange]))
                }
            }
        }
        guard !extracted.isEmpty else { return false }
        return !extracted.contains(cleanExpected)
    }

    /// Stage-leased harvest + Host VerifyGate + Deadlock-Free Quality Flywheel (`Carbon` -> `VerifyGate` -> `Neon High` Blind Review -> max-1 rework).
    private func finalizeSlotRun(
        _ current: RunRecord,
        beaconMarkdown: String?,
        verifyProfile: VerifyProfile,
        wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        guard let slotPath = current.folder, let slotId = current.slotId else {
            return try ledger.mutateRun(current.runId) {
                $0.status = .done; $0.markdown = beaconMarkdown; $0.elapsedSeconds = wallElapsed; $0.harvested = true
                if Self.isBackgroundKeeperHarvest { $0.backgroundCompleted = true; $0.notifiedStop = false }
            } ?? current
        }
        guard let previousStage = claimSlotTransition(runId: current.runId, requireUnharvested: true) else {
            return ledger.getRun(current.runId) ?? current
        }

        do {
            let slotMode = (current.strategy == .slotGit) ? "git" : (current.strategy == .slotReadOnly ? "readonly" : "pack")
            let slotBaseCommit = workspace.slotStatus().first(where: { $0.slotId == slotId })?.baseCommit ?? current.baseCommit
            let harvest = try await workspace.harvest(
                slotPath: slotPath, slotId: slotId, mode: slotMode,
                sourceRepo: current.sourceRepo, baseCommit: slotBaseCommit, branch: current.branch,
                runId: current.runId, expectedNonce: current.runNonce
            )
            let primaryMd = harvest.primaryMarkdown ?? beaconMarkdown ?? harvest.beacon?.summary ?? "Completed in \(slotId)."

            // Instant APFS stage snapshot BEFORE VerifyGate & slot release (prevents multi-slot flywheel deadlock!).
            let snapshotDir = try? await workspace.snapshotStage(slotPath: slotPath, runId: current.runId, stage: previousStage)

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
            let heartbeatLedger = self.ledger
            let heartbeatRunId = current.runId
            let verifyHeartbeat: Task<Void, Never>? = (effVerify != .none) ? Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    guard !Task.isCancelled else { break }
                    _ = try? heartbeatLedger.mutateRun(heartbeatRunId) { rec in
                        if rec.status == .running && rec.stage == "finalizing" {
                            rec.lastProgressAt = Date().timeIntervalSince1970
                        }
                    }
                }
            } : nil
            let verifyOut: VerifyOutcome
            do {
                defer { verifyHeartbeat?.cancel() }
                verifyOut = await VerifyGate.run(
                    profile: effVerify,
                    workDir: verifyWorkDir,
                    outputFile: current.outputFile,
                    inlineMarkdown: primaryMd,
                    changedFiles: harvest.changedFiles
                )
            }

            // If VerifyGate failed & rework budget remains -> 1-round surgical rework in the SAME hot slot before spending Neon!
            if !verifyOut.passed && !verifyOut.nonReworkable && current.reworkCount < current.maxRework {
                let nextRound = current.reworkCount + 1
                let newNonce = UUID().uuidString.lowercased()
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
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
                        $0.stage = previousStage
                        $0.status = .running; $0.reworkCount = nextRound; $0.runNonce = newNonce
                        $0.conversationId = sub.conversation.id
                        $0.requestedVerifyProfile = effVerify.rawValue
                        $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                        $0.note = "auto_rework_verify round \(nextRound)/\(current.maxRework)"
                        $0.elapsedSeconds = wallElapsed
                        $0.lastProgressAt = Date().timeIntervalSince1970
                    } ?? current
                } catch {
                    return try await failAndReleaseSlot(
                        current,
                        reason: "verify_rework_submit_failed: \(error.localizedDescription) (verify: \(verifyOut.summary))",
                        snapshotTag: "final",
                        restoreStage: previousStage,
                        note: nil,
                        wallElapsed: wallElapsed,
                        autoDrain: autoDrain
                    ) { rec in
                        rec.markdown = primaryMd
                        rec.harvested = true
                        rec.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                        rec.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                    }
                }
            }

            // If verification failed permanently, capture partial-final snapshot before releasing slot so `resume` remains available.
            if effVerify != .none && !verifyOut.passed {
                return try await failAndReleaseSlot(
                    current,
                    reason: "VerifyGate (\(verifyOut.profile)) failed: \(verifyOut.summary)",
                    snapshotTag: "final",
                    restoreStage: previousStage,
                    note: nil,
                    wallElapsed: wallElapsed,
                    autoDrain: autoDrain
                ) { rec in
                    rec.markdown = primaryMd
                    rec.harvested = true
                    rec.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                    rec.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                    rec.approvalPrompt = nil; rec.approvalButtons = []
                }
            }

            var savedTo = current.savedTo
            if let out = current.outputFile, !out.isEmpty, savedTo == nil {
                savedTo = try Security.writeExplicitOutput(to: out, content: primaryMd)
            }

            // Persist terminal `.done` state BEFORE releasing the slot so a transient SQLite lock or output error
            // can never leave a harvested run with a cleared slot lease (`slot.runId == nil`) and trigger false cancellation.
            var committed = try ledger.mutateRun(current.runId) {
                $0.stage = previousStage
                $0.status = .done
                $0.markdown = primaryMd
                $0.savedTo = savedTo
                $0.harvested = true
                $0.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = Date().timeIntervalSince1970
                $0.approvalPrompt = nil; $0.approvalButtons = []
                if Self.isBackgroundKeeperHarvest { $0.backgroundCompleted = true; $0.notifiedStop = false }
            } ?? current

            // Release slot IMMEDIATELY after snapshot + harvest + ledger commit (Stage-Level Slot Leasing -> 0 deadlock!), then drain FIFO queue!
            if let lease = current.leaseId ?? current.slotId {
                _ = try? workspace.releaseSlot(lease, force: true)
            }
            await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
            if autoDrain {
                _ = await drainQueueIfPossible()
            }

            // Stage 2: Optional independent blind review dispatch (Neon High, fallback to Carbon if Neon cooling down).
            if current.reviewGate && previousStage == "build" && verifyOut.passed {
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
                let reviewSummaryJSON: String?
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
                if let reviewSummaryJSON,
                   let updatedWithReview = try? ledger.mutateRun(current.runId, { $0.reviewJSON = reviewSummaryJSON }) {
                    committed = updatedWithReview
                }
            }

            return committed
        } catch {
            // Release finalizing claim cleanly if harvest/output writing threw unexpectedly.
            _ = try? ledger.mutateRun(current.runId) { rec in
                if rec.stage == "finalizing" {
                    rec.stage = previousStage
                }
            }
            throw error
        }
    }

    // MARK: - Manual One-Click Breakpoint Resume (`continue(action: "resume", job_id: ...)`)

    /// Restores a saved `partialSnapshotPath` into an idle authorized slot (or queues FIFO if all slots are busy) and continues execution.
    public func resumeRun(
        runId: String,
        prompt: String? = nil,
        outputFile: String? = nil,
        waitSeconds: Int = 100,
        noWait: Bool = false
    ) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else {
            throw SecurityError.invalidPath("Job '\(valid)' not found.")
        }
        guard existing.strategy.usesSlot else {
            throw SecurityError.invalidPath("Action 'resume' applies to isolated slot runs; use action='reply' for Ask conversations.")
        }
        guard existing.status == .failed || existing.status == .cancelled else {
            throw SecurityError.invalidPath("Job '\(valid)' currently has status '\(existing.status.rawValue)'; only failed or cancelled slot runs can be resumed.")
        }
        guard let snapPath = existing.partialSnapshotPath,
              FileManager.default.fileExists(atPath: snapPath) else {
            throw SecurityError.invalidPath("Job '\(valid)' has no saved partial_snapshot_path on disk to resume from.")
        }

        let slotMode: String = (existing.strategy == .slotGit) ? "git" : (existing.strategy == .slotReadOnly ? "readonly" : "pack")
        let extraInstruction = prompt.map { Security.scrubSecrets($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let authFolders = await currentAuthorizedFolders()
        let newNonce = UUID().uuidString.lowercased()

        // Try immediate slot restoration if an authorized slot is idle.
        if workspace.idleSlotCount(authorizedFolders: authFolders) > 0 {
            let preferredSlot = await resolvePreferredSlotId(
                sessionId: existing.sessionId,
                authorizedFolders: authFolders
            )
            do {
                let acq = try await workspace.acquireSlotFromPartialSnapshot(
                    snapshotPath: snapPath,
                    mode: slotMode,
                    runId: existing.runId,
                    oldNonce: existing.runNonce,
                    newNonce: newNonce,
                    fallbackBrief: extraInstruction ?? "Continue interrupted task from restored files.",
                    sourceRepo: existing.sourceRepo,
                    baseCommit: existing.baseCommit,
                    branch: existing.branch,
                    preferredSlot: preferredSlot,
                    authorizedFolders: authFolders
                )
                let ignitionPrompt = Self.buildPartialRestoreIgnitionPrompt(nonce: newNonce, extraPrompt: extraInstruction)
                let req = SubmitRequest(
                    prompt: ignitionPrompt,
                    mode: .task,
                    model: existing.model,
                    level: nil,
                    keepHistory: true,
                    folder: acq.slotPath
                )
                do {
                    await parkStageUnlessApprovalPending()
                    let sub = try await driver.withBatchFocusScope {
                        try await uiLock.withLock { try await driver.submit(req) }
                    }
                    workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                    let now = Date().timeIntervalSince1970
                    let resumed = try ledger.mutateRun(existing.runId) { rec in
                        rec.status = .running
                        rec.conversationId = sub.conversation.id
                        rec.slotId = acq.slotId
                        rec.leaseId = acq.leaseId
                        rec.folder = acq.slotPath
                        rec.workDir = acq.workDir
                        rec.branch = acq.branch ?? rec.branch
                        rec.baseCommit = acq.baseCommit ?? rec.baseCommit
                        rec.runNonce = newNonce
                        rec.autoResumeCount = 0
                        rec.harvested = false
                        rec.errorReason = nil
                        rec.queuedSpecJSON = nil
                        rec.createdAt = now
                        rec.lastProgressAt = now
                        rec.elapsedSeconds = 0
                        rec.note = "manual_resume restored into \(acq.slotId)"
                        if let outputFile { rec.outputFile = outputFile; rec.savedTo = nil }
                    } ?? existing

                    if noWait { return resumed }
                    let waited = try await awaitRuns(runIds: [resumed.runId], waitMode: "all", waitSeconds: waitSeconds)
                    return waited.runs.first ?? resumed
                } catch {
                    _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                    throw error
                }
            } catch where WorkspaceEngine.isAllSlotsBusyError(error) {
                // Fall through to automatic FIFO queue below!
            }
        }

        // All eligible slots are currently busy -> enqueue restoration spec in SQLite WAL FIFO queue!
        let spec = QueuedTaskSpec(
            prompt: extraInstruction ?? "",
            files: [],
            repoDir: existing.sourceRepo,
            sourceRepo: existing.sourceRepo,
            diff: nil,
            slotMode: slotMode,
            verifyProfile: existing.requestedVerifyProfile ?? "none",
            reviewGate: existing.reviewGate,
            roleLabel: existing.roleLabel,
            attachDiff: false,
            model: existing.model,
            mode: .task,
            strategy: existing.strategy,
            outputFile: outputFile ?? existing.outputFile,
            note: "manual_resume_from_snapshot",
            restoreSnapshotPath: snapPath
        )
        let specJSON = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
        let now = Date().timeIntervalSince1970
        let queued = try ledger.mutateRun(existing.runId) { rec in
            rec.status = .queued
            rec.slotId = nil
            rec.leaseId = nil
            rec.folder = nil
            rec.workDir = nil
            rec.autoResumeCount = 0
            rec.harvested = false
            rec.errorReason = nil
            rec.queuedSpecJSON = specJSON
            rec.createdAt = now
            rec.lastProgressAt = now
            rec.elapsedSeconds = 0
            rec.note = "manual_resume_queued (waiting for idle slot)"
            if let outputFile { rec.outputFile = outputFile; rec.savedTo = nil }
        } ?? existing

        if noWait { return queued }
        let waited = try await awaitRuns(runIds: [queued.runId], waitMode: "all", waitSeconds: waitSeconds)
        return waited.runs.first ?? queued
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
        let wasNeedsApproval = (existing?.status == .needsApproval) || (approveButton != nil)
        let sub = try await uiLock.withLock { try await driver.submit(req) }

        let target: RunRecord
        if let ex = existing {
            if ex.strategy.usesSlot, !detachReleasedSlot, let sid = ex.slotId {
                workspace.renewSlotLease(slotId: sid)
            }
            let now = Date().timeIntervalSince1970
            target = try ledger.mutateRun(ex.runId) {
                $0.status = .running
                $0.model = sub.appliedModel
                $0.level = (mode == .task) ? nil : sub.appliedLevel
                $0.approvalPrompt = nil; $0.approvalButtons = []
                $0.errorReason = nil
                $0.lastProgressAt = now
                if approveButton == nil {
                    $0.elapsedSeconds = 0
                    $0.createdAt = now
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
                outputFile: outputFile, lastProgressAt: Date().timeIntervalSince1970
            )
            try ledger.upsertRun(fresh)
            target = fresh
        }

        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)

        if noWait { return target }
        let res = try await awaitRuns(runIds: [target.runId], waitMode: "all", waitSeconds: waitSeconds)
        return res.runs.first ?? target
    }

    public func cancelRun(_ runId: String) throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if let lease = existing.leaseId ?? existing.slotId, lease != "claiming" {
            _ = try? workspace.releaseSlot(lease, force: true)
        }
        return try ledger.mutateRun(valid) {
            $0.status = .cancelled; $0.errorReason = "Cancelled by user."
            $0.queuedSpecJSON = nil
            $0.approvalPrompt = nil; $0.approvalButtons = []
        } ?? existing
    }

    public func cancelRunAndDrain(_ runId: String) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        let wasNeedsApproval = (ledger.getRun(valid)?.status == .needsApproval)
        let cancelled = try cancelRun(valid)
        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        _ = await drainQueueIfPossible()
        return cancelled
    }

    // MARK: - Ignition Prompt Builders

    private static func buildSlotIgnitionPrompt(nonce: String) -> String {
        """
        请读取当前关联文件夹根目录的 `BRIEF.md`，严格按其中要求在隔离目录内完成任务（运行校验令牌 `run_nonce`: `\(nonce)`）。
        长任务请按阶段及时将已完成进展写入 `outputs/` 或 `workspace/`（20 分钟内完成阶段落盘）；所有交付产物请写入 `outputs/`（代码改动直接提交/写入 `workspace/`），最后一步务必原子写入包含相同 `run_nonce` 的 `STATUS.json`。
        """
    }

    private static func buildPartialRestoreIgnitionPrompt(nonce: String, extraPrompt: String?) -> String {
        let extraSection: String
        if let extra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            extraSection = "\n补充续跑要求：\(extra)"
        } else {
            extraSection = ""
        }
        return """
        请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(nonce)`）。
        注意：当前槽位已从上次中断保存的半成品快照完整恢复，请先检查 `outputs/` 与 `workspace/` 中已有进度直接从断点接力完成，切勿重头重做！\(extraSection)
        完成后最后一步务必在槽位根目录原子写入包含最新 `run_nonce`（`\(nonce)`）的 `STATUS.json`。
        """
    }
}
