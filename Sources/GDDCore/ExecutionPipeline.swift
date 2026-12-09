import Darwin
import Foundation
import os

public struct BatchWaitResult: Sendable, Equatable {
    public var runs: [RunRecord], completedIds, stillRunningIds: [String], approvalRuns: [RunRecord]
    public init(runs: [RunRecord], completedIds: [String], stillRunningIds: [String], approvalRuns: [RunRecord]) { (self.runs, self.completedIds, self.stillRunningIds, self.approvalRuns) = (runs, completedIds, stillRunningIds, approvalRuns) }
}
public struct BackgroundKeeperTickReport: Sendable, Equatable {
    public var shortCircuited: Bool, harvestedIds, approvalIds, failedIds, reapedOrphanIds, dequeuedIds: [String]
    public init(shortCircuited: Bool = false, harvestedIds: [String] = [], approvalIds: [String] = [], failedIds: [String] = [], reapedOrphanIds: [String] = [], dequeuedIds: [String] = []) { (self.shortCircuited, self.harvestedIds, self.approvalIds, self.failedIds, self.reapedOrphanIds, self.dequeuedIds) = (shortCircuited, harvestedIds, approvalIds, failedIds, reapedOrphanIds, dequeuedIds) }
}
public actor UIActor {
    private var isBusy = false, isFlushingUnread = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private nonisolated let harvestLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private nonisolated let writeGuardHooks = OSAllocatedUnfairLock<(begin: (@Sendable () -> Void)?, end: (@Sendable () -> Void)?)>(initialState: (nil, nil))
    private var pendingUnreadConvIds: [String] = [], pendingAutoDeleteAskConvIds: Set<String> = []
    public init() {}
    public nonisolated func installAtomicWriteHooks(begin: @escaping @Sendable () -> Void, end: @escaping @Sendable () -> Void) { writeGuardHooks.withLock { $0 = (begin, end) } }
    public nonisolated func runNonCancellableAtomicWrite<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let hooks = writeGuardHooks.withLock { $0 }
        hooks.begin?()
        defer { hooks.end?() }
        return try await Task(priority: .userInitiated) { try await operation() }.value
    }
    private func cancelWaiter(id: UUID) { if let idx = waiters.firstIndex(where: { $0.id == id }) { waiters.remove(at: idx).continuation.resume(returning: false) } }
    private func releaseSerialLock() { if waiters.isEmpty { isBusy = false } else { waiters.removeFirst().continuation.resume(returning: true) } }
    public func withSerialUI<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if isBusy {
            let waiterId = UUID()
            let acquired = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled { cont.resume(returning: false) } else { waiters.append((id: waiterId, continuation: cont)) }
                }
            } onCancel: { Task { await self.cancelWaiter(id: waiterId) } }
            guard acquired else { throw CancellationError() }
        } else { isBusy = true }
        defer { releaseSerialLock() }
        try Task.checkCancellation()
        return try await operation()
    }
    public func tryClaimHarvest(_ runId: String) -> Bool { harvestLock.withLock { $0.insert(runId).inserted } }
    public func releaseHarvest(_ runId: String) { _ = harvestLock.withLock { $0.remove(runId) } }
    public nonisolated func releaseHarvestSync(_ runId: String) { _ = harvestLock.withLock { $0.remove(runId) } }
    public func isHarvestInFlight(_ runId: String) -> Bool { harvestLock.withLock { $0.contains(runId) } }
    public func enqueuePostCompletionSidebarCleanup(convId: String, autoDeleteManagedAsk: Bool = false) {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-"), !clean.hasPrefix("ephemeral-") else { return }
        if !pendingUnreadConvIds.contains(clean) { pendingUnreadConvIds.append(clean) }
        if autoDeleteManagedAsk { pendingAutoDeleteAskConvIds.insert(clean) }
    }
    public func pendingUnreadConversationIds() -> [String] { pendingUnreadConvIds }
    public func tryBeginUnreadFlush() -> Bool {
        guard !isFlushingUnread, !pendingUnreadConvIds.isEmpty else { return false }
        defer { isFlushingUnread = true }
        return true
    }
    public func drainPendingSidebarCleanupBatch() -> [(convId: String, autoDeleteAsk: Bool)] {
        defer { (pendingUnreadConvIds, pendingAutoDeleteAskConvIds) = ([], []) }
        return pendingUnreadConvIds.map { ($0, pendingAutoDeleteAskConvIds.contains($0)) }
    }
    public func requeueDeferredSidebarCleanup(_ items: [(convId: String, autoDeleteAsk: Bool)]) {
        for item in items.reversed() {
            if !pendingUnreadConvIds.contains(item.convId) { pendingUnreadConvIds.insert(item.convId, at: 0) }
            if item.autoDeleteAsk { pendingAutoDeleteAskConvIds.insert(item.convId) }
        }
    }
    public func endUnreadFlush() { isFlushingUnread = false }
}
public struct ExecutionPipeline: Sendable {
    public let driver: any GeminiDriving, uiActor: UIActor, ledger: LedgerStore, workspace: WorkspaceEngine, apiClient: ApiMediaClient
    public let pollIntervalNanoseconds, relayRetryDelayNanoseconds, unreadVerifyDelayNanoseconds: UInt64
    public let deadlineOverrideSeconds, progressHeartbeatSeconds: TimeInterval?
    public let maxIgnoredDomDoneChecks: Int, pendingConversationTimeoutSeconds: TimeInterval
    public let environmentProvider: @Sendable () -> [String: String]
    private let autoDrainGate: OSAllocatedUnfairLock<@Sendable () -> Bool>
    @TaskLocal private static var currentPollApprovalReleaseFlag: OSAllocatedUnfairLock<Bool>? = nil
    public var shouldAutoDrainProvider: @Sendable () -> Bool {
        get { autoDrainGate.withLock { $0 } }
        nonmutating set { autoDrainGate.withLock { $0 = newValue } }
    }
    public func setShouldAutoDrainProvider(_ provider: @escaping @Sendable () -> Bool) { autoDrainGate.withLock { $0 = provider } }
    public init(driver: any GeminiDriving, uiActor: UIActor = UIActor(), ledger: LedgerStore, workspace: WorkspaceEngine? = nil, apiClient: ApiMediaClient = ApiMediaClient(), pollIntervalNanoseconds: UInt64 = 400_000_000, relayRetryDelayNanoseconds: UInt64 = 350_000_000, deadlineOverrideSeconds: TimeInterval? = nil, progressHeartbeatSeconds: TimeInterval? = nil, maxIgnoredDomDoneChecks: Int = 3, pendingConversationTimeoutSeconds: TimeInterval = 20.0, unreadVerifyDelayNanoseconds: UInt64 = 150_000_000, environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }, shouldAutoDrainProvider: @escaping @Sendable () -> Bool = { true }) {
        (self.driver, self.uiActor, self.ledger, self.workspace, self.apiClient) = (driver, uiActor, ledger, workspace ?? WorkspaceEngine(ledger: ledger), apiClient)
        (self.pollIntervalNanoseconds, self.relayRetryDelayNanoseconds, self.unreadVerifyDelayNanoseconds) = (pollIntervalNanoseconds, relayRetryDelayNanoseconds, unreadVerifyDelayNanoseconds)
        (self.deadlineOverrideSeconds, self.progressHeartbeatSeconds, self.environmentProvider) = (deadlineOverrideSeconds, progressHeartbeatSeconds, environmentProvider)
        (self.maxIgnoredDomDoneChecks, self.pendingConversationTimeoutSeconds) = (max(1, maxIgnoredDomDoneChecks), max(0.05, pendingConversationTimeoutSeconds))
        self.autoDrainGate = OSAllocatedUnfairLock(initialState: shouldAutoDrainProvider)
    }
    public func currentAuthorizedFolders() async -> [AuthorizedFolderEntry] { await driver.doctor(includeModels: false, includeFolders: true).authorizedFolders }
    private static func slotMode(for strategy: RunStrategyKind) -> String { strategy == .slotGit ? "git" : (strategy == .slotReadOnly ? "readonly" : "pack") }
    private static func slotOwnsRun(_ slot: SlotLeaseRecord, _ run: RunRecord) -> Bool { slot.runId == run.runId && (run.leaseId == nil || slot.leaseId == run.leaseId) }
    private static func encodeSpec(_ spec: QueuedTaskSpec) throws -> String { String(decoding: try JSONEncoder().encode(spec), as: UTF8.self) }
    private static func withElapsed(_ rec: RunRecord, _ sec: Double) -> RunRecord {
        var copy = rec
        copy.elapsedSeconds = sec
        return copy
    }
    private static func joinNotes(_ parts: String?...) -> String? {
        let joined = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
        return joined.isEmpty ? nil : joined
    }
    private func upsertAndReturn(_ rec: RunRecord) throws -> RunRecord {
        try ledger.upsertRun(rec)
        return rec
    }
    private func sleepNs(_ ns: UInt64) async { if ns > 0 { try? await Task.sleep(nanoseconds: ns) } }
    private func autoDrainIfAllowed(_ enabled: Bool = true) async { if enabled && shouldAutoDrainProvider() { _ = await drainQueueIfPossible() } }
    private func finishOrAwait(_ rec: RunRecord, noWait: Bool, waitSeconds: Int) async throws -> RunRecord { noWait ? rec : (try await awaitRuns(runIds: [rec.runId], waitMode: "all", waitSeconds: waitSeconds).runs.first ?? rec) }
    private func withClaimedHarvest(_ current: RunRecord, _ body: () async throws -> RunRecord) async throws -> RunRecord {
        guard await uiActor.tryClaimHarvest(current.runId) else { return ledger.getRun(current.runId) ?? current }
        defer { uiActor.releaseHarvestSync(current.runId) }
        return try await body()
    }
    private func tryAcquireIfIdle(sessionId: String?, authorizedFolders: [AuthorizedFolderEntry], _ acquire: (String?) async throws -> AcquiredWorkspace) async throws -> AcquiredWorkspace? {
        guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else { return nil }
        let preferred = await resolvePreferredSlotId(sessionId: sessionId, authorizedFolders: authorizedFolders)
        do { return try await acquire(preferred) } catch where WorkspaceEngine.isAllSlotsBusyError(error) { return nil }
    }
    private func resolvePreferredSlotId(sessionId: String?, authorizedFolders: [AuthorizedFolderEntry]) async -> String? {
        let now = Date().timeIntervalSince1970
        let idleIds = Set(workspace.slotStatus(authorizedFolders: authorizedFolders).filter { $0.status == "idle" || $0.isExpired(at: now) }.map(\.slotId))
        guard !idleIds.isEmpty else { return nil }
        if let hint = await driver.currentAttachedFolderHint(), let hot = workspace.slotId(matchingFolderHint: hint, authorizedFolders: authorizedFolders), idleIds.contains(hot) { return hot }
        if let sessionId, !sessionId.isEmpty, let sticky = ledger.getStickySession(sessionId)?.lastSlotId, idleIds.contains(sticky),
           workspace.slotId(matchingFolderHint: workspace.slotsRoot.appendingPathComponent(sticky, isDirectory: true).path, authorizedFolders: authorizedFolders) == sticky { return sticky }
        return nil
    }
    private func hasPendingApprovalRuns() -> Bool { ledger.hasPendingApprovalRuns() }
    private func shouldYieldSidebarCleanup() async -> Bool {
        if hasPendingApprovalRuns() { return true }
        if await driver.isGeminiWindowFrontmost() { return true }
        if await driver.hasRecallHold() { return true }
        return await driver.hasActiveTemporaryConversation()
    }
    private func releaseApprovalHoldIfCleared(wasNeedsApproval: Bool) async {
        guard wasNeedsApproval, !hasPendingApprovalRuns() else { return }
        if let flag = Self.currentPollApprovalReleaseFlag, flag.withLock({ prev in
            defer { prev = true }
            return prev
        }) { return }
        await driver.releaseRecallHold(reason: "needs_approval")
    }
    private func parkStageUnlessApprovalPending() async { if !hasPendingApprovalRuns() { await driver.parkWindowOnStageIfEnabled() } }
    public static func isQuotaOrRateLimitError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return ["rate limit", "rate_limit", "quota", "429"].contains(where: { lower.contains($0) }) || message.contains("限流") || message.contains("额度")
    }
    private var isKeepUnreadDotEnabled: Bool { environmentProvider()["GDD_KEEP_UNREAD_DOT"] == "1" }
    private var isAutoDeleteManagedAskEnabled: Bool { environmentProvider()["GDD_AUTO_DELETE_MANAGED_ASK"] == "1" }
    public func schedulePostCompletionSidebarCleanup(for run: RunRecord, synchronousForTesting: Bool = false) async {
        let convId = run.conversationId.trimmingCharacters(in: .whitespacesAndNewlines), autoDeleteAsk = isAutoDeleteManagedAskEnabled && run.mode == .ask && !run.strategy.usesSlot
        guard run.status == .done, !run.isTemporary, !convId.isEmpty, !convId.hasPrefix("pending-"), !convId.hasPrefix("ephemeral-"), (!isKeepUnreadDotEnabled || autoDeleteAsk) else { return }
        await uiActor.enqueuePostCompletionSidebarCleanup(convId: convId, autoDeleteManagedAsk: autoDeleteAsk)
        if synchronousForTesting { await flushPendingUnreadDotsIfIdle() } else {
            let pipe = self
            Task.detached(priority: .utility) { await pipe.flushPendingUnreadDotsIfIdle() }
        }
    }
    public func clearUnreadDot(_ convId: String) async {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isKeepUnreadDotEnabled, ledger.isManagedCompletedConversation(clean) else { return }
        await uiActor.enqueuePostCompletionSidebarCleanup(convId: clean, autoDeleteManagedAsk: false)
        await flushPendingUnreadDotsIfIdle()
    }
    public func flushPendingUnreadDotsIfIdle() async {
        let keepUnread = isKeepUnreadDotEnabled, autoDeleteEnabled = isAutoDeleteManagedAskEnabled
        guard (!keepUnread || autoDeleteEnabled), !(await shouldYieldSidebarCleanup()), await uiActor.tryBeginUnreadFlush() else { return }
        try? await uiActor.withSerialUI {
            func yieldRequeue(_ items: [(convId: String, autoDeleteAsk: Bool)]) async -> Bool {
                guard await shouldYieldSidebarCleanup() else { return false }
                await uiActor.requeueDeferredSidebarCleanup(items)
                return true
            }
            while true {
                let batch = await uiActor.drainPendingSidebarCleanupBatch()
                guard !batch.isEmpty, !(await yieldRequeue(batch)) else { return }
                for idx in batch.indices {
                    let tail = Array(batch[idx...]), item = batch[idx]
                    if await yieldRequeue(tail) { return }
                    if item.autoDeleteAsk {
                        if ledger.isManagedAutoDeletableAskConversation(item.convId), !(await driver.deleteManagedConversation(item.convId)), await yieldRequeue(tail) { return }
                        continue
                    }
                    guard !keepUnread, ledger.isManagedCompletedConversation(item.convId), let desc = await driver.readSidebarConversationDescription(item.convId), UnreadSidebarInspector.hasUnreadReadySuffix(desc) else { continue }
                    guard await driver.pressSidebarConversation(item.convId) else {
                        if await yieldRequeue(tail) { return }
                        continue
                    }
                    await sleepNs(unreadVerifyDelayNanoseconds)
                    guard let afterDesc = await driver.readSidebarConversationDescription(item.convId), UnreadSidebarInspector.hasUnreadReadySuffix(afterDesc) else { continue }
                    if await yieldRequeue(tail) { return }
                    let bounceDelay = min(unreadVerifyDelayNanoseconds, 60_000_000)
                    if await driver.pressBounceAwayForUnreadClear(excluding: item.convId, allowedManagedConvIds: ledger.managedCompletedConversationIds(excluding: item.convId)) {
                        await sleepNs(bounceDelay)
                        if await yieldRequeue(tail) { return }
                        _ = await driver.pressSidebarConversation(item.convId)
                        await sleepNs(bounceDelay)
                    } else if await yieldRequeue(tail) { return }
                    if let finalDesc = await driver.readSidebarConversationDescription(item.convId), UnreadSidebarInspector.hasUnreadReadySuffix(finalDesc) {
                        StderrLog.write("[gdd] clearUnreadDot bounded fallback exhausted for \(item.convId); giving up without loop.")
                    }
                }
            }
        }
        await uiActor.endUnreadFlush()
    }
    @discardableResult
    public func reapStaleRuns(staleAskSeconds: TimeInterval = 3600, now: Double = Date().timeIntervalSince1970) -> [RunRecord] {
        let cutoff = now - max(1, staleAskSeconds)
        return ledger.listStaleRunningAskRuns(olderThanCutoff: cutoff, limit: 100).compactMap { c in
            guard c.status == .running, !c.strategy.usesSlot, c.mode == .ask, max(c.updatedAt, c.lastProgressAt ?? c.createdAt) <= cutoff,
                  let u = try? ledger.mutateRun(c.runId, { if $0.status == .running && !$0.strategy.usesSlot { ($0.status, $0.errorReason) = (.cancelled, "Reaped stale unmonitored Ask run.") } }), u.status == .cancelled else { return nil }
            return u
        }
    }
    public static func hasRecentSlotDiskActivity(slotPath: String, withinSeconds: TimeInterval = 600, now: Double = Date().timeIntervalSince1970) -> Bool {
        let cutoff = now - max(1, withinSeconds), root = URL(fileURLWithPath: slotPath, isDirectory: true), skip: Set<String> = [".git", ".build", ".swiftpm", "node_modules"]
        func statNonSymlink(_ path: String) -> (fmt: mode_t, mtime: Double)? {
            var st = Darwin.stat()
            guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return nil }
            return (st.st_mode & S_IFMT, Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
        }
        if ["workspace/.git/index", "workspace/.git/logs/HEAD"].contains(where: { statNonSymlink(root.appendingPathComponent($0).path).map { $0.fmt == S_IFREG && $0.mtime >= cutoff } == true }) { return true }
        func scan(_ dir: URL, _ depth: Int) -> Bool {
            guard depth <= 10, let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return false }
            return items.contains { item in
                guard !skip.contains(item.lastPathComponent), let info = statNonSymlink(item.path) else { return false }
                return ((info.fmt == S_IFREG || info.fmt == S_IFDIR) && info.mtime >= cutoff) || (info.fmt == S_IFDIR && scan(item, depth + 1))
            }
        }
        return scan(root.appendingPathComponent("outputs", isDirectory: true), 1) || scan(root.appendingPathComponent("workspace", isDirectory: true), 1)
    }
    private func refreshGraceProtectedLeases(now: Double = Date().timeIntervalSince1970) {
        for slot in ledger.loadAllSlots() where slot.status == "leased" {
            guard let rid = slot.runId, let exp = slot.expiresAt, exp <= now, let run = ledger.getRun(rid), run.status == .running, run.slotId == slot.slotId, Self.slotOwnsRun(slot, run) else { continue }
            if now <= exp + 600 || Self.hasRecentSlotDiskActivity(slotPath: run.folder ?? slot.path, withinSeconds: 600, now: now) { workspace.renewSlotLease(slotId: slot.slotId, now: now) }
        }
    }
    public func tickBackgroundKeeper(now: Double = Date().timeIntervalSince1970) async -> BackgroundKeeperTickReport {
        let counts = Task.isCancelled ? (running: 0, queued: 0) : ledger.activeRunningAndQueuedCounts()
        if Task.isCancelled || (counts.running == 0 && counts.queued == 0) { return BackgroundKeeperTickReport(shortCircuited: true) }
        var report = BackgroundKeeperTickReport()
        for run in ledger.listActiveSlotRuns(limit: 24) {
            if Task.isCancelled { break }
            guard run.status == .running, !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
            if let slotPath = run.folder, let st = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: run.runNonce)?.status?.lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st) {
                if let u = try? await pollSingleRunOnce(run, verifyProfile: .none, checkAXNow: false, autoDrain: false) {
                    if u.status == .done && u.deliveryState == .pendingDelivery { report.harvestedIds.append(run.runId) }
                    else if u.status == .needsApproval { report.approvalIds.append(run.runId) }
                    else if u.status == .failed { report.failedIds.append(run.runId) }
                }
                continue
            }
            guard let sid = run.slotId, let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }) else { continue }
            func verifyOwned(_ candidate: SlotLeaseRecord?) -> Bool {
                if let candidate, Self.slotOwnsRun(candidate, run) { return true }
                if let c = try? ledger.mutateRun(run.runId, { if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId { ($0.status, $0.errorReason) = (.cancelled, "Reaped orphaned slot run (slot reassigned).") } }), c.status == .cancelled { report.reapedOrphanIds.append(run.runId) }
                return false
            }
            guard verifyOwned(slot), let expiresAt = slot.expiresAt else { continue }
            let slotPath = run.folder ?? slot.path
            if now <= expiresAt + 600 || Self.hasRecentSlotDiskActivity(slotPath: slotPath, withinSeconds: 600, now: now) {
                if expiresAt - now < 300 { workspace.renewSlotLease(slotId: sid, now: now) }
                continue
            }
            guard await uiActor.tryClaimHarvest(run.runId) else { continue }
            defer { uiActor.releaseHarvestSync(run.runId) }
            guard verifyOwned(ledger.loadAllSlots().first(where: { $0.slotId == sid })) else { continue }
            let wsExists = FileManager.default.fileExists(atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("workspace", isDirectory: true).path)
            let snap = ((run.strategy == .slotGit && wsExists) || Self.slotOutputsContainAnyFile(slotPath: slotPath)) ? ((try? await workspace.snapshotPartial(slotPath: slotPath, runId: run.runId, tag: "orphan")) ?? run.partialSnapshotPath) : run.partialSnapshotPath
            if let rechecked = ledger.loadAllSlots().first(where: { $0.slotId == sid }), Self.slotOwnsRun(rechecked, run), let releaseKey = rechecked.leaseId ?? run.leaseId { _ = try? workspace.releaseSlot(releaseKey, force: true) }
            if let c = try? ledger.mutateRun(run.runId, { if $0.status == .running && $0.slotId == sid && $0.leaseId == run.leaseId { ($0.status, $0.partialSnapshotPath, $0.errorReason) = (.cancelled, snap ?? $0.partialSnapshotPath, "Reaped orphaned slot run (lease expired & inactive).") } }), c.status == .cancelled {
                report.reapedOrphanIds.append(run.runId)
            }
        }
        if !Task.isCancelled {
            report.reapedOrphanIds.append(contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
            if ledger.queuedRunCount() > 0 && !hasPendingApprovalRuns() && shouldAutoDrainProvider() { report.dequeuedIds = (await drainQueueIfPossible()).map(\.runId) }
        }
        return report
    }
    private func submitBoundSlotRequest<T: Sendable>(_ req: SubmitRequest, workspace acq: AcquiredWorkspace, onSubmitted: @Sendable (SubmitResult) throws -> T) async throws -> T {
        do {
            return try await uiActor.withSerialUI {
                let sub = try await driver.submit(req)
                workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                return try onSubmitted(sub)
            }
        } catch {
            _ = try? workspace.releaseSlot(acq.leaseId, force: true)
            throw error
        }
    }
    public func launchPlan(tracks: [CompiledTrack], files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil, verifyProfile: VerifyProfile = .none, reviewGate: Bool = false, outputFile: String? = nil, sessionId: String? = nil, detach: Bool = false, authorizedFolders: [AuthorizedFolderEntry]? = nil) async throws -> (runs: [RunRecord], warnings: [String]) {
        for i in 0..<tracks.count where tracks[i].folder != nil {
            for j in (i + 1)..<tracks.count where tracks[j].folder != nil && Security.pathsOverlap(tracks[i].folder!, tracks[j].folder!) {
                throw SecurityError.forbiddenMountPath("Concurrent tasks mount overlapping folders ('\(tracks[i].folder!)' vs '\(tracks[j].folder!)').")
            }
        }
        try files.forEach { _ = try Security.validateInputFile($0.path) }
        if let repoDir, !repoDir.isEmpty { _ = try Security.validateMountFolderPath(repoDir) }
        if let diff, !diff.isEmpty { _ = try Security.validateDiffSpec(diff) }
        for track in tracks {
            if let sr = track.sourceRepo, !sr.isEmpty {
                let validSR = try Security.validateMountFolderPath(sr)
                if track.strategy == .slotGit && !FileManager.default.fileExists(atPath: (validSR as NSString).appendingPathComponent(".git")) { throw SecurityError.invalidPath("Not a git repo: \(validSR)") }
            }
            if let ef = track.folder, !ef.isEmpty { _ = try Security.validateMountFolderPath(ef) }
        }
        let authFolders: [AuthorizedFolderEntry] = if let provided = authorizedFolders { provided } else { await currentAuthorizedFolders() }
        await parkStageUnlessApprovalPending()
        return try await driver.withBatchFocusScope {
            refreshGraceProtectedLeases()
            _ = await drainQueueCore(authorizedFolders: authFolders)
            var launched: [RunRecord] = [], warnings: [String] = [], queuedCountInBatch = 0
            let batchId: String? = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil, batchOut: String? = tracks.count > 1 ? outputFile : nil
            let baseNow = Date().timeIntervalSince1970, forcePersistentAsk = tracks.count > 1 || reviewGate || ledger.hasAnyActiveRuns()
            let verifyReqJSON = verifyProfile != .none ? JSONValue.object(["requested": .string(verifyProfile.rawValue)]).prettyPrintedJSONString() : nil, reqVerifyRaw = verifyProfile != .none ? verifyProfile.rawValue : nil
            do {
                for (idx, track) in tracks.enumerated() {
                    let singleOut = (tracks.count == 1) ? outputFile : nil, effectiveDiff = diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)
                    let orderedAt = baseNow + Double(idx) * 0.0001, runId = "job-\(UUID().uuidString.prefix(12).lowercased())", nonce = UUID().uuidString.lowercased()
                    if track.strategy.usesSlot {
                        let slotMode = Self.slotMode(for: track.strategy)
                        if let acq = try await tryAcquireIfIdle(sessionId: sessionId, authorizedFolders: authFolders, { pref in
                            try await workspace.acquireSlot(mode: slotMode, runId: runId, runNonce: nonce, brief: track.prompt, sourceRepo: track.sourceRepo ?? repoDir, inputFiles: files, diff: effectiveDiff, preferredSlot: pref, authorizedFolders: authFolders)
                        }) {
                            warnings.append(contentsOf: acq.warnings)
                            let req = SubmitRequest(prompt: Self.buildSlotIgnitionPrompt(nonce: nonce), mode: .task, model: track.model, level: nil, keepHistory: true, folder: acq.slotPath)
                            launched.append(try await submitBoundSlotRequest(req, workspace: acq) { sub in
                                try upsertAndReturn(RunRecord(runId: runId, conversationId: sub.conversation.id, sessionId: sessionId, batchId: batchId, batchOutputFile: batchOut, title: track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))", roleLabel: track.roleLabel, mode: .task, strategy: track.strategy, model: sub.appliedModel, level: nil, status: .running, deliveryState: .running, stage: reviewGate ? "build" : "primary", reworkCount: 0, maxRework: 1, reviewGate: reviewGate, detach: detach, keepHistory: true, isTemporary: false, slotId: acq.slotId, leaseId: acq.leaseId, branch: acq.branch, baseCommit: acq.baseCommit, folder: acq.slotPath, sourceRepo: acq.sourceRepo, workDir: acq.workDir, outputFile: singleOut, runNonce: nonce, note: Self.joinNotes(track.note, sub.note), requestedVerifyProfile: reqVerifyRaw, verifyJSON: verifyReqJSON, createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt))
                            })
                        } else {
                            let spec = QueuedTaskSpec(prompt: Security.scrubSecrets(track.prompt), files: files, repoDir: repoDir, sourceRepo: track.sourceRepo ?? repoDir, diff: effectiveDiff, slotMode: slotMode, verifyProfile: verifyProfile.rawValue, reviewGate: reviewGate, roleLabel: track.roleLabel, attachDiff: track.attachDiff, model: track.model, mode: .task, strategy: track.strategy, outputFile: singleOut, note: track.note.map(Security.scrubSecrets), restoreSnapshotPath: nil)
                            launched.append(try upsertAndReturn(RunRecord(runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId, batchOutputFile: batchOut, title: track.roleLabel ?? "Queued Slot (\(slotMode))", roleLabel: track.roleLabel, mode: .task, strategy: track.strategy, model: track.model, level: nil, status: .queued, deliveryState: .running, stage: reviewGate ? "build" : "primary", reworkCount: 0, maxRework: 1, reviewGate: reviewGate, detach: detach, keepHistory: true, isTemporary: false, sourceRepo: track.sourceRepo ?? repoDir, outputFile: singleOut, runNonce: nonce, note: Self.joinNotes(track.note, "queued_waiting_for_slot"), requestedVerifyProfile: reqVerifyRaw, verifyJSON: verifyReqJSON, createdAt: orderedAt, updatedAt: orderedAt, queuedSpecJSON: try Self.encodeSpec(spec), lastProgressAt: orderedAt)))
                            queuedCountInBatch += 1
                        }
                    } else {
                        let packed = try await WorkspaceEngine.packSmallContext(basePrompt: track.prompt, files: files, repoDir: repoDir, diff: effectiveDiff)
                        if let w = packed.warning { warnings.append(w) }
                        let baseForcePersistent = track.keepHistory || track.mode == .task || forcePersistentAsk || !launched.isEmpty
                        launched.append(try await uiActor.withSerialUI {
                            let effectiveKeep = baseForcePersistent || ledger.hasAnyActiveRuns()
                            let sub = try await driver.submit(SubmitRequest(prompt: packed.prompt, mode: track.mode, model: track.model, level: track.mode == .task ? nil : track.level, keepHistory: effectiveKeep, folder: track.folder))
                            return try upsertAndReturn(RunRecord(runId: runId, conversationId: sub.conversation.id, sessionId: sessionId, batchId: batchId, batchOutputFile: batchOut, title: track.roleLabel ?? (tracks.count > 1 ? "Track \(idx + 1)" : nil), roleLabel: track.roleLabel, mode: track.mode, strategy: .ephemeralAsk, model: sub.appliedModel, level: track.mode == .task ? nil : sub.appliedLevel, status: .running, deliveryState: .running, stage: "primary", reviewGate: false, detach: detach, keepHistory: effectiveKeep, isTemporary: sub.conversation.isTemporary, folder: sub.appliedFolder ?? track.folder, outputFile: singleOut, runNonce: nonce, note: Self.joinNotes(track.note, sub.note, packed.warning), createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt))
                        })
                    }
                }
            } catch {
                for prev in launched {
                    if prev.status == .running, let lease = prev.leaseId ?? prev.slotId { _ = try? workspace.releaseSlot(lease, force: true) }
                    _ = try? ledger.mutateRun(prev.runId) { ($0.status, $0.errorReason) = (.cancelled, "Rolled back after sibling track launch failed.") }
                }
                throw error
            }
            if queuedCountInBatch > 0 { warnings.append("Queued \(queuedCountInBatch) task(s) in SQLite WAL FIFO queue; they will start automatically as authorized slots become idle.") }
            if let sessionId, let last = launched.last {
                let prev = ledger.getStickySession(sessionId)
                try? ledger.upsertStickySession(SessionStickyRecord(conversationId: sessionId, stickyActive: true, lastRunId: last.runId, lastSlotId: last.slotId ?? prev?.lastSlotId, lastDigest: prev?.lastDigest, lastGlobalDigest: prev?.lastGlobalDigest, lastStopDigest: prev?.lastStopDigest, phase: prev?.phase ?? "build", midTurnKey: prev?.midTurnKey, updatedAt: Date().timeIntervalSince1970))
            }
            return (launched, warnings)
        }
    }
    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard ledger.queuedRunCount() > 0 else { return [] }
        let now = Date().timeIntervalSince1970
        refreshGraceProtectedLeases(now: now)
        let allSlots = workspace.slotStatus()
        if !allSlots.contains(where: { $0.status == "idle" || $0.isExpired(at: now) }) {
            let ready = allSlots.compactMap { slot -> RunRecord? in
                guard slot.status == "leased", let rid = slot.runId, let rec = ledger.getRun(rid), rec.status == .running, let folder = rec.folder,
                      let st = workspace.readValidBeacon(slotPath: folder, expectedNonce: rec.runNonce)?.status?.lowercased(), st == "done" || st == "failed" else { return nil }
                return rec
            }
            if ready.isEmpty { return [] }
            for rec in ready { _ = try? await pollSingleRunOnce(rec, verifyProfile: .none, checkAXNow: false, autoDrain: false) }
        }
        guard !(await driver.isUserActivelyUsingGeminiForeground()), ledger.queuedRunCount() > 0 else { return [] }
        let authFolders = await currentAuthorizedFolders()
        guard workspace.idleSlotCount(authorizedFolders: authFolders) > 0 else { return [] }
        await parkStageUnlessApprovalPending()
        return (try? await driver.withBatchFocusScope { await drainQueueCore(authorizedFolders: authFolders) }) ?? []
    }
    private static func activateSlotRun(_ rec: inout RunRecord, acq: AcquiredWorkspace, sub: SubmitResult, nonce: String, startedAt: Double, note: String?) {
        (rec.status, rec.deliveryState, rec.conversationId, rec.model) = (.running, .running, sub.conversation.id, sub.appliedModel)
        (rec.slotId, rec.leaseId, rec.folder, rec.workDir) = (acq.slotId, acq.leaseId, acq.slotPath, acq.workDir)
        (rec.branch, rec.baseCommit, rec.sourceRepo) = (acq.branch ?? rec.branch, acq.baseCommit ?? rec.baseCommit, acq.sourceRepo ?? rec.sourceRepo)
        (rec.runNonce, rec.queuedSpecJSON, rec.errorReason, rec.note, rec.createdAt, rec.lastProgressAt, rec.elapsedSeconds) = (nonce, nil, nil, note, startedAt, startedAt, 0)
    }
    private func drainQueueCore(authorizedFolders: [AuthorizedFolderEntry]) async -> [RunRecord] {
        let candidates = ledger.listQueuedRuns(limit: 16)
        guard !candidates.isEmpty else { return [] }
        let now = Date().timeIntervalSince1970, activeLeaseRunIds = Set(workspace.slotStatus().compactMap { $0.status != "idle" ? $0.runId : nil })
        for c in candidates where c.slotId == "claiming" && (now - c.updatedAt) > 180 && !activeLeaseRunIds.contains(c.runId) {
            _ = try? ledger.mutateRun(c.runId) { if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil } }
        }
        var started: [RunRecord] = []
        for candidate in candidates {
            if Task.isCancelled || workspace.idleSlotCount(authorizedFolders: authorizedFolders) == 0 { break }
            var claimedSpec: QueuedTaskSpec?
            _ = try? ledger.mutateRun(candidate.runId) { rec in
                guard rec.status == .queued, rec.slotId == nil, let data = rec.queuedSpecJSON?.data(using: .utf8), let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data) else { return }
                (rec.slotId, claimedSpec) = ("claiming", decoded)
            }
            guard let spec = claimedSpec else { continue }
            let nonce = UUID().uuidString.lowercased(), preferredSlot = await resolvePreferredSlotId(sessionId: candidate.sessionId, authorizedFolders: authorizedFolders)
            enum DrainOutcome: Sendable { case started(RunRecord?), retryLater }
            let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> DrainOutcome in
                do {
                    let (acq, ignitionPrompt): (AcquiredWorkspace, String) = if let snapPath = spec.restoreSnapshotPath, !snapPath.isEmpty {
                        (try await workspace.acquireSlotFromPartialSnapshot(snapshotPath: snapPath, mode: spec.slotMode, runId: candidate.runId, oldNonce: candidate.runNonce, newNonce: nonce, fallbackBrief: spec.prompt, sourceRepo: spec.sourceRepo ?? candidate.sourceRepo, baseCommit: candidate.baseCommit, branch: candidate.branch, preferredSlot: preferredSlot, authorizedFolders: authorizedFolders), Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt))
                    } else {
                        (try await workspace.acquireSlot(mode: spec.slotMode, runId: candidate.runId, runNonce: nonce, brief: spec.prompt, sourceRepo: spec.sourceRepo ?? spec.repoDir, inputFiles: spec.files, diff: spec.diff, preferredSlot: preferredSlot, authorizedFolders: authorizedFolders), Self.buildSlotIgnitionPrompt(nonce: nonce))
                    }
                    let req = SubmitRequest(prompt: ignitionPrompt, mode: .task, model: spec.model, level: nil, keepHistory: true, folder: acq.slotPath)
                    let updated = try await submitBoundSlotRequest(req, workspace: acq) { sub in
                        let startedAt = Date().timeIntervalSince1970, mergedNote = Self.joinNotes(spec.note, sub.note, "dequeued_to_\(acq.slotId)")
                        return try? ledger.mutateRun(candidate.runId) { rec in
                            rec.title = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                            Self.activateSlotRun(&rec, acq: acq, sub: sub, nonce: nonce, startedAt: startedAt, note: mergedNote)
                        }
                    }
                    return .started(updated)
                } catch where error is CancellationError || WorkspaceEngine.isAllSlotsBusyError(error) {
                    _ = try? ledger.mutateRun(candidate.runId) { if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil } }
                    return .retryLater
                } catch {
                    let safeReason = FailureReasonSanitizer.sanitize(error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId, slotId: candidate.slotId)
                    _ = try? ledger.mutateRun(candidate.runId) { ($0.status, $0.slotId, $0.queuedSpecJSON, $0.errorReason) = (.failed, nil, nil, safeReason) }
                    return .started(nil)
                }
            }
            if case .started(let updated?) = outcome { started.append(updated) } else if case .retryLater = outcome { break }
        }
        return started
    }
    public func awaitRuns(runIds: [String], waitMode: String = "all", waitSeconds: Int = 100, verifyProfile: VerifyProfile = .none) async throws -> BatchWaitResult {
        let clampedBudget = deadlineOverrideSeconds ?? TimeInterval(min(1800, max(15, waitSeconds)))
        let waitStartedAt = Date(), deadline = waitStartedAt.addingTimeInterval(clampedBudget), stopOnAny = waitMode.lowercased() == "any"
        var lastHeartbeatAt = waitStartedAt, states: [String: RunRecord] = [:], polls = 0
        for id in runIds {
            guard let rec = ledger.getRun(id) else { throw SecurityError.invalidPath("Run/Job '\(id)' not found in ledger.") }
            states[id] = rec
        }
        let baseSec = max(0.01, Double(pollIntervalNanoseconds) / 1_000_000_000.0)
        while true {
            try Task.checkCancellation()
            await autoDrainIfAllowed()
            try Task.checkCancellation()
            var anyTerminalOrApproval = false, allSettled = true
            for (idx, id) in runIds.enumerated() {
                if let latest = ledger.getRun(id), (states[id]?.status == .queued || latest.status != states[id]?.status) { states[id] = latest }
                guard let current = states[id] else { continue }
                if current.status.isTerminal { anyTerminalOrApproval = true }
                else if current.status == .queued { allSettled = false }
                else {
                    let updated = try await pollSingleRunOnce(current, verifyProfile: verifyProfile, checkAXNow: current.strategy.usesSlot ? (polls > 0 && (polls + idx) % 6 == 0) : true)
                    states[id] = updated
                    if updated.status.isTerminal || updated.status == .needsApproval { anyTerminalOrApproval = true } else { allSettled = false }
                }
            }
            if allSettled || (stopOnAny && anyTerminalOrApproval) || Date() >= deadline { break }
            if let hbInterval = progressHeartbeatSeconds, hbInterval > 0, Date().timeIntervalSince(lastHeartbeatAt) >= hbInterval {
                lastHeartbeatAt = Date()
                let snapRuns = runIds.compactMap { states[$0] }, activeParts = snapRuns.filter { !$0.status.isTerminal }.map { "\($0.runId)(\($0.status.rawValue)\($0.slotId.map { ":\($0)" } ?? ""))" }.joined(separator: ", ")
                StderrLog.write("[gdd wait] \(Int(lastHeartbeatAt.timeIntervalSince(waitStartedAt)))s elapsed: \(snapRuns.filter(\.status.isTerminal).count)/\(runIds.count) terminal; pending: \(activeParts)")
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)
            var slotTargets: [(slotPath: String, expectedNonce: String)] = runIds.compactMap { states[$0] }.compactMap { ($0.status == .running && $0.strategy.usesSlot && $0.folder != nil) ? ($0.folder!, $0.runNonce) : nil }
            if slotTargets.isEmpty && runIds.contains(where: { states[$0]?.status == .queued }) {
                slotTargets = ledger.listRuns(limit: 12, activeOnly: true).compactMap { ($0.status == .running && $0.strategy.usesSlot && $0.folder != nil) ? ($0.folder!, $0.runNonce) : nil }
            }
            if !slotTargets.isEmpty { await workspace.waitForAnyBeaconEvent(slots: slotTargets, maxWait: min(remaining, min(5.0, baseSec * Double(min(12, polls))))) }
            else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: { $0.status == .running && !$0.conversationId.isEmpty }) { await driver.waitForTurnSignal(runningAsk.conversationRef, maxWait: min(remaining, min(2.0, baseSec * Double(min(3, polls))))) }
            else { try? await Task.sleep(nanoseconds: UInt64(min(remaining, min(1.0, baseSec * Double(min(3, polls)))) * 1_000_000_000)) }
        }
        let ordered: [RunRecord] = runIds.compactMap { id in
            guard var rec = ledger.getRun(id) ?? states[id] else { return nil }
            if rec.status == .done && rec.deliveryState != .delivered {
                if let saved = try? ledger.mutateRun(rec.runId, { if $0.status == .done { $0.deliveryState = .delivered } }) { rec = saved } else { rec.deliveryState = .delivered }
            }
            return rec
        }
        return BatchWaitResult(runs: ordered, completedIds: ordered.filter { $0.status == .done }.map(\.runId), stillRunningIds: ordered.filter { $0.status == .running || $0.status == .queued }.map(\.runId), approvalRuns: ordered.filter { $0.status == .needsApproval })
    }
    private func transitionToNeedsApproval(_ current: RunRecord, prompt: String, buttons: [String], wallElapsed: Double, now: Double) async throws -> RunRecord {
        if current.strategy.usesSlot, let sid = current.slotId { workspace.renewSlotLease(slotId: sid) }
        if current.status != .needsApproval { await driver.recallWindowToMainDisplay(reason: "needs_approval") }
        return try ledger.mutateRun(current.runId) {
            ($0.status, $0.deliveryState, $0.elapsedSeconds, $0.lastProgressAt, $0.ignoredDomDoneCount, $0.approvalPrompt, $0.approvalButtons) = (.needsApproval, .running, wallElapsed, now, 0, Security.scrubSecrets(prompt), buttons)
        } ?? current
    }
    private func failNonSlotRun(_ run: RunRecord, reason: String, wallElapsed: Double) throws -> RunRecord {
        try ledger.mutateRun(run.runId) { ($0.status, $0.errorReason, $0.elapsedSeconds) = (.failed, reason, wallElapsed) } ?? run
    }
    private func ignorePrematureSlotDone(_ active: RunRecord, note: String, timeoutReason: (Int) -> String, wallElapsed: Double, autoDrain: Bool) async throws -> RunRecord {
        let nextIgnored = active.ignoredDomDoneCount + 1
        return nextIgnored > maxIgnoredDomDoneChecks
            ? try await handleSlotInterruptionFailure(active, reason: timeoutReason(nextIgnored), forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
            : (try ledger.mutateRun(active.runId) { ($0.status, $0.elapsedSeconds, $0.note, $0.ignoredDomDoneCount) = (.running, wallElapsed, note, nextIgnored) } ?? active)
    }
    private func pollSingleRunOnce(_ current: RunRecord, verifyProfile: VerifyProfile, checkAXNow: Bool, autoDrain: Bool = true) async throws -> RunRecord {
        let wasNeedsApproval = (current.status == .needsApproval)
        return try await Self.$currentPollApprovalReleaseFlag.withValue(OSAllocatedUnfairLock(initialState: false)) {
            let updated: RunRecord = try await {
                let now = Date().timeIntervalSince1970, wallElapsed = max(0, now - current.createdAt)
                if current.strategy.usesSlot, let slotPath = current.folder, let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: current.runNonce), let st = beacon.status?.lowercased() {
                    if st == "done" { return try await finalizeSlotRun(current, beaconMarkdown: beacon.summary, verifyProfile: verifyProfile, wallElapsed: wallElapsed, autoDrain: autoDrain) }
                    if st == "failed" {
                        return try await withClaimedHarvest(current) {
                            let nonVagueIssues = beacon.blockingIssues?.filter { !FailureReasonSanitizer.isVagueOrIconOnly($0) } ?? []
                            let rawReason = (beacon.summary.flatMap { FailureReasonSanitizer.isVagueOrIconOnly($0) ? nil : $0 }) ?? (nonVagueIssues.isEmpty ? beacon.summary : nonVagueIssues.joined(separator: "; "))
                            let err = FailureReasonSanitizer.sanitize(rawReason ?? "Slot task reported failed in STATUS.json.", stage: "file_bus_beacon", runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
                            return try await failAndReleaseSlot(current, reason: err, snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                    }
                    if st == "needs_approval" || st == "blocked" {
                        return try await transitionToNeedsApproval(current, prompt: beacon.summary ?? "Slot task reported '\(st)' in STATUS.json.", buttons: beacon.blockingIssues ?? [], wallElapsed: wallElapsed, now: now)
                    }
                }
                var active = current
                if active.conversationId.hasPrefix("pending-") {
                    let knownIds = Set((ledger.listRuns(limit: 100, activeOnly: false).filter { $0.runId != active.runId }.map(\.conversationId) + workspace.slotStatus().filter { $0.runId != active.runId }.compactMap(\.convId)).filter { !$0.isEmpty && !$0.hasPrefix("pending-") && !$0.hasPrefix("ephemeral-") })
                    let pendingRef = active.conversationRef
                    if let resolved = try? await uiActor.withSerialUI({ try await driver.resolvePendingConversation(pendingRef, knownExistingConversationIds: knownIds) }), !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") {
                        if let sid = active.slotId { workspace.bindConversation(slotId: sid, convId: resolved.id) }
                        if let saved = try? ledger.mutateRun(active.runId, {
                            $0.conversationId = resolved.id
                            if let t = resolved.title, ($0.title == nil || $0.title?.isEmpty == true) { $0.title = t }
                        }) { active = saved } else { active.conversationId = resolved.id }
                    }
                    if active.conversationId.hasPrefix("pending-") {
                        guard wallElapsed < pendingConversationTimeoutSeconds else {
                            let timeoutReason = "pending_conversation_bind_timeout: sidebar conversation ID ('\(active.conversationId)') could not be resolved within \(Int(pendingConversationTimeoutSeconds.rounded()))s."
                            return active.strategy.usesSlot ? try await handleSlotInterruptionFailure(active, reason: timeoutReason, forceNewConversation: true, wallElapsed: wallElapsed, autoDrain: autoDrain) : try failNonSlotRun(active, reason: timeoutReason, wallElapsed: wallElapsed)
                        }
                        return Self.withElapsed(active, wallElapsed)
                    }
                }
                if active.strategy.usesSlot && (!checkAXNow || active.conversationId.isEmpty) { return Self.withElapsed(active, wallElapsed) }
                let turn: TurnState, activeConvRef = active.conversationRef
                do { turn = try await uiActor.withSerialUI { try await driver.read(activeConvRef) } }
                catch let err as DriverError where err.isRecoverableTransient {
                    let nextNote = "transient_retry: \(err.localizedDescription)"
                    if active.note == nextNote && (now - active.updatedAt) < 60 { return Self.withElapsed(active, wallElapsed) }
                    if active.strategy.usesSlot, let sid = active.slotId, (now - active.updatedAt) >= 60 { workspace.renewSlotLease(slotId: sid) }
                    return try ledger.mutateRun(active.runId) { ($0.elapsedSeconds, $0.lastProgressAt, $0.note) = (wallElapsed, now, nextNote) } ?? active
                } catch {
                    let drvErr = error as? DriverError
                    let reason = FailureReasonSanitizer.sanitize(error.localizedDescription, stage: "driver_read", runId: active.runId, slotId: active.slotId, conversationId: active.conversationId, extraContext: drvErr.map { "code=\($0.errorCode)" })
                    guard active.strategy.usesSlot else { return try failNonSlotRun(active, reason: reason, wallElapsed: wallElapsed) }
                    if Self.isQuotaOrRateLimitError(reason) { return try await failSlotOnQuotaCooldown(active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain) }
                    let forceNew = if case .conversationNotFound? = drvErr { true } else { false }
                    return try await handleSlotInterruptionFailure(active, reason: reason, forceNewConversation: forceNew, wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
                switch turn {
                case .running(let elapsed):
                    let renewSlot = active.strategy.usesSlot && active.slotId != nil && (now - active.updatedAt) >= 60
                    if renewSlot, let sid = active.slotId { workspace.renewSlotLease(slotId: sid) }
                    guard renewSlot || active.status != .running || active.approvalPrompt != nil || active.ignoredDomDoneCount > 0 else { return Self.withElapsed(active, max(elapsed, wallElapsed)) }
                    return try ledger.mutateRun(active.runId) { ($0.status, $0.elapsedSeconds, $0.lastProgressAt, $0.ignoredDomDoneCount, $0.approvalPrompt, $0.approvalButtons) = (.running, max(elapsed, wallElapsed), now, 0, nil, []) } ?? active
                case .needsApproval(let prompt, let buttons):
                    return try await transitionToNeedsApproval(active, prompt: prompt, buttons: buttons, wallElapsed: wallElapsed, now: now)
                case .failed(let rawReason):
                    let reason = FailureReasonSanitizer.sanitize(rawReason, stage: "ax_turn_failed", runId: active.runId, slotId: active.slotId, conversationId: active.conversationId)
                    if Self.isQuotaOrRateLimitError(reason) {
                        if active.strategy.usesSlot { return try await failSlotOnQuotaCooldown(active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain) }
                        ledger.setTierCooldown(tier: active.model, durationSeconds: 900, reason: reason)
                        return try failNonSlotRun(active, reason: reason, wallElapsed: wallElapsed)
                    }
                    return active.strategy.usesSlot ? try await handleSlotInterruptionFailure(active, reason: reason, forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain) : try failNonSlotRun(active, reason: reason, wallElapsed: wallElapsed)
                case .done(let markdown, let steps):
                    let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if active.strategy.usesSlot {
                        let validBeacon = active.folder.flatMap { workspace.readValidBeacon(slotPath: $0, expectedNonce: active.runNonce) }
                        if validBeacon == nil {
                            let hasDiskMismatch = active.folder.map { Self.hasMismatchedBeaconOnDisk(slotPath: $0, expectedNonce: active.runNonce) } ?? false
                            if active.strategy == .slotReadOnly && !hasDiskMismatch {
                                return (cleaned.isEmpty && steps.isEmpty)
                                    ? try await handleSlotInterruptionFailure(active, reason: "empty_response_after_completion: readonly slot turn ended without readable output.", forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                                    : try await finalizeSlotRun(active, beaconMarkdown: markdown, verifyProfile: verifyProfile, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                            let hasOutputs = active.folder.map { Self.slotOutputsContainAnyFile(slotPath: $0) } ?? false
                            let hasGit = (active.strategy == .slotGit && active.folder != nil) ? await Self.slotGitHasAnyChanges(slotPath: active.folder!, baseCommit: active.baseCommit) : false
                            if hasDiskMismatch || (!hasGit && Self.containsMismatchedRunNonce(in: markdown, expectedNonce: active.runNonce)) {
                                return try await ignorePrematureSlotDone(active, note: "ignored_cross_conversation_mismatched_run_nonce", timeoutReason: { "mismatched_run_nonce_after_\($0)_verified_polls: target conversation finished without matching STATUS.json." }, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                            if !(hasOutputs || hasGit) {
                                return (cleaned.isEmpty && steps.isEmpty)
                                    ? try await handleSlotInterruptionFailure(active, reason: "empty_response_after_completion: slot turn ended without STATUS.json or readable output.", forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                                    : try await ignorePrematureSlotDone(active, note: "ignored_dom_done_without_status_beacon", timeoutReason: { "missing_status_beacon_after_dom_done: target slot conversation finished (\($0) verified checks) without STATUS.json or disk deliverables." }, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                        }
                        return try await finalizeSlotRun(active, beaconMarkdown: validBeacon?.summary ?? markdown, verifyProfile: verifyProfile, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    if cleaned.isEmpty && steps.isEmpty { return try failNonSlotRun(active, reason: "empty_response_after_completion: Gemini.app finished with no readable output (retry safe).", wallElapsed: wallElapsed) }
                    let savedTo = (active.savedTo == nil && active.outputFile?.isEmpty == false) ? (try Security.writeExplicitOutput(to: active.outputFile!, content: cleaned)) : active.savedTo
                    let completedAsk = try ledger.mutateRun(active.runId) {
                        ($0.status, $0.deliveryState, $0.markdown, $0.steps, $0.savedTo, $0.elapsedSeconds, $0.lastProgressAt, $0.ignoredDomDoneCount, $0.approvalPrompt, $0.approvalButtons) = (.done, .pendingDelivery, cleaned, steps, savedTo, wallElapsed, now, 0, nil, [])
                    } ?? active
                    await schedulePostCompletionSidebarCleanup(for: completedAsk)
                    return completedAsk
                }
            }()
            if wasNeedsApproval && updated.status != .needsApproval { await releaseApprovalHoldIfCleared(wasNeedsApproval: true) }
            return updated
        }
    }
    private func failAndReleaseSlot(_ current: RunRecord, reason: String, snapshotTag: String, fallbackSnapshot: String? = nil, note: String?, wallElapsed: Double, autoDrain: Bool, extraMutation: ((inout RunRecord) -> Void)? = nil) async throws -> RunRecord {
        var snap = fallbackSnapshot ?? current.partialSnapshotPath
        if let slotPath = current.folder { snap = (try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: snapshotTag)) ?? snap }
        if let lease = current.leaseId ?? current.slotId { _ = try? workspace.releaseSlot(lease, force: true) }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
        await autoDrainIfAllowed(autoDrain)
        let safeReason = FailureReasonSanitizer.sanitize(reason, stage: current.stage, runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
        return try ledger.mutateRun(current.runId) { rec in
            (rec.status, rec.errorReason, rec.elapsedSeconds, rec.partialSnapshotPath) = (.failed, safeReason, wallElapsed, snap ?? rec.partialSnapshotPath)
            if let note { rec.note = note }
            extraMutation?(&rec)
        } ?? current
    }
    private func failSlotOnQuotaCooldown(_ current: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true) async throws -> RunRecord {
        try await withClaimedHarvest(current) {
            ledger.setTierCooldown(tier: current.model, durationSeconds: 900, reason: reason)
            return try await failAndReleaseSlot(current, reason: reason, snapshotTag: "quota", note: "quota_or_rate_limit_cooldown (partial snapshot saved)", wallElapsed: wallElapsed, autoDrain: autoDrain)
        }
    }
    private static func isRetryableRelaySubmitError(_ error: Error) -> Bool {
        if error is CancellationError || error is SecurityError || error is PresetError { return false }
        if let drvErr = error as? DriverError, case .unauthorizedFolder = drvErr { return false }
        return !isQuotaOrRateLimitError(error.localizedDescription)
    }
    private func handleSlotInterruptionFailure(_ current: RunRecord, reason: String, forceNewConversation: Bool, wallElapsed: Double, autoDrain: Bool = true) async throws -> RunRecord {
        let normalizedReason = FailureReasonSanitizer.sanitize(reason, stage: current.stage, runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
        guard let slotPath = current.folder, let slotId = current.slotId else { return try failNonSlotRun(current, reason: normalizedReason, wallElapsed: wallElapsed) }
        return try await withClaimedHarvest(current) {
            let maxAllowed = max(0, current.maxAutoResume), exhaustedNote = "auto_resume_exhausted (\(current.autoResumeCount)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover."
            guard current.autoResumeCount < maxAllowed else { return try await failAndReleaseSlot(current, reason: normalizedReason, snapshotTag: "final", note: exhaustedNote, wallElapsed: wallElapsed, autoDrain: autoDrain) }
            let attempt = current.autoResumeCount + 1, snap = try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: "attempt-\(attempt)")
            workspace.renewSlotLease(slotId: slotId)
            let staleStatus = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
            if !Security.isSymlink(staleStatus.path) { try? FileManager.default.removeItem(at: staleStatus) }
            let newNonce = UUID().uuidString.lowercased(), cleanReason = Security.scrubSecrets(normalizedReason)
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
            var resumedSub: SubmitResult?, didRetryRelay = false
            if !forceNewConversation && !current.conversationId.isEmpty {
                let samePrompt = "上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let sameReq = SubmitRequest(prompt: samePrompt, mode: .task, model: current.model, level: nil, keepHistory: true, folder: nil, conversation: current.conversationRef)
                resumedSub = try? await uiActor.withSerialUI { try await driver.submit(sameReq) }
            }
            if resumedSub == nil {
                let relayPrompt = "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(newNonce)`）。\n上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查 `outputs/` 与 `workspace/` 中已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let relayReq = SubmitRequest(prompt: relayPrompt, mode: .task, model: current.model, level: nil, keepHistory: true, folder: slotPath, conversation: nil)
                var lastRelayError: Error?
                do {
                    resumedSub = try await submitBoundOrThrow(relayReq, slotId: slotId)
                } catch {
                    lastRelayError = error
                    if Self.isRetryableRelaySubmitError(error) {
                        if relayRetryDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: relayRetryDelayNanoseconds) }
                        try Task.checkCancellation()
                        didRetryRelay = true
                        do { (resumedSub, lastRelayError) = (try await submitBoundOrThrow(relayReq, slotId: slotId), nil) } catch { lastRelayError = error }
                    }
                }
                if resumedSub == nil, let relayError = lastRelayError {
                    let doc = await driver.doctor(includeModels: false, includeFolders: false), docNotes = doc.notes.isEmpty ? "none" : Security.scrubSecrets(doc.notes.joined(separator: " | "))
                    let safeSubmitErr = Security.scrubSecrets(FailureReasonSanitizer.sanitize(relayError.localizedDescription, stage: "auto_resume_relay_submit", runId: current.runId, slotId: slotId, conversationId: current.conversationId))
                    let diag = "slot=\(slotId), attempt=\(attempt)/\(maxAllowed), prev_conv=\(current.conversationId.isEmpty ? "none" : current.conversationId), force_new=\(forceNewConversation), retried=\(didRetryRelay), app_running=\(doc.appRunning), ax_trusted=\(doc.axTrusted), doctor_notes=\(docNotes)"
                    return try await failAndReleaseSlot(current, reason: "auto_resume_submit_failed: \(safeSubmitErr) (cause: \(cleanReason); diag: \(diag))", snapshotTag: "final", fallbackSnapshot: snap, note: "auto_resume_relay_failed (\(attempt)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.", wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
            }
            guard let sub = resumedSub else { return try await failAndReleaseSlot(current, reason: normalizedReason, snapshotTag: "final", note: exhaustedNote, wallElapsed: wallElapsed, autoDrain: autoDrain) }
            let now = Date().timeIntervalSince1970
            return try ledger.mutateRun(current.runId) {
                ($0.status, $0.deliveryState, $0.conversationId, $0.runNonce) = (.running, .running, sub.conversation.id, newNonce)
                ($0.autoResumeCount, $0.ignoredDomDoneCount, $0.lastProgressAt, $0.errorReason, $0.elapsedSeconds) = (attempt, 0, now, nil, wallElapsed)
                ($0.partialSnapshotPath, $0.note) = (snap ?? $0.partialSnapshotPath, didRetryRelay ? "auto_resume \(attempt)/\(maxAllowed) (relay_retried)" : "auto_resume \(attempt)/\(maxAllowed)")
            } ?? current
        }
    }
    private func submitBoundOrThrow(_ req: SubmitRequest, slotId: String) async throws -> SubmitResult {
        let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
        workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
        return sub
    }
    private static func slotOutputsContainAnyFile(slotPath: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("outputs", isDirectory: true).path)) ?? []).contains { !$0.hasPrefix(".") }
    }
    internal static func slotGitHasAnyChanges(slotPath: String, baseCommit: String?) async -> Bool {
        let ws = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("workspace", isDirectory: true)
        guard FileManager.default.fileExists(atPath: ws.appendingPathComponent(".git").path) else { return false }
        let gitEnv = ["PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "GIT_TERMINAL_PROMPT": "0"], baseArgs = ["--no-optional-locks", "-c", "core.hooksPath=/dev/null"]
        if let base = baseCommit?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
           let headRes = try? await SubprocessRunner.run(executable: "/usr/bin/git", arguments: baseArgs + ["rev-parse", "HEAD"], currentDirectory: ws, environment: gitEnv, timeoutSeconds: 10), headRes.exitCode == 0 {
            let head = headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head != base { return true }
        }
        let statusRes = try? await SubprocessRunner.run(executable: "/usr/bin/git", arguments: baseArgs + ["status", "--porcelain=v1", "-unormal"], currentDirectory: ws, environment: gitEnv, timeoutSeconds: 10)
        return statusRes?.exitCode == 0 && !(statusRes?.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
    public static func hasMismatchedBeaconOnDisk(slotPath: String, expectedNonce: String) -> Bool {
        let url = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
              let diskNonce = (try? JSONDecoder().decode(StatusBeacon.self, from: data))?.runNonce?.trimmingCharacters(in: .whitespacesAndNewlines), !diskNonce.isEmpty else { return false }
        return diskNonce.lowercased() != expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    public static func containsMismatchedRunNonce(in text: String, expectedNonce: String) -> Bool {
        let cleanExpected = expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), lowerText = text.lowercased()
        guard !cleanExpected.isEmpty, !lowerText.contains(cleanExpected) else { return false }
        let uuidPat = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", nsRange = NSRange(lowerText.startIndex..<lowerText.endIndex, in: lowerText)
        var extracted: Set<String> = []
        for pattern in ["run_nonce[`\"'\\s:=]+[`\"']?(\(uuidPat))", "\\\"run_nonce\\\"\\s*:\\s*\\\"(\(uuidPat))\\\""] {
            for match in (try? NSRegularExpression(pattern: pattern))?.matches(in: lowerText, range: nsRange) ?? [] where match.numberOfRanges >= 2 {
                if let r = Range(match.range(at: 1), in: lowerText) { extracted.insert(String(lowerText[r])) }
            }
        }
        return !extracted.isEmpty && !extracted.contains(cleanExpected)
    }
    private func finalizeSlotRun(_ current: RunRecord, beaconMarkdown: String?, verifyProfile: VerifyProfile, wallElapsed: Double, autoDrain: Bool = true) async throws -> RunRecord {
        try await uiActor.runNonCancellableAtomicWrite {
            guard let slotPath = current.folder, let slotId = current.slotId else {
                let doneRec = try ledger.mutateRun(current.runId) { ($0.status, $0.deliveryState, $0.markdown, $0.elapsedSeconds) = (.done, .pendingDelivery, beaconMarkdown, wallElapsed) } ?? current
                await schedulePostCompletionSidebarCleanup(for: doneRec)
                return doneRec
            }
            if let latest = ledger.getRun(current.runId), latest.deliveryState != .running { return latest }
            return try await withClaimedHarvest(current) {
                if let latest = ledger.getRun(current.runId), latest.deliveryState != .running { return latest }
                let previousStage = current.stage, slotBaseCommit = workspace.slotStatus().first(where: { $0.slotId == slotId })?.baseCommit ?? current.baseCommit
                let harvest = try await workspace.harvest(slotPath: slotPath, slotId: slotId, mode: Self.slotMode(for: current.strategy), sourceRepo: current.sourceRepo, baseCommit: slotBaseCommit, branch: current.branch, runId: current.runId, expectedNonce: current.runNonce)
                let primaryMd = harvest.primaryMarkdown ?? beaconMarkdown ?? harvest.beacon?.summary ?? "Completed in \(slotId)."
                let snapshotDir = try? await workspace.snapshotStage(slotPath: slotPath, runId: current.runId, stage: previousStage)
                let storedVerify = current.requestedVerifyProfile.flatMap(VerifyProfile.init(rawValue:)) ?? current.verifyJSON?.data(using: .utf8).flatMap { (try? JSONDecoder().decode(JSONValue.self, from: $0))?["requested"]?.stringValue }.flatMap(VerifyProfile.init(rawValue:))
                let effVerify: VerifyProfile = verifyProfile != .none ? verifyProfile : (storedVerify ?? ((current.reviewGate && current.strategy == .slotGit) ? .auto : .none))
                let verifyOut = await VerifyGate.run(profile: effVerify, workDir: snapshotDir.map { current.strategy == .slotGit ? "\($0)/workspace" : $0 } ?? current.workDir, outputFile: current.outputFile, inlineMarkdown: primaryMd, changedFiles: harvest.changedFiles)
                let harvestStr = harvest.toJSON().prettyPrintedJSONString(), verifyStr = verifyOut.toJSON().prettyPrintedJSONString()
                if !verifyOut.passed && !verifyOut.nonReworkable && current.reworkCount < current.maxRework {
                    let nextRound = current.reworkCount + 1, newNonce = UUID().uuidString.lowercased()
                    workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
                    let reworkMsg = "宿主机本地质检未通过（第 \(nextRound) 轮定向修复，仅修以下报错，不要扩大范围）：\n- 校验项：\(verifyOut.profile)\n- 摘要：\(verifyOut.summary)\n- 问题列表：\(verifyOut.issues.joined(separator: "; "))\n- 输出尾部：\n\(verifyOut.outputTail ?? "(none)")\n\n修完后请重新落盘产物，并写入包含新令牌 `run_nonce`: `\(newNonce)` 的 `STATUS.json`。"
                    let req = SubmitRequest(prompt: reworkMsg, mode: .task, model: current.model, level: nil, keepHistory: true, folder: slotPath, conversation: current.conversationRef)
                    do {
                        let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
                        workspace.renewSlotLease(slotId: slotId)
                        return try ledger.mutateRun(current.runId) {
                            ($0.stage, $0.status, $0.deliveryState, $0.reworkCount, $0.runNonce, $0.conversationId) = (previousStage, .running, .running, nextRound, newNonce, sub.conversation.id)
                            ($0.requestedVerifyProfile, $0.verifyJSON, $0.note, $0.elapsedSeconds, $0.lastProgressAt) = (effVerify.rawValue, verifyStr, "auto_rework_verify round \(nextRound)/\(current.maxRework)", wallElapsed, Date().timeIntervalSince1970)
                        } ?? current
                    } catch {
                        return try await failAndReleaseSlot(current, reason: "verify_rework_submit_failed: \(error.localizedDescription) (verify: \(verifyOut.summary))", snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain) { ($0.markdown, $0.harvestJSON, $0.verifyJSON) = (primaryMd, harvestStr, verifyStr) }
                    }
                }
                if effVerify != .none && !verifyOut.passed {
                    return try await failAndReleaseSlot(current, reason: "VerifyGate (\(verifyOut.profile)) failed: \(verifyOut.summary)", snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain) { ($0.markdown, $0.harvestJSON, $0.verifyJSON, $0.approvalPrompt, $0.approvalButtons) = (primaryMd, harvestStr, verifyStr, nil, []) }
                }
                let savedTo = (current.savedTo == nil && current.outputFile?.isEmpty == false) ? (try Security.writeExplicitOutput(to: current.outputFile!, content: primaryMd)) : current.savedTo
                var committed = try ledger.mutateRun(current.runId) {
                    ($0.stage, $0.status, $0.deliveryState, $0.markdown, $0.savedTo, $0.harvestJSON, $0.verifyJSON, $0.elapsedSeconds, $0.lastProgressAt, $0.approvalPrompt, $0.approvalButtons) = (previousStage, .done, .pendingDelivery, primaryMd, savedTo, harvestStr, verifyStr, wallElapsed, Date().timeIntervalSince1970, nil, [])
                } ?? current
                if let lease = current.leaseId ?? current.slotId { _ = try? workspace.releaseSlot(lease, force: true) }
                await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
                await schedulePostCompletionSidebarCleanup(for: committed)
                await autoDrainIfAllowed(autoDrain)
                if current.reviewGate && previousStage == "build" && verifyOut.passed {
                    let reviewModel = ledger.isTierCoolingDown("neon") ? "carbon" : "neon"
                    let patchText = harvest.patchPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }.map { Security.scrubSecrets(String(decoding: $0.prefix(40_000), as: UTF8.self)) } ?? ""
                    let reviewPrompt = "【独立无偏见盲审】请仅依据以下真实代码差异与宿主机测试日志，排查阻断级缺陷（崩溃、并发竞态、安全越界、核心需求遗漏）。\n请严格在结尾输出 JSON 块：`{\"verdict\":\"pass|blocker\",\"blocking_issues\":[...]}`（仅命名或风格建议勿列入 blocking_issues）。\n\n### 宿主机验证结果\n\(verifyOut.summary)\n\n### 代码变更补丁\n```diff\n\(patchText.isEmpty ? Security.scrubSecrets(String(primaryMd.prefix(24_000))) : patchText)\n```"
                    let reviewSummaryJSON: String
                    do {
                        let sub = try await uiActor.withSerialUI { try await driver.submit(SubmitRequest(prompt: reviewPrompt, mode: .ask, model: reviewModel, level: "high", keepHistory: true)) }
                        let revRec = try upsertAndReturn(RunRecord(conversationId: sub.conversation.id, sessionId: current.sessionId, title: "Independent Blind Review (\(current.runId))", mode: .ask, strategy: .ephemeralAsk, model: sub.appliedModel, level: sub.appliedLevel, status: .running, deliveryState: .running, stage: "blind_review", keepHistory: true, isTemporary: sub.conversation.isTemporary))
                        reviewSummaryJSON = JSONValue.object(["review_run_id": .string(revRec.runId), "review_model": .string(reviewModel), "status": .string("dispatched"), "next_action": .string("Call continue(wait, job_id: \"\(revRec.runId)\") or gdd wait --job-id \(revRec.runId) to collect blind review verdict.")]).prettyPrintedJSONString()
                    } catch {
                        reviewSummaryJSON = JSONValue.object(["review_model": .string(reviewModel), "status": .string("dispatch_failed"), "error": .string(Security.scrubSecrets(error.localizedDescription))]).prettyPrintedJSONString()
                    }
                    if let updated = try? ledger.mutateRun(current.runId, { $0.reviewJSON = reviewSummaryJSON }) { committed = updated }
                }
                return committed
            }
        }
    }
    public func resumeRun(runId: String, prompt: String? = nil, outputFile: String? = nil, waitSeconds: Int = 100, noWait: Bool = false) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Job '\(valid)' not found.") }
        guard existing.strategy.usesSlot else { throw SecurityError.invalidPath("Action 'resume' applies to isolated slot runs; use action='reply' for Ask conversations.") }
        guard existing.status == .failed || existing.status == .cancelled else { throw SecurityError.invalidPath("Job '\(valid)' currently has status '\(existing.status.rawValue)'; only failed or cancelled slot runs can be resumed.") }
        guard let snapPath = existing.partialSnapshotPath, FileManager.default.fileExists(atPath: snapPath) else { throw SecurityError.invalidPath("Job '\(valid)' has no saved partial_snapshot_path on disk to resume from.") }
        let slotMode = Self.slotMode(for: existing.strategy), extraInstruction = prompt.map { Security.scrubSecrets($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let authFolders = await currentAuthorizedFolders(), newNonce = UUID().uuidString.lowercased()
        if let acq = try await tryAcquireIfIdle(sessionId: existing.sessionId, authorizedFolders: authFolders, { pref in
            try await workspace.acquireSlotFromPartialSnapshot(snapshotPath: snapPath, mode: slotMode, runId: existing.runId, oldNonce: existing.runNonce, newNonce: newNonce, fallbackBrief: extraInstruction ?? "Continue interrupted task from restored files.", sourceRepo: existing.sourceRepo, baseCommit: existing.baseCommit, branch: existing.branch, preferredSlot: pref, authorizedFolders: authFolders)
        }) {
            let req = SubmitRequest(prompt: Self.buildPartialRestoreIgnitionPrompt(nonce: newNonce, extraPrompt: extraInstruction), mode: .task, model: existing.model, level: nil, keepHistory: true, folder: acq.slotPath)
            await parkStageUnlessApprovalPending()
            let resumed = try await driver.withBatchFocusScope {
                try await submitBoundSlotRequest(req, workspace: acq) { sub in
                    let now = Date().timeIntervalSince1970
                    return try ledger.mutateRun(existing.runId) { rec in
                        Self.activateSlotRun(&rec, acq: acq, sub: sub, nonce: newNonce, startedAt: now, note: "manual_resume restored into \(acq.slotId)")
                        rec.autoResumeCount = 0
                        if let outputFile { (rec.outputFile, rec.savedTo) = (outputFile, nil) }
                    } ?? existing
                }
            }
            return try await finishOrAwait(resumed, noWait: noWait, waitSeconds: waitSeconds)
        }
        let spec = QueuedTaskSpec(prompt: extraInstruction ?? "", files: [], repoDir: existing.sourceRepo, sourceRepo: existing.sourceRepo, diff: nil, slotMode: slotMode, verifyProfile: existing.requestedVerifyProfile ?? "none", reviewGate: existing.reviewGate, roleLabel: existing.roleLabel, attachDiff: false, model: existing.model, mode: .task, strategy: existing.strategy, outputFile: outputFile ?? existing.outputFile, note: "manual_resume_from_snapshot", restoreSnapshotPath: snapPath)
        let specJSON = try Self.encodeSpec(spec), now = Date().timeIntervalSince1970
        let queued = try ledger.mutateRun(existing.runId) { rec in
            (rec.status, rec.deliveryState, rec.slotId, rec.leaseId, rec.folder, rec.workDir) = (.queued, .running, nil, nil, nil, nil)
            (rec.autoResumeCount, rec.errorReason, rec.queuedSpecJSON, rec.createdAt, rec.lastProgressAt, rec.elapsedSeconds, rec.note) = (0, nil, specJSON, now, now, 0, "manual_resume_queued (waiting for idle slot)")
            if let outputFile { (rec.outputFile, rec.savedTo) = (outputFile, nil) }
        } ?? existing
        return try await finishOrAwait(queued, noWait: noWait, waitSeconds: waitSeconds)
    }
    public func followup(runId: String?, conversationId: String?, prompt: String?, approveButton: String?, files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil, outputFile: String? = nil, waitSeconds: Int = 100, noWait: Bool = false) async throws -> RunRecord {
        let existing: RunRecord? = if let runId, !runId.isEmpty {
            if let found = ledger.getRun(try Security.validateJobId(runId)) { found } else { throw SecurityError.invalidPath("Job '\(runId)' not found.") }
        } else if let conversationId, !conversationId.isEmpty { ledger.findRun(byConversationId: conversationId) }
        else { throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.") }
        let convRef = existing?.conversationRef ?? ConversationRef(id: conversationId!, isTemporary: false)
        let mode = existing?.mode ?? .ask, model = existing?.model ?? "carbon", level = (mode == .task) ? nil : existing?.level
        let detachReleasedSlot = existing.map { $0.strategy.usesSlot && ($0.deliveryState != .running || $0.status.isTerminal) } ?? false
        let rotatedNonce: String? = ((existing?.strategy.usesSlot ?? false) && !detachReleasedSlot && approveButton == nil) ? UUID().uuidString.lowercased() : nil
        var finalPrompt = (prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? (try await WorkspaceEngine.packSmallContext(basePrompt: prompt!, files: files, repoDir: repoDir, diff: diff).prompt) : ""
        if let newNonce = rotatedNonce, let ex = existing {
            if let slotPath = ex.folder { workspace.updateBriefNonce(slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce) }
            if !finalPrompt.isEmpty { finalPrompt += "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` 并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）" }
        }
        let req = SubmitRequest(prompt: finalPrompt, mode: mode, model: model, level: level, keepHistory: existing?.keepHistory ?? !convRef.isTemporary, folder: nil, conversation: convRef, approvalButton: approveButton)
        let wasNeedsApproval = (existing?.status == .needsApproval) || (approveButton != nil), sub = try await uiActor.withSerialUI { try await driver.submit(req) }, now = Date().timeIntervalSince1970
        let target: RunRecord
        if let ex = existing {
            if ex.strategy.usesSlot, !detachReleasedSlot, let sid = ex.slotId { workspace.renewSlotLease(slotId: sid) }
            target = try ledger.mutateRun(ex.runId) {
                ($0.status, $0.deliveryState, $0.model, $0.level, $0.approvalPrompt, $0.approvalButtons, $0.errorReason, $0.lastProgressAt) = (.running, .running, sub.appliedModel, mode == .task ? nil : sub.appliedLevel, nil, [], nil, now)
                if approveButton == nil { ($0.elapsedSeconds, $0.createdAt) = (0, now) }
                if detachReleasedSlot { ($0.strategy, $0.slotId, $0.leaseId, $0.folder, $0.workDir) = (.ephemeralAsk, nil, nil, nil, nil) }
                else if let newNonce = rotatedNonce { $0.runNonce = newNonce }
                if let outputFile { ($0.outputFile, $0.savedTo) = (outputFile, nil) }
            } ?? ex
        } else {
            target = try upsertAndReturn(RunRecord(conversationId: sub.conversation.id, mode: sub.appliedMode, strategy: .ephemeralAsk, model: sub.appliedModel, level: sub.appliedLevel, status: .running, deliveryState: .running, keepHistory: !sub.conversation.isTemporary, isTemporary: sub.conversation.isTemporary, outputFile: outputFile, lastProgressAt: now))
        }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        return try await finishOrAwait(target, noWait: noWait, waitSeconds: waitSeconds)
    }
    public func cancelRun(_ runId: String) throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if let lease = existing.leaseId ?? existing.slotId, lease != "claiming" { _ = try? workspace.releaseSlot(lease, force: true) }
        return try ledger.mutateRun(valid) { ($0.status, $0.errorReason, $0.queuedSpecJSON, $0.approvalPrompt, $0.approvalButtons) = (.cancelled, "Cancelled by user.", nil, nil, []) } ?? existing
    }
    public func cancelRunAndDrain(_ runId: String) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId), wasNeedsApproval = (ledger.getRun(valid)?.status == .needsApproval)
        let cancelled = try cancelRun(valid)
        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        await autoDrainIfAllowed()
        return cancelled
    }
    private static func buildSlotIgnitionPrompt(nonce: String) -> String {
        "请读取当前关联文件夹根目录的 `BRIEF.md`，严格按其中要求在隔离目录内完成任务（运行校验令牌 `run_nonce`: `\(nonce)`）。\n长任务请按阶段及时将已完成进展写入 `outputs/` 或 `workspace/`（20 分钟内完成阶段落盘）；所有交付产物请写入 `outputs/`（代码改动直接提交/写入 `workspace/`），最后一步务必原子写入包含相同 `run_nonce` 的 `STATUS.json`。"
    }
    private static func buildPartialRestoreIgnitionPrompt(nonce: String, extraPrompt: String?) -> String {
        let extra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(nonce)`）。\n注意：当前槽位已从上次中断保存的半成品快照完整恢复，请先检查 `outputs/` 与 `workspace/` 中已有进度直接从断点接力完成，切勿重头重做！\(extra.isEmpty ? "" : "\n补充续跑要求：\(extra)")\n完成后最后一步务必在槽位根目录原子写入包含最新 `run_nonce`（`\(nonce)`）的 `STATUS.json`。"
    }
}
