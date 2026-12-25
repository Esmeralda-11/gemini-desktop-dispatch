import Darwin
import Foundation
import os

extension ExecutionPipeline {
    private static let terminalOrAttentionBeaconStatuses: Set<String> = [
        "done", "failed", "needs_approval", "blocked",
    ]

    public func runDiskSnapshotGC(now: Double? = nil, dryRun: Bool = false) async
        -> RunSnapshotGCResult?
    {
        let tickNow = now ?? nowProvider()
        let config = loadConfig().snapshotGC
        guard config.enabled else {
            if !dryRun && !Task.isCancelled {
                _ = ledger.pruneExpiredDatabaseRecords(now: tickNow)
            }
            return nil
        }
        var runsById: [String: RunRecord] = [:]
        for r in ledger.listRuns(limit: 10_000) + ledger.listRuns(limit: 10_000, activeOnly: true) {
            runsById[r.runId] = r
        }
        let activeLeased = Set(
            ledger.loadAllSlots().compactMap { $0.status != "idle" ? $0.runId : nil })
        let inFlight = uiActor.inFlightHarvestRunIds()
        let cancelledFlag = OSAllocatedUnfairLock<Bool>(initialState: Task.isCancelled)
        let runsRoot = workspace.runsRoot
        let ledgerRef = ledger
        let uiRef = uiActor
        let snapshotMap = runsById
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<RunSnapshotGCResult, Never>) in
                Self.snapshotGCQueue.async {
                    let isCancelled: @Sendable () -> Bool = { cancelledFlag.withLock { $0 } }
                    let res = RunSnapshotGC.execute(
                        runsRoot: runsRoot, runsById: snapshotMap, activeLeasedRunIds: activeLeased,
                        inFlightHarvestRunIds: inFlight, now: tickNow, config: config, dryRun: dryRun,
                        shouldPreserveRunNow: { rid in
                            uiRef.inFlightHarvestRunIds().contains(rid)
                                || ledgerRef.getRun(rid)?.status.isTerminal == false
                                || ledgerRef.loadAllSlots().contains {
                                    $0.status != "idle" && $0.runId == rid
                                }
                        },
                        isCancelled: isCancelled)
                    if !dryRun && !isCancelled() {
                        let prot = activeLeased.union(inFlight).union(uiRef.inFlightHarvestRunIds())
                        _ = ledgerRef.pruneExpiredRunDirectories(
                            runsRoot: runsRoot, now: tickNow, protectedRunIds: prot,
                            isCancelled: isCancelled)
                    }
                    cont.resume(returning: res)
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
        }
    }

    internal func withSerialUIIfAutomationAllowed<T: Sendable>(
        _ op: @escaping @Sendable () async -> T
    ) async -> T? {
        try? await uiActor.withSerialUI {
            guard (await self.driver.sessionExecutionCapability()).allowsUIAutomation else {
                return nil
            }
            return await op()
        }
    }

    private static func sidebarGCPauseError(
        from cap: SessionExecutionCapability
    ) -> SidebarGCSessionPauseError? {
        guard let blocked = cap.uiAutomationBlockedError(
            context: "Sidebar GC", detail: "disk snapshot GC completed.")
        else { return nil }
        return SidebarGCSessionPauseError(
            errorCode: blocked.error.errorCode,
            error: blocked.error.localizedDescription,
            skippedReason: blocked.skippedReason)
    }

    public func runSidebarGC(_ request: SidebarGCRequest, now: Double? = nil) async -> SidebarGCResult {
        let tickNow = now ?? nowProvider()
        let diskResult = await runDiskSnapshotGC(now: tickNow, dryRun: request.dryRun)
        let activeSlots = ledger.loadAllSlots().filter { $0.status != "idle" }
        let plan = SidebarGCPlanner.selectCandidates(
            runs: ledger.listAllManagedSidebarRuns(), now: tickNow, config: loadConfig().sidebarGC,
            request: request, inFlightHarvestRunIds: uiActor.inFlightHarvestRunIds(),
            activeSlotRunIds: Set(activeSlots.compactMap(\.runId)),
            activeSlotConversationIds: Set(activeSlots.compactMap(\.convId)))
        guard !request.dryRun, !plan.candidates.isEmpty else {
            return SidebarGCResult(dryRun: request.dryRun, plan: plan, diskSnapshots: diskResult)
        }
        let allIds = plan.candidates.map(\.conversationId)
        if let entryPause = Self.sidebarGCPauseError(from: await driver.sessionExecutionCapability()) {
            return SidebarGCResult(
                dryRun: false, plan: plan,
                outcome: SidebarSweepOutcome(failedOrYieldedIds: allIds),
                diskSnapshots: diskResult, sessionPauseError: entryPause)
        }
        await driver.parkWindowOnStageIfEnabled()
        let canDeleteNow: @Sendable (String) async -> Bool = { [self] cid in
            self.ledger.isManagedConversationSafeForGC(
                cid, inFlightHarvestRunIds: self.uiActor.inFlightHarvestRunIds())
        }
        enum SliceStep: Sendable {
            case paused(SidebarGCSessionPauseError)
            case swept(SidebarSweepOutcome)
        }
        var finalOutcome = SidebarSweepOutcome()
        var sessionPauseError: SidebarGCSessionPauseError?
        var remaining = allIds
        for _ in 0..<64
        where !remaining.isEmpty && !Task.isCancelled
            && (request.limit.map { finalOutcome.deletedIds.count < $0 } ?? true)
        {
            let yielded = OSAllocatedUnfairLock(initialState: false)
            let sliceIds = remaining
            let sliceLimit = request.limit.map { max(1, $0 - finalOutcome.deletedIds.count) }
            guard
                let step: SliceStep = try? await uiActor.withSerialUI({
                    if let pause = Self.sidebarGCPauseError(
                        from: await self.driver.sessionExecutionCapability())
                    {
                        return .paused(pause)
                    }
                    let outcome = await self.driver.sweepManagedConversationsInSidebar(
                        targetIds: sliceIds, allowScroll: true, maxDeletes: sliceLimit,
                        canDelete: canDeleteNow,
                        shouldAbort: { [self] in
                            if Task.isCancelled { return true }
                            guard await self.uiActor.hasPendingSerialWaiters() else { return false }
                            yielded.withLock { $0 = true }
                            return true
                        })
                    return .swept(outcome)
                })
            else { break }
            guard case .swept(let sweep) = step else {
                if case .paused(let pause) = step { sessionPauseError = pause }
                break
            }
            let didYield = yielded.withLock { $0 }
            let doneAt = now ?? nowProvider()
            for (ids, state) in [(sweep.deletedIds, "deleted"), (sweep.alreadyMissingIds, "missing")] {
                for cid in ids { ledger.markConversationSidebarCleaned(cid, state: state, at: doneAt) }
            }
            finalOutcome.deletedIds += sweep.deletedIds
            finalOutcome.alreadyMissingIds += sweep.alreadyMissingIds
            finalOutcome.notVisibleInSidebarIds += sweep.notVisibleInSidebarIds
            if !didYield { finalOutcome.failedOrYieldedIds += sweep.failedOrYieldedIds }
            guard didYield, !Task.isCancelled else { break }
            let settled = Set(
                sweep.deletedIds + sweep.alreadyMissingIds + sweep.notVisibleInSidebarIds)
            remaining = sliceIds.filter { !settled.contains($0) }
            await Task.yield()
        }
        let accounted = Set(
            finalOutcome.deletedIds + finalOutcome.alreadyMissingIds
                + finalOutcome.notVisibleInSidebarIds + finalOutcome.failedOrYieldedIds)
        for cid in allIds where !accounted.contains(cid) {
            finalOutcome.failedOrYieldedIds.append(cid)
        }
        if sessionPauseError == nil && !finalOutcome.failedOrYieldedIds.isEmpty {
            sessionPauseError = Self.sidebarGCPauseError(
                from: await driver.sessionExecutionCapability())
        }
        return SidebarGCResult(
            dryRun: false, plan: plan, outcome: finalOutcome, diskSnapshots: diskResult,
            sessionPauseError: sessionPauseError)
    }

    @discardableResult
    public func reapStaleRuns(
        staleAskSeconds: TimeInterval = 3600, now: Double = Date.nowUnix
    ) -> [RunRecord] {
        let cutoff = now - max(1, staleAskSeconds)
        return ledger.listStaleRunningAskRuns(olderThanCutoff: cutoff, limit: 100).compactMap { c in
            let wallProgress = max(c.updatedAt, c.lastProgressAt ?? c.createdAt)
            guard c.status == .running, !c.strategy.usesSlot, c.mode == .ask,
                wallProgress <= cutoff,
                !isAskRunAwakeWithinStaleBudget(
                    runId: c.runId, wallProgressAt: wallProgress, staleAskSeconds: staleAskSeconds),
                let u = try? ledger.mutateRun(c.runId, {
                    if $0.status == .running && !$0.strategy.usesSlot {
                        $0.status = .cancelled
                        $0.errorReason = "Reaped stale unmonitored Ask run."
                    }
                }), u.status == .cancelled
            else { return nil }
            clearPendingBindTracking(runId: c.runId)
            return u
        }
    }

    public static func hasRecentSlotDiskActivity(
        slotPath: String, withinSeconds: TimeInterval = 600,
        now: Double = Date.nowUnix, maxScannedEntries: Int = 2048
    ) -> Bool {
        let cutoff = now - max(1, withinSeconds)
        let root = slotPath.dirURL
        let skip = WorkspaceEngine.ignoredDirs
        func statNonSymlink(_ path: String) -> (fmt: mode_t, mtime: Double)? {
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return nil }
            let mt = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            return (st.st_mode & S_IFMT, mt)
        }
        if let bStat = statNonSymlink(root.appendingPathComponent("STATUS.json").path),
            bStat.fmt == S_IFREG && bStat.mtime >= cutoff
        {
            return true
        }
        func scanBFS(_ startDir: URL, budget: Int) -> Bool {
            guard budget > 0 else { return false }
            var queue: [(url: URL, depth: Int)] = [(startDir, 1)]
            var head = 0
            var scanned = 0
            while head < queue.count && scanned < budget {
                let (dir, depth) = queue[head]
                head += 1
                guard depth <= 10,
                    let items = try? FileManager.default.contentsOfDirectory(
                        at: dir, includingPropertiesForKeys: nil)
                else { continue }
                for item in items where !skip.contains(item.lastPathComponent) {
                    if scanned >= budget { return false }
                    scanned += 1
                    guard let info = statNonSymlink(item.path) else { continue }
                    if (info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff {
                        return true
                    }
                    if info.fmt == S_IFDIR && depth < 10 { queue.append((item, depth + 1)) }
                }
            }
            return false
        }
        if scanBFS(
            root.appendingPathComponent("outputs", isDirectory: true),
            budget: max(32, min(256, max(1, maxScannedEntries))))
        {
            return true
        }
        for marker in ["workspace/.git/index", "workspace/.git/logs/HEAD", ".git/index", ".git/logs/HEAD"] {
            if let info = statNonSymlink(root.appendingPathComponent(marker).path),
                info.fmt == S_IFREG && info.mtime >= cutoff
            {
                return true
            }
        }
        let rootSkip = skip.union(["BRIEF.md", "STATUS.json", "inputs", "outputs", "workspace"])
        if let rootItems = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        {
            for item in rootItems.filter({ !rootSkip.contains($0.lastPathComponent) }).prefix(128) {
                if let info = statNonSymlink(item.path),
                    (info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff
                {
                    return true
                }
            }
        }
        return scanBFS(
            root.appendingPathComponent("workspace", isDirectory: true), budget: maxScannedEntries)
    }

    internal func refreshGraceProtectedLeases(now: Double = Date.nowUnix) {
        for rawSlot in ledger.loadAllSlots()
        where rawSlot.status == "leased" || rawSlot.status == "harvested" {
            let slot = workspace.healWallClockLeaseIfNeeded(for: rawSlot, wallNow: now)
            guard let rid = slot.runId, let exp = slot.expiresAt, exp <= now,
                let run = ledger.getRun(rid),
                run.status == .running || run.status == .needsApproval, run.slotId == slot.slotId,
                Self.slotOwnsRun(slot, run)
            else { continue }
            let hasDisk = Self.hasRecentSlotDiskActivity(
                slotPath: run.folder ?? slot.path, withinSeconds: 600, now: now)
            let idleAge = max(0, now - (run.lastProgressAt ?? run.createdAt))
            let withinIdleCap = idleAge <= WorkspaceEngine.defaultTTLSeconds + 600
            let inGrace: Bool =
                if let rem = workspace.remainingMonotonicLeaseSeconds(for: slot, at: now) {
                    rem > -600 && withinIdleCap
                } else {
                    now <= exp + 600 && withinIdleCap
                }
            if run.status == .needsApproval || hasDisk || inGrace {
                workspace.renewSlotLease(slotId: slot.slotId, expectedLeaseId: slot.leaseId, now: now)
            }
        }
    }

    private func reconcileExpiredQuarantinedSlots(now: Double) async -> Bool {
        let dueSlots = ledger.loadAllSlots().filter {
            $0.status == "quarantined" && $0.isExpired(at: now)
        }
        guard !dueSlots.isEmpty else { return false }
        let frontmost = await driver.isGeminiWindowFrontmost()
        var didMutate = false
        for qSlot in dueSlots {
            if Task.isCancelled { break }
            let hitCap =
                (now - (qSlot.quarantinedAt ?? qSlot.acquiredAt ?? now))
                >= WorkspaceEngine.maxQuarantineDurationSeconds
            let convId =
                qSlot.convId ?? qSlot.runId.flatMap { ledger.getRun($0)?.conversationId } ?? ""
            if frontmost && !hitCap { continue }
            let stopped =
                frontmost
                ? false
                : ((await withSerialUIIfAutomationAllowed {
                    await self.driver.stopTurn(convId, allowUnminimize: false)
                }) ?? false)
            guard let live = ledger.loadAllSlots().first(where: { $0.slotId == qSlot.slotId }),
                live.status == "quarantined", live.leaseId == qSlot.leaseId
            else { continue }
            didMutate = true
            if stopped || hitCap {
                _ = try? workspace.releaseSlot(live.leaseId ?? live.slotId, force: true)
            } else {
                _ = workspace.quarantineSlot(
                    live.slotId, expectedLeaseId: live.leaseId, runId: live.runId, convId: convId,
                    now: now, ttlSec: WorkspaceEngine.quarantineRetrySeconds)
            }
        }
        return didMutate
    }

    public func tickBackgroundKeeper(now: Double = Date.nowUnix) async
        -> BackgroundKeeperTickReport
    {
        if Task.isCancelled { return BackgroundKeeperTickReport(shortCircuited: true) }
        let counts = ledger.activeRunningAndQueuedCounts()
        let cap = await driver.sessionExecutionCapability()
        let reconciled =
            cap.allowsUIAutomation ? await reconcileExpiredQuarantinedSlots(now: now) : false
        let cfg = loadConfig()
        var diskDeleted = 0
        var diskReclaimed: UInt64 = 0
        if cfg.snapshotGC.enabled,
            await uiActor.canRunDiskSnapshotGC(
                now: now, intervalSeconds: cfg.snapshotGC.backgroundIntervalSeconds)
        {
            await uiActor.recordDiskSnapshotGCCompleted(at: now)
            if let snapRes = await runDiskSnapshotGC(now: now, dryRun: false) {
                diskDeleted = snapRes.deletedCount
                diskReclaimed = snapRes.reclaimedBytes
            }
        }
        let hasApprovals = hasPendingApprovalRuns()
        let hasLeasedSlots =
            !cap.allowsUIAutomation
            && ledger.loadAllSlots().contains { $0.status == "leased" || $0.status == "acquiring" }
        if counts.running == 0 && counts.queued == 0 && !hasApprovals && !hasLeasedSlots
            && (!reconciled || ledger.queuedRunCount() == 0)
        {
            return BackgroundKeeperTickReport(
                shortCircuited: !(reconciled || diskDeleted > 0),
                diskSnapshotDeletedCount: diskDeleted, diskSnapshotReclaimedBytes: diskReclaimed)
        }
        var report = BackgroundKeeperTickReport(
            diskSnapshotDeletedCount: diskDeleted, diskSnapshotReclaimedBytes: diskReclaimed)

        guard cap.allowsUIAutomation else {
            if cap.allowsFileBusHarvest {
                if hasApprovals {
                    for run in ledger.listPendingApprovalRuns(limit: 16) where !Task.isCancelled {
                        guard run.status == .needsApproval,
                            !(await uiActor.isHarvestInFlight(run.runId))
                        else { continue }
                        _ = await harvestSlotBeaconIfReady(
                            run, statuses: ["done", "failed"], allowDeferredRework: true,
                            report: &report)
                    }
                }
                for run in ledger.listActiveSlotRuns(limit: 24) where !Task.isCancelled {
                    guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else {
                        continue
                    }
                    _ = await harvestSlotBeaconIfReady(
                        run, statuses: Self.terminalOrAttentionBeaconStatuses,
                        allowDeferredRework: false, report: &report)
                }
            }
            freezeInactiveLeasesAndTimers(now: now)
            return report
        }

        if hasApprovals {
            let frontmost = await driver.isGeminiWindowFrontmost()
            for run in ledger.listPendingApprovalRuns(limit: 16) where !Task.isCancelled {
                guard run.status == .needsApproval, !(await uiActor.isHarvestInFlight(run.runId))
                else { continue }
                if await harvestSlotBeaconIfReady(
                    run, statuses: ["done", "failed"], allowDeferredRework: true, report: &report)
                {
                    continue
                }
                guard !frontmost, (now - (run.lastProgressAt ?? run.updatedAt)) >= 30.0,
                    let updated = try? await pollSingleRunOnce(
                        run, verifyProfile: .none, checkAXNow: true, autoDrain: false)
                else { continue }
                if updated.status == .needsApproval {
                    _ = try? ledger.mutateRun(run.runId) { $0.lastProgressAt = now }
                }
                Self.recordKeeperPollOutcome(updated, into: &report)
            }
        }
        for run in ledger.listActiveSlotRuns(limit: 24) where !Task.isCancelled {
            guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else {
                continue
            }
            if await harvestSlotBeaconIfReady(
                run, statuses: Self.terminalOrAttentionBeaconStatuses, allowDeferredRework: true,
                report: &report)
            {
                clearAsleepOrphanNotGenerating(runId: run.runId)
                continue
            }
            if let sid = run.slotId,
                let rawSlot = ledger.loadAllSlots().first(where: { $0.slotId == sid })
            {
                await inspectExpiredSlotOrphanIfDue(
                    run: run, sid: sid, rawSlot: rawSlot, now: now, report: &report)
            }
        }
        await drainQueuedRunsIntoReport(&report)
        if !Task.isCancelled { await pollBackgroundSidebarRunsWithUI(now: now, report: &report) }
        if !Task.isCancelled && cap.allowsStaleReap {
            report.reapedOrphanIds.append(
                contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
        }
        await drainQueuedRunsIntoReport(&report)
        return report
    }

    private static func recordKeeperPollOutcome(
        _ updated: RunRecord, into report: inout BackgroundKeeperTickReport
    ) {
        if updated.status == .done && updated.deliveryState == .pendingDelivery {
            report.harvestedIds.append(updated.runId)
        } else if updated.status == .needsApproval {
            report.approvalIds.append(updated.runId)
        } else if updated.status == .failed {
            report.failedIds.append(updated.runId)
        }
    }

    private func harvestSlotBeaconIfReady(
        _ run: RunRecord, statuses: Set<String>, allowDeferredRework: Bool,
        report: inout BackgroundKeeperTickReport
    ) async -> Bool {
        if !allowDeferredRework && Self.isDeferredVerifyReworkPending(run) { return false }
        guard run.strategy.usesSlot, let slotPath = run.folder,
            let st = workspace.readValidBeacon(
                slotPath: slotPath, expectedNonce: run.runNonce)?.status?.lowercased(),
            statuses.contains(st)
        else { return false }
        if let updated = try? await pollSingleRunOnce(
            run, verifyProfile: .none, checkAXNow: false, autoDrain: false)
        {
            Self.recordKeeperPollOutcome(updated, into: &report)
        }
        return true
    }

    private func freezeInactiveLeasesAndTimers(now: Double) {
        for slot in ledger.loadAllSlots()
        where ["leased", "acquiring", "harvested"].contains(slot.status) {
            guard let rid = slot.runId, let live = ledger.getRun(rid),
                live.status == .running || live.status == .needsApproval,
                Self.slotOwnsRun(slot, live)
            else { continue }
            let deferred = Self.isDeferredVerifyReworkPending(live)
            guard slot.status != "harvested" || deferred else { continue }
            renewInactiveSlotLease(
                slotId: slot.slotId, expectedLeaseId: slot.leaseId, restoreLeased: deferred,
                now: now)
        }
        for run in ledger.listRuns(limit: 64, activeOnly: true) where run.status == .running {
            if run.conversationId.hasPrefix("pending-") {
                _ = observePendingBindElapsed(
                    runId: run.runId, createdAt: run.createdAt, now: now, isActive: false)
            }
            if !run.strategy.usesSlot {
                recordAskRunMonotonicActivity(runId: run.runId, wallProgressAt: now)
                if (now - (run.lastProgressAt ?? run.updatedAt)) >= 15.0 {
                    _ = try? ledger.mutateRun(run.runId) {
                        if $0.status == .running { $0.lastProgressAt = now }
                    }
                }
            }
        }
    }

    private func cancelOrphanedSlotRun(
        _ run: RunRecord, sid: String, now: Double, reason: String, partialSnapshot: String? = nil,
        report: inout BackgroundKeeperTickReport
    ) -> Bool {
        guard
            let cancelled = try? ledger.mutateRun(run.runId, {
                if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId {
                    $0.status = .cancelled
                    $0.elapsedSeconds = max($0.elapsedSeconds, max(0, now - $0.createdAt))
                    if let partialSnapshot { $0.partialSnapshotPath = partialSnapshot }
                    $0.errorReason = reason
                }
            }), cancelled.status == .cancelled
        else { return false }
        clearAsleepOrphanNotGenerating(runId: run.runId)
        report.reapedOrphanIds.append(run.runId)
        return true
    }

    private func verifySlotOwnedOrCancelOrphan(
        _ candidate: SlotLeaseRecord?, run: RunRecord, sid: String, now: Double,
        report: inout BackgroundKeeperTickReport
    ) -> Bool {
        if let candidate, Self.slotOwnsRun(candidate, run) { return true }
        let reassigned =
            candidate.map {
                $0.status != "idle" && $0.status != "releasing" && $0.runId != nil
                    && $0.runId != run.runId
            } ?? false
        let detail = reassigned ? "slot reassigned" : "slot released or idle"
        _ = cancelOrphanedSlotRun(
            run, sid: sid, now: now, reason: "Reaped orphaned slot run (\(detail)).",
            report: &report)
        return false
    }

    private func reconcileDetachedSlotBeforeOrphanReap(
        _ run: RunRecord, now: Double, report: inout BackgroundKeeperTickReport
    ) async -> Bool {
        guard
            let reconciled = try? await pollSingleRunOnce(
                run, verifyProfile: .none, checkAXNow: true, autoDrain: false)
        else { return false }
        if reconciled.status != .running {
            clearAsleepOrphanNotGenerating(runId: run.runId)
            Self.recordKeeperPollOutcome(reconciled, into: &report)
            return true
        }
        if reconciled.autoResumeCount > run.autoResumeCount
            || !StatusBeacon.matchesNormalizedNonce(run.runNonce, candidate: reconciled.runNonce)
        {
            clearAsleepOrphanNotGenerating(runId: run.runId)
            return true
        }
        guard reconciled.ignoredDomDoneCount > run.ignoredDomDoneCount,
            reconciled.autoResumeCount < max(0, reconciled.maxAutoResume),
            let resumed = try? await handleSlotInterruptionFailure(
                reconciled, reason: "orphan_stopped_without_status_beacon",
                forceNewConversation: false, wallElapsed: max(0, now - reconciled.createdAt),
                autoDrain: false),
            resumed.status != .running || resumed.autoResumeCount > reconciled.autoResumeCount
        else { return false }
        clearAsleepOrphanNotGenerating(runId: run.runId)
        Self.recordKeeperPollOutcome(resumed, into: &report)
        return true
    }

    private func inspectExpiredSlotOrphanIfDue(
        run: RunRecord, sid: String, rawSlot: SlotLeaseRecord, now: Double,
        report: inout BackgroundKeeperTickReport
    ) async {
        guard
            verifySlotOwnedOrCancelOrphan(
                rawSlot, run: run, sid: sid, now: now, report: &report)
        else { return }
        let slot = workspace.healWallClockLeaseIfNeeded(for: rawSlot, wallNow: now)
        guard let expiresAt = slot.expiresAt else { return }
        if workspace.isMonotonicLeaseActive(for: slot, at: now) {
            clearAsleepOrphanNotGenerating(runId: run.runId)
            return
        }
        let slotPath = run.folder ?? slot.path
        if Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now) {
            clearAsleepOrphanNotGenerating(runId: run.runId)
            if expiresAt - now < 300 {
                workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, now: now)
                _ = try? ledger.mutateRun(run.runId) {
                    if !$0.status.isTerminal { $0.lastProgressAt = now }
                }
            }
            return
        }
        if workspace.isWithinMonotonicPostExpiryGrace(for: slot, graceSeconds: 600, at: now) {
            return
        }
        guard now > expiresAt + 600 else { return }

        let liveCap = await driver.sessionExecutionCapability()
        guard liveCap.allowsUIAutomation else {
            workspace.renewSlotLease(
                slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
            return
        }
        let activeElapsed = workspace.activeLeaseElapsedSeconds(
            for: slot, wallNow: now, fallbackCreatedAt: run.createdAt)
        let activeConvId = !run.conversationId.isEmpty ? run.conversationId : (slot.convId ?? "")
        if activeElapsed < 10_800, !activeConvId.isEmpty {
            if activeConvId.hasPrefix("pending-") {
                _ = await withSerialUIIfAutomationAllowed {
                    await self.driver.dismissOrphanSidebarDeleteModals()
                }
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                return
            }
            guard
                let probe = await withSerialUIIfAutomationAllowed({
                    await self.driver.probeConversationGeneration(activeConvId)
                })
            else {
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                return
            }
            switch probe {
            case .generating:
                clearAsleepOrphanNotGenerating(runId: run.runId)
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: slot.leaseId,
                    ttlSec: WorkspaceEngine.defaultTTLSeconds, now: now)
                _ = try? ledger.mutateRun(run.runId) {
                    if !$0.status.isTerminal { $0.lastProgressAt = now }
                }
                return
            case .deferredForeground:
                clearAsleepOrphanNotGenerating(runId: run.runId)
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                return
            case .indeterminate(let reason):
                clearAsleepOrphanNotGenerating(runId: run.runId)
                if reason == "inline_approval_pending", !(await driver.isGeminiWindowFrontmost()),
                    await reconcileDetachedSlotBeforeOrphanReap(run, now: now, report: &report)
                {
                    return
                }
                _ = await withSerialUIIfAutomationAllowed {
                    await self.driver.dismissOrphanSidebarDeleteModals()
                }
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                return
            case .notGenerating:
                if recordAsleepOrphanNotGenerating(runId: run.runId) < 2 {
                    workspace.renewSlotLease(
                        slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                    return
                }
            }
        }
        let frontmost = await driver.isGeminiWindowFrontmost()
        if frontmost && activeElapsed < 10_800 {
            workspace.renewSlotLease(
                slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
            return
        }
        if !frontmost && activeElapsed < 10_800 && activeConvId.hasPrefix("c_"),
            await reconcileDetachedSlotBeforeOrphanReap(run, now: now, report: &report)
        {
            return
        }

        guard await uiActor.tryClaimHarvest(run.runId) else { return }
        defer { uiActor.releaseHarvestSync(run.runId) }
        guard
            verifySlotOwnedOrCancelOrphan(
                ledger.loadAllSlots().first { $0.slotId == sid }, run: run, sid: sid, now: now,
                report: &report)
        else { return }
        if let lateSt = workspace.readValidBeacon(
            slotPath: slotPath, expectedNonce: run.runNonce)?.status?.lowercased(),
            Self.terminalOrAttentionBeaconStatuses.contains(lateSt)
        {
            return
        }
        let initialConv =
            !run.conversationId.isEmpty
            ? run.conversationId
            : (ledger.loadAllSlots().first { $0.slotId == sid }?.convId ?? "")
        let stopOutcome: (stopped: Bool, convId: String) =
            frontmost
            ? (false, initialConv)
            : ((await withSerialUIIfAutomationAllowed {
                let cid = await self.resolvePendingSlotConversationLocked(run, slotId: sid)
                return (await self.driver.stopTurn(cid, allowUnminimize: false), cid)
            }) ?? (false, initialConv))
        let wsPath = slotPath.dirURL.appendingPathComponent("workspace", isDirectory: true).path
        let hasWork =
            (run.strategy == .slotGit && FileManager.default.fileExists(atPath: wsPath))
            || Self.slotOutputsContainAnyFile(slotPath: slotPath)
        let snap =
            hasWork
            ? ((try? await workspace.snapshotPartial(
                slotPath: slotPath, runId: run.runId, tag: "orphan")) ?? run.partialSnapshotPath)
            : run.partialSnapshotPath
        guard
            cancelOrphanedSlotRun(
                run, sid: sid, now: now, reason: "Reaped orphaned slot run (lease expired & inactive).",
                partialSnapshot: snap, report: &report),
            let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            Self.slotOwnsRun(rechecked, run)
        else { return }
        if stopOutcome.stopped, let releaseKey = rechecked.leaseId ?? run.leaseId {
            _ = try? workspace.releaseSlot(releaseKey, force: true)
        } else if !stopOutcome.stopped {
            _ = workspace.quarantineSlot(
                sid, expectedLeaseId: rechecked.leaseId, runId: run.runId,
                convId: stopOutcome.convId, now: now, ttlSec: WorkspaceEngine.quarantineRetrySeconds)
        }
    }

    private func drainQueuedRunsIntoReport(_ report: inout BackgroundKeeperTickReport) async {
        if !Task.isCancelled && ledger.queuedRunCount() > 0 && shouldAutoDrainProvider() {
            report.dequeuedIds.append(contentsOf: (await drainQueueIfPossible()).map(\.runId))
        }
    }

    private func pollBackgroundSidebarRunsWithUI(
        now: Double, report: inout BackgroundKeeperTickReport
    ) async {
        let sidebarRuns =
            ledger.listActiveRuns(strategy: .askImage)
            + ledger.listActiveRuns(strategy: .ask).filter(\.detach)
        guard !sidebarRuns.isEmpty else { return }
        guard
            let snap = await withSerialUIIfAutomationAllowed({
                await self.driver.readSidebarReadySnapshot()
            })
        else { return }
        for run in sidebarRuns where !Task.isCancelled {
            guard !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            let cid = run.conversationId
            let isStale = (now - (run.lastProgressAt ?? run.updatedAt)) >= 30.0
            guard
                cid.isEmpty || cid.hasPrefix("pending-") || snap.readyIds.contains(cid)
                    || snap.selectedId == cid || isStale,
                let updated = try? await pollSingleRunOnce(
                    run, verifyProfile: .none, checkAXNow: true, autoDrain: false)
            else { continue }
            if isStale && updated.status == .running && (now - run.createdAt) < 3600.0 {
                _ = try? ledger.mutateRun(run.runId) { $0.lastProgressAt = now }
            }
            if updated.status.isTerminal {
                if updated.strategy == .askImage {
                    _ = writeImageBatchManifestIfReady(
                        runs: [updated], outputDir: updated.batchOutputDir)
                } else if updated.strategy == .ask {
                    writeAskBatchOutputIfReady(for: updated)
                }
            }
            Self.recordKeeperPollOutcome(updated, into: &report)
        }
    }
}
