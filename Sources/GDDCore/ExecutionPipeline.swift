import Darwin
import Foundation
import os

public struct BatchWaitResult: Sendable, Equatable {
    public var runs: [RunRecord]
    public var completedIds: [String]
    public var stillRunningIds: [String]
    public var approvalRuns: [RunRecord]

    public init(runs: [RunRecord], completedIds: [String], stillRunningIds: [String], approvalRuns: [RunRecord]) {
        (self.runs, self.completedIds, self.stillRunningIds, self.approvalRuns) = (runs, completedIds, stillRunningIds, approvalRuns)
    }
}

public struct BackgroundKeeperTickReport: Sendable, Equatable {
    public var shortCircuited: Bool
    public var harvestedIds, approvalIds, failedIds, reapedOrphanIds, dequeuedIds: [String]

    public init(
        shortCircuited: Bool = false, harvestedIds: [String] = [], approvalIds: [String] = [],
        failedIds: [String] = [], reapedOrphanIds: [String] = [], dequeuedIds: [String] = []
    ) {
        self.shortCircuited = shortCircuited
        (self.harvestedIds, self.approvalIds, self.failedIds) = (harvestedIds, approvalIds, failedIds)
        (self.reapedOrphanIds, self.dequeuedIds) = (reapedOrphanIds, dequeuedIds)
    }
}

/// Non-reentrant in-memory serial UI scheduler serializing Accessibility & submission critical sections
/// inside the single resident `GDDEngine`.
public actor UIActor {
    private var isBusy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private nonisolated let harvestLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private nonisolated let writeGuardHooks = OSAllocatedUnfairLock<(begin: (@Sendable () -> Void)?, end: (@Sendable () -> Void)?)>(initialState: (nil, nil))
    private var pendingUnreadConvIds: [String] = []
    private var pendingAutoDeleteAskConvIds: Set<String> = []
    private var isFlushingUnread = false

    public init() {}

    public nonisolated func installAtomicWriteHooks(
        begin: @escaping @Sendable () -> Void,
        end: @escaping @Sendable () -> Void
    ) {
        writeGuardHooks.withLock { $0 = (begin, end) }
    }

    /// Shields disk/Git harvest & queue-drain transactions from parent waiter cancellation while counting `atomicWriteInFlight`.
    public nonisolated func runNonCancellableAtomicWrite<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let hooks = writeGuardHooks.withLock { $0 }
        hooks.begin?()
        defer { hooks.end?() }
        return try await Task(priority: .userInitiated) {
            try await operation()
        }.value
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: idx)
            entry.continuation.resume(returning: false)
        }
    }

    private func releaseSerialLock() {
        if waiters.isEmpty {
            isBusy = false
        } else {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
        }
    }

    /// Executes `operation` with strict FIFO mutual exclusion across suspension points and cancellable waiting.
    public func withSerialUI<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if isBusy {
            let waiterId = UUID()
            let acquired: Bool = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        cont.resume(returning: false)
                    } else {
                        waiters.append((id: waiterId, continuation: cont))
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterId) }
            }
            guard acquired else { throw CancellationError() }
        } else {
            isBusy = true
        }
        defer {
            releaseSerialLock()
        }
        try Task.checkCancellation()
        return try await operation()
    }

    public func tryClaimHarvest(_ runId: String) -> Bool {
        harvestLock.withLock { $0.insert(runId).inserted }
    }

    public func releaseHarvest(_ runId: String) {
        _ = harvestLock.withLock { $0.remove(runId) }
    }

    public nonisolated func releaseHarvestSync(_ runId: String) {
        _ = harvestLock.withLock { $0.remove(runId) }
    }

    public func isHarvestInFlight(_ runId: String) -> Bool {
        harvestLock.withLock { $0.contains(runId) }
    }

    public func enqueuePostCompletionSidebarCleanup(convId: String, autoDeleteManagedAsk: Bool = false) {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-"), !clean.hasPrefix("ephemeral-") else { return }
        if !pendingUnreadConvIds.contains(clean) {
            pendingUnreadConvIds.append(clean)
        }
        if autoDeleteManagedAsk {
            pendingAutoDeleteAskConvIds.insert(clean)
        }
    }

    public func pendingUnreadConversationIds() -> [String] {
        pendingUnreadConvIds
    }

    public func tryBeginUnreadFlush() -> Bool {
        guard !isFlushingUnread, !pendingUnreadConvIds.isEmpty else { return false }
        isFlushingUnread = true
        return true
    }

    public func drainPendingSidebarCleanupBatch() -> [(convId: String, autoDeleteAsk: Bool)] {
        let ids = pendingUnreadConvIds
        let deletes = pendingAutoDeleteAskConvIds
        pendingUnreadConvIds.removeAll()
        pendingAutoDeleteAskConvIds.removeAll()
        return ids.map { ($0, deletes.contains($0)) }
    }

    public func requeueDeferredSidebarCleanup(_ items: [(convId: String, autoDeleteAsk: Bool)]) {
        for item in items.reversed() {
            if !pendingUnreadConvIds.contains(item.convId) {
                pendingUnreadConvIds.insert(item.convId, at: 0)
            }
            if item.autoDeleteAsk {
                pendingAutoDeleteAskConvIds.insert(item.convId)
            }
        }
    }

    public func endUnreadFlush() {
        isFlushingUnread = false
    }
}

/// Single-engine execution pipeline for Ask, Task, and isolated 6-slot runs:
/// - In-memory `UIActor` serial UI ignition -> parallel execution across 1..6 authorized slots
/// - Single `DeliveryState` (`.running` -> `.pendingDelivery` -> `.delivered`) state machine
/// - Asynchronous post-harvest sidebar unread blue-dot clearing with 5 anti-disturbance guardrails
/// - Anti-cross-talk enforcement: concurrent / blind-review Ask runs force persistent sidebar conversations
public struct ExecutionPipeline: Sendable {
    public let driver: any GeminiDriving
    public let uiActor: UIActor
    public let ledger: LedgerStore
    public let workspace: WorkspaceEngine
    public let apiClient: ApiMediaClient
    public let pollIntervalNanoseconds: UInt64
    public let relayRetryDelayNanoseconds: UInt64
    public let deadlineOverrideSeconds: TimeInterval?
    public let progressHeartbeatSeconds: TimeInterval?
    public let maxIgnoredDomDoneChecks: Int
    public let pendingConversationTimeoutSeconds: TimeInterval
    public let unreadVerifyDelayNanoseconds: UInt64
    public let environmentProvider: @Sendable () -> [String: String]

    public init(
        driver: any GeminiDriving,
        uiActor: UIActor = UIActor(),
        ledger: LedgerStore,
        workspace: WorkspaceEngine? = nil,
        apiClient: ApiMediaClient = ApiMediaClient(),
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        relayRetryDelayNanoseconds: UInt64 = 350_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil,
        maxIgnoredDomDoneChecks: Int = 3,
        pendingConversationTimeoutSeconds: TimeInterval = 20.0,
        unreadVerifyDelayNanoseconds: UInt64 = 150_000_000,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    ) {
        self.driver = driver
        self.uiActor = uiActor
        self.ledger = ledger
        self.workspace = workspace ?? WorkspaceEngine(ledger: ledger)
        self.apiClient = apiClient
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.relayRetryDelayNanoseconds = relayRetryDelayNanoseconds
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
        self.progressHeartbeatSeconds = progressHeartbeatSeconds
        self.maxIgnoredDomDoneChecks = max(1, maxIgnoredDomDoneChecks)
        self.pendingConversationTimeoutSeconds = max(0.05, pendingConversationTimeoutSeconds)
        self.unreadVerifyDelayNanoseconds = unreadVerifyDelayNanoseconds
        self.environmentProvider = environmentProvider
    }

    public func currentAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        await driver.doctor(includeModels: false, includeFolders: true).authorizedFolders
    }

    private func resolvePreferredSlotId(sessionId: String?, authorizedFolders: [AuthorizedFolderEntry]) async -> String? {
        let now = Date().timeIntervalSince1970
        let idleEligibleIds = Set(
            workspace.slotStatus(authorizedFolders: authorizedFolders)
                .filter { $0.status == "idle" || $0.isExpired(at: now) }
                .map(\.slotId)
        )
        guard !idleEligibleIds.isEmpty else { return nil }
        if let hint = await driver.currentAttachedFolderHint(),
           let hotSlotId = workspace.slotId(matchingFolderHint: hint, authorizedFolders: authorizedFolders),
           idleEligibleIds.contains(hotSlotId) {
            return hotSlotId
        }
        if let sessionId, !sessionId.isEmpty,
           let stickySlotId = ledger.getStickySession(sessionId)?.lastSlotId,
           idleEligibleIds.contains(stickySlotId) {
            let stickyPath = workspace.slotsRoot.appendingPathComponent(stickySlotId, isDirectory: true).path
            if workspace.slotId(matchingFolderHint: stickyPath, authorizedFolders: authorizedFolders) == stickySlotId {
                return stickySlotId
            }
        }
        return nil
    }

    private final class PollApprovalReleaseFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var didRelease = false
        func markReleasedIfFirst() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if didRelease { return false }
            didRelease = true; return true
        }
    }

    @TaskLocal private static var currentPollApprovalReleaseFlag: PollApprovalReleaseFlag? = nil

    private func hasPendingApprovalRuns() -> Bool { ledger.hasPendingApprovalRuns() }

    private func shouldYieldSidebarCleanup() async -> Bool {
        if await driver.isGeminiWindowFrontmost() { return true }
        if hasPendingApprovalRuns() { return true }
        if await driver.hasRecallHold() { return true }
        if await driver.hasActiveTemporaryConversation() { return true }
        return false
    }

    private func releaseApprovalHoldIfCleared(wasNeedsApproval: Bool) async {
        guard wasNeedsApproval, !hasPendingApprovalRuns() else { return }
        if let flag = Self.currentPollApprovalReleaseFlag, !flag.markReleasedIfFirst() { return }
        await driver.releaseRecallHold(reason: "needs_approval")
    }

    private func parkStageUnlessApprovalPending() async {
        guard !hasPendingApprovalRuns() else { return }
        await driver.parkWindowOnStageIfEnabled()
    }

    public static func isQuotaOrRateLimitError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("rate limit") || lower.contains("rate_limit") || lower.contains("quota")
            || lower.contains("429") || message.contains("限流") || message.contains("额度")
    }

    // MARK: - Auto-Clear Sidebar Unread Blue Dot (5 Hard Guardrails, Zero Blocking)

    private var isKeepUnreadDotEnabled: Bool {
        environmentProvider()["GDD_KEEP_UNREAD_DOT"] == "1"
    }

    private var isAutoDeleteManagedAskEnabled: Bool {
        environmentProvider()["GDD_AUTO_DELETE_MANAGED_ASK"] == "1"
    }

    /// Asynchronously schedules post-harvest sidebar unread-dot clearing (and optional managed-Ask cleanup)
    /// without blocking deliverable return or FIFO queue promotion.
    public func schedulePostCompletionSidebarCleanup(for run: RunRecord, synchronousForTesting: Bool = false) async {
        guard run.status == .done, !run.isTemporary else { return }
        let convId = run.conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !convId.isEmpty, !convId.hasPrefix("pending-"), !convId.hasPrefix("ephemeral-") else { return }
        let autoDeleteAsk = isAutoDeleteManagedAskEnabled && run.mode == .ask && !run.strategy.usesSlot
        guard !isKeepUnreadDotEnabled || autoDeleteAsk else { return }
        await uiActor.enqueuePostCompletionSidebarCleanup(convId: convId, autoDeleteManagedAsk: autoDeleteAsk)
        if synchronousForTesting {
            await flushPendingUnreadDotsIfIdle()
        } else {
            let pipe = self
            Task.detached(priority: .utility) {
                await pipe.flushPendingUnreadDotsIfIdle()
            }
        }
    }

    /// Enqueues and immediately attempts to clear the unread blue dot on a single managed completed `convId`
    /// while strictly honoring all 5 guardrails (defers into `UIActor` queue if Gemini is frontmost).
    public func clearUnreadDot(_ convId: String) async {
        guard !isKeepUnreadDotEnabled else { return }
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ledger.isManagedCompletedConversation(clean) else { return }
        await uiActor.enqueuePostCompletionSidebarCleanup(convId: clean, autoDeleteManagedAsk: false)
        await flushPendingUnreadDotsIfIdle()
    }

    /// Batch-flushes coalesced pending sidebar unread dots inside a single `UIActor` serial pass
    /// whenever Gemini.app is NOT frontmost, no `needs_approval` recall hold is active, and no temporary chat is active.
    public func flushPendingUnreadDotsIfIdle() async {
        let keepUnread = isKeepUnreadDotEnabled
        let autoDeleteEnabled = isAutoDeleteManagedAskEnabled
        if keepUnread && !autoDeleteEnabled { return }
        if await shouldYieldSidebarCleanup() { return }
        guard await uiActor.tryBeginUnreadFlush() else { return }

        try? await uiActor.withSerialUI {
            while true {
                let batch = await uiActor.drainPendingSidebarCleanupBatch()
                guard !batch.isEmpty else { return }
                if await shouldYieldSidebarCleanup() {
                    await uiActor.requeueDeferredSidebarCleanup(batch)
                    return
                }
                for idx in batch.indices {
                    if await shouldYieldSidebarCleanup() {
                        await uiActor.requeueDeferredSidebarCleanup(Array(batch[idx...]))
                        return
                    }
                    let item = batch[idx]
                    if item.autoDeleteAsk {
                        guard ledger.isManagedAutoDeletableAskConversation(item.convId) else { continue }
                        let deleted = await driver.deleteManagedConversation(item.convId)
                        if !deleted, await shouldYieldSidebarCleanup() {
                            await uiActor.requeueDeferredSidebarCleanup(Array(batch[idx...]))
                            return
                        }
                        continue
                    }
                    guard !keepUnread,
                          ledger.isManagedCompletedConversation(item.convId),
                          let desc = await driver.readSidebarConversationDescription(item.convId),
                          UnreadSidebarInspector.hasUnreadReadySuffix(desc) else { continue }

                    let pressed = await driver.pressSidebarConversation(item.convId)
                    if !pressed {
                        if await shouldYieldSidebarCleanup() {
                            await uiActor.requeueDeferredSidebarCleanup(Array(batch[idx...]))
                            return
                        }
                        continue
                    }

                    if unreadVerifyDelayNanoseconds > 0 { try? await Task.sleep(nanoseconds: unreadVerifyDelayNanoseconds) }
                    if let afterDesc = await driver.readSidebarConversationDescription(item.convId),
                       UnreadSidebarInspector.hasUnreadReadySuffix(afterDesc) {
                        if await shouldYieldSidebarCleanup() {
                            await uiActor.requeueDeferredSidebarCleanup([item] + Array(batch[(idx + 1)...]))
                            return
                        }
                        let allowedSiblings = ledger.managedCompletedConversationIds(excluding: item.convId)
                        if await driver.pressBounceAwayForUnreadClear(excluding: item.convId, allowedManagedConvIds: allowedSiblings) {
                            if unreadVerifyDelayNanoseconds > 0 { try? await Task.sleep(nanoseconds: min(unreadVerifyDelayNanoseconds, 60_000_000)) }
                            if await shouldYieldSidebarCleanup() {
                                await uiActor.requeueDeferredSidebarCleanup([item] + Array(batch[(idx + 1)...]))
                                return
                            }
                            _ = await driver.pressSidebarConversation(item.convId)
                            if unreadVerifyDelayNanoseconds > 0 { try? await Task.sleep(nanoseconds: min(unreadVerifyDelayNanoseconds, 60_000_000)) }
                        } else if await shouldYieldSidebarCleanup() {
                            await uiActor.requeueDeferredSidebarCleanup([item] + Array(batch[(idx + 1)...]))
                            return
                        }
                        if let finalDesc = await driver.readSidebarConversationDescription(item.convId),
                           UnreadSidebarInspector.hasUnreadReadySuffix(finalDesc) {
                            StderrLog.write("[gdd] clearUnreadDot bounded fallback exhausted for \(item.convId); giving up without loop.")
                        }
                    }
                }
            }
        }
        await uiActor.endUnreadFlush()
    }

    // MARK: - Stale Reaper & Background Keeper

    @discardableResult
    public func reapStaleRuns(staleAskSeconds: TimeInterval = 3600, now: Double = Date().timeIntervalSince1970) -> [RunRecord] {
        let cutoff = now - max(1, staleAskSeconds)
        var reaped: [RunRecord] = []
        for candidate in ledger.listStaleRunningAskRuns(olderThanCutoff: cutoff, limit: 100) {
            guard candidate.status == .running, !candidate.strategy.usesSlot, candidate.mode == .ask else { continue }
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
                  run.slotId == slot.slotId, (run.leaseId == nil || run.leaseId == slot.leaseId) else { continue }
            let slotPath = run.folder ?? slot.path
            if now <= exp + 600 || Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now) {
                workspace.renewSlotLease(slotId: slot.slotId, now: now)
            }
        }
    }

    public func tickBackgroundKeeper(now: Double = Date().timeIntervalSince1970) async -> BackgroundKeeperTickReport {
        if Task.isCancelled { return BackgroundKeeperTickReport(shortCircuited: true) }
        let counts = ledger.activeRunningAndQueuedCounts()
        if counts.running == 0 && counts.queued == 0 { return BackgroundKeeperTickReport(shortCircuited: true) }
        var report = BackgroundKeeperTickReport()

        for run in ledger.listActiveSlotRuns(limit: 24) {
            guard !Task.isCancelled else { break }
            guard run.status == .running else { continue }
            if await uiActor.isHarvestInFlight(run.runId) { continue }

            if let slotPath = run.folder, let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: run.runNonce),
               let st = beacon.status?.lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st) {
                if let u = try? await pollSingleRunOnce(run, verifyProfile: .none, checkAXNow: false, autoDrain: false) {
                    if u.status == .done && u.deliveryState == .pendingDelivery { report.harvestedIds.append(run.runId) }
                    else if u.status == .needsApproval { report.approvalIds.append(run.runId) }
                    else if u.status == .failed { report.failedIds.append(run.runId) }
                }
                continue
            }
            guard let sid = run.slotId, let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }) else { continue }
            if slot.runId != run.runId || (run.leaseId != nil && slot.leaseId != run.leaseId) {
                if let c = try? ledger.mutateRun(run.runId, {
                    guard $0.status == .running, $0.slotId == sid, $0.leaseId == run.leaseId else { return }
                    $0.status = .cancelled; $0.errorReason = "Reaped orphaned slot run (slot reassigned)."
                }), c.status == .cancelled {
                    report.reapedOrphanIds.append(run.runId)
                }
                continue
            }
            guard let expiresAt = slot.expiresAt else { continue }
            let slotPath = run.folder ?? slot.path
            if now <= expiresAt + 600 || Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now) {
                if expiresAt - now < 300 { workspace.renewSlotLease(slotId: sid, now: now) }
                continue
            }
            guard await uiActor.tryClaimHarvest(run.runId) else { continue }
            defer { uiActor.releaseHarvestSync(run.runId) }

            guard let latestSlot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
                  latestSlot.runId == run.runId, (run.leaseId == nil || latestSlot.leaseId == run.leaseId) else {
                if let c = try? ledger.mutateRun(run.runId, {
                    guard $0.status == .running, $0.slotId == sid, $0.leaseId == run.leaseId else { return }
                    $0.status = .cancelled; $0.errorReason = "Reaped orphaned slot run (slot reassigned)."
                }), c.status == .cancelled {
                    report.reapedOrphanIds.append(run.runId)
                }
                continue
            }
            let wsExists = FileManager.default.fileExists(atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("workspace", isDirectory: true).path)
            let shouldSnap = (run.strategy == .slotGit && wsExists) || Self.slotOutputsContainAnyFile(slotPath: slotPath)
            let snap = shouldSnap ? ((try? await workspace.snapshotPartial(slotPath: slotPath, runId: run.runId, tag: "orphan")) ?? run.partialSnapshotPath) : run.partialSnapshotPath
            if let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
               rechecked.runId == run.runId, (run.leaseId == nil || rechecked.leaseId == run.leaseId),
               let releaseKey = rechecked.leaseId ?? run.leaseId {
                _ = try? workspace.releaseSlot(releaseKey, force: true)
            }
            if let c = try? ledger.mutateRun(run.runId, {
                guard $0.status == .running, $0.slotId == sid, $0.leaseId == run.leaseId else { return }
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

    // MARK: - Launch Tracks (Batch Focus Scope, Auto-Queue Overflow, Anti-Cross-Talk)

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
        for f in files { _ = try Security.validateInputFile(f.path) }
        if let repoDir, !repoDir.isEmpty { _ = try Security.validateMountFolderPath(repoDir) }
        if let diff, !diff.isEmpty { _ = try Security.validateDiffSpec(diff) }
        for track in tracks {
            if let sr = track.sourceRepo, !sr.isEmpty {
                let validSR = try Security.validateMountFolderPath(sr)
                if track.strategy == .slotGit && !FileManager.default.fileExists(atPath: (validSR as NSString).appendingPathComponent(".git")) {
                    throw SecurityError.invalidPath("Not a git repo: \(validSR)")
                }
            }
            if let ef = track.folder, !ef.isEmpty { _ = try Security.validateMountFolderPath(ef) }
        }

        let authFolders: [AuthorizedFolderEntry]
        if let provided = authorizedFolders { authFolders = provided }
        else { authFolders = await currentAuthorizedFolders() }
        await parkStageUnlessApprovalPending()

        return try await driver.withBatchFocusScope {
            refreshGraceProtectedLeases()
            _ = await drainQueueCore(authorizedFolders: authFolders)

            var launched: [RunRecord] = []
            var warnings: [String] = []
            var queuedCountInBatch = 0
            let batchId: String? = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
            let batchOut: String? = tracks.count > 1 ? outputFile : nil
            let baseNow = Date().timeIntervalSince1970
            let forcePersistentAsk = tracks.count > 1 || reviewGate || ledger.hasAnyActiveRuns()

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
                    let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                    let nonce = UUID().uuidString.lowercased()

                    if track.strategy.usesSlot {
                        let slotMode = (track.strategy == .slotGit) ? "git" : (track.strategy == .slotReadOnly ? "readonly" : "pack")
                        var acquired: AcquiredWorkspace? = nil
                        if workspace.idleSlotCount(authorizedFolders: authFolders) > 0 {
                            let preferredSlot = await resolvePreferredSlotId(sessionId: sessionId, authorizedFolders: authFolders)
                            do {
                                let acq = try await workspace.acquireSlot(
                                    mode: slotMode, runId: runId, runNonce: nonce, brief: track.prompt,
                                    sourceRepo: track.sourceRepo ?? repoDir, inputFiles: files, diff: effectiveDiff,
                                    preferredSlot: preferredSlot, authorizedFolders: authFolders
                                )
                                warnings.append(contentsOf: acq.warnings)
                                acquired = acq
                            } catch where WorkspaceEngine.isAllSlotsBusyError(error) {
                                acquired = nil
                            }
                        }

                        if let acq = acquired {
                            let req = SubmitRequest(
                                prompt: Self.buildSlotIgnitionPrompt(nonce: nonce),
                                mode: .task, model: track.model, level: nil, keepHistory: true, folder: acq.slotPath
                            )
                            do {
                                let rec = try await uiActor.withSerialUI { () -> RunRecord in
                                    let sub = try await driver.submit(req)
                                    workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                                    let note = [track.note, sub.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
                                    let created = RunRecord(
                                        runId: runId, conversationId: sub.conversation.id, sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        title: track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))", roleLabel: track.roleLabel,
                                        mode: .task, strategy: track.strategy, model: sub.appliedModel, level: nil,
                                        status: .running, deliveryState: .running, stage: reviewGate ? "build" : "primary",
                                        reworkCount: 0, maxRework: 1, reviewGate: reviewGate, detach: detach,
                                        keepHistory: true, isTemporary: false, slotId: acq.slotId, leaseId: acq.leaseId,
                                        branch: acq.branch, baseCommit: acq.baseCommit, folder: acq.slotPath,
                                        sourceRepo: acq.sourceRepo, workDir: acq.workDir, outputFile: singleOut,
                                        runNonce: nonce, note: note.isEmpty ? nil : note,
                                        requestedVerifyProfile: verifyProfile != .none ? verifyProfile.rawValue : nil,
                                        verifyJSON: verifyRequestedJSON,
                                        createdAt: orderedCreatedAt, updatedAt: orderedCreatedAt, lastProgressAt: orderedCreatedAt
                                    )
                                    try ledger.upsertRun(created)
                                    return created
                                }
                                launched.append(rec)
                            } catch {
                                _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                                throw error
                            }
                        } else {
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(track.prompt), files: files, repoDir: repoDir,
                                sourceRepo: track.sourceRepo ?? repoDir, diff: effectiveDiff, slotMode: slotMode,
                                verifyProfile: verifyProfile.rawValue, reviewGate: reviewGate, roleLabel: track.roleLabel,
                                attachDiff: track.attachDiff, model: track.model, mode: .task, strategy: track.strategy,
                                outputFile: singleOut, note: track.note.map(Security.scrubSecrets), restoreSnapshotPath: nil
                            )
                            let specJSON = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
                            let note = [track.note, "queued_waiting_for_slot"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
                            let queuedRec = RunRecord(
                                runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId, batchOutputFile: batchOut,
                                title: track.roleLabel ?? "Queued Slot (\(slotMode))", roleLabel: track.roleLabel,
                                mode: .task, strategy: track.strategy, model: track.model, level: nil,
                                status: .queued, deliveryState: .running, stage: reviewGate ? "build" : "primary",
                                reworkCount: 0, maxRework: 1, reviewGate: reviewGate, detach: detach,
                                keepHistory: true, isTemporary: false, sourceRepo: track.sourceRepo ?? repoDir,
                                outputFile: singleOut, runNonce: nonce, note: note.isEmpty ? nil : note,
                                requestedVerifyProfile: verifyProfile != .none ? verifyProfile.rawValue : nil,
                                verifyJSON: verifyRequestedJSON, createdAt: orderedCreatedAt, updatedAt: orderedCreatedAt,
                                queuedSpecJSON: specJSON, lastProgressAt: orderedCreatedAt
                            )
                            try ledger.upsertRun(queuedRec)
                            launched.append(queuedRec)
                            queuedCountInBatch += 1
                        }
                    } else {
                        let packed = try await WorkspaceEngine.packSmallContext(basePrompt: track.prompt, files: files, repoDir: repoDir, diff: effectiveDiff)
                        if let w = packed.warning { warnings.append(w) }
                        let baseForcePersistent = track.keepHistory || track.mode == .task || forcePersistentAsk || !launched.isEmpty
                        let rec = try await uiActor.withSerialUI { () -> RunRecord in
                            let effectiveKeep = baseForcePersistent || ledger.hasAnyActiveRuns()
                            let req = SubmitRequest(
                                prompt: packed.prompt, mode: track.mode, model: track.model,
                                level: track.mode == .task ? nil : track.level,
                                keepHistory: effectiveKeep, folder: track.folder
                            )
                            let sub = try await driver.submit(req)
                            let note = [track.note, sub.note, packed.warning].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
                            let created = RunRecord(
                                runId: runId, conversationId: sub.conversation.id, sessionId: sessionId,
                                batchId: batchId, batchOutputFile: batchOut,
                                title: track.roleLabel ?? (tracks.count > 1 ? "Track \(idx + 1)" : nil), roleLabel: track.roleLabel,
                                mode: track.mode, strategy: .ephemeralAsk, model: sub.appliedModel,
                                level: track.mode == .task ? nil : sub.appliedLevel,
                                status: .running, deliveryState: .running, stage: "primary", reviewGate: false, detach: detach,
                                keepHistory: effectiveKeep, isTemporary: sub.conversation.isTemporary,
                                folder: sub.appliedFolder ?? track.folder, outputFile: singleOut, runNonce: nonce,
                                note: note.isEmpty ? nil : note,
                                createdAt: orderedCreatedAt, updatedAt: orderedCreatedAt, lastProgressAt: orderedCreatedAt
                            )
                            try ledger.upsertRun(created)
                            return created
                        }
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
                    conversationId: sessionId, stickyActive: true, lastRunId: last.runId,
                    lastSlotId: last.slotId ?? prev?.lastSlotId, lastDigest: prev?.lastDigest,
                    lastGlobalDigest: prev?.lastGlobalDigest, lastStopDigest: prev?.lastStopDigest,
                    phase: prev?.phase ?? "build", midTurnKey: prev?.midTurnKey, updatedAt: Date().timeIntervalSince1970
                ))
            }
            return (launched, warnings)
        }
    }

    // MARK: - FIFO Queue Drain (`queued` -> `running`)

    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard ledger.queuedRunCount() > 0 else { return [] }
        let now = Date().timeIntervalSince1970
        refreshGraceProtectedLeases(now: now)
        let allSlots = workspace.slotStatus()
        let hasAnyPhysicalIdle = allSlots.contains { $0.status == "idle" || $0.isExpired(at: now) }
        var readyToHarvest: [RunRecord] = []
        if !hasAnyPhysicalIdle {
            for slot in allSlots where slot.status == "leased" {
                guard let rid = slot.runId, let runningRec = ledger.getRun(rid), runningRec.status == .running,
                      let folder = runningRec.folder,
                      let beacon = workspace.readValidBeacon(slotPath: folder, expectedNonce: runningRec.runNonce),
                      let st = beacon.status?.lowercased(), (st == "done" || st == "failed") else { continue }
                readyToHarvest.append(runningRec)
            }
            guard !readyToHarvest.isEmpty else { return [] }
        }
        for rec in readyToHarvest {
            _ = try? await pollSingleRunOnce(rec, verifyProfile: .none, checkAXNow: false, autoDrain: false)
        }
        if await driver.isUserActivelyUsingGeminiForeground() { return [] }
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

        let now = Date().timeIntervalSince1970
        let activeLeaseRunIds = Set(workspace.slotStatus().compactMap { $0.status != "idle" ? $0.runId : nil })
        for candidate in candidates where candidate.slotId == "claiming" && (now - candidate.updatedAt) > 180 && !activeLeaseRunIds.contains(candidate.runId) {
            _ = try? ledger.mutateRun(candidate.runId) { if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil } }
        }

        for candidate in candidates {
            if Task.isCancelled { break }
            guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else { break }

            var claimedSpec: QueuedTaskSpec? = nil
            _ = try? ledger.mutateRun(candidate.runId) { rec in
                guard rec.status == .queued, rec.slotId == nil,
                      let raw = rec.queuedSpecJSON, let data = raw.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data) else { return }
                rec.slotId = "claiming"
                claimedSpec = decoded
            }
            guard let spec = claimedSpec else { continue }

            let nonce = UUID().uuidString.lowercased()
            let preferredSlot = await resolvePreferredSlotId(sessionId: candidate.sessionId, authorizedFolders: authorizedFolders)
            enum DrainOutcome: Sendable {
                case started(RunRecord?)
                case retryLater
            }
            let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> DrainOutcome in
                do {
                    let acq: AcquiredWorkspace
                    let ignitionPrompt: String
                    if let snapPath = spec.restoreSnapshotPath, !snapPath.isEmpty {
                        acq = try await workspace.acquireSlotFromPartialSnapshot(
                            snapshotPath: snapPath, mode: spec.slotMode, runId: candidate.runId,
                            oldNonce: candidate.runNonce, newNonce: nonce, fallbackBrief: spec.prompt,
                            sourceRepo: spec.sourceRepo ?? candidate.sourceRepo, baseCommit: candidate.baseCommit,
                            branch: candidate.branch, preferredSlot: preferredSlot, authorizedFolders: authorizedFolders
                        )
                        ignitionPrompt = Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt)
                    } else {
                        acq = try await workspace.acquireSlot(
                            mode: spec.slotMode, runId: candidate.runId, runNonce: nonce, brief: spec.prompt,
                            sourceRepo: spec.sourceRepo ?? spec.repoDir, inputFiles: spec.files, diff: spec.diff,
                            preferredSlot: preferredSlot, authorizedFolders: authorizedFolders
                        )
                        ignitionPrompt = Self.buildSlotIgnitionPrompt(nonce: nonce)
                    }

                    let req = SubmitRequest(prompt: ignitionPrompt, mode: .task, model: spec.model, level: nil, keepHistory: true, folder: acq.slotPath)
                    do {
                        let updated = try await uiActor.withSerialUI { () -> RunRecord? in
                            let sub = try await driver.submit(req)
                            workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                            let startedAt = Date().timeIntervalSince1970
                            let noteParts = [spec.note, sub.note, "dequeued_to_\(acq.slotId)"].compactMap { $0 }.filter { !$0.isEmpty }
                            return try? ledger.mutateRun(candidate.runId) { rec in
                                rec.status = .running; rec.deliveryState = .running
                                rec.conversationId = sub.conversation.id; rec.model = sub.appliedModel
                                rec.title = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                                rec.slotId = acq.slotId; rec.leaseId = acq.leaseId; rec.branch = acq.branch
                                rec.baseCommit = acq.baseCommit ?? rec.baseCommit; rec.folder = acq.slotPath
                                rec.sourceRepo = acq.sourceRepo ?? rec.sourceRepo; rec.workDir = acq.workDir
                                rec.runNonce = nonce; rec.queuedSpecJSON = nil; rec.errorReason = nil
                                rec.createdAt = startedAt; rec.lastProgressAt = startedAt; rec.elapsedSeconds = 0
                                rec.note = noteParts.isEmpty ? nil : noteParts.joined(separator: "; ")
                            }
                        }
                        return .started(updated)
                    } catch {
                        _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                        throw error
                    }
                } catch is CancellationError {
                    _ = try? ledger.mutateRun(candidate.runId) { if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil } }
                    return .retryLater
                } catch where WorkspaceEngine.isAllSlotsBusyError(error) {
                    _ = try? ledger.mutateRun(candidate.runId) { if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil } }
                    return .retryLater
                } catch {
                    let safeReason = FailureReasonSanitizer.sanitize(error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId, slotId: candidate.slotId)
                    _ = try? ledger.mutateRun(candidate.runId) {
                        $0.status = .failed; $0.slotId = nil; $0.queuedSpecJSON = nil; $0.errorReason = safeReason
                    }
                    return .started(nil)
                }
            }
            if case .started(let updated?) = outcome {
                started.append(updated)
            } else if case .retryLater = outcome {
                break
            }
        }
        return started
    }

    // MARK: - Event-Driven Single & Batch Wait (`all` | `any`, Queued-Aware)

    public func awaitRuns(
        runIds: [String],
        waitMode: String = "all",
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
            guard let rec = ledger.getRun(id) else { throw SecurityError.invalidPath("Run/Job '\(id)' not found in ledger.") }
            states[id] = rec
        }

        let baseSec = max(0.01, Double(pollIntervalNanoseconds) / 1_000_000_000.0)
        var polls = 0

        while true {
            try Task.checkCancellation()
            _ = await drainQueueIfPossible()
            try Task.checkCancellation()

            var anyTerminalOrApproval = false
            var allSettled = true

            for (idx, id) in runIds.enumerated() {
                if let latest = ledger.getRun(id), (states[id]?.status == .queued || latest.status != states[id]?.status) {
                    states[id] = latest
                }
                guard let current = states[id] else { continue }
                if current.status.isTerminal { anyTerminalOrApproval = true; continue }
                if current.status == .queued { allSettled = false; continue }
                let shouldProbeAX = current.strategy.usesSlot ? (polls > 0 && (polls + idx) % 6 == 0) : true
                let updated = try await pollSingleRunOnce(current, verifyProfile: verifyProfile, checkAXNow: shouldProbeAX)
                states[id] = updated
                if updated.status.isTerminal || updated.status == .needsApproval { anyTerminalOrApproval = true }
                else { allSettled = false }
            }

            if allSettled || (stopOnAny && anyTerminalOrApproval) || Date() >= deadline { break }
            if let hbInterval = progressHeartbeatSeconds, hbInterval > 0 {
                let nowDate = Date()
                if nowDate.timeIntervalSince(lastHeartbeatAt) >= hbInterval {
                    lastHeartbeatAt = nowDate
                    let elapsedSec = Int(nowDate.timeIntervalSince(waitStartedAt))
                    let snapRuns = runIds.compactMap { states[$0] }
                    let termCount = snapRuns.filter { $0.status.isTerminal }.count
                    let activeParts = snapRuns.filter { !$0.status.isTerminal }
                        .map { "\($0.runId)(\($0.status.rawValue)\($0.slotId.map { ":\($0)" } ?? ""))" }.joined(separator: ", ")
                    StderrLog.write("[gdd wait] \(elapsedSec)s elapsed: \(termCount)/\(runIds.count) terminal; pending: \(activeParts)")
                }
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)

            var runningSlotTargets: [(slotPath: String, expectedNonce: String)] = runIds.compactMap { states[$0] }.compactMap { r in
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
                await workspace.waitForAnyBeaconEvent(slots: runningSlotTargets, maxWait: min(remaining, min(5.0, baseSec * Double(min(12, polls)))))
            } else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: { $0.status == .running && !$0.conversationId.isEmpty }) {
                await driver.waitForTurnSignal(runningAsk.conversationRef, maxWait: min(remaining, min(2.0, baseSec * Double(min(3, polls)))))
            } else {
                try? await Task.sleep(nanoseconds: UInt64(min(remaining, min(1.0, baseSec * Double(min(3, polls)))) * 1_000_000_000))
            }
        }

        var ordered: [RunRecord] = []
        for id in runIds {
            guard var rec = ledger.getRun(id) ?? states[id] else { continue }
            if rec.status == .done && rec.deliveryState != .delivered {
                rec = (try? ledger.mutateRun(rec.runId, { if $0.status == .done { $0.deliveryState = .delivered } })) ?? {
                    var c = rec; c.deliveryState = .delivered; return c
                }()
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
            let updated = try await pollSingleRunOnceCore(current, verifyProfile: verifyProfile, checkAXNow: checkAXNow, autoDrain: autoDrain)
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

        // 1. Slot File Bus fast-path (`STATUS.json` with strict `run_nonce` match, ZERO AX touch)
        if current.strategy.usesSlot, let slotPath = current.folder,
           let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: current.runNonce),
           let st = beacon.status?.lowercased() {
            if st == "done" {
                return try await finalizeSlotRun(current, beaconMarkdown: beacon.summary, verifyProfile: verifyProfile, wallElapsed: wallElapsed, autoDrain: autoDrain)
            } else if st == "failed" {
                guard await uiActor.tryClaimHarvest(current.runId) else { return ledger.getRun(current.runId) ?? current }
                defer { uiActor.releaseHarvestSync(current.runId) }
                let rawBeaconReason: String? = {
                    if let s = beacon.summary, !FailureReasonSanitizer.isVagueOrIconOnly(s) { return s }
                    if let issues = beacon.blockingIssues?.filter({ !FailureReasonSanitizer.isVagueOrIconOnly($0) }), !issues.isEmpty { return issues.joined(separator: "; ") }
                    return beacon.summary
                }()
                let err = FailureReasonSanitizer.sanitize(
                    rawBeaconReason ?? "Slot task reported failed in STATUS.json.",
                    stage: "file_bus_beacon", runId: current.runId, slotId: current.slotId, conversationId: current.conversationId
                )
                return try await failAndReleaseSlot(current, reason: err, snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain)
            } else if st == "needs_approval" || st == "blocked" {
                let promptText = Security.scrubSecrets(beacon.summary ?? "Slot task reported '\(st)' in STATUS.json.")
                if let sid = current.slotId { workspace.renewSlotLease(slotId: sid) }
                if current.status != .needsApproval { await driver.recallWindowToMainDisplay(reason: "needs_approval") }
                return try ledger.mutateRun(current.runId) {
                    $0.status = .needsApproval; $0.deliveryState = .running
                    $0.elapsedSeconds = wallElapsed; $0.lastProgressAt = now
                    $0.approvalPrompt = promptText; $0.approvalButtons = beacon.blockingIssues ?? []
                } ?? current
            }
        }

        // 2. Bounded `"pending-..."` sidebar conversation ID re-binding
        var activeCurrent = current
        if activeCurrent.conversationId.hasPrefix("pending-") {
            var knownIds = Set(
                ledger.listRuns(limit: 100, activeOnly: false)
                    .filter { $0.runId != activeCurrent.runId }
                    .map(\.conversationId)
                    .filter { !$0.isEmpty && !$0.hasPrefix("pending-") && !$0.hasPrefix("ephemeral-") }
            )
            for slot in workspace.slotStatus() where slot.runId != activeCurrent.runId {
                if let cid = slot.convId, !cid.isEmpty, !cid.hasPrefix("pending-") { knownIds.insert(cid) }
            }
            let pendingConvRef = activeCurrent.conversationRef
            let snapshotKnownIds = knownIds
            if let resolvedConv = try? await uiActor.withSerialUI({
                try await driver.resolvePendingConversation(pendingConvRef, knownExistingConversationIds: snapshotKnownIds)
            }), !resolvedConv.id.isEmpty, !resolvedConv.id.hasPrefix("pending-") {
                if let sid = activeCurrent.slotId { workspace.bindConversation(slotId: sid, convId: resolvedConv.id) }
                activeCurrent = (try? ledger.mutateRun(activeCurrent.runId) {
                    $0.conversationId = resolvedConv.id
                    if let resolvedTitle = resolvedConv.title, ($0.title == nil || $0.title?.isEmpty == true) { $0.title = resolvedTitle }
                }) ?? { var c = activeCurrent; c.conversationId = resolvedConv.id; return c }()
            }
            if activeCurrent.conversationId.hasPrefix("pending-") {
                if wallElapsed >= pendingConversationTimeoutSeconds {
                    let timeoutReason = "pending_conversation_bind_timeout: sidebar conversation ID ('\(activeCurrent.conversationId)') could not be resolved within \(Int(pendingConversationTimeoutSeconds.rounded()))s."
                    if activeCurrent.strategy.usesSlot {
                        return try await handleSlotInterruptionFailure(activeCurrent, reason: timeoutReason, forceNewConversation: true, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    return try ledger.mutateRun(activeCurrent.runId) {
                        $0.status = .failed; $0.errorReason = timeoutReason; $0.elapsedSeconds = wallElapsed
                    } ?? activeCurrent
                }
                var copy = activeCurrent; copy.elapsedSeconds = wallElapsed; return copy
            }
        }

        if activeCurrent.strategy.usesSlot && (!checkAXNow || activeCurrent.conversationId.isEmpty) {
            var copy = activeCurrent; copy.elapsedSeconds = wallElapsed; return copy
        }

        let turn: TurnState
        let activeConvRef = activeCurrent.conversationRef
        do {
            turn = try await uiActor.withSerialUI { try await driver.read(activeConvRef) }
        } catch let err as DriverError where err.isRecoverableTransient {
            let nextNote = "transient_retry: \(err.localizedDescription)"
            if activeCurrent.note == nextNote && (now - activeCurrent.updatedAt) < 60 {
                var copy = activeCurrent; copy.elapsedSeconds = wallElapsed; return copy
            }
            if activeCurrent.strategy.usesSlot, let sid = activeCurrent.slotId, (now - activeCurrent.updatedAt) >= 60 {
                workspace.renewSlotLease(slotId: sid)
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.elapsedSeconds = wallElapsed; $0.lastProgressAt = now; $0.note = nextNote
            } ?? activeCurrent
        } catch let err as DriverError where activeCurrent.strategy.usesSlot {
            let reason = FailureReasonSanitizer.sanitize(err.localizedDescription, stage: "driver_read", runId: activeCurrent.runId, slotId: activeCurrent.slotId, conversationId: activeCurrent.conversationId, extraContext: "code=\(err.errorCode)")
            if Self.isQuotaOrRateLimitError(reason) {
                return try await failSlotOnQuotaCooldown(activeCurrent, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            let forceNew: Bool = { if case .conversationNotFound = err { return true }; return false }()
            return try await handleSlotInterruptionFailure(activeCurrent, reason: reason, forceNewConversation: forceNew, wallElapsed: wallElapsed, autoDrain: autoDrain)
        } catch {
            let safeErrReason = FailureReasonSanitizer.sanitize(error.localizedDescription, stage: "driver_read", runId: activeCurrent.runId, slotId: activeCurrent.slotId, conversationId: activeCurrent.conversationId)
            if activeCurrent.strategy.usesSlot {
                if Self.isQuotaOrRateLimitError(safeErrReason) {
                    return try await failSlotOnQuotaCooldown(activeCurrent, reason: safeErrReason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
                return try await handleSlotInterruptionFailure(activeCurrent, reason: safeErrReason, forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .failed; $0.errorReason = safeErrReason; $0.elapsedSeconds = wallElapsed
            } ?? activeCurrent
        }

        switch turn {
        case .running(let elapsed):
            if activeCurrent.strategy.usesSlot, let sid = activeCurrent.slotId, (now - activeCurrent.updatedAt) >= 60 {
                workspace.renewSlotLease(slotId: sid)
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .running; $0.elapsedSeconds = max(elapsed, wallElapsed); $0.lastProgressAt = now
                    $0.ignoredDomDoneCount = 0; $0.approvalPrompt = nil; $0.approvalButtons = []
                } ?? activeCurrent
            }
            if activeCurrent.status != .running || activeCurrent.approvalPrompt != nil || activeCurrent.ignoredDomDoneCount > 0 {
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .running; $0.elapsedSeconds = max(elapsed, wallElapsed); $0.lastProgressAt = now
                    $0.ignoredDomDoneCount = 0; $0.approvalPrompt = nil; $0.approvalButtons = []
                } ?? activeCurrent
            }
            var copy = activeCurrent; copy.elapsedSeconds = max(elapsed, wallElapsed); return copy

        case .needsApproval(let prompt, let buttons):
            if activeCurrent.strategy.usesSlot, let sid = activeCurrent.slotId { workspace.renewSlotLease(slotId: sid) }
            if activeCurrent.status != .needsApproval { await driver.recallWindowToMainDisplay(reason: "needs_approval") }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .needsApproval; $0.deliveryState = .running
                $0.elapsedSeconds = wallElapsed; $0.lastProgressAt = now; $0.ignoredDomDoneCount = 0
                $0.approvalPrompt = Security.scrubSecrets(prompt); $0.approvalButtons = buttons
            } ?? activeCurrent

        case .failed(let rawReason):
            let reason = FailureReasonSanitizer.sanitize(rawReason, stage: "ax_turn_failed", runId: activeCurrent.runId, slotId: activeCurrent.slotId, conversationId: activeCurrent.conversationId)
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
                return try await handleSlotInterruptionFailure(activeCurrent, reason: reason, forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            return try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .failed; $0.errorReason = reason; $0.elapsedSeconds = wallElapsed
            } ?? activeCurrent

        case .done(let markdown, let steps):
            let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if activeCurrent.strategy.usesSlot {
                let validBeacon = activeCurrent.folder.flatMap { workspace.readValidBeacon(slotPath: $0, expectedNonce: activeCurrent.runNonce) }
                if validBeacon == nil {
                    let hasDiskNonceMismatch = activeCurrent.folder.map { Self.hasMismatchedBeaconOnDisk(slotPath: $0, expectedNonce: activeCurrent.runNonce) } ?? false
                    if activeCurrent.strategy == .slotReadOnly && !hasDiskNonceMismatch {
                        if cleaned.isEmpty && steps.isEmpty {
                            return try await handleSlotInterruptionFailure(activeCurrent, reason: "empty_response_after_completion: readonly slot turn ended without readable output.", forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        return try await finalizeSlotRun(activeCurrent, beaconMarkdown: markdown, verifyProfile: verifyProfile, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    let hasOutputsFile = activeCurrent.folder.map { Self.slotOutputsContainAnyFile(slotPath: $0) } ?? false
                    let hasGitChanges = (activeCurrent.strategy == .slotGit && activeCurrent.folder != nil)
                        ? await Self.slotGitHasAnyChanges(slotPath: activeCurrent.folder!, baseCommit: activeCurrent.baseCommit)
                        : false
                    let hasTextUuidMismatch = !hasGitChanges && Self.containsMismatchedRunNonce(in: markdown, expectedNonce: activeCurrent.runNonce)
                    if hasDiskNonceMismatch || hasTextUuidMismatch {
                        let nextIgnored = activeCurrent.ignoredDomDoneCount + 1
                        if nextIgnored > maxIgnoredDomDoneChecks {
                            return try await handleSlotInterruptionFailure(activeCurrent, reason: "mismatched_run_nonce_after_\(nextIgnored)_verified_polls: target conversation finished without matching STATUS.json.", forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        return try ledger.mutateRun(activeCurrent.runId) {
                            $0.status = .running; $0.elapsedSeconds = wallElapsed
                            $0.note = "ignored_cross_conversation_mismatched_run_nonce"; $0.ignoredDomDoneCount = nextIgnored
                        } ?? activeCurrent
                    }
                    if !(hasOutputsFile || hasGitChanges) {
                        if cleaned.isEmpty && steps.isEmpty {
                            return try await handleSlotInterruptionFailure(activeCurrent, reason: "empty_response_after_completion: slot turn ended without STATUS.json or readable output.", forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        let nextIgnored = activeCurrent.ignoredDomDoneCount + 1
                        if nextIgnored > maxIgnoredDomDoneChecks {
                            return try await handleSlotInterruptionFailure(activeCurrent, reason: "missing_status_beacon_after_dom_done: target slot conversation finished (\(nextIgnored) verified checks) without STATUS.json or disk deliverables.", forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        return try ledger.mutateRun(activeCurrent.runId) {
                            $0.status = .running; $0.elapsedSeconds = wallElapsed
                            $0.note = "ignored_dom_done_without_status_beacon"; $0.ignoredDomDoneCount = nextIgnored
                        } ?? activeCurrent
                    }
                }
                return try await finalizeSlotRun(activeCurrent, beaconMarkdown: validBeacon?.summary ?? markdown, verifyProfile: verifyProfile, wallElapsed: wallElapsed, autoDrain: autoDrain)
            }

            if cleaned.isEmpty && steps.isEmpty {
                return try ledger.mutateRun(activeCurrent.runId) {
                    $0.status = .failed; $0.errorReason = "empty_response_after_completion: Gemini.app finished with no readable output (retry safe)."
                    $0.elapsedSeconds = wallElapsed
                } ?? activeCurrent
            }
            var savedTo = activeCurrent.savedTo
            if let out = activeCurrent.outputFile, !out.isEmpty, savedTo == nil {
                savedTo = try Security.writeExplicitOutput(to: out, content: cleaned)
            }
            let completedAsk = try ledger.mutateRun(activeCurrent.runId) {
                $0.status = .done
                $0.deliveryState = .pendingDelivery
                $0.markdown = cleaned
                $0.steps = steps
                $0.savedTo = savedTo
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = now
                $0.ignoredDomDoneCount = 0
                $0.approvalPrompt = nil; $0.approvalButtons = []
            } ?? activeCurrent
            await schedulePostCompletionSidebarCleanup(for: completedAsk)
            return completedAsk
        }
    }

    private func failAndReleaseSlot(
        _ current: RunRecord,
        reason: String,
        snapshotTag: String,
        fallbackSnapshot: String? = nil,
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
        if autoDrain { _ = await drainQueueIfPossible() }
        let safeReason = FailureReasonSanitizer.sanitize(reason, stage: current.stage, runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
        return try ledger.mutateRun(current.runId) { rec in
            rec.status = .failed; rec.errorReason = safeReason
            rec.partialSnapshotPath = snap ?? rec.partialSnapshotPath
            rec.elapsedSeconds = wallElapsed
            if let note { rec.note = note }
            extraMutation?(&rec)
        } ?? current
    }

    private func failSlotOnQuotaCooldown(_ current: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true) async throws -> RunRecord {
        guard await uiActor.tryClaimHarvest(current.runId) else { return ledger.getRun(current.runId) ?? current }
        defer { uiActor.releaseHarvestSync(current.runId) }
        ledger.setTierCooldown(tier: current.model, durationSeconds: 900, reason: reason)
        return try await failAndReleaseSlot(current, reason: reason, snapshotTag: "quota", note: "quota_or_rate_limit_cooldown (partial snapshot saved)", wallElapsed: wallElapsed, autoDrain: autoDrain)
    }

    private static func isRetryableRelaySubmitError(_ error: Error) -> Bool {
        if error is CancellationError || error is SecurityError || error is PresetError { return false }
        if let drvErr = error as? DriverError, case .unauthorizedFolder = drvErr { return false }
        return !isQuotaOrRateLimitError(error.localizedDescription)
    }

    private func handleSlotInterruptionFailure(
        _ current: RunRecord,
        reason: String,
        forceNewConversation: Bool,
        wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        let normalizedReason = FailureReasonSanitizer.sanitize(reason, stage: current.stage, runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
        guard let slotPath = current.folder, let slotId = current.slotId else {
            return try ledger.mutateRun(current.runId) {
                $0.status = .failed; $0.errorReason = normalizedReason; $0.elapsedSeconds = wallElapsed
            } ?? current
        }
        guard await uiActor.tryClaimHarvest(current.runId) else { return ledger.getRun(current.runId) ?? current }
        defer { uiActor.releaseHarvestSync(current.runId) }

        let maxAllowed = max(0, current.maxAutoResume)
        if current.autoResumeCount < maxAllowed {
            let attempt = current.autoResumeCount + 1
            let snap = try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: "attempt-\(attempt)")
            workspace.renewSlotLease(slotId: slotId)

            let staleStatus = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
            if !Security.isSymlink(staleStatus.path) { try? FileManager.default.removeItem(at: staleStatus) }

            let newNonce = UUID().uuidString.lowercased()
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
            let cleanReason = Security.scrubSecrets(normalizedReason)

            var resumedSub: SubmitResult? = nil
            var didRetryRelay = false
            if !forceNewConversation && !current.conversationId.isEmpty {
                let sameConvPrompt = "上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let sameReq = SubmitRequest(prompt: sameConvPrompt, mode: .task, model: current.model, level: nil, keepHistory: true, folder: nil, conversation: current.conversationRef)
                resumedSub = try? await uiActor.withSerialUI { try await driver.submit(sameReq) }
            }

            if resumedSub == nil {
                let relayPrompt = """
                请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(newNonce)`）。
                上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查 `outputs/` 与 `workspace/` 中已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。
                """
                let relayReq = SubmitRequest(prompt: relayPrompt, mode: .task, model: current.model, level: nil, keepHistory: true, folder: slotPath, conversation: nil)
                var lastRelayError: Error?
                do {
                    let sub = try await uiActor.withSerialUI { try await driver.submit(relayReq) }
                    workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
                    resumedSub = sub
                } catch {
                    lastRelayError = error
                    if Self.isRetryableRelaySubmitError(error) {
                        if relayRetryDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: relayRetryDelayNanoseconds) }
                        try Task.checkCancellation()
                        didRetryRelay = true
                        do {
                            let sub = try await uiActor.withSerialUI { try await driver.submit(relayReq) }
                            workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
                            resumedSub = sub; lastRelayError = nil
                        } catch {
                            lastRelayError = error
                        }
                    }
                }

                if resumedSub == nil, let relayError = lastRelayError {
                    let doc = await driver.doctor(includeModels: false, includeFolders: false)
                    let docNotes = doc.notes.isEmpty ? "none" : Security.scrubSecrets(doc.notes.joined(separator: " | "))
                    let prevConv = current.conversationId.isEmpty ? "none" : current.conversationId
                    let safeSubmitErr = Security.scrubSecrets(FailureReasonSanitizer.sanitize(relayError.localizedDescription, stage: "auto_resume_relay_submit", runId: current.runId, slotId: slotId, conversationId: current.conversationId))
                    let diagSummary = "slot=\(slotId), attempt=\(attempt)/\(maxAllowed), prev_conv=\(prevConv), force_new=\(forceNewConversation), retried=\(didRetryRelay), app_running=\(doc.appRunning), ax_trusted=\(doc.axTrusted), doctor_notes=\(docNotes)"
                    return try await failAndReleaseSlot(
                        current, reason: "auto_resume_submit_failed: \(safeSubmitErr) (cause: \(cleanReason); diag: \(diagSummary))",
                        snapshotTag: "final", fallbackSnapshot: snap,
                        note: "auto_resume_relay_failed (\(attempt)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.",
                        wallElapsed: wallElapsed, autoDrain: autoDrain
                    )
                }
            }

            if let sub = resumedSub {
                let now = Date().timeIntervalSince1970
                return try ledger.mutateRun(current.runId) {
                    $0.status = .running; $0.deliveryState = .running
                    $0.conversationId = sub.conversation.id; $0.runNonce = newNonce
                    $0.autoResumeCount = attempt; $0.ignoredDomDoneCount = 0
                    $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                    $0.lastProgressAt = now; $0.errorReason = nil
                    $0.note = didRetryRelay ? "auto_resume \(attempt)/\(maxAllowed) (relay_retried)" : "auto_resume \(attempt)/\(maxAllowed)"
                    $0.elapsedSeconds = wallElapsed
                } ?? current
            }
        }

        return try await failAndReleaseSlot(
            current, reason: normalizedReason, snapshotTag: "final",
            note: "auto_resume_exhausted (\(current.autoResumeCount)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.",
            wallElapsed: wallElapsed, autoDrain: autoDrain
        )
    }

    private static func slotOutputsContainAnyFile(slotPath: String) -> Bool {
        let outURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("outputs", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: outURL.path) else { return false }
        return !items.filter { !$0.hasPrefix(".") }.isEmpty
    }

    internal static func slotGitHasAnyChanges(slotPath: String, baseCommit: String?) async -> Bool {
        let ws = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("workspace", isDirectory: true)
        guard FileManager.default.fileExists(atPath: ws.appendingPathComponent(".git").path) else { return false }
        let gitEnv = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "GIT_TERMINAL_PROMPT": "0"]
        let baseArgs = ["--no-optional-locks", "-c", "core.hooksPath=/dev/null"]
        if let base = baseCommit?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
           let headRes = try? await SubprocessRunner.run(executable: "/usr/bin/git", arguments: baseArgs + ["rev-parse", "HEAD"], currentDirectory: ws, environment: gitEnv, timeoutSeconds: 10),
           headRes.exitCode == 0 {
            let head = headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head != base { return true }
        }
        if let statusRes = try? await SubprocessRunner.run(executable: "/usr/bin/git", arguments: baseArgs + ["status", "--porcelain=v1", "-unormal"], currentDirectory: ws, environment: gitEnv, timeoutSeconds: 10),
           statusRes.exitCode == 0 {
            return !statusRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return false
    }

    public static func hasMismatchedBeaconOnDisk(slotPath: String, expectedNonce: String) -> Bool {
        let url = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
              let beacon = try? JSONDecoder().decode(StatusBeacon.self, from: data),
              let diskNonce = beacon.runNonce?.trimmingCharacters(in: .whitespacesAndNewlines), !diskNonce.isEmpty else { return false }
        return diskNonce.lowercased() != expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func containsMismatchedRunNonce(in text: String, expectedNonce: String) -> Bool {
        let cleanExpected = expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanExpected.isEmpty else { return false }
        let lowerText = text.lowercased()
        if lowerText.contains(cleanExpected) { return false }
        let uuidPattern = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        let patterns = ["run_nonce[`\"'\\s:=]+[`\"']?(\(uuidPattern))", "\\\"run_nonce\\\"\\s*:\\s*\\\"(\(uuidPattern))\\\""]
        var extracted: Set<String> = []
        let nsRange = NSRange(lowerText.startIndex..<lowerText.endIndex, in: lowerText)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: lowerText, range: nsRange) where match.numberOfRanges >= 2 {
                if let tokenRange = Range(match.range(at: 1), in: lowerText) { extracted.insert(String(lowerText[tokenRange])) }
            }
        }
        return !extracted.isEmpty && !extracted.contains(cleanExpected)
    }

    /// Stage-leased harvest + Host VerifyGate + Independent Persistent Blind Review (`keepHistory: true`).
    private func finalizeSlotRun(
        _ current: RunRecord,
        beaconMarkdown: String?,
        verifyProfile: VerifyProfile,
        wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        try await uiActor.runNonCancellableAtomicWrite {
            try await self.finalizeSlotRunCore(
                current,
                beaconMarkdown: beaconMarkdown,
                verifyProfile: verifyProfile,
                wallElapsed: wallElapsed,
                autoDrain: autoDrain
            )
        }
    }

    private func finalizeSlotRunCore(
        _ current: RunRecord,
        beaconMarkdown: String?,
        verifyProfile: VerifyProfile,
        wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        guard let slotPath = current.folder, let slotId = current.slotId else {
            let doneRec = try ledger.mutateRun(current.runId) {
                $0.status = .done; $0.deliveryState = .pendingDelivery
                $0.markdown = beaconMarkdown; $0.elapsedSeconds = wallElapsed
            } ?? current
            await schedulePostCompletionSidebarCleanup(for: doneRec)
            return doneRec
        }
        if let latest = ledger.getRun(current.runId), latest.deliveryState != .running {
            return latest
        }
        guard await uiActor.tryClaimHarvest(current.runId) else {
            return ledger.getRun(current.runId) ?? current
        }
        defer { uiActor.releaseHarvestSync(current.runId) }

        if let latest = ledger.getRun(current.runId), latest.deliveryState != .running {
            return latest
        }

        let previousStage = current.stage
        let slotMode = (current.strategy == .slotGit) ? "git" : (current.strategy == .slotReadOnly ? "readonly" : "pack")
        let slotBaseCommit = workspace.slotStatus().first(where: { $0.slotId == slotId })?.baseCommit ?? current.baseCommit
        let harvest = try await workspace.harvest(
            slotPath: slotPath, slotId: slotId, mode: slotMode,
            sourceRepo: current.sourceRepo, baseCommit: slotBaseCommit, branch: current.branch,
            runId: current.runId, expectedNonce: current.runNonce
        )
        let primaryMd = harvest.primaryMarkdown ?? beaconMarkdown ?? harvest.beacon?.summary ?? "Completed in \(slotId)."
        let snapshotDir = try? await workspace.snapshotStage(slotPath: slotPath, runId: current.runId, stage: previousStage)

        var effVerify = verifyProfile
        if effVerify == .none, let reqRaw = current.requestedVerifyProfile, let parsed = VerifyProfile(rawValue: reqRaw) { effVerify = parsed }
        if effVerify == .none, let vJSON = current.verifyJSON, let data = vJSON.data(using: .utf8),
           let val = try? JSONDecoder().decode(JSONValue.self, from: data),
           let reqStr = val["requested"]?.stringValue, let parsed = VerifyProfile(rawValue: reqStr) { effVerify = parsed }
        if effVerify == .none && current.reviewGate && current.strategy == .slotGit { effVerify = .auto }

        let verifyWorkDir = snapshotDir.map { current.strategy == .slotGit ? "\($0)/workspace" : $0 } ?? current.workDir
        let verifyOut = await VerifyGate.run(
            profile: effVerify, workDir: verifyWorkDir, outputFile: current.outputFile,
            inlineMarkdown: primaryMd, changedFiles: harvest.changedFiles
        )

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
            let req = SubmitRequest(prompt: reworkMsg, mode: .task, model: current.model, level: nil, keepHistory: true, folder: slotPath, conversation: current.conversationRef)
            do {
                let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
                workspace.renewSlotLease(slotId: slotId)
                return try ledger.mutateRun(current.runId) {
                    $0.stage = previousStage; $0.status = .running; $0.deliveryState = .running
                    $0.reworkCount = nextRound; $0.runNonce = newNonce; $0.conversationId = sub.conversation.id
                    $0.requestedVerifyProfile = effVerify.rawValue
                    $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                    $0.note = "auto_rework_verify round \(nextRound)/\(current.maxRework)"
                    $0.elapsedSeconds = wallElapsed; $0.lastProgressAt = Date().timeIntervalSince1970
                } ?? current
            } catch {
                return try await failAndReleaseSlot(
                    current, reason: "verify_rework_submit_failed: \(error.localizedDescription) (verify: \(verifyOut.summary))",
                    snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain
                ) { rec in
                    rec.markdown = primaryMd
                    rec.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                    rec.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                }
            }
        }

        if effVerify != .none && !verifyOut.passed {
            return try await failAndReleaseSlot(
                current, reason: "VerifyGate (\(verifyOut.profile)) failed: \(verifyOut.summary)",
                snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain
            ) { rec in
                rec.markdown = primaryMd
                rec.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
                rec.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
                rec.approvalPrompt = nil; rec.approvalButtons = []
            }
        }

        var savedTo = current.savedTo
        if let out = current.outputFile, !out.isEmpty, savedTo == nil {
            savedTo = try Security.writeExplicitOutput(to: out, content: primaryMd)
        }

        var committed = try ledger.mutateRun(current.runId) {
            $0.stage = previousStage
            $0.status = .done
            $0.deliveryState = .pendingDelivery
            $0.markdown = primaryMd
            $0.savedTo = savedTo
            $0.harvestJSON = harvest.toJSON().prettyPrintedJSONString()
            $0.verifyJSON = verifyOut.toJSON().prettyPrintedJSONString()
            $0.elapsedSeconds = wallElapsed
            $0.lastProgressAt = Date().timeIntervalSince1970
            $0.approvalPrompt = nil; $0.approvalButtons = []
        } ?? current

        if let lease = current.leaseId ?? current.slotId {
            _ = try? workspace.releaseSlot(lease, force: true)
        }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
        await schedulePostCompletionSidebarCleanup(for: committed)
        if autoDrain { _ = await drainQueueIfPossible() }

        // Stage 2: Optional independent blind review dispatch — ALWAYS persistent sidebar chat (`keepHistory: true, isTemporary: false`)!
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
                let sub = try await uiActor.withSerialUI {
                    try await driver.submit(SubmitRequest(prompt: reviewPrompt, mode: .ask, model: reviewModel, level: "high", keepHistory: true))
                }
                let revRec = RunRecord(
                    conversationId: sub.conversation.id, sessionId: current.sessionId,
                    title: "Independent Blind Review (\(current.runId))",
                    mode: .ask, strategy: .ephemeralAsk, model: sub.appliedModel, level: sub.appliedLevel,
                    status: .running, deliveryState: .running, stage: "blind_review",
                    keepHistory: true, isTemporary: sub.conversation.isTemporary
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
            if let reviewSummaryJSON, let updatedWithReview = try? ledger.mutateRun(current.runId, { $0.reviewJSON = reviewSummaryJSON }) {
                committed = updatedWithReview
            }
        }
        return committed
    }

    // MARK: - Manual One-Click Breakpoint Resume (`continue(action: "resume", job_id: ...)`)

    public func resumeRun(
        runId: String,
        prompt: String? = nil,
        outputFile: String? = nil,
        waitSeconds: Int = 100,
        noWait: Bool = false
    ) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Job '\(valid)' not found.") }
        guard existing.strategy.usesSlot else {
            throw SecurityError.invalidPath("Action 'resume' applies to isolated slot runs; use action='reply' for Ask conversations.")
        }
        guard existing.status == .failed || existing.status == .cancelled else {
            throw SecurityError.invalidPath("Job '\(valid)' currently has status '\(existing.status.rawValue)'; only failed or cancelled slot runs can be resumed.")
        }
        guard let snapPath = existing.partialSnapshotPath, FileManager.default.fileExists(atPath: snapPath) else {
            throw SecurityError.invalidPath("Job '\(valid)' has no saved partial_snapshot_path on disk to resume from.")
        }

        let slotMode = (existing.strategy == .slotGit) ? "git" : (existing.strategy == .slotReadOnly ? "readonly" : "pack")
        let extraInstruction = prompt.map { Security.scrubSecrets($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let authFolders = await currentAuthorizedFolders()
        let newNonce = UUID().uuidString.lowercased()

        if workspace.idleSlotCount(authorizedFolders: authFolders) > 0 {
            let preferredSlot = await resolvePreferredSlotId(sessionId: existing.sessionId, authorizedFolders: authFolders)
            do {
                let acq = try await workspace.acquireSlotFromPartialSnapshot(
                    snapshotPath: snapPath, mode: slotMode, runId: existing.runId,
                    oldNonce: existing.runNonce, newNonce: newNonce,
                    fallbackBrief: extraInstruction ?? "Continue interrupted task from restored files.",
                    sourceRepo: existing.sourceRepo, baseCommit: existing.baseCommit, branch: existing.branch,
                    preferredSlot: preferredSlot, authorizedFolders: authFolders
                )
                let req = SubmitRequest(
                    prompt: Self.buildPartialRestoreIgnitionPrompt(nonce: newNonce, extraPrompt: extraInstruction),
                    mode: .task, model: existing.model, level: nil, keepHistory: true, folder: acq.slotPath
                )
                do {
                    await parkStageUnlessApprovalPending()
                    let sub = try await driver.withBatchFocusScope {
                        try await uiActor.withSerialUI { try await driver.submit(req) }
                    }
                    workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                    let now = Date().timeIntervalSince1970
                    let resumed = try ledger.mutateRun(existing.runId) { rec in
                        rec.status = .running; rec.deliveryState = .running
                        rec.conversationId = sub.conversation.id; rec.slotId = acq.slotId; rec.leaseId = acq.leaseId
                        rec.folder = acq.slotPath; rec.workDir = acq.workDir
                        rec.branch = acq.branch ?? rec.branch; rec.baseCommit = acq.baseCommit ?? rec.baseCommit
                        rec.runNonce = newNonce; rec.autoResumeCount = 0; rec.errorReason = nil; rec.queuedSpecJSON = nil
                        rec.createdAt = now; rec.lastProgressAt = now; rec.elapsedSeconds = 0
                        rec.note = "manual_resume restored into \(acq.slotId)"
                        if let outputFile { rec.outputFile = outputFile; rec.savedTo = nil }
                    } ?? existing
                    if noWait { return resumed }
                    return try await awaitRuns(runIds: [resumed.runId], waitMode: "all", waitSeconds: waitSeconds).runs.first ?? resumed
                } catch {
                    _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                    throw error
                }
            } catch where WorkspaceEngine.isAllSlotsBusyError(error) {}
        }

        let spec = QueuedTaskSpec(
            prompt: extraInstruction ?? "", files: [], repoDir: existing.sourceRepo, sourceRepo: existing.sourceRepo,
            diff: nil, slotMode: slotMode, verifyProfile: existing.requestedVerifyProfile ?? "none",
            reviewGate: existing.reviewGate, roleLabel: existing.roleLabel, attachDiff: false,
            model: existing.model, mode: .task, strategy: existing.strategy,
            outputFile: outputFile ?? existing.outputFile, note: "manual_resume_from_snapshot", restoreSnapshotPath: snapPath
        )
        let specJSON = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
        let now = Date().timeIntervalSince1970
        let queued = try ledger.mutateRun(existing.runId) { rec in
            rec.status = .queued; rec.deliveryState = .running
            rec.slotId = nil; rec.leaseId = nil; rec.folder = nil; rec.workDir = nil
            rec.autoResumeCount = 0; rec.errorReason = nil; rec.queuedSpecJSON = specJSON
            rec.createdAt = now; rec.lastProgressAt = now; rec.elapsedSeconds = 0
            rec.note = "manual_resume_queued (waiting for idle slot)"
            if let outputFile { rec.outputFile = outputFile; rec.savedTo = nil }
        } ?? existing
        if noWait { return queued }
        return try await awaitRuns(runIds: [queued.runId], waitMode: "all", waitSeconds: waitSeconds).runs.first ?? queued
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
        let detachReleasedSlot = existing.map { $0.strategy.usesSlot && ($0.deliveryState != .running || $0.status.isTerminal) } ?? false
        let rotateNonce = (existing?.strategy.usesSlot ?? false) && !detachReleasedSlot && approveButton == nil
        let rotatedNonce: String? = rotateNonce ? UUID().uuidString.lowercased() : nil

        var finalPrompt: String = ""
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPrompt = try await WorkspaceEngine.packSmallContext(basePrompt: prompt, files: files, repoDir: repoDir, diff: diff).prompt
        }
        if let newNonce = rotatedNonce, let ex = existing {
            if let slotPath = ex.folder { workspace.updateBriefNonce(slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce) }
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
        let sub = try await uiActor.withSerialUI { try await driver.submit(req) }

        let target: RunRecord
        if let ex = existing {
            if ex.strategy.usesSlot, !detachReleasedSlot, let sid = ex.slotId { workspace.renewSlotLease(slotId: sid) }
            let now = Date().timeIntervalSince1970
            target = try ledger.mutateRun(ex.runId) {
                $0.status = .running; $0.deliveryState = .running
                $0.model = sub.appliedModel; $0.level = (mode == .task) ? nil : sub.appliedLevel
                $0.approvalPrompt = nil; $0.approvalButtons = []; $0.errorReason = nil; $0.lastProgressAt = now
                if approveButton == nil { $0.elapsedSeconds = 0; $0.createdAt = now }
                if detachReleasedSlot {
                    $0.strategy = .ephemeralAsk; $0.slotId = nil; $0.leaseId = nil; $0.folder = nil; $0.workDir = nil
                } else if let newNonce = rotatedNonce {
                    $0.runNonce = newNonce
                }
                if let outputFile { $0.outputFile = outputFile; $0.savedTo = nil }
            } ?? ex
        } else {
            let fresh = RunRecord(
                conversationId: sub.conversation.id, mode: sub.appliedMode, strategy: .ephemeralAsk,
                model: sub.appliedModel, level: sub.appliedLevel, status: .running, deliveryState: .running,
                keepHistory: !sub.conversation.isTemporary, isTemporary: sub.conversation.isTemporary,
                outputFile: outputFile, lastProgressAt: Date().timeIntervalSince1970
            )
            try ledger.upsertRun(fresh)
            target = fresh
        }

        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        if noWait { return target }
        return try await awaitRuns(runIds: [target.runId], waitMode: "all", waitSeconds: waitSeconds).runs.first ?? target
    }

    public func cancelRun(_ runId: String) throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if let lease = existing.leaseId ?? existing.slotId, lease != "claiming" {
            _ = try? workspace.releaseSlot(lease, force: true)
        }
        return try ledger.mutateRun(valid) {
            $0.status = .cancelled; $0.errorReason = "Cancelled by user."
            $0.queuedSpecJSON = nil; $0.approvalPrompt = nil; $0.approvalButtons = []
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
