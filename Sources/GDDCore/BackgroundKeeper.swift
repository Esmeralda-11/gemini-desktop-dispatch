import Darwin
import Foundation
import os

extension ExecutionPipeline {
    internal func isSystemIdleForBackground(requiredSeconds: TimeInterval) async -> Bool {
        guard requiredSeconds > 0 else { return true }
        let idle: Double? =
            if let provider = hidIdleSecondsProvider {
                await provider()
            } else {
                await driver.systemHIDIdleSeconds()
            }
        guard let idle, idle.isFinite, idle >= 0 else { return false }
        return idle >= requiredSeconds
    }

    internal func withPreemptibleBackgroundTask<T: Sendable>(
        expectedGeneration: UInt64,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        guard automationState.currentBackgroundPreemptGeneration() == expectedGeneration else { return nil }
        let worker = Task(priority: .utility) { await operation() }
        guard
            let regId = automationState.registerBackgroundCleanupCancelHandler(
                expectedGeneration: expectedGeneration, { worker.cancel() })
        else {
            worker.cancel()
            _ = await worker.value
            return nil
        }
        defer { automationState.unregisterBackgroundCleanupCancelHandler(regId) }
        return await withTaskCancellationHandler {
            let value = await worker.value
            return Task.isCancelled ? nil : value
        } onCancel: {
            worker.cancel()
        }
    }

    internal func shouldYieldSidebarCleanup(
        isBackgroundAuto: Bool = false,
        requiredIdleSeconds: TimeInterval = 0,
        deferIfUnparkedOnMain: Bool = false
    ) async -> Bool {
        if Task.isCancelled { return true }
        if hasPendingApprovalRuns() { return true }
        if await driver.isGeminiWindowFrontmost() { return true }
        if await driver.hasRecallHold() { return true }
        if isBackgroundAuto, !(await isSystemIdleForBackground(requiredSeconds: requiredIdleSeconds)) {
            return true
        }
        if deferIfUnparkedOnMain, await driver.isWindowUnparkedOnMainWithStageEnabled() {
            return true
        }
        return await driver.shouldDeferBackgroundSidebarCleanup()
    }


    public func schedulePostCompletionSidebarCleanup(for run: RunRecord, synchronousForTesting: Bool = false) async {
        let convId = run.conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard run.status.isTerminal, !convId.isEmpty, !convId.hasPrefix("pending-"), !isKeepUnreadDotEnabled else {
            return
        }
        await uiActor.enqueuePostCompletionSidebarCleanup(convId: convId)
        if synchronousForTesting {
            await flushPendingUnreadDotsIfIdle()
        } else {
            let pipe = self
            Task.detached(priority: .utility) { await pipe.flushPendingUnreadDotsIfIdle() }
        }
    }

    public func clearUnreadDot(_ convId: String) async {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isKeepUnreadDotEnabled, ledger.managedUnreadClearableUpdatedAt(clean) != nil else { return }
        await uiActor.enqueuePostCompletionSidebarCleanup(convId: clean)
        await flushPendingUnreadDotsIfIdle()
    }

    public func flushPendingUnreadDotsIfIdle(now: Double? = nil) async {
        let cfg = loadConfig()
        guard !cfg.keepUnreadDot else { return }
        let tickNow = now ?? nowProvider()
        let requiredIdle = cfg.sidebarGC.unreadClearIdleSeconds
        let begin = await uiActor.tryBeginUnreadFlush(
            now: tickNow, reconcileIntervalSeconds: unreadReconcileIntervalSeconds, includeReconcile: true)
        guard begin.started else { return }
        let preemptGen = automationState.currentBackgroundPreemptGeneration()
        let shouldYieldNow: @Sendable () async -> Bool = { [self] in
            if self.automationState.currentBackgroundPreemptGeneration() != preemptGen { return true }
            return await self.shouldYieldSidebarCleanup(
                isBackgroundAuto: true, requiredIdleSeconds: requiredIdle, deferIfUnparkedOnMain: true)
        }
        if !(await shouldYieldNow()) {
            _ = await withPreemptibleBackgroundTask(expectedGeneration: preemptGen) { [self] in
                try? await self.uiActor.withSerialUI {
                    var didReconcile = false
                    func yieldRequeue(_ items: [String]) async -> Bool {
                        guard await shouldYieldNow() else { return false }
                        await self.uiActor.requeueDeferredSidebarCleanup(items)
                        return true
                    }
                    batchLoop: while true {
                        var batch = await self.uiActor.drainPendingSidebarCleanupBatch()
                        if begin.shouldReconcile && !didReconcile {
                            if await yieldRequeue(batch) { break batchLoop }
                            didReconcile = true
                            let unreadIds = await self.driver.listUnreadSidebarConversationIds()
                            await self.uiActor.recordUnreadReconcileCompleted(at: now ?? self.nowProvider())
                            var seen = Set(batch)
                            for id in unreadIds where !seen.contains(id) {
                                guard let updatedAt = self.ledger.managedUnreadClearableUpdatedAt(id),
                                    !(await self.uiActor.hasAlreadyClearedUnread(convId: id, updatedAt: updatedAt)),
                                    await self.uiActor.canAttemptUnreadClear(convId: id, updatedAt: updatedAt)
                                else { continue }
                                seen.insert(id)
                                batch.append(id)
                            }
                        }
                        guard !batch.isEmpty, !(await yieldRequeue(batch)) else { break batchLoop }
                        for idx in batch.indices {
                            let tail = Array(batch[idx...])
                            let convId = batch[idx]
                            if await yieldRequeue(tail) { break batchLoop }
                            guard let updatedAt = self.ledger.managedUnreadClearableUpdatedAt(convId),
                                await self.uiActor.canAttemptUnreadClear(convId: convId, updatedAt: updatedAt),
                                let desc = await self.driver.readSidebarConversationDescription(convId),
                                UnreadSidebarInspector.hasUnreadReadySuffix(desc)
                            else { continue }
                            let marked = await self.driver.markSidebarConversationAsRead(
                                convId, shouldAbort: shouldYieldNow)
                            if !marked, await yieldRequeue(tail) { break batchLoop }
                            if marked { await self.sleepNs(self.unreadVerifyDelayNanoseconds) }
                            guard let afterDesc = await self.driver.readSidebarConversationDescription(convId)
                            else {
                                if await yieldRequeue(tail) { break batchLoop }
                                continue
                            }
                            if UnreadSidebarInspector.hasUnreadReadySuffix(afterDesc) {
                                let attempts = await self.uiActor.recordUnreadClearFailure(
                                    convId: convId, updatedAt: updatedAt)
                                if attempts >= 2 {
                                    StderrLog.write(
                                        "[gdd] markSidebarConversationAsRead exhausted after \(attempts) attempts "
                                            + "for \(convId); skipping until next turn."
                                    )
                                }
                            } else {
                                await self.uiActor.recordUnreadCleared(convId: convId, updatedAt: updatedAt)
                            }
                        }
                    }
                }
            }
        }
        await uiActor.endUnreadFlush()
    }

    public func runDiskSnapshotGC(now: Double? = nil, dryRun: Bool = false) async -> RunSnapshotGCResult? {
        let tickNow = now ?? nowProvider()
        let config = loadConfig().snapshotGC
        guard config.enabled else {
            if !dryRun && !Task.isCancelled {
                _ = ledger.pruneExpiredDatabaseRecords(now: tickNow)
            }
            return nil
        }
        var runsById: [String: RunRecord] = [:]
        for r in ledger.listRuns(limit: 10_000) { runsById[r.runId] = r }
        for r in ledger.listRuns(limit: 10_000, activeOnly: true) { runsById[r.runId] = r }
        let activeLeased = Set(ledger.loadAllSlots().compactMap { $0.status != "idle" ? $0.runId : nil })
        let inFlightHarvest = uiActor.inFlightHarvestRunIds()
        let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: Task.isCancelled)
        let runsRoot = workspace.runsRoot
        let ledgerRef = ledger
        let uiRef = uiActor
        let snapshotRunsById = runsById
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<RunSnapshotGCResult, Never>) in
                Self.snapshotGCQueue.async {
                    let res = RunSnapshotGC.execute(
                        runsRoot: runsRoot,
                        runsById: snapshotRunsById,
                        activeLeasedRunIds: activeLeased,
                        inFlightHarvestRunIds: inFlightHarvest,
                        now: tickNow,
                        config: config,
                        dryRun: dryRun,
                        shouldPreserveRunNow: { rid in
                            if uiRef.inFlightHarvestRunIds().contains(rid) { return true }
                            if ledgerRef.getRun(rid)?.status.isTerminal == false { return true }
                            return ledgerRef.loadAllSlots().contains { $0.status != "idle" && $0.runId == rid }
                        },
                        isCancelled: { cancelledFlag.withLock { $0 } })
                    if !dryRun && !cancelledFlag.withLock({ $0 }) {
                        let protected = activeLeased.union(inFlightHarvest).union(uiRef.inFlightHarvestRunIds())
                        _ = ledgerRef.pruneExpiredRunDirectories(
                            runsRoot: runsRoot,
                            now: tickNow,
                            protectedRunIds: protected,
                            isCancelled: { cancelledFlag.withLock { $0 } })
                    }
                    cont.resume(returning: res)
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
        }
    }

    public func runSidebarGC(
        _ request: SidebarGCRequest, now: Double? = nil, isBackgroundAuto: Bool = false
    ) async -> SidebarGCResult {
        let tickNow = now ?? nowProvider()
        let config = loadConfig().sidebarGC
        if isBackgroundAuto && !config.enabled {
            return SidebarGCResult(dryRun: request.dryRun)
        }
        if isBackgroundAuto,
            !(await uiActor.canRunBackgroundSidebarGC(now: tickNow, cooldownSeconds: config.backgroundCooldownSeconds))
        {
            return SidebarGCResult(dryRun: request.dryRun)
        }
        let diskResult: RunSnapshotGCResult? =
            isBackgroundAuto ? nil : await runDiskSnapshotGC(now: tickNow, dryRun: request.dryRun)
        let excluded: Set<String> = isBackgroundAuto ? await uiActor.activeGCBackoffIds(now: tickNow) : []
        let managedRuns = ledger.listAllManagedSidebarRuns()
        let plan = SidebarGCPlanner.selectCandidates(
            runs: managedRuns, now: tickNow, config: config, request: request, isBackgroundAuto: isBackgroundAuto,
            excludedConversationIds: excluded)
        var result = SidebarGCResult(
            dryRun: request.dryRun,
            candidates: plan.candidates,
            totalEligibleBeforeLimit: plan.totalEligibleBeforeLimit,
            skippedActiveCount: plan.skippedActiveCount,
            skippedPendingDeliveryCount: plan.skippedPendingDeliveryCount,
            skippedProtectedImageCount: plan.skippedProtectedImageCount,
            skippedWithinTTLCount: plan.skippedWithinTTLCount,
            alreadyCleanedCount: plan.alreadyCleanedCount,
            personalChatsUntouched: true,
            diskSnapshots: diskResult
        )
        guard !request.dryRun, !plan.candidates.isEmpty else { return result }
        let bgIdleSec = config.backgroundIdleSeconds
        let preemptGen = automationState.currentBackgroundPreemptGeneration()
        let shouldYieldBG: @Sendable () async -> Bool = { [self] in
            if self.automationState.currentBackgroundPreemptGeneration() != preemptGen { return true }
            return await self.shouldYieldSidebarCleanup(
                isBackgroundAuto: true, requiredIdleSeconds: bgIdleSec, deferIfUnparkedOnMain: true)
        }
        if isBackgroundAuto, await shouldYieldBG() {
            result.failedOrYieldedIds = plan.candidates.map(\.conversationId)
            return result
        }
        let candidates = plan.candidates
        let runBody: @Sendable () async -> ([String], [String], [String], [String])? = { [self] in
            try? await self.uiActor.withSerialUI {
                var deleted: [String] = []
                var missing: [String] = []
                var notVisible: [String] = []
                var yielded: [String] = []
                for idx in candidates.indices {
                    let cid = candidates[idx].conversationId
                    if Task.isCancelled {
                        yielded.append(contentsOf: candidates[idx...].map(\.conversationId))
                        break
                    }
                    if isBackgroundAuto, await shouldYieldBG() {
                        yielded.append(contentsOf: candidates[idx...].map(\.conversationId))
                        break
                    }
                    guard self.ledger.isManagedConversationSafeForGC(cid) else {
                        if isBackgroundAuto {
                            await self.uiActor.recordGCBackoff(convId: cid, until: tickNow + 120)
                        }
                        yielded.append(cid)
                        continue
                    }
                    let step = await self.driver.deleteManagedConversationDetailed(
                        cid, rowLimit: isBackgroundAuto ? 80 : 300, shouldAbort: isBackgroundAuto ? shouldYieldBG : nil)
                    let doneAt = now ?? self.nowProvider()
                    if isBackgroundAuto && step != .yieldedOrFailed {
                        await self.uiActor.recordBackgroundSidebarGCAttempt(at: doneAt)
                    }
                    switch step {
                    case .deleted:
                        self.ledger.markConversationSidebarCleaned(cid, state: "deleted", at: doneAt)
                        await self.uiActor.clearUnreadClearAttempts(convId: cid)
                        await self.uiActor.clearGCBackoff(convId: cid)
                        deleted.append(cid)
                    case .absentFromFullSidebar:
                        self.ledger.markConversationSidebarCleaned(cid, state: "missing", at: doneAt)
                        await self.uiActor.clearUnreadClearAttempts(convId: cid)
                        await self.uiActor.clearGCBackoff(convId: cid)
                        missing.append(cid)
                    case .notVisibleInSidebar:
                        if isBackgroundAuto {
                            await self.uiActor.recordGCBackoff(convId: cid, until: doneAt + 900)
                        }
                        notVisible.append(cid)
                    case .yieldedOrFailed:
                        if isBackgroundAuto, !Task.isCancelled, !(await shouldYieldBG()) {
                            await self.uiActor.recordGCBackoff(convId: cid, until: doneAt + 120)
                            await self.uiActor.recordBackgroundSidebarGCAttempt(at: doneAt)
                        }
                        yielded.append(cid)
                    }
                }
                return (deleted, missing, notVisible, yielded)
            }
        }
        let outcome: ([String], [String], [String], [String])? =
            if isBackgroundAuto {
                await withPreemptibleBackgroundTask(expectedGeneration: preemptGen) { await runBody() } ?? nil
            } else {
                await runBody()
            }
        if let outcome {
            result.deletedIds = outcome.0
            result.alreadyMissingIds = outcome.1
            result.notVisibleInSidebarIds = outcome.2
            result.failedOrYieldedIds = outcome.3
        } else {
            result.failedOrYieldedIds = candidates.map(\.conversationId)
        }
        return result
    }
    @discardableResult
    public func reapStaleRuns(staleAskSeconds: TimeInterval = 3600, now: Double = Date().timeIntervalSince1970)
        -> [RunRecord]
    {
        let cutoff = now - max(1, staleAskSeconds)
        return ledger.listStaleRunningAskRuns(olderThanCutoff: cutoff, limit: 100).compactMap { c in
            guard c.status == .running, !c.strategy.usesSlot, c.mode == .ask,
                max(c.updatedAt, c.lastProgressAt ?? c.createdAt) <= cutoff,
                let u = try? ledger.mutateRun(
                    c.runId,
                    {
                        if $0.status == .running && !$0.strategy.usesSlot {
                            $0.status = .cancelled
                            $0.errorReason = "Reaped stale unmonitored Ask run."
                        }
                    }), u.status == .cancelled
            else { return nil }
            return u
        }
    }

    public static func hasRecentSlotDiskActivity(
        slotPath: String, withinSeconds: TimeInterval = 600, now: Double = Date().timeIntervalSince1970,
        maxScannedEntries: Int = 256
    ) -> Bool {
        let cutoff = now - max(1, withinSeconds)
        let root = URL(fileURLWithPath: slotPath, isDirectory: true)
        let skip = WorkspaceEngine.ignoredDirs
        func statNonSymlink(_ path: String) -> (fmt: mode_t, mtime: Double)? {
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return nil }
            return (
                st.st_mode & S_IFMT, Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            )
        }
        if ["workspace/.git/index", "workspace/.git/logs/HEAD"].contains(where: {
            statNonSymlink(root.appendingPathComponent($0).path).map { $0.fmt == S_IFREG && $0.mtime >= cutoff } == true
        }) {
            return true
        }

        func scanBFS(_ startDir: URL, budget: Int) -> Bool {
            var queue: [(url: URL, depth: Int)] = [(startDir, 1)]
            var head = 0
            var scannedEntries = 0
            while head < queue.count && scannedEntries < budget {
                let (dir, depth) = queue[head]
                head += 1
                guard depth <= 10,
                    let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                else { continue }
                for item in items {
                    if scannedEntries >= budget { return false }
                    if skip.contains(item.lastPathComponent) { continue }
                    scannedEntries += 1
                    guard let info = statNonSymlink(item.path) else { continue }
                    if (info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff { return true }
                    if info.fmt == S_IFDIR && depth < 10 {
                        queue.append((item, depth + 1))
                    }
                }
            }
            return false
        }
        let outputsBudget = max(32, min(64, maxScannedEntries))
        return scanBFS(root.appendingPathComponent("outputs", isDirectory: true), budget: outputsBudget)
            || scanBFS(root.appendingPathComponent("workspace", isDirectory: true), budget: maxScannedEntries)
    }

    internal func refreshGraceProtectedLeases(now: Double = Date().timeIntervalSince1970) {
        for slot in ledger.loadAllSlots() where slot.status == "leased" {
            guard let rid = slot.runId, let exp = slot.expiresAt, exp <= now, let run = ledger.getRun(rid),
                run.status == .running || run.status == .needsApproval, run.slotId == slot.slotId,
                Self.slotOwnsRun(slot, run)
            else { continue }
            if run.status == .needsApproval || now <= exp + 600
                || Self.hasRecentSlotDiskActivity(slotPath: run.folder ?? slot.path, withinSeconds: 600, now: now)
            {
                workspace.renewSlotLease(slotId: slot.slotId, expectedLeaseId: slot.leaseId, now: now)
            }
        }
    }

    public func tickBackgroundKeeper(now: Double = Date().timeIntervalSince1970) async -> BackgroundKeeperTickReport {
        let counts = Task.isCancelled ? (running: 0, queued: 0) : ledger.activeRunningAndQueuedCounts()
        if Task.isCancelled {
            return BackgroundKeeperTickReport(shortCircuited: true)
        }
        let cfg = loadConfig()
        let snapshotConfig = cfg.snapshotGC
        var diskDeletedCount = 0
        var diskReclaimedBytes: UInt64 = 0
        if snapshotConfig.enabled,
            await uiActor.canRunDiskSnapshotGC(now: now, intervalSeconds: snapshotConfig.backgroundIntervalSeconds)
        {
            await uiActor.recordDiskSnapshotGCCompleted(at: now)
            if let snapRes = await runDiskSnapshotGC(now: now, dryRun: false) {
                diskDeletedCount = snapRes.deletedCount
                diskReclaimedBytes = snapRes.reclaimedBytes
            }
        }
        let gcConfig = cfg.sidebarGC
        if counts.running == 0 && counts.queued == 0 {
            var didWork = diskDeletedCount > 0
            let hadPending = await uiActor.hasPendingUnreadClears()
            let reconcileDue =
                cfg.keepUnreadDot
                ? false
                : await uiActor.isUnreadReconcileDue(now: now, intervalSeconds: unreadReconcileIntervalSeconds)
            if hadPending || reconcileDue,
                !(await shouldYieldSidebarCleanup(
                    isBackgroundAuto: true, requiredIdleSeconds: gcConfig.unreadClearIdleSeconds,
                    deferIfUnparkedOnMain: true))
            {
                await flushPendingUnreadDotsIfIdle(now: now)
                if hadPending { didWork = true }
            }
            if gcConfig.enabled,
                await uiActor.canRunBackgroundSidebarGC(
                    now: now, cooldownSeconds: gcConfig.backgroundCooldownSeconds),
                !(await shouldYieldSidebarCleanup(
                    isBackgroundAuto: true, requiredIdleSeconds: gcConfig.backgroundIdleSeconds,
                    deferIfUnparkedOnMain: true))
            {
                let excluded = await uiActor.activeGCBackoffIds(now: now)
                let preview = SidebarGCPlanner.selectCandidates(
                    runs: ledger.listAllManagedSidebarRuns(),
                    now: now, config: gcConfig, request: SidebarGCRequest(), isBackgroundAuto: true,
                    excludedConversationIds: excluded)
                if !preview.candidates.isEmpty {
                    let gcRes = await runSidebarGC(SidebarGCRequest(), now: now, isBackgroundAuto: true)
                    return BackgroundKeeperTickReport(
                        shortCircuited: false, gcDeletedIds: gcRes.deletedIds,
                        diskSnapshotDeletedCount: diskDeletedCount,
                        diskSnapshotReclaimedBytes: diskReclaimedBytes)
                }
            }
            return BackgroundKeeperTickReport(
                shortCircuited: !didWork,
                diskSnapshotDeletedCount: diskDeletedCount,
                diskSnapshotReclaimedBytes: diskReclaimedBytes)
        }
        var report = BackgroundKeeperTickReport(
            diskSnapshotDeletedCount: diskDeletedCount,
            diskSnapshotReclaimedBytes: diskReclaimedBytes)
        for run in ledger.listActiveSlotRuns(limit: 24) {
            if Task.isCancelled { break }
            guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            if let slotPath = run.folder,
                let st = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: run.runNonce)?.status?
                    .lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st)
            {
                if let u = try? await pollSingleRunOnce(run, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                {
                    if u.status == .done && u.deliveryState == .pendingDelivery {
                        report.harvestedIds.append(run.runId)
                    } else if u.status == .needsApproval {
                        report.approvalIds.append(run.runId)
                    } else if u.status == .failed {
                        report.failedIds.append(run.runId)
                    }
                }
                continue
            }
            guard let sid = run.slotId, let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }) else {
                continue
            }

            func verifyOwned(_ candidate: SlotLeaseRecord?) -> Bool {
                if let candidate, Self.slotOwnsRun(candidate, run) { return true }
                if let c = try? ledger.mutateRun(
                    run.runId,
                    {
                        if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId {
                            $0.status = .cancelled
                            $0.errorReason = "Reaped orphaned slot run (slot reassigned)."
                        }
                    }), c.status == .cancelled
                {
                    report.reapedOrphanIds.append(run.runId)
                }
                return false
            }
            guard verifyOwned(slot), let expiresAt = slot.expiresAt else { continue }
            let slotPath = run.folder ?? slot.path
            if now <= expiresAt + 600
                || Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now)
            {
                if expiresAt - now < 300 {
                    workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, now: now)
                }
                continue
            }
            guard await uiActor.tryClaimHarvest(run.runId) else { continue }
            defer { uiActor.releaseHarvestSync(run.runId) }
            guard verifyOwned(ledger.loadAllSlots().first(where: { $0.slotId == sid })) else { continue }
            let wsExists = FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent(
                    "workspace", isDirectory: true
                ).path)
            let snap =
                ((run.strategy == .slotGit && wsExists) || Self.slotOutputsContainAnyFile(slotPath: slotPath))
                ? ((try? await workspace.snapshotPartial(slotPath: slotPath, runId: run.runId, tag: "orphan"))
                    ?? run.partialSnapshotPath) : run.partialSnapshotPath
            if let c = try? ledger.mutateRun(
                run.runId,
                {
                    if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId {
                        $0.status = .cancelled
                        $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                        $0.errorReason = "Reaped orphaned slot run (lease expired & inactive)."
                    }
                }), c.status == .cancelled
            {
                if let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
                    Self.slotOwnsRun(rechecked, run), let releaseKey = rechecked.leaseId ?? run.leaseId
                {
                    _ = try? workspace.releaseSlot(releaseKey, force: true)
                }
                report.reapedOrphanIds.append(run.runId)
            }
        }
        if !Task.isCancelled {
            report.reapedOrphanIds.append(contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
        }
        if !Task.isCancelled && ledger.queuedRunCount() > 0 && !hasPendingApprovalRuns() && shouldAutoDrainProvider() {
            report.dequeuedIds.append(contentsOf: (await drainQueueIfPossible()).map(\.runId))
        }
        var hasActiveSidebarRun = false
        if !Task.isCancelled {
            let activeImgRuns = ledger.listActiveRuns(strategy: .askImage)
            let activeAskRuns = ledger.listActiveRuns(strategy: .ask).filter(\.detach)
            let sidebarRuns = activeImgRuns + activeAskRuns
            hasActiveSidebarRun = !sidebarRuns.isEmpty
            if !sidebarRuns.isEmpty {
                let snap = (try? await uiActor.withSerialUI {
                    await driver.readSidebarReadySnapshot()
                }) ?? SidebarReadySnapshot()
                for run in sidebarRuns {
                    if Task.isCancelled { break }
                    guard !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
                    let convId = run.conversationId
                    let isPending = convId.isEmpty || convId.hasPrefix("pending-")
                    let staleSeconds = now - (run.lastProgressAt ?? run.updatedAt)
                    let isStaleFallback = staleSeconds >= 30.0 && (now - run.createdAt) < 3600.0
                    let shouldPoll = isPending
                        || snap.readyIds.contains(convId)
                        || snap.selectedId == convId
                        || isStaleFallback
                    guard shouldPoll else { continue }
                    if let u = try? await pollSingleRunOnce(
                        run, verifyProfile: .none, checkAXNow: true, autoDrain: false)
                    {
                        if isStaleFallback && u.status == .running {
                            _ = try? ledger.mutateRun(run.runId) { $0.lastProgressAt = now }
                        }
                        if u.status.isTerminal {
                            if u.strategy == .askImage {
                                _ = writeImageBatchManifestIfReady(runs: [u], outputDir: u.batchOutputDir)
                            } else if u.strategy == .ask {
                                writeAskBatchOutputIfReady(for: u)
                            }
                        }
                        if u.status == .done && u.deliveryState == .pendingDelivery {
                            report.harvestedIds.append(run.runId)
                        } else if u.status == .needsApproval {
                            report.approvalIds.append(run.runId)
                        } else if u.status == .failed {
                            report.failedIds.append(run.runId)
                        }
                    }
                }
            }
        }
        if !Task.isCancelled {
            if ledger.queuedRunCount() > 0 && !hasPendingApprovalRuns() && shouldAutoDrainProvider() {
                report.dequeuedIds.append(contentsOf: (await drainQueueIfPossible()).map(\.runId))
            }
            if !hasActiveSidebarRun,
                await uiActor.hasPendingUnreadClears(),
                !(await shouldYieldSidebarCleanup(
                    isBackgroundAuto: true, requiredIdleSeconds: gcConfig.unreadClearIdleSeconds,
                    deferIfUnparkedOnMain: true))
            {
                await flushPendingUnreadDotsIfIdle(now: now)
            }
        }
        return report
    }
}
