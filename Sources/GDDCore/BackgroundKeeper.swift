import Darwin
import Foundation
import os

extension ExecutionPipeline {
    private func makeSafeSidebarDeleteCheck() -> @Sendable (String) async -> Bool {
        { [self] cid in
            self.ledger.isManagedConversationSafeForGC(
                cid, inFlightHarvestRunIds: self.uiActor.inFlightHarvestRunIds())
        }
    }

    private func markSweepCleaned(_ sweep: SidebarSweepOutcome, at doneAt: Double) {
        for (ids, state) in [(sweep.deletedIds, "deleted"), (sweep.alreadyMissingIds, "missing")] {
            for cid in ids {
                ledger.markConversationSidebarCleaned(cid, state: state, at: doneAt)
            }
        }
    }

    public func runDiskSnapshotGC(now: Double? = nil, dryRun: Bool = false) async
        -> RunSnapshotGCResult?
    {
        let tickNow = now ?? nowProvider()
        let config = loadConfig().snapshotGC
        guard config.enabled else {
            if !dryRun && !Task.isCancelled { _ = ledger.pruneExpiredDatabaseRecords(now: tickNow) }
            return nil
        }
        var runsById: [String: RunRecord] = [:]
        for r in ledger.listRuns(limit: 10_000) + ledger.listRuns(limit: 10_000, activeOnly: true) {
            runsById[r.runId] = r
        }
        let activeLeased = Set(
            ledger.loadAllSlots().compactMap { $0.status != "idle" ? $0.runId : nil })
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
                        isCancelled: { cancelledFlag.withLock { $0 } }
                    )
                    if !dryRun && !cancelledFlag.withLock({ $0 }) {
                        let protected = activeLeased.union(inFlightHarvest).union(uiRef.inFlightHarvestRunIds())
                        _ = ledgerRef.pruneExpiredRunDirectories(
                            runsRoot: runsRoot,
                            now: tickNow,
                            protectedRunIds: protected,
                            isCancelled: { cancelledFlag.withLock { $0 } }
                        )
                    }
                    cont.resume(returning: res)
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
        }
    }

    public func runSidebarGC(_ request: SidebarGCRequest, now: Double? = nil) async -> SidebarGCResult {
        let tickNow = now ?? nowProvider()
        let config = loadConfig().sidebarGC
        let diskResult = await runDiskSnapshotGC(now: tickNow, dryRun: request.dryRun)
        let activeSlots = ledger.loadAllSlots().filter { $0.status != "idle" }
        let runs = ledger.listAllManagedSidebarRuns()
        let plan = SidebarGCPlanner.selectCandidates(
            runs: runs,
            now: tickNow,
            config: config,
            request: request,
            inFlightHarvestRunIds: uiActor.inFlightHarvestRunIds(),
            activeSlotRunIds: Set(activeSlots.compactMap(\.runId)),
            activeSlotConversationIds: Set(activeSlots.compactMap(\.convId))
        )
        guard !request.dryRun, !plan.candidates.isEmpty else {
            return SidebarGCResult(dryRun: request.dryRun, plan: plan, diskSnapshots: diskResult)
        }
        await driver.parkWindowOnStageIfEnabled()
        let allIds = plan.candidates.map(\.conversationId)
        let canDeleteNow = makeSafeSidebarDeleteCheck()
        var finalOutcome = SidebarSweepOutcome()
        var remaining = allIds
        for _ in 0..<64
        where !remaining.isEmpty && !Task.isCancelled
            && (request.limit.map { finalOutcome.deletedIds.count < $0 } ?? true)
        {
            let yieldedForWaiter = OSAllocatedUnfairLock(initialState: false)
            let sliceIds = remaining
            let sliceLimit = request.limit.map { max(1, $0 - finalOutcome.deletedIds.count) }
            guard
                let sweep = try? await uiActor.withSerialUI({
                    await self.driver.sweepManagedConversationsInSidebar(
                        targetIds: sliceIds,
                        allowScroll: true,
                        maxDeletes: sliceLimit,
                        canDelete: canDeleteNow,
                        shouldAbort: { [self] in
                            if Task.isCancelled { return true }
                            guard await self.uiActor.hasPendingSerialWaiters() else { return false }
                            yieldedForWaiter.withLock { $0 = true }
                            return true
                        }
                    )
                })
            else { break }
            let didYield = yieldedForWaiter.withLock { $0 }
            let doneAt = now ?? nowProvider()
            markSweepCleaned(sweep, at: doneAt)
            finalOutcome.deletedIds += sweep.deletedIds
            finalOutcome.alreadyMissingIds += sweep.alreadyMissingIds
            finalOutcome.notVisibleInSidebarIds += sweep.notVisibleInSidebarIds
            if !didYield {
                finalOutcome.failedOrYieldedIds += sweep.failedOrYieldedIds
            }
            guard didYield, !Task.isCancelled else { break }
            let settled = Set(sweep.deletedIds + sweep.alreadyMissingIds + sweep.notVisibleInSidebarIds)
            remaining = sliceIds.filter { !settled.contains($0) }
            await Task.yield()
        }
        let accounted = Set(finalOutcome.deletedIds)
            .union(finalOutcome.alreadyMissingIds)
            .union(finalOutcome.notVisibleInSidebarIds)
            .union(finalOutcome.failedOrYieldedIds)
        for cid in allIds where !accounted.contains(cid) {
            finalOutcome.failedOrYieldedIds.append(cid)
        }
        return SidebarGCResult(
            dryRun: false, plan: plan, outcome: finalOutcome, diskSnapshots: diskResult)
    }

    @discardableResult
    public func reapStaleRuns(
        staleAskSeconds: TimeInterval = 3600,
        now: Double = Date().timeIntervalSince1970
    ) -> [RunRecord] {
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
                    }),
                u.status == .cancelled
            else { return nil }
            return u
        }
    }

    public static func hasRecentSlotDiskActivity(
        slotPath: String,
        withinSeconds: TimeInterval = 600,
        now: Double = Date().timeIntervalSince1970,
        maxScannedEntries: Int = 2048
    ) -> Bool {
        let cutoff = now - max(1, withinSeconds)
        let root = URL(fileURLWithPath: slotPath, isDirectory: true)
        let skip = WorkspaceEngine.ignoredDirs
        func statNonSymlink(_ path: String) -> (fmt: mode_t, mtime: Double)? {
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return nil }
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            return (st.st_mode & S_IFMT, mtime)
        }
        if let beaconStat = statNonSymlink(root.appendingPathComponent("STATUS.json").path),
            beaconStat.fmt == S_IFREG && beaconStat.mtime >= cutoff
        {
            return true
        }

        func scanBFS(_ startDir: URL, budget: Int) -> Bool {
            guard budget > 0 else { return false }
            var queue: [(url: URL, depth: Int)] = [(startDir, 1)]
            var head = 0
            var scannedEntries = 0
            while head < queue.count && scannedEntries < budget {
                let (dir, depth) = queue[head]
                head += 1
                guard depth <= 10,
                    let items = try? FileManager.default.contentsOfDirectory(
                        at: dir, includingPropertiesForKeys: nil)
                else { continue }
                for item in items {
                    if scannedEntries >= budget { return false }
                    if skip.contains(item.lastPathComponent) { continue }
                    scannedEntries += 1
                    guard let info = statNonSymlink(item.path) else { continue }
                    if (info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff { return true }
                    if info.fmt == S_IFDIR && depth < 10 { queue.append((item, depth + 1)) }
                }
            }
            return false
        }

        let outputsBudget = max(32, min(256, max(1, maxScannedEntries)))
        if scanBFS(root.appendingPathComponent("outputs", isDirectory: true), budget: outputsBudget) {
            return true
        }
        let gitMarkers = [
            "workspace/.git/index", "workspace/.git/logs/HEAD", ".git/index", ".git/logs/HEAD",
        ]
        if gitMarkers.contains(where: {
            statNonSymlink(root.appendingPathComponent($0).path).map {
                $0.fmt == S_IFREG && $0.mtime >= cutoff
            } == true
        }) {
            return true
        }
        let packRootSkip = skip.union(["BRIEF.md", "STATUS.json", "inputs", "outputs", "workspace"])
        if let rootItems = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        {
            var rootScanned = 0
            for item in rootItems {
                if rootScanned >= 128 { break }
                if packRootSkip.contains(item.lastPathComponent) { continue }
                rootScanned += 1
                guard let info = statNonSymlink(item.path) else { continue }
                if (info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff { return true }
            }
        }
        return scanBFS(
            root.appendingPathComponent("workspace", isDirectory: true), budget: maxScannedEntries)
    }

    internal func refreshGraceProtectedLeases(now: Double = Date().timeIntervalSince1970) {
        for rawSlot in ledger.loadAllSlots() where rawSlot.status == "leased" {
            let slot = workspace.healWallClockLeaseIfNeeded(for: rawSlot, wallNow: now)
            guard let rid = slot.runId, let exp = slot.expiresAt, exp <= now,
                let run = ledger.getRun(rid),
                run.status == .running || run.status == .needsApproval, run.slotId == slot.slotId,
                Self.slotOwnsRun(slot, run)
            else { continue }
            let hasDisk = Self.hasRecentSlotDiskActivity(
                slotPath: run.folder ?? slot.path, withinSeconds: 600, now: now)
            let idleAge = max(0, now - (run.lastProgressAt ?? run.createdAt))
            let withinInitialGrace =
                now <= exp + 600 && idleAge <= WorkspaceEngine.defaultTTLSeconds + 600
            if run.status == .needsApproval || hasDisk || withinInitialGrace {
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
        var didMutateAny = false
        for qSlot in dueSlots {
            if Task.isCancelled { break }
            let qStart = qSlot.quarantinedAt ?? qSlot.acquiredAt ?? now
            let hitHardCap = (now - qStart) >= WorkspaceEngine.maxQuarantineDurationSeconds
            let convId = qSlot.convId ?? qSlot.runId.flatMap { ledger.getRun($0)?.conversationId } ?? ""
            let stopped: Bool
            if frontmost {
                if !hitHardCap { continue }
                stopped = false
            } else {
                stopped =
                    (try? await uiActor.withSerialUI {
                        await driver.stopTurn(convId, allowUnminimize: false)
                    }) ?? false
            }
            guard let live = ledger.loadAllSlots().first(where: { $0.slotId == qSlot.slotId }),
                live.status == "quarantined", live.leaseId == qSlot.leaseId
            else { continue }
            didMutateAny = true
            if stopped || hitHardCap {
                _ = try? workspace.releaseSlot(live.leaseId ?? live.slotId, force: true)
            } else {
                _ = workspace.quarantineSlot(
                    live.slotId,
                    expectedLeaseId: live.leaseId,
                    runId: live.runId,
                    convId: convId,
                    now: now,
                    ttlSec: WorkspaceEngine.quarantineRetrySeconds
                )
            }
        }
        return didMutateAny
    }

    public func tickBackgroundKeeper(now: Double = Date().timeIntervalSince1970) async
        -> BackgroundKeeperTickReport
    {
        let counts = Task.isCancelled ? (running: 0, queued: 0) : ledger.activeRunningAndQueuedCounts()
        if Task.isCancelled { return BackgroundKeeperTickReport(shortCircuited: true) }
        let cap = await driver.sessionExecutionCapability()
        let reconciledQuarantine =
            cap.allowsUIAutomation ? await reconcileExpiredQuarantinedSlots(now: now) : false
        let diskStats = await runPeriodicDiskSnapshotGCIfDue(now: now)
        let hasPendingApprovals = hasPendingApprovalRuns()
        let hasLeasedSlots =
            !cap.allowsUIAutomation
            && ledger.loadAllSlots().contains { $0.status == "leased" || $0.status == "acquiring" }
        if counts.running == 0 && counts.queued == 0 && !hasPendingApprovals && !hasLeasedSlots
            && (!reconciledQuarantine || ledger.queuedRunCount() == 0)
        {
            let didWork = reconciledQuarantine || diskStats.deletedCount > 0
            return BackgroundKeeperTickReport(
                shortCircuited: !didWork,
                diskSnapshotDeletedCount: diskStats.deletedCount,
                diskSnapshotReclaimedBytes: diskStats.reclaimedBytes
            )
        }
        var report = BackgroundKeeperTickReport(
            diskSnapshotDeletedCount: diskStats.deletedCount,
            diskSnapshotReclaimedBytes: diskStats.reclaimedBytes
        )
        guard cap.allowsUIAutomation else {
            if cap.allowsFileBusHarvest {
                await harvestFileBusOnlyRuns(hasPendingApprovals: hasPendingApprovals, report: &report)
            }
            freezeInactiveLeasesAndTimers(now: now)
            return report
        }

        if hasPendingApprovals {
            await pollPendingApprovalsWithUI(now: now, report: &report)
        }
        await pollActiveSlotsAndOrphansWithUI(now: now, report: &report)
        await drainQueuedRunsIntoReport(&report)
        if !Task.isCancelled {
            await pollBackgroundSidebarRunsWithUI(now: now, report: &report)
        }
        if !Task.isCancelled && cap.allowsStaleReap {
            report.reapedOrphanIds.append(
                contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
        }
        await drainQueuedRunsIntoReport(&report)
        return report
    }

    private func runPeriodicDiskSnapshotGCIfDue(
        now: Double
    ) async -> (deletedCount: Int, reclaimedBytes: UInt64) {
        let cfg = loadConfig()
        guard cfg.snapshotGC.enabled,
            await uiActor.canRunDiskSnapshotGC(
                now: now, intervalSeconds: cfg.snapshotGC.backgroundIntervalSeconds)
        else { return (0, 0) }
        await uiActor.recordDiskSnapshotGCCompleted(at: now)
        guard let snapRes = await runDiskSnapshotGC(now: now, dryRun: false) else { return (0, 0) }
        return (snapRes.deletedCount, snapRes.reclaimedBytes)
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

    private func cancelOrphanedSlotRun(
        _ run: RunRecord,
        sid: String,
        reason: String,
        partialSnapshot: String? = nil,
        report: inout BackgroundKeeperTickReport
    ) -> Bool {
        guard
            let cancelled = try? ledger.mutateRun(
                run.runId,
                {
                    if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId {
                        $0.status = .cancelled
                        if let partialSnapshot { $0.partialSnapshotPath = partialSnapshot }
                        $0.errorReason = reason
                    }
                }),
            cancelled.status == .cancelled
        else { return false }
        clearAsleepOrphanNotGenerating(runId: run.runId)
        report.reapedOrphanIds.append(run.runId)
        return true
    }

    private func harvestPendingApprovalBeaconIfReady(
        _ approvalRun: RunRecord, report: inout BackgroundKeeperTickReport
    ) async -> Bool {
        guard approvalRun.strategy.usesSlot,
            let slotPath = approvalRun.folder,
            let st = workspace.readValidBeacon(
                slotPath: slotPath, expectedNonce: approvalRun.runNonce)?.status?.lowercased(),
            st == "done" || st == "failed"
        else { return false }
        if let updated = try? await pollSingleRunOnce(
            approvalRun, verifyProfile: .none, checkAXNow: false, autoDrain: false)
        {
            Self.recordKeeperPollOutcome(updated, into: &report)
        }
        return true
    }

    private func harvestActiveSlotBeaconIfReady(
        _ run: RunRecord,
        allowDeferredRework: Bool,
        report: inout BackgroundKeeperTickReport
    ) async -> Bool {
        if !allowDeferredRework && Self.isDeferredVerifyReworkPending(run) { return false }
        guard let slotPath = run.folder,
            let st = workspace.readValidBeacon(
                slotPath: slotPath, expectedNonce: run.runNonce)?.status?.lowercased(),
            ["done", "failed", "needs_approval", "blocked"].contains(st)
        else { return false }
        if let updated = try? await pollSingleRunOnce(
            run, verifyProfile: .none, checkAXNow: false, autoDrain: false)
        {
            Self.recordKeeperPollOutcome(updated, into: &report)
        }
        return true
    }

    private func harvestFileBusOnlyRuns(
        hasPendingApprovals: Bool, report: inout BackgroundKeeperTickReport
    ) async {
        if hasPendingApprovals {
            for approvalRun in ledger.listPendingApprovalRuns(limit: 16) {
                if Task.isCancelled { break }
                guard approvalRun.status == .needsApproval,
                    !(await uiActor.isHarvestInFlight(approvalRun.runId))
                else { continue }
                _ = await harvestPendingApprovalBeaconIfReady(approvalRun, report: &report)
            }
        }
        for run in ledger.listActiveSlotRuns(limit: 24) {
            if Task.isCancelled { break }
            guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            _ = await harvestActiveSlotBeaconIfReady(run, allowDeferredRework: false, report: &report)
        }
    }

    private func freezeInactiveLeasesAndTimers(now: Double) {
        for slot in ledger.loadAllSlots() where ["leased", "acquiring", "harvested"].contains(slot.status) {
            guard let rid = slot.runId, let liveRun = ledger.getRun(rid),
                liveRun.status == .running || liveRun.status == .needsApproval,
                Self.slotOwnsRun(slot, liveRun)
            else { continue }
            let deferred = Self.isDeferredVerifyReworkPending(liveRun)
            guard slot.status != "harvested" || deferred else { continue }
            renewInactiveSlotLease(
                slotId: slot.slotId, expectedLeaseId: slot.leaseId, restoreLeased: deferred, now: now)
        }
        for activeRun in ledger.listRuns(limit: 64, activeOnly: true) where activeRun.status == .running {
            if activeRun.conversationId.hasPrefix("pending-") {
                _ = observePendingBindElapsed(
                    runId: activeRun.runId, createdAt: activeRun.createdAt, now: now, isActive: false)
            }
            if !activeRun.strategy.usesSlot,
                (now - (activeRun.lastProgressAt ?? activeRun.updatedAt)) >= 15.0
            {
                _ = try? ledger.mutateRun(activeRun.runId) {
                    if $0.status == .running { $0.lastProgressAt = now }
                }
            }
        }
    }

    private func pollPendingApprovalsWithUI(
        now: Double, report: inout BackgroundKeeperTickReport
    ) async {
        let frontmostForApproval = await driver.isGeminiWindowFrontmost()
        for approvalRun in ledger.listPendingApprovalRuns(limit: 16) {
            if Task.isCancelled { break }
            guard approvalRun.status == .needsApproval,
                !(await uiActor.isHarvestInFlight(approvalRun.runId))
            else { continue }
            if await harvestPendingApprovalBeaconIfReady(approvalRun, report: &report) { continue }
            guard !frontmostForApproval,
                (now - (approvalRun.lastProgressAt ?? approvalRun.updatedAt)) >= 30.0
            else { continue }
            if let updated = try? await pollSingleRunOnce(
                approvalRun, verifyProfile: .none, checkAXNow: true, autoDrain: false)
            {
                if updated.status == .needsApproval {
                    _ = try? ledger.mutateRun(approvalRun.runId) { $0.lastProgressAt = now }
                }
                Self.recordKeeperPollOutcome(updated, into: &report)
            }
        }
    }

    private func pollActiveSlotsAndOrphansWithUI(
        now: Double, report: inout BackgroundKeeperTickReport
    ) async {
        for run in ledger.listActiveSlotRuns(limit: 24) {
            if Task.isCancelled { break }
            guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            if await harvestActiveSlotBeaconIfReady(run, allowDeferredRework: true, report: &report) {
                clearAsleepOrphanNotGenerating(runId: run.runId)
                continue
            }
            guard let sid = run.slotId,
                let rawSlot = ledger.loadAllSlots().first(where: { $0.slotId == sid })
            else { continue }
            await inspectExpiredSlotOrphanIfDue(
                run: run, sid: sid, rawSlot: rawSlot, now: now, report: &report)
        }
    }

    private func verifySlotOwnedOrCancelOrphan(
        _ candidate: SlotLeaseRecord?,
        run: RunRecord,
        sid: String,
        report: inout BackgroundKeeperTickReport
    ) -> Bool {
        if let candidate, Self.slotOwnsRun(candidate, run) { return true }
        _ = cancelOrphanedSlotRun(
            run, sid: sid, reason: "Reaped orphaned slot run (slot reassigned).", report: &report)
        return false
    }

    private func inspectExpiredSlotOrphanIfDue(
        run: RunRecord,
        sid: String,
        rawSlot: SlotLeaseRecord,
        now: Double,
        report: inout BackgroundKeeperTickReport
    ) async {
        guard verifySlotOwnedOrCancelOrphan(rawSlot, run: run, sid: sid, report: &report) else { return }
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
        guard now > expiresAt + 600 else { return }

        let liveCap = await driver.sessionExecutionCapability()
        guard liveCap.allowsUIAutomation else {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
            return
        }
        let activeElapsed = workspace.activeLeaseElapsedSeconds(
            for: slot, wallNow: now, fallbackCreatedAt: run.createdAt)
        let activeConvId = !run.conversationId.isEmpty ? run.conversationId : (slot.convId ?? "")
        if activeElapsed < 10_800, !activeConvId.isEmpty {
            let shouldProceedToReap = await probeOrphanConversationBeforeReap(
                run: run, sid: sid, slot: slot, activeConvId: activeConvId,
                liveCap: liveCap, now: now)
            guard shouldProceedToReap else { return }
        }
        let frontmostForReap = await driver.isGeminiWindowFrontmost()
        if frontmostForReap && activeElapsed < 10_800 { return }
        await reapConfirmedOrphanSlotRun(
            run: run, sid: sid, slotPath: slotPath, frontmostForReap: frontmostForReap,
            now: now, report: &report)
    }

    private func probeOrphanConversationBeforeReap(
        run: RunRecord,
        sid: String,
        slot: SlotLeaseRecord,
        activeConvId: String,
        liveCap: SessionExecutionCapability,
        now: Double
    ) async -> Bool {
        if activeConvId.hasPrefix("pending-") {
            _ = try? await uiActor.withSerialUI { await driver.dismissOrphanSidebarDeleteModals() }
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
            return false
        }
        let probe =
            (try? await uiActor.withSerialUI { await driver.probeConversationGeneration(activeConvId) })
            ?? .indeterminate(reason: "serial_ui_interrupted")
        switch probe {
        case .generating:
            clearAsleepOrphanNotGenerating(runId: run.runId)
            workspace.renewSlotLease(
                slotId: sid, expectedLeaseId: slot.leaseId,
                ttlSec: WorkspaceEngine.defaultTTLSeconds, now: now)
            _ = try? ledger.mutateRun(run.runId) {
                if !$0.status.isTerminal { $0.lastProgressAt = now }
            }
            return false
        case .deferredForeground:
            clearAsleepOrphanNotGenerating(runId: run.runId)
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
            return false
        case .indeterminate:
            clearAsleepOrphanNotGenerating(runId: run.runId)
            _ = try? await uiActor.withSerialUI { await driver.dismissOrphanSidebarDeleteModals() }
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
            return false
        case .notGenerating:
            if liveCap.interactiveState == .displayAsleepUnlocked {
                let consecutive = recordAsleepOrphanNotGenerating(runId: run.runId)
                if consecutive < 2 {
                    workspace.renewSlotLease(
                        slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                    return false
                }
            } else {
                clearAsleepOrphanNotGenerating(runId: run.runId)
            }
            return true
        }
    }

    private func reapConfirmedOrphanSlotRun(
        run: RunRecord,
        sid: String,
        slotPath: String,
        frontmostForReap: Bool,
        now: Double,
        report: inout BackgroundKeeperTickReport
    ) async {
        guard await uiActor.tryClaimHarvest(run.runId) else { return }
        defer { uiActor.releaseHarvestSync(run.runId) }
        guard verifySlotOwnedOrCancelOrphan(
            ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            run: run, sid: sid, report: &report)
        else { return }
        if let lateStatus = workspace.readValidBeacon(
            slotPath: slotPath, expectedNonce: run.runNonce)?.status?.lowercased(),
            ["done", "failed", "needs_approval", "blocked"].contains(lateStatus)
        {
            return
        }
        let liveSlotBeforeReap = ledger.loadAllSlots().first(where: { $0.slotId == sid })
        let initialReapConvId =
            !run.conversationId.isEmpty ? run.conversationId : (liveSlotBeforeReap?.convId ?? "")
        let stopOutcome: (stopped: Bool, convId: String) =
            if frontmostForReap {
                (false, initialReapConvId)
            } else {
                (try? await uiActor.withSerialUI {
                    let resolvedId = await self.resolvePendingSlotConversationLocked(run, slotId: sid)
                    return (await self.driver.stopTurn(resolvedId, allowUnminimize: false), resolvedId)
                }) ?? (false, initialReapConvId)
            }
        let wsPath = URL(fileURLWithPath: slotPath, isDirectory: true)
            .appendingPathComponent("workspace", isDirectory: true).path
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
                run,
                sid: sid,
                reason: "Reaped orphaned slot run (lease expired & inactive).",
                partialSnapshot: snap,
                report: &report),
            let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            Self.slotOwnsRun(rechecked, run)
        else { return }
        if stopOutcome.stopped {
            if let releaseKey = rechecked.leaseId ?? run.leaseId {
                _ = try? workspace.releaseSlot(releaseKey, force: true)
            }
        } else {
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
        let snap =
            (try? await uiActor.withSerialUI { await driver.readSidebarReadySnapshot() })
            ?? SidebarReadySnapshot()
        for run in sidebarRuns {
            if Task.isCancelled { break }
            guard !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            let convId = run.conversationId
            let isPending = convId.isEmpty || convId.hasPrefix("pending-")
            let lastTouch = run.lastProgressAt ?? run.updatedAt
            let isStale = (now - lastTouch) >= 30.0
            guard isPending || snap.readyIds.contains(convId) || snap.selectedId == convId || isStale else {
                continue
            }
            guard
                let updated = try? await pollSingleRunOnce(
                    run, verifyProfile: .none, checkAXNow: true, autoDrain: false)
            else { continue }
            if isStale && updated.status == .running && (now - run.createdAt) < 3600.0 {
                _ = try? ledger.mutateRun(run.runId) { $0.lastProgressAt = now }
            }
            if updated.status.isTerminal {
                if updated.strategy == .askImage {
                    _ = writeImageBatchManifestIfReady(runs: [updated], outputDir: updated.batchOutputDir)
                } else if updated.strategy == .ask {
                    writeAskBatchOutputIfReady(for: updated)
                }
            }
            Self.recordKeeperPollOutcome(updated, into: &report)
        }
    }
}
