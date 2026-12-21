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
        let sessionState = await driver.sessionInteractiveState()
        let isSessionActive = (sessionState == .active)
        let cfg = loadConfig()
        let reconciledQuarantine =
            isSessionActive ? await reconcileExpiredQuarantinedSlots(now: now) : false
        var diskDeletedCount = 0
        var diskReclaimedBytes: UInt64 = 0
        if cfg.snapshotGC.enabled,
            await uiActor.canRunDiskSnapshotGC(
                now: now, intervalSeconds: cfg.snapshotGC.backgroundIntervalSeconds)
        {
            await uiActor.recordDiskSnapshotGCCompleted(at: now)
            if let snapRes = await runDiskSnapshotGC(now: now, dryRun: false) {
                diskDeletedCount = snapRes.deletedCount
                diskReclaimedBytes = snapRes.reclaimedBytes
            }
        }
        let hasPendingApprovals = hasPendingApprovalRuns()
        let hasLeasedSlots =
            !isSessionActive
            && ledger.loadAllSlots().contains { $0.status == "leased" || $0.status == "acquiring" }
        if counts.running == 0 && counts.queued == 0 && !hasPendingApprovals && !hasLeasedSlots
            && (!reconciledQuarantine || ledger.queuedRunCount() == 0)
        {
            let didWork = reconciledQuarantine || diskDeletedCount > 0
            return BackgroundKeeperTickReport(
                shortCircuited: !didWork,
                diskSnapshotDeletedCount: diskDeletedCount,
                diskSnapshotReclaimedBytes: diskReclaimedBytes
            )
        }
        var report = BackgroundKeeperTickReport(
            diskSnapshotDeletedCount: diskDeletedCount,
            diskSnapshotReclaimedBytes: diskReclaimedBytes
        )
        func recordPollOutcome(_ updated: RunRecord) {
            if updated.status == .done && updated.deliveryState == .pendingDelivery {
                report.harvestedIds.append(updated.runId)
            } else if updated.status == .needsApproval {
                report.approvalIds.append(updated.runId)
            } else if updated.status == .failed {
                report.failedIds.append(updated.runId)
            }
        }
        func cancelOrphanedSlotRun(
            _ run: RunRecord, sid: String, reason: String, partialSnapshot: String? = nil
        ) -> Bool {
            guard
                let c = try? ledger.mutateRun(
                    run.runId,
                    {
                        if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId {
                            $0.status = .cancelled
                            if let partialSnapshot { $0.partialSnapshotPath = partialSnapshot }
                            $0.errorReason = reason
                        }
                    }),
                c.status == .cancelled
            else { return false }
            report.reapedOrphanIds.append(run.runId)
            return true
        }
        if !isSessionActive {
            if hasPendingApprovals {
                for approvalRun in ledger.listPendingApprovalRuns(limit: 16) {
                    if Task.isCancelled { break }
                    guard approvalRun.status == .needsApproval,
                        !(await uiActor.isHarvestInFlight(approvalRun.runId)),
                        approvalRun.strategy.usesSlot, let slotPath = approvalRun.folder,
                        let st = workspace.readValidBeacon(
                            slotPath: slotPath, expectedNonce: approvalRun.runNonce)?
                            .status?.lowercased(),
                        ["done", "failed"].contains(st)
                    else { continue }
                    if let u = try? await pollSingleRunOnce(
                        approvalRun, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                    {
                        recordPollOutcome(u)
                    }
                }
            }
            for run in ledger.listActiveSlotRuns(limit: 24) {
                if Task.isCancelled { break }
                guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else {
                    continue
                }
                if let slotPath = run.folder,
                    let st = workspace.readValidBeacon(
                        slotPath: slotPath, expectedNonce: run.runNonce)?.status?.lowercased(),
                    ["done", "failed", "needs_approval", "blocked"].contains(st)
                {
                    if let u = try? await pollSingleRunOnce(
                        run, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                    {
                        recordPollOutcome(u)
                    }
                }
            }
            for slot in ledger.loadAllSlots()
            where slot.status == "leased" || slot.status == "acquiring" {
                guard let rid = slot.runId, let liveRun = ledger.getRun(rid),
                    liveRun.status == .running || liveRun.status == .needsApproval,
                    Self.slotOwnsRun(slot, liveRun)
                else { continue }
                workspace.renewSlotLease(slotId: slot.slotId, expectedLeaseId: slot.leaseId, now: now)
            }
            for activeRun in ledger.listRuns(limit: 64, activeOnly: true)
            where activeRun.status == .running && activeRun.conversationId.hasPrefix("pending-") {
                _ = observePendingBindElapsed(
                    runId: activeRun.runId, createdAt: activeRun.createdAt, now: now, isActive: false)
            }
            return report
        }
        if hasPendingApprovals {
            let frontmostForApproval = await driver.isGeminiWindowFrontmost()
            for approvalRun in ledger.listPendingApprovalRuns(limit: 16) {
                if Task.isCancelled { break }
                guard approvalRun.status == .needsApproval,
                    !(await uiActor.isHarvestInFlight(approvalRun.runId))
                else { continue }
                if approvalRun.strategy.usesSlot, let slotPath = approvalRun.folder,
                    let st = workspace.readValidBeacon(
                        slotPath: slotPath, expectedNonce: approvalRun.runNonce)?
                        .status?.lowercased(),
                    ["done", "failed"].contains(st)
                {
                    if let u = try? await pollSingleRunOnce(
                        approvalRun, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                    {
                        recordPollOutcome(u)
                    }
                    continue
                }
                guard !frontmostForApproval,
                    (now - (approvalRun.lastProgressAt ?? approvalRun.updatedAt)) >= 30.0
                else { continue }
                if let u = try? await pollSingleRunOnce(
                    approvalRun, verifyProfile: .none, checkAXNow: true, autoDrain: false)
                {
                    if u.status == .needsApproval {
                        _ = try? ledger.mutateRun(approvalRun.runId) { $0.lastProgressAt = now }
                    }
                    recordPollOutcome(u)
                }
            }
        }
        for run in ledger.listActiveSlotRuns(limit: 24) {
            if Task.isCancelled { break }
            guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            if let slotPath = run.folder,
                let st = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: run.runNonce)?.status?
                    .lowercased(),
                ["done", "failed", "needs_approval", "blocked"].contains(st)
            {
                if let u = try? await pollSingleRunOnce(
                    run, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                {
                    recordPollOutcome(u)
                }
                continue
            }
            guard let sid = run.slotId,
                let rawSlot = ledger.loadAllSlots().first(where: { $0.slotId == sid })
            else {
                continue
            }
            func verifyOwned(_ candidate: SlotLeaseRecord?) -> Bool {
                if let candidate, Self.slotOwnsRun(candidate, run) { return true }
                _ = cancelOrphanedSlotRun(
                    run, sid: sid, reason: "Reaped orphaned slot run (slot reassigned).")
                return false
            }
            guard verifyOwned(rawSlot) else { continue }
            let slot = workspace.healWallClockLeaseIfNeeded(for: rawSlot, wallNow: now)
            guard let expiresAt = slot.expiresAt else { continue }
            if workspace.isMonotonicLeaseActive(for: slot, at: now) {
                continue
            }
            let slotPath = run.folder ?? slot.path
            let hasDiskActivity = Self.hasRecentSlotDiskActivity(
                slotPath: slotPath, withinSeconds: 600, now: now)
            if hasDiskActivity {
                if expiresAt - now < 300 {
                    workspace.renewSlotLease(slotId: sid, expectedLeaseId: slot.leaseId, now: now)
                    _ = try? ledger.mutateRun(run.runId) {
                        if !$0.status.isTerminal { $0.lastProgressAt = now }
                    }
                }
                continue
            }
            if now <= expiresAt + 600 {
                continue
            }
            let activeElapsed = workspace.activeLeaseElapsedSeconds(
                for: slot, wallNow: now, fallbackCreatedAt: run.createdAt)
            let activeConvId = !run.conversationId.isEmpty ? run.conversationId : (slot.convId ?? "")
            if activeElapsed < 10_800, !activeConvId.isEmpty {
                if activeConvId.hasPrefix("pending-") {
                    _ = try? await uiActor.withSerialUI {
                        await driver.dismissOrphanSidebarDeleteModals()
                    }
                    workspace.renewSlotLease(
                        slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                    continue
                }
                let probe =
                    (try? await uiActor.withSerialUI {
                        await driver.probeConversationGeneration(activeConvId)
                    })
                    ?? .indeterminate(reason: "serial_ui_interrupted")
                switch probe {
                case .generating:
                    workspace.renewSlotLease(
                        slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: WorkspaceEngine.defaultTTLSeconds,
                        now: now)
                    _ = try? ledger.mutateRun(run.runId) {
                        if !$0.status.isTerminal { $0.lastProgressAt = now }
                    }
                    continue
                case .deferredForeground:
                    workspace.renewSlotLease(
                        slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                    continue
                case .indeterminate:
                    _ = try? await uiActor.withSerialUI {
                        await driver.dismissOrphanSidebarDeleteModals()
                    }
                    workspace.renewSlotLease(
                        slotId: sid, expectedLeaseId: slot.leaseId, ttlSec: 300, now: now)
                    continue
                case .notGenerating:
                    break
                }
            }
            let frontmostForReap = await driver.isGeminiWindowFrontmost()
            if frontmostForReap && activeElapsed < 10_800 {
                continue
            }
            guard await uiActor.tryClaimHarvest(run.runId) else { continue }
            defer { uiActor.releaseHarvestSync(run.runId) }
            guard verifyOwned(ledger.loadAllSlots().first(where: { $0.slotId == sid })) else { continue }
            if let lateStatus = workspace.readValidBeacon(
                slotPath: slotPath, expectedNonce: run.runNonce)?.status?
                .lowercased(),
                ["done", "failed", "needs_approval", "blocked"].contains(lateStatus)
            {
                continue
            }
            let liveSlotBeforeReap = ledger.loadAllSlots().first(where: { $0.slotId == sid })
            let initialReapConvId =
                !run.conversationId.isEmpty ? run.conversationId : (liveSlotBeforeReap?.convId ?? "")
            let stopOutcome: (stopped: Bool, convId: String)
            if frontmostForReap {
                stopOutcome = (false, initialReapConvId)
            } else {
                stopOutcome =
                    (try? await uiActor.withSerialUI {
                        var resolvedId = initialReapConvId
                        if resolvedId.hasPrefix("pending-") {
                            let knownIds = self.ledger.allKnownManagedConversationIds(excludingRunId: run.runId)
                                .union(
                                    self.workspace.slotStatus().filter { $0.runId != run.runId }.compactMap(\.convId)
                                        .filter { !$0.isEmpty && !$0.hasPrefix("pending-") }
                                )
                            if let resolved = try? await self.driver.resolvePendingConversation(
                                run.conversationRef, knownExistingConversationIds: knownIds
                            ), !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") {
                                resolvedId = resolved.id
                                self.workspace.bindConversation(slotId: sid, convId: resolved.id)
                                _ = try? self.ledger.mutateRun(run.runId) { $0.conversationId = resolved.id }
                            }
                        }
                        let ok = await self.driver.stopTurn(resolvedId, allowUnminimize: false)
                        return (ok, resolvedId)
                    }) ?? (false, initialReapConvId)
            }
            let stopped = stopOutcome.stopped
            let reapConvId = stopOutcome.convId
            let wsPath = URL(fileURLWithPath: slotPath, isDirectory: true)
                .appendingPathComponent("workspace", isDirectory: true).path
            let wsExists = FileManager.default.fileExists(atPath: wsPath)
            let snap =
                ((run.strategy == .slotGit && wsExists)
                    || Self.slotOutputsContainAnyFile(slotPath: slotPath))
                ? ((try? await workspace.snapshotPartial(
                    slotPath: slotPath, runId: run.runId, tag: "orphan"))
                    ?? run.partialSnapshotPath)
                : run.partialSnapshotPath
            if cancelOrphanedSlotRun(
                run, sid: sid, reason: "Reaped orphaned slot run (lease expired & inactive).",
                partialSnapshot: snap),
                let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
                Self.slotOwnsRun(rechecked, run)
            {
                if stopped {
                    if let releaseKey = rechecked.leaseId ?? run.leaseId {
                        _ = try? workspace.releaseSlot(releaseKey, force: true)
                    }
                } else {
                    _ = workspace.quarantineSlot(
                        sid,
                        expectedLeaseId: rechecked.leaseId,
                        runId: run.runId,
                        convId: reapConvId,
                        now: now,
                        ttlSec: WorkspaceEngine.quarantineRetrySeconds
                    )
                }
            }
        }
        if !Task.isCancelled {
            report.reapedOrphanIds.append(
                contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
        }
        func drainQueuedIfReady() async {
            if !Task.isCancelled && ledger.queuedRunCount() > 0 && shouldAutoDrainProvider() {
                report.dequeuedIds.append(contentsOf: (await drainQueueIfPossible()).map(\.runId))
            }
        }
        await drainQueuedIfReady()
        if !Task.isCancelled {
            let sidebarRuns =
                ledger.listActiveRuns(strategy: .askImage)
                + ledger.listActiveRuns(strategy: .ask).filter(\.detach)
            if !sidebarRuns.isEmpty {
                let snap =
                    (try? await uiActor.withSerialUI { await driver.readSidebarReadySnapshot() })
                    ?? SidebarReadySnapshot()
                for run in sidebarRuns {
                    if Task.isCancelled { break }
                    guard !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
                    let convId = run.conversationId
                    let isPending = convId.isEmpty || convId.hasPrefix("pending-")
                    let isStale =
                        (now - (run.lastProgressAt ?? run.updatedAt)) >= 30.0 && (now - run.createdAt) < 3600.0
                    guard isPending || snap.readyIds.contains(convId) || snap.selectedId == convId || isStale
                    else {
                        continue
                    }
                    if let u = try? await pollSingleRunOnce(
                        run, verifyProfile: .none, checkAXNow: true, autoDrain: false)
                    {
                        if isStale && u.status == .running {
                            _ = try? ledger.mutateRun(run.runId) { $0.lastProgressAt = now }
                        }
                        if u.status.isTerminal {
                            if u.strategy == .askImage {
                                _ = writeImageBatchManifestIfReady(runs: [u], outputDir: u.batchOutputDir)
                            } else if u.strategy == .ask {
                                writeAskBatchOutputIfReady(for: u)
                            }
                        }
                        recordPollOutcome(u)
                    }
                }
            }
        }
        await drainQueuedIfReady()
        return report
    }
}
