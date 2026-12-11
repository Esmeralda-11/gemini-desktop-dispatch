import Darwin
import Foundation
import os

public struct BatchWaitResult: Sendable, Equatable {
    public var runs: [RunRecord], completedIds, stillRunningIds: [String], approvalRuns: [RunRecord]
    public init(runs: [RunRecord], completedIds: [String], stillRunningIds: [String], approvalRuns: [RunRecord]) {
        self.runs = runs
        self.completedIds = completedIds
        self.stillRunningIds = stillRunningIds
        self.approvalRuns = approvalRuns
    }
}

public struct BackgroundKeeperTickReport: Sendable, Equatable {
    public var shortCircuited: Bool, harvestedIds, approvalIds, failedIds, reapedOrphanIds, dequeuedIds,
        gcDeletedIds: [String]
    public var diskSnapshotDeletedCount: Int
    public var diskSnapshotReclaimedBytes: UInt64
    public init(
        shortCircuited: Bool = false, harvestedIds: [String] = [], approvalIds: [String] = [], failedIds: [String] = [],
        reapedOrphanIds: [String] = [], dequeuedIds: [String] = [], gcDeletedIds: [String] = [],
        diskSnapshotDeletedCount: Int = 0, diskSnapshotReclaimedBytes: UInt64 = 0
    ) {
        self.shortCircuited = shortCircuited
        self.harvestedIds = harvestedIds
        self.approvalIds = approvalIds
        self.failedIds = failedIds
        self.reapedOrphanIds = reapedOrphanIds
        self.dequeuedIds = dequeuedIds
        self.gcDeletedIds = gcDeletedIds
        self.diskSnapshotDeletedCount = diskSnapshotDeletedCount
        self.diskSnapshotReclaimedBytes = diskSnapshotReclaimedBytes
    }
}

public actor UIActor {
    private var isBusy = false, isFlushingUnread = false,
        waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private nonisolated let harvestLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private nonisolated let uiApprovalTimestamps = OSAllocatedUnfairLock<[String: Double]>(initialState: [:])
    private struct WriteGuardHooksState: Sendable {
        var begin: (@Sendable () -> Void)?
        var end: (@Sendable () -> Void)?
    }
    private nonisolated let writeGuardHooks = OSAllocatedUnfairLock<WriteGuardHooksState>(
        initialState: WriteGuardHooksState())
    private var pendingUnreadConvIds: [String] = []
    private var lastUnreadReconcileAt: Double?
    private var lastBackgroundSidebarGCAt: Double?
    private var lastDiskSnapshotGCAt: Double?
    private var unreadClearStates: [String: (updatedAt: Double, failureCount: Int, cleared: Bool)] = [:]
    private var gcBackoffUntil: [String: Double] = [:]
    public init() {}

    public nonisolated func installAtomicWriteHooks(
        begin: @escaping @Sendable () -> Void, end: @escaping @Sendable () -> Void
    ) { writeGuardHooks.withLock { $0 = WriteGuardHooksState(begin: begin, end: end) } }

    public nonisolated func runNonCancellableAtomicWrite<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let hooks = writeGuardHooks.withLock { $0 }
        hooks.begin?()
        defer { hooks.end?() }
        return try await Task(priority: .userInitiated) { try await operation() }.value
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: idx).continuation.resume(returning: false)
        }
    }

    private func releaseSerialLock() {
        if waiters.isEmpty { isBusy = false } else { waiters.removeFirst().continuation.resume(returning: true) }
    }

    public func withSerialUI<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if isBusy {
            let waiterId = UUID()
            let acquired = await withTaskCancellationHandler {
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
        defer { releaseSerialLock() }
        try Task.checkCancellation()
        return try await operation()
    }

    public func tryClaimHarvest(_ runId: String) -> Bool { harvestLock.withLock { $0.insert(runId).inserted } }

    public nonisolated func tryClaimHarvestSync(_ runId: String) -> Bool {
        harvestLock.withLock { $0.insert(runId).inserted }
    }

    public func releaseHarvest(_ runId: String) { _ = harvestLock.withLock { $0.remove(runId) } }

    public nonisolated func releaseHarvestSync(_ runId: String) { _ = harvestLock.withLock { $0.remove(runId) } }

    public func isHarvestInFlight(_ runId: String) -> Bool { harvestLock.withLock { $0.contains(runId) } }

    public nonisolated func inFlightHarvestRunIds() -> Set<String> { harvestLock.withLock { $0 } }

    public nonisolated func recordUIApprovalSync(runId: String, at timestamp: Double) {
        uiApprovalTimestamps.withLock { map in
            if map[runId] == nil && map.count >= 512,
                let oldest = map.min(by: { $0.value < $1.value })?.key
            {
                map.removeValue(forKey: oldest)
            }
            map[runId] = timestamp
        }
    }

    public nonisolated func lastUIApprovalSync(for runId: String) -> Double? {
        uiApprovalTimestamps.withLock { $0[runId] }
    }

    public func enqueuePostCompletionSidebarCleanup(convId: String) {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-") else { return }
        if unreadClearStates[clean]?.cleared == true { unreadClearStates.removeValue(forKey: clean) }
        if !pendingUnreadConvIds.contains(clean) { pendingUnreadConvIds.append(clean) }
    }

    public func pendingUnreadConversationIds() -> [String] { pendingUnreadConvIds }

    public func tryBeginUnreadFlush(
        now: Double, reconcileIntervalSeconds: Double, includeReconcile: Bool
    ) -> (started: Bool, shouldReconcile: Bool) {
        guard !isFlushingUnread else { return (false, false) }
        let due: Bool
        if !includeReconcile {
            due = false
        } else if let last = lastUnreadReconcileAt {
            due = (now - last) >= reconcileIntervalSeconds || (last - now) >= 60.0
        } else {
            due = true
        }
        guard !pendingUnreadConvIds.isEmpty || due else { return (false, false) }
        isFlushingUnread = true
        return (true, due)
    }

    public func recordUnreadReconcileCompleted(at now: Double) { lastUnreadReconcileAt = now }

    private func setUnreadClearState(
        _ state: (updatedAt: Double, failureCount: Int, cleared: Bool), for convId: String
    ) {
        if unreadClearStates[convId] == nil && unreadClearStates.count >= 512,
            let oldest = unreadClearStates.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key
        {
            unreadClearStates.removeValue(forKey: oldest)
        }
        unreadClearStates[convId] = state
    }

    public func canAttemptUnreadClear(convId: String, updatedAt: Double, maxAttempts: Int = 2) -> Bool {
        guard let entry = unreadClearStates[convId], entry.updatedAt == updatedAt else { return true }
        return entry.failureCount < maxAttempts
    }

    @discardableResult
    public func recordUnreadClearFailure(convId: String, updatedAt: Double) -> Int {
        let nextCount =
            (unreadClearStates[convId]?.updatedAt == updatedAt)
            ? (unreadClearStates[convId]!.failureCount + 1) : 1
        setUnreadClearState((updatedAt: updatedAt, failureCount: nextCount, cleared: false), for: convId)
        return nextCount
    }

    public func clearUnreadClearAttempts(convId: String) { unreadClearStates.removeValue(forKey: convId) }

    public func hasAlreadyClearedUnread(convId: String, updatedAt: Double) -> Bool {
        guard let entry = unreadClearStates[convId], entry.updatedAt == updatedAt else { return false }
        return entry.cleared
    }

    public func recordUnreadCleared(convId: String, updatedAt: Double) {
        setUnreadClearState((updatedAt: updatedAt, failureCount: 0, cleared: true), for: convId)
    }

    public func drainPendingSidebarCleanupBatch() -> [String] {
        defer { pendingUnreadConvIds = [] }
        return pendingUnreadConvIds
    }

    public func requeueDeferredSidebarCleanup(_ convIds: [String]) {
        for convId in convIds.reversed() where !pendingUnreadConvIds.contains(convId) {
            pendingUnreadConvIds.insert(convId, at: 0)
        }
    }

    public func endUnreadFlush() { isFlushingUnread = false }

    public func activeGCBackoffIds(now: Double) -> Set<String> {
        gcBackoffUntil = gcBackoffUntil.filter { now < $0.value }
        return Set(gcBackoffUntil.keys)
    }

    public func recordGCBackoff(convId: String, until: Double) {
        if gcBackoffUntil[convId] == nil && gcBackoffUntil.count >= 512,
            let oldest = gcBackoffUntil.min(by: { $0.value < $1.value })?.key
        {
            gcBackoffUntil.removeValue(forKey: oldest)
        }
        gcBackoffUntil[convId] = until
    }

    public func clearGCBackoff(convId: String) { gcBackoffUntil.removeValue(forKey: convId) }

    public func hasPendingUnreadClears() -> Bool { !pendingUnreadConvIds.isEmpty }

    public func isUnreadReconcileDue(now: Double, intervalSeconds: TimeInterval) -> Bool {
        guard !isFlushingUnread else { return false }
        guard let last = lastUnreadReconcileAt else { return true }
        return (now - last) >= intervalSeconds || (last - now) >= 60.0
    }

    public func canRunBackgroundSidebarGC(now: Double, cooldownSeconds: TimeInterval) -> Bool {
        guard cooldownSeconds > 0, let last = lastBackgroundSidebarGCAt else { return true }
        return (now - last) >= cooldownSeconds || (last - now) >= 60.0
    }

    public func recordBackgroundSidebarGCAttempt(at now: Double) { lastBackgroundSidebarGCAt = now }

    public func canRunDiskSnapshotGC(now: Double, intervalSeconds: TimeInterval) -> Bool {
        guard intervalSeconds > 0, let last = lastDiskSnapshotGCAt else { return true }
        return (now - last) >= intervalSeconds || (last - now) >= 60.0
    }

    public func recordDiskSnapshotGCCompleted(at now: Double) { lastDiskSnapshotGCAt = now }
}

/// Core execution orchestrator managing serial UI submissions (`UIActor`), parallel 6-slot execution,
/// SQLite FIFO auto-queueing, `kqueue` File Bus waiting, 2x tiered auto-resume, and approval hard-stops.
public struct ExecutionPipeline: Sendable {
    public let driver: any GeminiDriving, uiActor: UIActor, ledger: LedgerStore, workspace: WorkspaceEngine,
        apiClient: ApiMediaClient, automationState: StageAutomationState
    public let pollIntervalNanoseconds, relayRetryDelayNanoseconds, unreadVerifyDelayNanoseconds: UInt64
    public let deadlineOverrideSeconds, progressHeartbeatSeconds: TimeInterval?, maxIgnoredDomDoneChecks: Int,
        pendingConversationTimeoutSeconds: TimeInterval, unreadReconcileIntervalSeconds: TimeInterval
    public let environmentProvider: @Sendable () -> [String: String]
    public let nowProvider: @Sendable () -> Double
    public let hidIdleSecondsProvider: (@Sendable () async -> Double?)?
    public static let maxConcurrentDesktopImageRuns = 6
    private struct AutoDrainGateState: Sendable {
        var provider: @Sendable () -> Bool
        var onQueueEnqueued: (@Sendable () -> Void)? = nil
    }
    private let autoDrainGate: OSAllocatedUnfairLock<AutoDrainGateState>
    private static let snapshotGCQueue = DispatchQueue(label: "com.gdd.snapshot-gc", qos: .utility)
    @TaskLocal private static var currentPollApprovalReleaseFlag: OSAllocatedUnfairLock<Bool>? = nil
    public var shouldAutoDrainProvider: @Sendable () -> Bool {
        get { autoDrainGate.withLock { $0.provider } }
        nonmutating set { autoDrainGate.withLock { $0.provider = newValue } }
    }

    public func setShouldAutoDrainProvider(_ provider: @escaping @Sendable () -> Bool) {
        autoDrainGate.withLock { $0.provider = provider }
    }

    public func setOnQueueEnqueued(_ handler: (@Sendable () -> Void)?) {
        autoDrainGate.withLock { $0.onQueueEnqueued = handler }
    }

    private func notifyQueueEnqueued() {
        autoDrainGate.withLock { $0.onQueueEnqueued }?()
    }

    public init(
        driver: any GeminiDriving, uiActor: UIActor = UIActor(), ledger: LedgerStore, workspace: WorkspaceEngine? = nil,
        apiClient: ApiMediaClient = ApiMediaClient(), automationState: StageAutomationState = .shared,
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        relayRetryDelayNanoseconds: UInt64 = 350_000_000, deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil, maxIgnoredDomDoneChecks: Int = 3,
        pendingConversationTimeoutSeconds: TimeInterval = 20.0, unreadVerifyDelayNanoseconds: UInt64 = 150_000_000,
        unreadReconcileIntervalSeconds: TimeInterval = 60.0,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        nowProvider: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        hidIdleSecondsProvider: (@Sendable () async -> Double?)? = nil,
        shouldAutoDrainProvider: @escaping @Sendable () -> Bool = { true }
    ) {
        self.driver = driver
        self.uiActor = uiActor
        self.ledger = ledger
        self.workspace = workspace ?? WorkspaceEngine(ledger: ledger)
        self.apiClient = apiClient
        self.automationState = automationState
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.relayRetryDelayNanoseconds = relayRetryDelayNanoseconds
        self.unreadVerifyDelayNanoseconds = unreadVerifyDelayNanoseconds
        self.unreadReconcileIntervalSeconds = max(0, unreadReconcileIntervalSeconds)
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
        self.progressHeartbeatSeconds = progressHeartbeatSeconds
        self.environmentProvider = environmentProvider
        self.nowProvider = nowProvider
        self.hidIdleSecondsProvider = hidIdleSecondsProvider
        self.maxIgnoredDomDoneChecks = max(1, maxIgnoredDomDoneChecks)
        self.pendingConversationTimeoutSeconds = max(0.05, pendingConversationTimeoutSeconds)
        self.autoDrainGate = OSAllocatedUnfairLock(initialState: AutoDrainGateState(provider: shouldAutoDrainProvider))
    }

    public func currentAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        await driver.readAuthorizedFolders()
    }

    private static func slotMode(for strategy: RunStrategyKind) -> String {
        strategy == .slotGit ? "git" : (strategy == .slotReadOnly ? "readonly" : "pack")
    }

    private static func slotOwnsRun(_ slot: SlotLeaseRecord, _ run: RunRecord) -> Bool {
        slot.runId == run.runId && (run.leaseId == nil || slot.leaseId == run.leaseId)
    }

    private static func encodeSpec(_ spec: QueuedTaskSpec) throws -> String {
        String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
    }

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

    private func autoDrainIfAllowed(_ enabled: Bool = true) async {
        if enabled && shouldAutoDrainProvider() { _ = await drainQueueIfPossible() }
    }

    private func finishOrAwait(_ rec: RunRecord, noWait: Bool, waitSeconds: Int) async throws -> RunRecord {
        noWait
            ? rec
            : (try await awaitRuns(runIds: [rec.runId], waitMode: "all", waitSeconds: waitSeconds).runs.first ?? rec)
    }

    private func withClaimedHarvest(_ current: RunRecord, _ body: () async throws -> RunRecord) async throws
        -> RunRecord
    {
        guard await uiActor.tryClaimHarvest(current.runId) else { return ledger.getRun(current.runId) ?? current }
        defer { uiActor.releaseHarvestSync(current.runId) }
        return try await body()
    }

    private func tryAcquireIfIdle(
        sessionId: String?, authorizedFolders: [AuthorizedFolderEntry],
        _ acquire: (String?) async throws -> AcquiredWorkspace
    ) async throws -> AcquiredWorkspace? {
        guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else { return nil }
        let preferred = await resolvePreferredSlotId(sessionId: sessionId, authorizedFolders: authorizedFolders)
        do { return try await acquire(preferred) } catch  where WorkspaceEngine.isAllSlotsBusyError(error) {
            return nil
        }
    }

    private func resolvePreferredSlotId(sessionId: String?, authorizedFolders: [AuthorizedFolderEntry]) async -> String?
    {
        let now = Date().timeIntervalSince1970
        let idleIds = Set(
            workspace.slotStatus(authorizedFolders: authorizedFolders).filter { $0.isClaimable(at: now) }.map(\.slotId))
        guard !idleIds.isEmpty else { return nil }
        if let hint = await driver.currentAttachedFolderHint(),
            let hot = workspace.slotId(matchingFolderHint: hint, authorizedFolders: authorizedFolders),
            idleIds.contains(hot)
        {
            return hot
        }
        if let sessionId, !sessionId.isEmpty, let sticky = ledger.getStickySession(sessionId)?.lastSlotId,
            idleIds.contains(sticky),
            workspace.slotId(
                matchingFolderHint: workspace.slotsRoot.appendingPathComponent(sticky, isDirectory: true).path,
                authorizedFolders: authorizedFolders) == sticky
        {
            return sticky
        }
        return nil
    }

    private func hasPendingApprovalRuns() -> Bool { ledger.hasPendingApprovalRuns() }

    private func isSystemIdleForBackground(requiredSeconds: TimeInterval) async -> Bool {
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

    private func withPreemptibleBackgroundTask<T: Sendable>(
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

    private func shouldYieldSidebarCleanup(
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

    private func releaseApprovalHoldIfCleared(wasNeedsApproval: Bool) async {
        guard wasNeedsApproval, !hasPendingApprovalRuns() else { return }
        if let flag = Self.currentPollApprovalReleaseFlag,
            flag.withLock({ prev in
                defer { prev = true }
                return prev
            })
        {
            return
        }
        await driver.releaseRecallHold(reason: "needs_approval")
    }

    private func parkStageUnlessApprovalPending() async {
        if !hasPendingApprovalRuns() { await driver.parkWindowOnStageIfEnabled() }
    }

    public static func isQuotaOrRateLimitError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return ["rate limit", "rate_limit", "quota", "429"].contains(where: { lower.contains($0) })
            || message.contains("限流") || message.contains("额度")
    }
    private var configStateDir: URL { ledger.databaseURL.deletingLastPathComponent() }
    private func loadConfig() -> GDDConfig { GDDConfigStore.load(stateDir: configStateDir) }
    private var isKeepUnreadDotEnabled: Bool { loadConfig().keepUnreadDot }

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

    private func refreshGraceProtectedLeases(now: Double = Date().timeIntervalSince1970) {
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
        if !Task.isCancelled && ledger.queuedRunCount() > 0 && !hasPendingApprovalRuns() && shouldAutoDrainProvider() {
            report.dequeuedIds.append(contentsOf: (await drainQueueIfPossible()).map(\.runId))
        }
        var hasActiveImageRun = false
        if !Task.isCancelled {
            let activeImgRuns = ledger.listActiveImageRuns()
            hasActiveImageRun = !activeImgRuns.isEmpty
            if !activeImgRuns.isEmpty {
                let snap = (try? await uiActor.withSerialUI {
                    await driver.readSidebarReadySnapshot()
                }) ?? SidebarReadySnapshot()
                for run in activeImgRuns {
                    if Task.isCancelled { break }
                    guard !(await uiActor.isHarvestInFlight(run.runId)) else { continue }
                    let convId = run.conversationId
                    let isPending = convId.isEmpty || convId.hasPrefix("pending-")
                    let staleSeconds = now - (run.lastProgressAt ?? run.updatedAt)
                    let isStaleFallback = staleSeconds >= 30.0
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
                            _ = writeImageBatchManifestIfReady(runs: [u], outputDir: u.batchOutputDir)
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
            report.reapedOrphanIds.append(contentsOf: reapStaleRuns(staleAskSeconds: 3600, now: now).map(\.runId))
            if ledger.queuedRunCount() > 0 && !hasPendingApprovalRuns() && shouldAutoDrainProvider() {
                report.dequeuedIds.append(contentsOf: (await drainQueueIfPossible()).map(\.runId))
            }
            if !hasActiveImageRun,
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

    private func submitBoundSlotRequest<T: Sendable>(
        _ req: SubmitRequest, workspace acq: AcquiredWorkspace, onSubmitted: @Sendable (SubmitResult) throws -> T
    ) async throws -> T {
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

    internal static func deriveFollowupImageOutputPath(
        previousOutputFile: String?, batchOutputDir: String?
    ) -> String? {
        let fm = FileManager.default
        if let prev = previousOutputFile?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            let prevURL = URL(fileURLWithPath: prev)
            if prevURL.pathExtension.isEmpty || Security.isSupportedDesktopImageOutputExtension(prev) {
                let dirURL = prevURL.deletingLastPathComponent()
                let ext = prevURL.pathExtension.isEmpty ? "png" : prevURL.pathExtension
                let rawStem = prevURL.deletingPathExtension().lastPathComponent
                let baseStem: String
                if let range = rawStem.range(of: #"_edit\d+$"#, options: .regularExpression) {
                    baseStem = String(rawStem[..<range.lowerBound])
                } else {
                    baseStem = rawStem
                }
                for idx in 1...999 {
                    let candidate = dirURL.appendingPathComponent("\(baseStem)_edit\(idx).\(ext)").path
                    if !fm.fileExists(atPath: candidate),
                        let valid = try? Security.validateOutputPath(candidate)
                    {
                        return valid
                    }
                }
            }
        }
        if let dir = batchOutputDir?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
            for idx in 1...999 {
                let candidate = dirURL.appendingPathComponent("edit-\(idx).png").path
                if !fm.fileExists(atPath: candidate),
                    let valid = try? Security.validateOutputPath(candidate)
                {
                    return valid
                }
            }
        }
        return nil
    }

    private static func validateOptionalOutputFile(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        if raw.contains("\0") || raw.contains("\n") || raw.contains("\r") {
            return try Security.validateOutputPath(raw)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : try Security.validateOutputPath(raw)
    }

    public static func buildImageArtifactJSON(_ r: RunRecord, index: Int) -> JSONValue {
        let trackIdx = r.trackIndex ?? (index + 1)
        let candId = String(format: "cand-%02d", trackIdx)
        var item: [String: JSONValue] = [
            "index": .int(trackIdx),
            "candidate_id": .string(candId),
            "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId),
            "status": .string(r.status.rawValue),
            "image_generated": .bool(r.imageGenerated ?? false),
        ]
        if let role = r.roleLabel { item["role"] = .string(role) }
        if let saved = r.savedTo { item["saved_to"] = .string(saved) }
        if let w = r.imageWidth { item["width"] = .int(w) }
        if let h = r.imageHeight { item["height"] = .int(h) }
        if let bc = r.imageByteCount { item["byte_count"] = .int(bc) }
        if let sha = r.imageSha256Prefix { item["sha256_prefix"] = .string(sha) }
        if let ar = r.aspectRatio { item["aspect_ratio"] = .string(ar) }
        if let note = r.note { item["note"] = .string(note) }
        if let err = r.errorReason { item["error"] = .string(err) }
        return .object(item)
    }

    public func writeImageBatchManifestIfReady(runs: [RunRecord], outputDir: String?) -> String? {
        guard let rawDir = outputDir?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDir.isEmpty,
            let validDir = try? Security.validateOutputDirectoryPath(rawDir)
        else { return nil }
        let manifestRuns: [RunRecord]
        if let batchId = runs.compactMap(\.batchId).first {
            let fullBatch = ledger.findRuns(byBatchId: batchId)
            manifestRuns = (fullBatch.isEmpty ? runs : fullBatch).sorted {
                ($0.trackIndex ?? Int.max) < ($1.trackIndex ?? Int.max)
            }
        } else {
            manifestRuns = runs.sorted { ($0.trackIndex ?? Int.max) < ($1.trackIndex ?? Int.max) }
        }
        guard !manifestRuns.isEmpty, manifestRuns.allSatisfy(\.status.isTerminal) else { return nil }
        let dirURL = URL(fileURLWithPath: validDir, isDirectory: true)
        guard (try? Security.ensureExplicitOutputDirectory(dirURL)) != nil else { return nil }
        let manifestPath = dirURL.appendingPathComponent("manifest.json").path
        let artifacts = manifestRuns.enumerated().map { Self.buildImageArtifactJSON($1, index: $0) }
        let iso = ISO8601DateFormatter().string(from: Date())
        let manifest: JSONValue = .object([
            "schema": .string("gdd-image-batch/v1"),
            "generated_at": .string(iso),
            "output_dir": .string(validDir),
            "all_terminal": .bool(true),
            "artifacts": .array(artifacts),
        ])
        return try? Security.writeExplicitOutput(to: manifestPath, content: manifest.prettyPrintedJSONString() + "\n")
    }

    private static func writeExplicitOutputSafely(to rawPath: String?, existingSavedTo: String?, content: String) -> (
        savedTo: String?, writeError: String?
    ) {
        guard existingSavedTo == nil, let out = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty
        else { return (existingSavedTo, nil) }
        if WorkspaceEngine.isKnownBinaryExtension(out) {
            return (nil, "output_write_failed: refusing to write plain text to binary path '\(out)'")
        }
        do { return (try Security.writeExplicitOutput(to: out, content: content), nil) } catch {
            return (nil, "output_write_failed: \(Security.scrubSecrets(error.localizedDescription))")
        }
    }

    private static func resolveExplicitSlotOutputPath(
        targetPath: String, harvest: HarvestReport
    ) -> String? {
        guard !harvest.outputFiles.isEmpty else { return nil }
        let targetURL = URL(fileURLWithPath: targetPath)
        let targetName = targetURL.lastPathComponent.lowercased()
        let targetExt = targetURL.pathExtension.lowercased()
        let declaredNorms: [String] = (harvest.beacon?.outputs ?? []).compactMap { raw in
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
            while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
            if s.lowercased().hasPrefix("outputs/") { s = String(s.dropFirst(8)) }
            return s.isEmpty ? nil : s.lowercased()
        }
        let beaconFiles = harvest.outputFiles.filter { path in
            declaredNorms.contains {
                path.lowercased().hasSuffix("/" + $0) || URL(fileURLWithPath: path.lowercased()).lastPathComponent == $0
            }
        }
        let byName = (beaconFiles + harvest.outputFiles).first {
            URL(fileURLWithPath: $0).lastPathComponent.lowercased() == targetName
        }
        let byExt =
            targetExt.isEmpty
            ? nil
            : (beaconFiles + harvest.outputFiles).first {
                URL(fileURLWithPath: $0).pathExtension.lowercased() == targetExt
            }
        let sole =
            beaconFiles.count == 1 ? beaconFiles[0] : (harvest.outputFiles.count == 1 ? harvest.outputFiles[0] : nil)
        guard let matched = byName ?? byExt ?? sole, !Security.isSymlink(matched) else { return nil }
        return matched
    }

    private static func resolveExplicitSlotOutputContent(
        targetPath: String, harvest: HarvestReport, fallbackMarkdown: String
    ) -> String {
        guard let matched = resolveExplicitSlotOutputPath(targetPath: targetPath, harvest: harvest),
            !WorkspaceEngine.isBinaryFile(atPath: matched),
            let text = try? String(contentsOfFile: matched, encoding: .utf8)
        else { return fallbackMarkdown }
        return Security.scrubSecrets(text)
    }

    private static func copyExplicitBinaryOutputSafely(
        from sourcePath: String, to targetPath: String, existingSavedTo: String?
    ) -> (savedTo: String?, error: String?) {
        guard existingSavedTo == nil else { return (existingSavedTo, nil) }
        do {
            let validTarget = try Security.validateOutputPath(targetPath)
            let targetURL = URL(fileURLWithPath: validTarget)
            try GDDPaths.atomicCopyPrivate(
                from: URL(fileURLWithPath: sourcePath), to: targetURL, preserveExistingParentPermissions: true)
            return (validTarget, nil)
        } catch {
            return (existingSavedTo, "output_file_write_failed: \(Security.scrubSecrets(error.localizedDescription))")
        }
    }

    private func convergePendingConversationBeforeNextTrack(_ initial: RunRecord) async -> RunRecord {
        var rec = initial
        guard rec.conversationId.hasPrefix("pending-") else { return rec }
        let budget = min(4.0, pendingConversationTimeoutSeconds)
        let deadline = Date().addingTimeInterval(budget)
        let tickNs = max(10_000_000, min(250_000_000, pollIntervalNanoseconds))
        while rec.conversationId.hasPrefix("pending-"), Date() < deadline, !Task.isCancelled {
            let knownIds = ledger.allKnownManagedConversationIds(excludingRunId: rec.runId)
                .union(
                    workspace.slotStatus().filter { $0.runId != rec.runId }.compactMap(\.convId).filter {
                        !$0.isEmpty && !$0.hasPrefix("pending-")
                    })
            let pendingRef = rec.conversationRef
            if let resolved = try? await uiActor.withSerialUI({
                try await driver.resolvePendingConversation(pendingRef, knownExistingConversationIds: knownIds)
            }), !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") {
                if let sid = rec.slotId { workspace.bindConversation(slotId: sid, convId: resolved.id) }
                if let updated = try? ledger.mutateRun(
                    rec.runId,
                    {
                        $0.conversationId = resolved.id
                        if let t = resolved.title, $0.title == nil || $0.title?.isEmpty == true {
                            $0.title = t
                        }
                    })
                {
                    rec = updated
                } else {
                    rec.conversationId = resolved.id
                }
                break
            }
            try? await Task.sleep(nanoseconds: tickNs)
        }
        return rec
    }

    public func launchPlan(
        tracks: [CompiledTrack], files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil,
        verifyProfile: VerifyProfile = .none, reviewGate: Bool = false, outputFile: String? = nil,
        sessionId: String? = nil, detach: Bool = false, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> (runs: [RunRecord], warnings: [String]) {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        for i in 0..<tracks.count where tracks[i].folder != nil {
            for j in (i + 1)..<tracks.count
            where tracks[j].folder != nil && Security.pathsOverlap(tracks[i].folder!, tracks[j].folder!) {
                throw SecurityError.forbiddenMountPath(
                    "Concurrent tasks mount overlapping folders ('\(tracks[i].folder!)' vs '\(tracks[j].folder!)').")
            }
        }
        try files.forEach { _ = try Security.validateInputFile($0.path) }
        if let repoDir, !repoDir.isEmpty { _ = try Security.validateMountFolderPath(repoDir) }
        if let diff, !diff.isEmpty { _ = try Security.validateDiffSpec(diff) }
        for track in tracks {
            if let sr = track.sourceRepo, !sr.isEmpty {
                let validSR = try Security.validateMountFolderPath(sr)
                if track.strategy == .slotGit
                    && !FileManager.default.fileExists(atPath: (validSR as NSString).appendingPathComponent(".git"))
                {
                    throw SecurityError.invalidPath("Not a git repo: \(validSR)")
                }
            }
            if let ef = track.folder, !ef.isEmpty { _ = try Security.validateMountFolderPath(ef) }
            if let out = track.outputFile, !out.isEmpty { _ = try Security.validateOutputPath(out) }
            if let imgs = track.inputFiles, !imgs.isEmpty {
                _ = try Security.validateReferenceImageFiles(imgs)
            }
        }
        let purelyDeferredDetached =
            detach && tracks.count > 1 && tracks.allSatisfy { !$0.strategy.usesSlot }
        let executeBody: @Sendable () async throws -> (runs: [RunRecord], warnings: [String]) = {
            let authFolders: [AuthorizedFolderEntry]
            if purelyDeferredDetached {
                authFolders = []
            } else {
                authFolders =
                    if let provided = authorizedFolders { provided } else { await self.currentAuthorizedFolders() }
                self.refreshGraceProtectedLeases()
                if self.shouldAutoDrainProvider() && !self.hasPendingApprovalRuns() {
                    _ = await self.drainQueueCore(authorizedFolders: authFolders)
                }
            }
            var launched: [RunRecord] = []
            var warnings: [String] = []
            var queuedCountInBatch = 0
            var activeImageCount = purelyDeferredDetached ? 0 : self.ledger.listActiveImageRuns().count
            let batchId: String? = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
            let batchOut: String? = tracks.count > 1 ? validatedOut : nil
            let baseNow = Date().timeIntervalSince1970
            let verifyReqJSON =
                verifyProfile != .none
                ? JSONValue.object(["requested": .string(verifyProfile.rawValue)]).prettyPrintedJSONString() : nil
            let reqVerifyRaw = verifyProfile != .none ? verifyProfile.rawValue : nil
            do {
                for (idx, track) in tracks.enumerated() {
                    let singleOut = try track.outputFile.map(Security.validateOutputPath)
                        ?? ((tracks.count == 1) ? validatedOut : nil)
                    let effectiveDiff =
                        diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)
                    let orderedAt = baseNow + Double(idx) * 0.0001
                    let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                    let nonce = UUID().uuidString.lowercased()
                    if track.strategy.usesSlot {
                        let slotMode = Self.slotMode(for: track.strategy)
                        if let acq = try await self.tryAcquireIfIdle(
                            sessionId: sessionId, authorizedFolders: authFolders,
                            { pref in
                                try await self.workspace.acquireSlot(
                                    mode: slotMode, runId: runId, runNonce: nonce, brief: track.prompt,
                                    sourceRepo: track.sourceRepo ?? repoDir, inputFiles: files, diff: effectiveDiff,
                                    preferredSlot: pref, authorizedFolders: authFolders)
                            })
                        {
                            warnings.append(contentsOf: acq.warnings)
                            let req = SubmitRequest(
                                prompt: Self.buildSlotIgnitionPrompt(nonce: nonce), mode: .task, model: track.model,
                                level: nil, folder: acq.slotPath)
                            var rec = try await self.submitBoundSlotRequest(req, workspace: acq) { sub in
                                try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: sub.conversation.id, sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        title: track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))",
                                        roleLabel: track.roleLabel, mode: .task, strategy: track.strategy,
                                        model: sub.appliedModel, level: nil, status: .running,
                                        deliveryState: .running, stage: reviewGate ? "build" : "primary",
                                        reworkCount: 0, maxRework: 1, reviewGate: reviewGate, detach: detach,
                                        slotId: acq.slotId,
                                        leaseId: acq.leaseId, branch: acq.branch, baseCommit: acq.baseCommit,
                                        folder: acq.slotPath, sourceRepo: acq.sourceRepo, workDir: acq.workDir,
                                        outputFile: singleOut, runNonce: nonce,
                                        note: Self.joinNotes(track.note, sub.note),
                                        requestedVerifyProfile: reqVerifyRaw, verifyJSON: verifyReqJSON,
                                        createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt))
                            }
                            if tracks.count > 1, idx + 1 < tracks.count, rec.conversationId.hasPrefix("pending-") {
                                rec = await self.convergePendingConversationBeforeNextTrack(rec)
                            }
                            launched.append(rec)
                        } else {
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(track.prompt), files: files, repoDir: repoDir,
                                sourceRepo: track.sourceRepo ?? repoDir, diff: effectiveDiff, slotMode: slotMode,
                                verifyProfile: verifyProfile.rawValue, reviewGate: reviewGate,
                                roleLabel: track.roleLabel, attachDiff: track.attachDiff, model: track.model,
                                mode: .task, strategy: track.strategy, outputFile: singleOut,
                                note: track.note.map(Security.scrubSecrets), restoreSnapshotPath: nil)
                            launched.append(
                                try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId,
                                        batchOutputFile: batchOut,
                                        title: track.roleLabel ?? "Queued Slot (\(slotMode))",
                                        roleLabel: track.roleLabel, mode: .task, strategy: track.strategy,
                                        model: track.model, level: nil, status: .queued, deliveryState: .running,
                                        stage: reviewGate ? "build" : "primary", reworkCount: 0, maxRework: 1,
                                        reviewGate: reviewGate, detach: detach,
                                        sourceRepo: track.sourceRepo ?? repoDir, outputFile: singleOut, runNonce: nonce,
                                        note: Self.joinNotes(track.note, "queued_waiting_for_slot"),
                                        requestedVerifyProfile: reqVerifyRaw, verifyJSON: verifyReqJSON,
                                        createdAt: orderedAt, updatedAt: orderedAt,
                                        queuedSpecJSON: try Self.encodeSpec(spec), lastProgressAt: orderedAt)))
                            queuedCountInBatch += 1
                        }
                    } else if track.strategy == .askImage {
                        let trackImgs = track.inputFiles ?? []
                        let resolvedTrackIdx = track.trackIndex ?? (idx + 1)
                        let shouldQueueImage =
                            (detach && tracks.count > 1) || activeImageCount >= Self.maxConcurrentDesktopImageRuns
                        if shouldQueueImage {
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(track.prompt), slotMode: "none",
                                roleLabel: track.roleLabel, model: track.model, mode: .ask, strategy: .askImage,
                                outputFile: singleOut, note: track.note.map(Security.scrubSecrets),
                                level: track.level, aspectRatio: track.aspectRatio,
                                inputFiles: trackImgs.isEmpty ? nil : trackImgs,
                                batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                batchId: batchId, batchOutputFile: batchOut)
                            launched.append(
                                try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: "", sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                        title: track.roleLabel ?? (tracks.count > 1 ? "Image \(idx + 1)" : nil),
                                        roleLabel: track.roleLabel, mode: .ask, strategy: .askImage,
                                        model: track.model, level: track.level,
                                        status: .queued, deliveryState: .running, stage: "primary",
                                        reviewGate: false, detach: detach,
                                        outputFile: singleOut, runNonce: nonce,
                                        note: Self.joinNotes(track.note, "queued_waiting_for_image_slot"),
                                        createdAt: orderedAt, updatedAt: orderedAt,
                                        queuedSpecJSON: try Self.encodeSpec(spec), lastProgressAt: orderedAt,
                                        aspectRatio: track.aspectRatio, beforeImageCardCount: 0)))
                            queuedCountInBatch += 1
                            continue
                        }
                        let imgOpts = ImageGenerationOptions(
                            aspectRatio: track.aspectRatio,
                            inputFiles: trackImgs)
                        do {
                            if !trackImgs.isEmpty {
                                try await self.driver.prepareForClipboardOperation()
                            }
                            var rec: RunRecord = try await self.uiActor.withSerialUI {
                                let sub = try await self.driver.submit(
                                    SubmitRequest(
                                        prompt: track.prompt, mode: .ask, model: track.model,
                                        level: track.level, folder: nil, imageGen: imgOpts))
                                let finalConvId = sub.conversation.id
                                return try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: finalConvId, sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                        title: track.roleLabel ?? (tracks.count > 1 ? "Image \(idx + 1)" : nil),
                                        roleLabel: track.roleLabel, mode: .ask, strategy: .askImage,
                                        model: sub.appliedModel, level: sub.appliedLevel,
                                        status: .running, deliveryState: .running, stage: "primary",
                                        reviewGate: false, detach: detach,
                                        outputFile: singleOut, runNonce: nonce,
                                        note: Self.joinNotes(track.note, sub.note),
                                        createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt,
                                        aspectRatio: track.aspectRatio,
                                        beforeImageCardCount: sub.beforeImageCardCount ?? 0))
                            }
                            activeImageCount += 1
                            if tracks.count > 1, idx + 1 < tracks.count, rec.conversationId.hasPrefix("pending-") {
                                rec = await self.convergePendingConversationBeforeNextTrack(rec)
                            }
                            launched.append(rec)
                        } catch {
                            if tracks.count == 1 { throw error }
                            let errMsg = Security.scrubSecrets(error.localizedDescription)
                            warnings.append("Track \(idx + 1) launch failed: \(errMsg)")
                            launched.append(
                                try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: "", sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                        title: track.roleLabel ?? "Image \(idx + 1)",
                                        roleLabel: track.roleLabel, mode: .ask, strategy: .askImage,
                                        model: track.model, level: track.level,
                                        status: .failed, deliveryState: .running, stage: "primary",
                                        reviewGate: false, detach: detach,
                                        outputFile: singleOut, runNonce: nonce,
                                        errorReason: errMsg, note: track.note,
                                        createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt,
                                        imageGenerated: false, aspectRatio: track.aspectRatio,
                                        beforeImageCardCount: 0)))
                        }
                    } else {
                        let trackImgs = track.inputFiles ?? []
                        if !trackImgs.isEmpty && track.mode == .task {
                            throw SecurityError.invalidPath(
                                "Reference images ('input_files') are not supported on Task runs; use 'files'.")
                        }
                        let packed = try await WorkspaceEngine.packSmallContext(
                            basePrompt: track.prompt, files: files, repoDir: repoDir, diff: effectiveDiff)
                        if let w = packed.warning { warnings.append(w) }
                        if detach && tracks.count > 1 {
                            let mergedNote = Self.joinNotes(track.note, packed.warning)
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(packed.prompt), slotMode: "none",
                                roleLabel: track.roleLabel, model: track.model, mode: track.mode, strategy: .ask,
                                outputFile: singleOut, note: mergedNote.map(Security.scrubSecrets),
                                level: track.mode == .task ? nil : track.level, folder: track.folder,
                                inputFiles: trackImgs.isEmpty ? nil : trackImgs,
                                batchId: batchId, batchOutputFile: batchOut)
                            launched.append(
                                try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: "", sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        title: track.roleLabel ?? (tracks.count > 1 ? "Track \(idx + 1)" : nil),
                                        roleLabel: track.roleLabel, mode: track.mode, strategy: .ask,
                                        model: track.model, level: track.mode == .task ? nil : track.level,
                                        status: .queued, deliveryState: .running, stage: "primary",
                                        reviewGate: false, detach: detach,
                                        folder: track.folder, outputFile: singleOut, runNonce: nonce,
                                        note: Self.joinNotes(mergedNote, "queued_for_background_dispatch"),
                                        createdAt: orderedAt, updatedAt: orderedAt,
                                        queuedSpecJSON: try Self.encodeSpec(spec), lastProgressAt: orderedAt)))
                            queuedCountInBatch += 1
                            continue
                        }
                        if !trackImgs.isEmpty {
                            try await self.driver.prepareForClipboardOperation()
                        }
                        var rec: RunRecord = try await self.uiActor.withSerialUI {
                            let sub = try await self.driver.submit(
                                SubmitRequest(
                                    prompt: packed.prompt, mode: track.mode, model: track.model,
                                    level: track.mode == .task ? nil : track.level, folder: track.folder,
                                    referenceImages: trackImgs))
                            return try self.upsertAndReturn(
                                RunRecord(
                                    runId: runId, conversationId: sub.conversation.id, sessionId: sessionId,
                                    batchId: batchId, batchOutputFile: batchOut,
                                    title: track.roleLabel ?? (tracks.count > 1 ? "Track \(idx + 1)" : nil),
                                    roleLabel: track.roleLabel, mode: track.mode, strategy: .ask,
                                    model: sub.appliedModel, level: track.mode == .task ? nil : sub.appliedLevel,
                                    status: .running, deliveryState: .running, stage: "primary", reviewGate: false,
                                    detach: detach,
                                    folder: sub.appliedFolder ?? track.folder, outputFile: singleOut,
                                    runNonce: nonce, note: Self.joinNotes(track.note, sub.note, packed.warning),
                                    createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt))
                        }
                        if tracks.count > 1, idx + 1 < tracks.count, rec.conversationId.hasPrefix("pending-") {
                            rec = await self.convergePendingConversationBeforeNextTrack(rec)
                        }
                        launched.append(rec)
                    }
                }
            } catch {
                for prev in launched {
                    if prev.status == .running, let lease = prev.leaseId ?? prev.slotId {
                        _ = try? self.workspace.releaseSlot(lease, force: true)
                    }
                    _ = try? self.ledger.mutateRun(prev.runId) {
                        $0.status = .cancelled
                        $0.errorReason = "Rolled back after sibling track launch failed."
                    }
                }
                throw error
            }
            if queuedCountInBatch > 0 {
                warnings.append(
                    "Queued \(queuedCountInBatch) task(s) in SQLite WAL FIFO queue; they will start automatically as capacity becomes available."
                )
            }
            if let sessionId, let last = launched.last {
                let prev = self.ledger.getStickySession(sessionId)
                try? self.ledger.upsertStickySession(
                    SessionStickyRecord(
                        conversationId: sessionId, stickyActive: true, lastRunId: last.runId,
                        lastSlotId: last.slotId ?? prev?.lastSlotId, lastDigest: prev?.lastDigest,
                        lastGlobalDigest: prev?.lastGlobalDigest, lastStopDigest: prev?.lastStopDigest,
                        phase: prev?.phase ?? "build", midTurnKey: prev?.midTurnKey,
                        updatedAt: Date().timeIntervalSince1970))
            }
            if queuedCountInBatch > 0 {
                self.notifyQueueEnqueued()
            }
            return (launched, warnings)
        }
        if purelyDeferredDetached {
            return try await executeBody()
        }
        await parkStageUnlessApprovalPending()
        return try await driver.withBatchFocusScope(executeBody)
    }
    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard shouldAutoDrainProvider(), ledger.queuedRunCount() > 0, !hasPendingApprovalRuns() else { return [] }
        let now = Date().timeIntervalSince1970
        refreshGraceProtectedLeases(now: now)
        let queuedSnapshot = ledger.listQueuedRuns(limit: 32)
        guard !queuedSnapshot.isEmpty else { return [] }
        let hasQueuedSlot = queuedSnapshot.contains { $0.strategy.usesSlot }
        let hasQueuedImage = queuedSnapshot.contains { $0.strategy == .askImage }
        let hasQueuedAsk = queuedSnapshot.contains { $0.strategy == .ask }
        let authFolders = hasQueuedSlot ? await currentAuthorizedFolders() : []
        if hasQueuedSlot {
            let eligibleSlots = workspace.slotStatus(authorizedFolders: authFolders)
            if !eligibleSlots.contains(where: { $0.isClaimable(at: now) }) {
                let ready = eligibleSlots.compactMap { slot -> RunRecord? in
                    guard slot.status == "leased", let rid = slot.runId, let rec = ledger.getRun(rid),
                        rec.status == .running, let folder = rec.folder,
                        let st = workspace.readValidBeacon(slotPath: folder, expectedNonce: rec.runNonce)?.status?
                            .lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st)
                    else { return nil }
                    return rec
                }
                for rec in ready {
                    _ = try? await pollSingleRunOnce(rec, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                }
            }
        }
        let canDrainSlot = hasQueuedSlot && workspace.idleSlotCount(authorizedFolders: authFolders) > 0
        let canDrainImage = hasQueuedImage && ledger.listActiveImageRuns().count < Self.maxConcurrentDesktopImageRuns
        let canDrainAsk = hasQueuedAsk
        guard shouldAutoDrainProvider(), !hasPendingApprovalRuns(),
            !(await driver.isUserActivelyUsingGeminiForeground()),
            ledger.queuedRunCount() > 0, (canDrainSlot || canDrainImage || canDrainAsk)
        else { return [] }
        await parkStageUnlessApprovalPending()
        return (try? await driver.withBatchFocusScope { await drainQueueCore(authorizedFolders: authFolders) }) ?? []
    }

    private static func activateSlotRun(
        _ rec: inout RunRecord, acq: AcquiredWorkspace, sub: SubmitResult, nonce: String, startedAt: Double,
        note: String?
    ) {
        rec.status = .running
        rec.deliveryState = .running
        rec.conversationId = sub.conversation.id
        rec.model = sub.appliedModel
        rec.slotId = acq.slotId
        rec.leaseId = acq.leaseId
        rec.folder = acq.slotPath
        rec.workDir = acq.workDir
        (rec.branch, rec.baseCommit, rec.sourceRepo) = (
            acq.branch ?? rec.branch, acq.baseCommit ?? rec.baseCommit, acq.sourceRepo ?? rec.sourceRepo
        )
        rec.runNonce = nonce
        rec.queuedSpecJSON = nil
        rec.errorReason = nil
        rec.note = note
        rec.createdAt = startedAt
        rec.lastProgressAt = startedAt
        rec.elapsedSeconds = 0
        rec.ignoredDomDoneCount = 0
    }

    private func drainQueueCore(authorizedFolders: [AuthorizedFolderEntry]) async -> [RunRecord] {
        let candidates = ledger.listQueuedRuns(limit: 32)
        guard !candidates.isEmpty else { return [] }
        let now = Date().timeIntervalSince1970
        let activeLeaseRunIds = Set(workspace.slotStatus().compactMap { $0.status != "idle" ? $0.runId : nil })
        for c in candidates
        where c.slotId == "claiming" && (now - c.updatedAt) > 180 && !activeLeaseRunIds.contains(c.runId) {
            _ = try? ledger.mutateRun(c.runId) {
                if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil }
            }
        }
        var started: [RunRecord] = []
        var slotPoolBlocked = false
        var imagePoolBlocked = false
        var activeImageCount = ledger.listActiveImageRuns().count
        for (idx, candidate) in candidates.enumerated() {
            if Task.isCancelled { break }
            if candidate.strategy.usesSlot {
                if slotPoolBlocked || workspace.idleSlotCount(authorizedFolders: authorizedFolders) == 0 {
                    slotPoolBlocked = true
                    continue
                }
            } else if candidate.strategy == .askImage {
                if imagePoolBlocked || activeImageCount >= Self.maxConcurrentDesktopImageRuns {
                    imagePoolBlocked = true
                    continue
                }
            }
            var claimedSpec: QueuedTaskSpec?
            _ = try? ledger.mutateRun(candidate.runId) { rec in
                guard rec.status == .queued, rec.slotId == nil, let data = rec.queuedSpecJSON?.data(using: .utf8),
                    let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data)
                else { return }
                rec.slotId = "claiming"
                claimedSpec = decoded
            }
            guard let spec = claimedSpec else { continue }

            enum DrainOutcome: Sendable {
                case started(RunRecord?)
                case retryLater
            }

            if spec.strategy.usesSlot {
                let nonce = UUID().uuidString.lowercased()
                let preferredSlot = await resolvePreferredSlotId(
                    sessionId: candidate.sessionId, authorizedFolders: authorizedFolders)
                let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> DrainOutcome in
                    do {
                        let (acq, ignitionPrompt): (AcquiredWorkspace, String) =
                            if let snapPath = spec.restoreSnapshotPath, !snapPath.isEmpty {
                                (
                                    try await workspace.acquireSlotFromPartialSnapshot(
                                        snapshotPath: snapPath, mode: spec.slotMode, runId: candidate.runId,
                                        oldNonce: candidate.runNonce, newNonce: nonce, fallbackBrief: spec.prompt,
                                        sourceRepo: spec.sourceRepo ?? candidate.sourceRepo,
                                        baseCommit: candidate.baseCommit, branch: candidate.branch,
                                        preferredSlot: preferredSlot, authorizedFolders: authorizedFolders),
                                    Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt)
                                )
                            } else {
                                (
                                    try await workspace.acquireSlot(
                                        mode: spec.slotMode, runId: candidate.runId, runNonce: nonce,
                                        brief: spec.prompt, sourceRepo: spec.sourceRepo ?? spec.repoDir,
                                        inputFiles: spec.files, diff: spec.diff, preferredSlot: preferredSlot,
                                        authorizedFolders: authorizedFolders),
                                    Self.buildSlotIgnitionPrompt(nonce: nonce)
                                )
                            }
                        if ledger.getRun(candidate.runId)?.status != .queued {
                            _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                            return .started(nil)
                        }
                        let req = SubmitRequest(
                            prompt: ignitionPrompt, mode: .task, model: spec.model, level: nil, folder: acq.slotPath)
                        let updated = try await submitBoundSlotRequest(req, workspace: acq) {
                            (sub: SubmitResult) -> RunRecord? in
                            let startedAt = Date().timeIntervalSince1970
                            let mergedNote = Self.joinNotes(spec.note, sub.note, "dequeued_to_\(acq.slotId)")
                            var cancelledMidDequeue = false
                            let mutated = try? ledger.mutateRun(candidate.runId) { rec in
                                guard rec.status == .queued else {
                                    cancelledMidDequeue = true
                                    return
                                }
                                rec.title = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                                Self.activateSlotRun(
                                    &rec, acq: acq, sub: sub, nonce: nonce, startedAt: startedAt, note: mergedNote)
                            }
                            if cancelledMidDequeue { _ = try? workspace.releaseSlot(acq.leaseId, force: true) }
                            return cancelledMidDequeue ? nil : mutated
                        }
                        return .started(updated)
                    } catch where error is CancellationError || WorkspaceEngine.isAllSlotsBusyError(error) {
                        _ = try? ledger.mutateRun(candidate.runId) {
                            if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil }
                        }
                        return .retryLater
                    } catch {
                        let safeReason = FailureReasonSanitizer.sanitize(
                            error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId,
                            slotId: candidate.slotId)
                        _ = try? ledger.mutateRun(candidate.runId) {
                            if $0.status == .queued {
                                $0.status = .failed
                                $0.slotId = nil
                                $0.queuedSpecJSON = nil
                                $0.errorReason = safeReason
                            }
                        }
                        return .started(nil)
                    }
                }
                if case .started(let updated?) = outcome {
                    started.append(updated)
                } else if case .retryLater = outcome {
                    slotPoolBlocked = true
                }
            } else {
                let refImgs = spec.inputFiles ?? []
                let isImage = (spec.strategy == .askImage)
                let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> DrainOutcome in
                    do {
                        if ledger.getRun(candidate.runId)?.status != .queued { return .started(nil) }
                        if !refImgs.isEmpty {
                            try await self.driver.prepareForClipboardOperation()
                        }
                        if ledger.getRun(candidate.runId)?.status != .queued { return .started(nil) }
                        let req = SubmitRequest(
                            prompt: spec.prompt,
                            mode: isImage ? .ask : spec.mode,
                            model: spec.model,
                            level: (!isImage && spec.mode == .task) ? nil : spec.level,
                            folder: isImage ? nil : spec.folder,
                            imageGen: isImage
                                ? ImageGenerationOptions(aspectRatio: spec.aspectRatio, inputFiles: refImgs) : nil,
                            referenceImages: isImage ? [] : refImgs)
                        let updated: RunRecord? = try await self.uiActor.withSerialUI {
                            let sub = try await self.driver.submit(req)
                            let startedAt = Date().timeIntervalSince1970
                            var cancelledMidDequeue = false
                            let mutated = try? self.ledger.mutateRun(candidate.runId) { rec in
                                guard rec.status == .queued else {
                                    cancelledMidDequeue = true
                                    return
                                }
                                rec.status = .running
                                rec.deliveryState = .running
                                rec.conversationId = sub.conversation.id
                                rec.model = sub.appliedModel
                                rec.level = (!isImage && spec.mode == .task) ? nil : sub.appliedLevel
                                rec.slotId = nil
                                rec.queuedSpecJSON = nil
                                rec.errorReason = nil
                                rec.folder = isImage ? nil : (sub.appliedFolder ?? spec.folder)
                                rec.note = Self.joinNotes(spec.note, sub.note)
                                rec.createdAt = startedAt
                                rec.lastProgressAt = startedAt
                                rec.elapsedSeconds = 0
                                rec.ignoredDomDoneCount = 0
                                if isImage {
                                    rec.beforeImageCardCount = sub.beforeImageCardCount ?? 0
                                }
                            }
                            return cancelledMidDequeue ? nil : mutated
                        }
                        return .started(updated)
                    } catch is CancellationError {
                        _ = try? self.ledger.mutateRun(candidate.runId) {
                            if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil }
                        }
                        return .retryLater
                    } catch {
                        let safeReason = FailureReasonSanitizer.sanitize(
                            error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId,
                            slotId: nil)
                        _ = try? self.ledger.mutateRun(candidate.runId) {
                            if $0.status == .queued {
                                $0.status = .failed
                                $0.slotId = nil
                                $0.queuedSpecJSON = nil
                                $0.errorReason = safeReason
                                if isImage { $0.imageGenerated = false }
                            }
                        }
                        return .started(nil)
                    }
                }
                if case .started(var updated?) = outcome {
                    if isImage { activeImageCount += 1 }
                    if idx + 1 < candidates.count, updated.conversationId.hasPrefix("pending-") {
                        updated = await convergePendingConversationBeforeNextTrack(updated)
                    }
                    started.append(updated)
                } else if case .retryLater = outcome {
                    if isImage { imagePoolBlocked = true } else { break }
                }
            }
        }
        return started
    }

    /// Event-driven batch waiter backed by `kqueue` (`waitForAnyBeaconEvent`) with anti-busy-spin backoff.
    ///
    /// Invariant: snapshots `hadTerminalBefore` BEFORE entering `waitForAnyBeaconEvent`; skips backoff ONLY
    /// when a terminal/approval beacon freshly appeared during this watch (`!hadTerminalBefore && hasTerminalBeacon()`),
    /// preventing 100% CPU spin when a pre-existing beacon is gated by `harvestLock`, pending approvals, or draining.
    public func awaitRuns(
        runIds: [String], waitMode: String = "all", waitSeconds: Int = 100, verifyProfile: VerifyProfile = .none
    ) async throws -> BatchWaitResult {
        let clampedBudget = deadlineOverrideSeconds ?? TimeInterval(min(1800, max(15, waitSeconds)))
        let waitStartedAt = Date()
        let deadline = waitStartedAt.addingTimeInterval(clampedBudget)
        let stopOnAny = waitMode.lowercased() == "any"
        var lastHeartbeatAt = waitStartedAt
        var states: [String: RunRecord] = [:]
        var lastImagePollAt: [String: Date] = [:]
        var polls = 0
        for id in runIds {
            guard let rec = ledger.getRun(id) else {
                throw SecurityError.invalidPath("Run/Job '\(id)' not found in ledger.")
            }
            states[id] = rec
        }
        let baseSec = max(0.01, Double(pollIntervalNanoseconds) / 1_000_000_000.0)
        let sidebarFallbackInterval: TimeInterval = pollIntervalNanoseconds < 100_000_000 ? 0.05 : 8.0
        while true {
            try Task.checkCancellation()
            await autoDrainIfAllowed()
            try Task.checkCancellation()
            let hasMultiSidebarAskRunning = runIds.count > 1 && runIds.contains {
                guard let r = states[$0] else { return false }
                return (r.strategy == .ask || r.strategy == .askImage) && !r.status.isTerminal && r.status != .queued
            }
            let sidebarSnap: SidebarReadySnapshot = hasMultiSidebarAskRunning
                ? ((try? await uiActor.withSerialUI {
                    await driver.readSidebarReadySnapshot()
                }) ?? SidebarReadySnapshot())
                : SidebarReadySnapshot()
            var anyTerminalOrApproval = false
            var allSettled = true
            var didProgress = false
            var liveSelectedId = sidebarSnap.selectedId
            for (idx, id) in runIds.enumerated() {
                let prevStatus = states[id]?.status
                let prevNonce = states[id]?.runNonce
                if let latest = ledger.getRun(id) { states[id] = latest }
                guard let current = states[id] else { continue }
                if current.status.isTerminal {
                    anyTerminalOrApproval = true
                } else if current.status == .queued {
                    allSettled = false
                } else {
                    let shouldCheckAX: Bool
                    if current.strategy.usesSlot {
                        shouldCheckAX = polls > 0 && (polls + idx) % 6 == 0
                    } else if hasMultiSidebarAskRunning
                        && (current.strategy == .ask || current.strategy == .askImage)
                        && !current.conversationId.isEmpty && !current.conversationId.hasPrefix("pending-")
                    {
                        let isReady = sidebarSnap.readyIds.contains(current.conversationId)
                            || liveSelectedId == current.conversationId
                        let sinceLast = Date().timeIntervalSince(lastImagePollAt[id] ?? waitStartedAt)
                        shouldCheckAX = isReady || sinceLast >= sidebarFallbackInterval
                        if shouldCheckAX { lastImagePollAt[id] = Date() }
                    } else {
                        shouldCheckAX = true
                    }
                    if shouldCheckAX {
                        let updated = try await pollSingleRunOnce(
                            current, verifyProfile: verifyProfile, checkAXNow: true)
                        states[id] = updated
                        if !current.strategy.usesSlot, !updated.conversationId.isEmpty,
                            !updated.conversationId.hasPrefix("pending-")
                        {
                            liveSelectedId = updated.conversationId
                        }
                        if updated.status.isTerminal || updated.status == .needsApproval {
                            anyTerminalOrApproval = true
                        } else {
                            allSettled = false
                        }
                    } else {
                        allSettled = false
                    }
                }
                if states[id]?.status != prevStatus || states[id]?.runNonce != prevNonce { didProgress = true }
            }
            if allSettled || (stopOnAny && anyTerminalOrApproval) || Date() >= deadline { break }
            if let hbInterval = progressHeartbeatSeconds, hbInterval > 0,
                Date().timeIntervalSince(lastHeartbeatAt) >= hbInterval
            {
                lastHeartbeatAt = Date()
                let snapRuns = runIds.compactMap { states[$0] }
                let activeParts = snapRuns.filter { !$0.status.isTerminal }.map {
                    "\($0.runId)(\($0.status.rawValue)\($0.slotId.map { ":\($0)" } ?? ""))"
                }.joined(separator: ", ")
                StderrLog.write(
                    "[gdd wait] \(Int(lastHeartbeatAt.timeIntervalSince(waitStartedAt)))s elapsed: \(snapRuns.filter(\.status.isTerminal).count)/\(runIds.count) terminal; pending: \(activeParts)"
                )
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)
            var slotTargets: [(slotPath: String, expectedNonce: String)] = runIds.compactMap { states[$0] }.compactMap {
                ($0.status == .running && $0.strategy.usesSlot && $0.folder != nil) ? ($0.folder!, $0.runNonce) : nil
            }
            if slotTargets.isEmpty && runIds.contains(where: { states[$0]?.status == .queued }) {
                slotTargets = ledger.listRuns(limit: 12, activeOnly: true).compactMap {
                    ($0.status == .running && $0.strategy.usesSlot && $0.folder != nil)
                        ? ($0.folder!, $0.runNonce) : nil
                }
            }
            if !slotTargets.isEmpty {
                let hasTerminalBeacon: () -> Bool = {
                    slotTargets.contains(where: {
                        workspace.readValidBeacon(slotPath: $0.slotPath, expectedNonce: $0.expectedNonce)?.status.map {
                            ["done", "failed", "needs_approval", "blocked"].contains($0.lowercased())
                        } == true
                    })
                }
                let hadTerminalBefore = hasTerminalBeacon()
                let watchStarted = Date()
                await workspace.waitForAnyBeaconEvent(
                    slots: slotTargets, maxWait: min(remaining, min(5.0, baseSec * Double(min(12, polls)))))
                if !didProgress && !(!hadTerminalBefore && hasTerminalBeacon())
                    && Date().timeIntervalSince(watchStarted) < 0.01 && !Task.isCancelled
                {
                    let backoff = min(max(0.0, deadline.timeIntervalSinceNow), baseSec)
                    if backoff > 0 { try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000)) }
                }
            } else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: {
                $0.status == .running && !$0.conversationId.isEmpty
            }) {
                await driver.waitForTurnSignal(
                    runningAsk.conversationRef, maxWait: min(remaining, min(2.0, baseSec * Double(min(3, polls)))))
            } else {
                try? await Task.sleep(
                    nanoseconds: UInt64(min(remaining, min(1.0, baseSec * Double(min(3, polls)))) * 1_000_000_000))
            }
        }
        try Task.checkCancellation()
        let ordered: [RunRecord] = runIds.compactMap { id in
            guard var rec = ledger.getRun(id) ?? states[id] else { return nil }
            if rec.status == .done && rec.deliveryState != .delivered {
                if let saved = try? ledger.mutateRun(
                    rec.runId, { if $0.status == .done { $0.deliveryState = .delivered } })
                {
                    rec = saved
                } else {
                    rec.deliveryState = .delivered
                }
            }
            return rec
        }
        return BatchWaitResult(
            runs: ordered, completedIds: ordered.filter { $0.status == .done }.map(\.runId),
            stillRunningIds: ordered.filter { $0.status == .running || $0.status == .queued }.map(\.runId),
            approvalRuns: ordered.filter { $0.status == .needsApproval })
    }

    private func transitionToNeedsApproval(
        _ current: RunRecord, prompt: String, buttons: [String], wallElapsed: Double, now: Double
    ) async throws -> RunRecord {
        let scrubbed = Security.scrubSecrets(prompt)
        let scrubbedButtons = buttons.map(Security.scrubSecrets)
        if current.status == .needsApproval && current.approvalPrompt == scrubbed
            && current.approvalButtons == scrubbedButtons && (now - (current.lastProgressAt ?? 0)) < 60
        {
            return current
        }
        if current.strategy.usesSlot, let sid = current.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: current.leaseId)
        }
        var didEnterApproval = false
        let updated =
            try ledger.mutateRun(current.runId) {
                guard !$0.status.isTerminal, $0.createdAt == current.createdAt, $0.runNonce == current.runNonce else {
                    return
                }
                if current.status == .needsApproval && $0.status == .running { return }
                if let approvedAt = uiActor.lastUIApprovalSync(for: current.runId),
                    approvedAt >= now && $0.status == .running && $0.approvalPrompt == nil
                {
                    return
                }
                didEnterApproval = ($0.status != .needsApproval)
                $0.status = .needsApproval
                $0.deliveryState = .running
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = now
                $0.ignoredDomDoneCount = 0
                $0.approvalPrompt = scrubbed
                $0.approvalButtons = scrubbedButtons
            } ?? current
        if didEnterApproval {
            await driver.recallWindowToMainDisplay(reason: "needs_approval")
            if !hasPendingApprovalRuns() { await releaseApprovalHoldIfCleared(wasNeedsApproval: true) }
        }
        return updated
    }

    private func failNonSlotRun(
        _ run: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        let failed = try ledger.mutateRun(run.runId) {
            guard !$0.status.isTerminal, $0.createdAt == run.createdAt, $0.runNonce == run.runNonce else { return }
            $0.status = .failed
            $0.errorReason = reason
            $0.elapsedSeconds = wallElapsed
        } ?? run
        if failed.status == .failed && failed.createdAt == run.createdAt {
            await schedulePostCompletionSidebarCleanup(for: failed)
            if failed.strategy == .askImage {
                await autoDrainIfAllowed(autoDrain)
            }
        }
        return failed
    }

    private func ignorePrematureSlotDone(
        _ active: RunRecord, note: String, timeoutReason: (Int) -> String, wallElapsed: Double, autoDrain: Bool
    ) async throws -> RunRecord {
        let nextIgnored = active.ignoredDomDoneCount + 1
        return nextIgnored > maxIgnoredDomDoneChecks
            ? try await handleSlotInterruptionFailure(
                active, reason: timeoutReason(nextIgnored), forceNewConversation: false, wallElapsed: wallElapsed,
                autoDrain: autoDrain)
            : (try ledger.mutateRun(active.runId) {
                guard !$0.status.isTerminal, $0.createdAt == active.createdAt, $0.runNonce == active.runNonce else {
                    return
                }
                $0.status = .running
                $0.elapsedSeconds = wallElapsed
                $0.note = note
                $0.ignoredDomDoneCount = nextIgnored
            } ?? active)
    }

    private func pollSingleRunOnce(
        _ current: RunRecord, verifyProfile: VerifyProfile, checkAXNow: Bool, autoDrain: Bool = true
    ) async throws -> RunRecord {
        let wasNeedsApproval = (current.status == .needsApproval)
        return try await Self.$currentPollApprovalReleaseFlag.withValue(OSAllocatedUnfairLock(initialState: false)) {
            let updated: RunRecord = try await {
                let now = Date().timeIntervalSince1970
                let wallElapsed = max(0, now - current.createdAt)
                if current.strategy.usesSlot, let slotPath = current.folder,
                    let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: current.runNonce),
                    let st = beacon.status?.lowercased()
                {
                    if st == "done" {
                        return try await finalizeSlotRun(
                            current, beaconMarkdown: beacon.summary, verifyProfile: verifyProfile,
                            wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    if st == "failed" {
                        return try await withClaimedHarvest(current) {
                            let nonVagueIssues =
                                beacon.blockingIssues?.filter { !FailureReasonSanitizer.isVagueOrIconOnly($0) } ?? []
                            let rawReason =
                                (beacon.summary.flatMap { FailureReasonSanitizer.isVagueOrIconOnly($0) ? nil : $0 })
                                ?? (nonVagueIssues.isEmpty ? beacon.summary : nonVagueIssues.joined(separator: "; "))
                            let err = FailureReasonSanitizer.sanitize(
                                rawReason ?? "Slot task reported failed in STATUS.json.", stage: "file_bus_beacon",
                                runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
                            return try await failAndReleaseSlot(
                                current, reason: err, snapshotTag: "final", note: nil, wallElapsed: wallElapsed,
                                autoDrain: autoDrain)
                        }
                    }
                    if st == "needs_approval" || st == "blocked" {
                        return try await transitionToNeedsApproval(
                            current, prompt: beacon.summary ?? "Slot task reported '\(st)' in STATUS.json.",
                            buttons: beacon.blockingIssues ?? [], wallElapsed: wallElapsed, now: now)
                    }
                }
                var active = current
                if active.conversationId.hasPrefix("pending-") {
                    let knownIds: Set<String> = ledger.allKnownManagedConversationIds(excludingRunId: active.runId)
                        .union(
                            workspace.slotStatus().filter { $0.runId != active.runId }.compactMap(\.convId).filter {
                                !$0.isEmpty && !$0.hasPrefix("pending-")
                            })
                    let pendingRef = active.conversationRef
                    if let resolved = try? await uiActor.withSerialUI({
                        try await driver.resolvePendingConversation(pendingRef, knownExistingConversationIds: knownIds)
                    }), !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") {
                        if let sid = active.slotId { workspace.bindConversation(slotId: sid, convId: resolved.id) }
                        if let saved = try? ledger.mutateRun(
                            active.runId,
                            {
                                $0.conversationId = resolved.id
                                if let t = resolved.title, $0.title == nil || $0.title?.isEmpty == true {
                                    $0.title = t
                                }
                            })
                        {
                            active = saved
                        } else {
                            active.conversationId = resolved.id
                        }
                    }
                    if active.conversationId.hasPrefix("pending-") {
                        guard wallElapsed < pendingConversationTimeoutSeconds else {
                            let timeoutReason =
                                "pending_conversation_bind_timeout: sidebar conversation ID ('\(active.conversationId)') could not be resolved within \(Int(pendingConversationTimeoutSeconds.rounded()))s."
                            return active.strategy.usesSlot
                                ? try await handleSlotInterruptionFailure(
                                    active, reason: timeoutReason, forceNewConversation: true, wallElapsed: wallElapsed,
                                    autoDrain: autoDrain)
                                : try await failNonSlotRun(
                                    active, reason: timeoutReason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        return Self.withElapsed(active, wallElapsed)
                    }
                }
                if active.strategy.usesSlot && (!checkAXNow || active.conversationId.isEmpty) {
                    return Self.withElapsed(active, wallElapsed)
                }
                let turn: TurnState
                let activeConvRef = active.conversationRef
                do { turn = try await uiActor.withSerialUI { try await driver.read(activeConvRef) } } catch let err
                    as DriverError where err.isRecoverableTransient
                {
                    let nextNote = "transient_retry: \(err.localizedDescription)"
                    if active.note == nextNote && (now - active.updatedAt) < 60 {
                        return Self.withElapsed(active, wallElapsed)
                    }
                    if active.strategy.usesSlot, let sid = active.slotId, (now - active.updatedAt) >= 60 {
                        workspace.renewSlotLease(slotId: sid, expectedLeaseId: active.leaseId)
                    }
                    return try ledger.mutateRun(active.runId) {
                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt, $0.runNonce == active.runNonce
                        else { return }
                        $0.elapsedSeconds = wallElapsed
                        $0.lastProgressAt = now
                        $0.note = nextNote
                    } ?? active
                } catch {
                    let drvErr = error as? DriverError
                    let reason = FailureReasonSanitizer.sanitize(
                        error.localizedDescription, stage: "driver_read", runId: active.runId, slotId: active.slotId,
                        conversationId: active.conversationId, extraContext: drvErr.map { "code=\($0.errorCode)" })
                    guard active.strategy.usesSlot else {
                        return try await failNonSlotRun(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    if Self.isQuotaOrRateLimitError(reason) {
                        return try await failSlotOnQuotaCooldown(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    let forceNew = if case .conversationNotFound? = drvErr { true } else { false }
                    return try await handleSlotInterruptionFailure(
                        active, reason: reason, forceNewConversation: forceNew, wallElapsed: wallElapsed,
                        autoDrain: autoDrain)
                }
                switch turn {
                case .running(let elapsed):
                    let renewSlot = active.strategy.usesSlot && active.slotId != nil && (now - active.updatedAt) >= 60
                    if renewSlot, let sid = active.slotId {
                        workspace.renewSlotLease(slotId: sid, expectedLeaseId: active.leaseId)
                    }
                    guard
                        renewSlot || active.status != .running || active.approvalPrompt != nil
                            || active.ignoredDomDoneCount > 0
                    else { return Self.withElapsed(active, max(elapsed, wallElapsed)) }
                    return try ledger.mutateRun(active.runId) {
                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt, $0.runNonce == active.runNonce
                        else { return }
                        $0.status = .running
                        $0.elapsedSeconds = max(elapsed, wallElapsed)
                        $0.lastProgressAt = now
                        $0.ignoredDomDoneCount = 0
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                    } ?? active
                case .needsApproval(let prompt, let buttons):
                    return try await transitionToNeedsApproval(
                        active, prompt: prompt, buttons: buttons, wallElapsed: wallElapsed, now: now)
                case .failed(let rawReason):
                    let reason = FailureReasonSanitizer.sanitize(
                        rawReason, stage: "ax_turn_failed", runId: active.runId, slotId: active.slotId,
                        conversationId: active.conversationId)
                    if Self.isQuotaOrRateLimitError(reason) {
                        if active.strategy.usesSlot {
                            return try await failSlotOnQuotaCooldown(
                                active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        let cooldownTier = (active.strategy == .askImage) ? "ask_image" : active.model
                        ledger.setTierCooldown(tier: cooldownTier, durationSeconds: 900, reason: reason)
                        return try await failNonSlotRun(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    return active.strategy.usesSlot
                        ? try await handleSlotInterruptionFailure(
                            active, reason: reason, forceNewConversation: false, wallElapsed: wallElapsed,
                            autoDrain: autoDrain)
                        : try await failNonSlotRun(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                case .done(let markdown, let steps, let imageCardCount):
                    let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if active.strategy.usesSlot {
                        let validBeacon = active.folder.flatMap {
                            workspace.readValidBeacon(slotPath: $0, expectedNonce: active.runNonce)
                        }
                        if validBeacon == nil {
                            let hasDiskMismatch =
                                active.folder.map {
                                    Self.hasMismatchedBeaconOnDisk(slotPath: $0, expectedNonce: active.runNonce)
                                } ?? false
                            if active.strategy == .slotReadOnly && !hasDiskMismatch {
                                return (cleaned.isEmpty && steps.isEmpty)
                                    ? try await handleSlotInterruptionFailure(
                                        active,
                                        reason:
                                            "empty_response_after_completion: readonly slot turn ended without readable output.",
                                        forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                                    : try await finalizeSlotRun(
                                        active, beaconMarkdown: markdown, verifyProfile: verifyProfile,
                                        wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                            let hasOutputs = active.folder.map { Self.slotOutputsContainAnyFile(slotPath: $0) } ?? false
                            let hasGit =
                                (active.strategy == .slotGit && active.folder != nil)
                                ? await Self.slotGitHasAnyChanges(
                                    slotPath: active.folder!, baseCommit: active.baseCommit) : false
                            if hasDiskMismatch
                                || (!hasGit
                                    && Self.containsMismatchedRunNonce(in: markdown, expectedNonce: active.runNonce))
                            {
                                return try await ignorePrematureSlotDone(
                                    active, note: "ignored_cross_conversation_mismatched_run_nonce",
                                    timeoutReason: {
                                        "mismatched_run_nonce_after_\($0)_verified_polls: target conversation finished without matching STATUS.json."
                                    }, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                            if !(hasOutputs || hasGit) {
                                return (cleaned.isEmpty && steps.isEmpty)
                                    ? try await handleSlotInterruptionFailure(
                                        active,
                                        reason:
                                            "empty_response_after_completion: slot turn ended without STATUS.json or readable output.",
                                        forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                                    : try await ignorePrematureSlotDone(
                                        active, note: "ignored_dom_done_without_status_beacon",
                                        timeoutReason: {
                                            "missing_status_beacon_after_dom_done: target slot conversation finished (\($0) verified checks) without STATUS.json or disk deliverables."
                                        }, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                        }
                        return try await finalizeSlotRun(
                            active, beaconMarkdown: validBeacon?.summary ?? markdown, verifyProfile: verifyProfile,
                            wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    if active.strategy == .askImage {
                        return try await withClaimedHarvest(active) {
                            if let live = ledger.getRun(active.runId),
                                live.status.isTerminal || live.createdAt != active.createdAt
                                    || live.runNonce != active.runNonce
                            {
                                return live
                            }
                            if imageCardCount > 0 {
                                let explicitImageOut: String?
                                let explicitTextOut: String?
                                if let explicitOut = active.outputFile {
                                    let ext = URL(fileURLWithPath: explicitOut).pathExtension.lowercased()
                                    if ext.isEmpty || Security.isSupportedDesktopImageOutputExtension(explicitOut) {
                                        explicitImageOut = explicitOut
                                        explicitTextOut = nil
                                    } else {
                                        explicitImageOut = nil
                                        explicitTextOut =
                                            WorkspaceEngine.isKnownBinaryExtension(explicitOut) ? nil : explicitOut
                                    }
                                } else {
                                    explicitImageOut = nil
                                    explicitTextOut = nil
                                }
                                let targetPath: String
                                if let explicitImageOut {
                                    targetPath = explicitImageOut
                                } else {
                                    let defaultDir = workspace.runsRoot
                                        .appendingPathComponent(active.runId, isDirectory: true)
                                        .appendingPathComponent("outputs", isDirectory: true)
                                    try GDDPaths.ensurePrivateDirectory(defaultDir)
                                    let baseFile = (active.beforeImageCardCount ?? 0) > 0
                                        ? "\(active.runId)_turn_\(Int(now)).png"
                                        : "\(active.runId).png"
                                    targetPath = defaultDir.appendingPathComponent(baseFile).path
                                }
                                do {
                                    let imgConvRef = active.conversationRef
                                    let beforeCardCount = active.beforeImageCardCount ?? 0
                                    try await driver.prepareForClipboardOperation()
                                    let extracted = try await uiActor.withSerialUI {
                                        try await driver.extractLatestImage(
                                            imgConvRef,
                                            beforeCardCount: beforeCardCount,
                                            outputPath: targetPath,
                                            minShortEdge: 1024)
                                    }
                                    if let live = ledger.getRun(active.runId),
                                        live.status.isTerminal || live.createdAt != active.createdAt
                                            || live.runNonce != active.runNonce
                                    {
                                        return live
                                    }
                                    let textSideNote: String?
                                    if let explicitTextOut {
                                        if !cleaned.isEmpty {
                                            let (textSaved, textErr) = Self.writeExplicitOutputSafely(
                                                to: explicitTextOut, existingSavedTo: nil, content: cleaned)
                                            textSideNote = textErr
                                                ?? textSaved.map { "text_output_saved_to:\($0)" }
                                        } else {
                                            textSideNote = "explicit_text_output_skipped_image_returned"
                                        }
                                    } else {
                                        textSideNote = nil
                                    }
                                    let completedImg = try ledger.mutateRun(active.runId) {
                                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                            $0.runNonce == active.runNonce
                                        else { return }
                                        $0.status = .done
                                        $0.deliveryState = .pendingDelivery
                                        $0.markdown = cleaned
                                        $0.steps = steps
                                        $0.savedTo = extracted.savedTo
                                        $0.imageGenerated = true
                                        $0.imageWidth = extracted.width
                                        $0.imageHeight = extracted.height
                                        $0.imageByteCount = extracted.byteCount
                                        $0.imageSha256Prefix = extracted.sha256Prefix
                                        if let textSideNote {
                                            $0.note = Self.joinNotes($0.note, textSideNote)
                                        }
                                        $0.elapsedSeconds = wallElapsed
                                        $0.lastProgressAt = now
                                        $0.ignoredDomDoneCount = 0
                                        $0.approvalPrompt = nil
                                        $0.approvalButtons = []
                                    } ?? active
                                    if completedImg.status == .done && completedImg.createdAt == active.createdAt {
                                        await schedulePostCompletionSidebarCleanup(for: completedImg)
                                        await autoDrainIfAllowed(autoDrain)
                                    }
                                    return completedImg
                                } catch let err as DriverError where err.isRecoverableTransient {
                                    let nextNote = "transient_retry: \(err.localizedDescription)"
                                    return try ledger.mutateRun(active.runId) {
                                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                            $0.runNonce == active.runNonce
                                        else { return }
                                        $0.elapsedSeconds = wallElapsed
                                        $0.lastProgressAt = now
                                        $0.note = nextNote
                                    } ?? active
                                } catch {
                                    let errDetail = Security.scrubSecrets(error.localizedDescription)
                                    return try await failNonSlotRun(
                                        active,
                                        reason: "image_extract_failed: \(errDetail)",
                                        wallElapsed: wallElapsed,
                                        autoDrain: autoDrain)
                                }
                            }
                            if cleaned.isEmpty && steps.isEmpty {
                                let emptyMsg =
                                    "empty_response_after_completion: Gemini.app finished with no image or text output."
                                return try await failNonSlotRun(
                                    active,
                                    reason: emptyMsg,
                                    wallElapsed: wallElapsed,
                                    autoDrain: autoDrain)
                            }
                            let (textSavedTo, textWriteErr): (String?, String?)
                            if let explicitOut = active.outputFile,
                                !WorkspaceEngine.isKnownBinaryExtension(explicitOut)
                            {
                                (textSavedTo, textWriteErr) = Self.writeExplicitOutputSafely(
                                    to: explicitOut, existingSavedTo: active.savedTo, content: cleaned)
                            } else {
                                (textSavedTo, textWriteErr) = (nil, nil)
                            }
                            let textOnlyImg = try ledger.mutateRun(active.runId) {
                                guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                    $0.runNonce == active.runNonce
                                else { return }
                                $0.status = .done
                                $0.deliveryState = .pendingDelivery
                                $0.markdown = cleaned
                                $0.steps = steps
                                $0.savedTo = textSavedTo
                                $0.imageGenerated = false
                                $0.note = Self.joinNotes($0.note, "text_only_no_image_card", textWriteErr)
                                $0.elapsedSeconds = wallElapsed
                                $0.lastProgressAt = now
                                $0.ignoredDomDoneCount = 0
                                $0.approvalPrompt = nil
                                $0.approvalButtons = []
                            } ?? active
                            if textOnlyImg.status == .done && textOnlyImg.createdAt == active.createdAt {
                                await schedulePostCompletionSidebarCleanup(for: textOnlyImg)
                                await autoDrainIfAllowed(autoDrain)
                            }
                            return textOnlyImg
                        }
                    }
                    if cleaned.isEmpty && steps.isEmpty {
                        return try await failNonSlotRun(
                            active,
                            reason:
                                "empty_response_after_completion: Gemini.app finished with no readable output (retry safe).",
                            wallElapsed: wallElapsed)
                    }
                    if let live = ledger.getRun(active.runId),
                        live.status.isTerminal || live.createdAt != active.createdAt || live.runNonce != active.runNonce
                    {
                        return live
                    }
                    let (savedTo, writeErr) = Self.writeExplicitOutputSafely(
                        to: active.outputFile, existingSavedTo: active.savedTo, content: cleaned)
                    let completedAsk =
                        try ledger.mutateRun(active.runId) {
                            guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                $0.runNonce == active.runNonce
                            else { return }
                            $0.status = .done
                            $0.deliveryState = .pendingDelivery
                            $0.markdown = cleaned
                            $0.steps = steps
                            $0.savedTo = savedTo
                            $0.elapsedSeconds = wallElapsed
                            $0.lastProgressAt = now
                            $0.ignoredDomDoneCount = 0
                            $0.approvalPrompt = nil
                            $0.approvalButtons = []
                            if let writeErr {
                                $0.errorReason = writeErr
                                $0.note = Self.joinNotes($0.note, writeErr)
                            }
                        } ?? active
                    if completedAsk.status == .done && completedAsk.createdAt == active.createdAt {
                        await schedulePostCompletionSidebarCleanup(for: completedAsk)
                    }
                    return completedAsk
                }
            }()
            if wasNeedsApproval && updated.status != .needsApproval {
                await releaseApprovalHoldIfCleared(wasNeedsApproval: true)
            }
            return updated
        }
    }

    private func failAndReleaseSlot(
        _ current: RunRecord, reason: String, snapshotTag: String, fallbackSnapshot: String? = nil, note: String?,
        wallElapsed: Double, autoDrain: Bool, extraMutation: ((inout RunRecord) -> Void)? = nil
    ) async throws -> RunRecord {
        var snap = fallbackSnapshot ?? current.partialSnapshotPath
        if let slotPath = current.folder {
            snap =
                (try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: snapshotTag))
                ?? snap
        }
        let safeReason = FailureReasonSanitizer.sanitize(
            reason, stage: current.stage, runId: current.runId, slotId: current.slotId,
            conversationId: current.conversationId)
        let failedRec =
            try ledger.mutateRun(current.runId) { rec in
                (
                    rec.status, rec.errorReason, rec.elapsedSeconds, rec.partialSnapshotPath, rec.approvalPrompt,
                    rec.approvalButtons
                ) = (.failed, safeReason, wallElapsed, snap ?? rec.partialSnapshotPath, nil, [])
                if let note { rec.note = note }
                extraMutation?(&rec)
            } ?? current
        if let lease = current.leaseId {
            _ = try? workspace.releaseSlot(lease, force: true)
        } else if let sid = current.slotId, let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            Self.slotOwnsRun(slot, current)
        {
            _ = try? workspace.releaseSlot(slot.leaseId ?? sid, force: true)
        }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
        await autoDrainIfAllowed(autoDrain)
        return failedRec
    }

    private func failSlotOnQuotaCooldown(
        _ current: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        try await withClaimedHarvest(current) {
            ledger.setTierCooldown(tier: current.model, durationSeconds: 900, reason: reason)
            return try await failAndReleaseSlot(
                current, reason: reason, snapshotTag: "quota",
                note: "quota_or_rate_limit_cooldown (partial snapshot saved)", wallElapsed: wallElapsed,
                autoDrain: autoDrain)
        }
    }

    private static func isRetryableRelaySubmitError(_ error: Error) -> Bool {
        if error is CancellationError || error is SecurityError || error is PresetError { return false }
        if let drvErr = error as? DriverError, case .unauthorizedFolder = drvErr { return false }
        return !isQuotaOrRateLimitError(error.localizedDescription)
    }

    private func handleSlotInterruptionFailure(
        _ current: RunRecord, reason: String, forceNewConversation: Bool, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        let normalizedReason = FailureReasonSanitizer.sanitize(
            reason, stage: current.stage, runId: current.runId, slotId: current.slotId,
            conversationId: current.conversationId)
        guard let slotPath = current.folder, let slotId = current.slotId else {
            return try await failNonSlotRun(current, reason: normalizedReason, wallElapsed: wallElapsed)
        }
        return try await withClaimedHarvest(current) {
            let maxAllowed = max(0, current.maxAutoResume)
            let exhaustedNote =
                "auto_resume_exhausted (\(current.autoResumeCount)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover."
            guard current.autoResumeCount < maxAllowed else {
                return try await failAndReleaseSlot(
                    current, reason: normalizedReason, snapshotTag: "final", note: exhaustedNote,
                    wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            let attempt = current.autoResumeCount + 1
            let snap = try? await workspace.snapshotPartial(
                slotPath: slotPath, runId: current.runId, tag: "attempt-\(attempt)")
            workspace.renewSlotLease(slotId: slotId, restoreLeased: true)
            workspace.removeStaleBeacon(slotPath: slotPath)
            let newNonce = UUID().uuidString.lowercased()
            let cleanReason = Security.scrubSecrets(normalizedReason)
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
            var nonceSettled = false
            var resumedSub: SubmitResult?
            var didRetryRelay = false
            defer {
                if !nonceSettled {
                    workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                }
            }
            if !forceNewConversation && !current.conversationId.isEmpty {
                let samePrompt =
                    "上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let sameReq = SubmitRequest(
                    prompt: samePrompt, mode: .task, model: current.model, level: nil, folder: nil,
                    conversation: current.conversationRef)
                resumedSub = try? await uiActor.withSerialUI { try await driver.submit(sameReq) }
            }
            if resumedSub == nil {
                let relayPrompt =
                    "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(newNonce)`）。\n上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查 `outputs/` 与 `workspace/` 中已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let relayReq = SubmitRequest(
                    prompt: relayPrompt, mode: .task, model: current.model, level: nil, folder: slotPath,
                    conversation: nil)
                var lastRelayError: Error?
                do { resumedSub = try await submitBoundOrThrow(relayReq, slotId: slotId) } catch {
                    lastRelayError = error
                    if Self.isRetryableRelaySubmitError(error) {
                        if relayRetryDelayNanoseconds > 0 {
                            try await Task.sleep(nanoseconds: relayRetryDelayNanoseconds)
                        }
                        try Task.checkCancellation()
                        didRetryRelay = true
                        do {
                            resumedSub = try await submitBoundOrThrow(relayReq, slotId: slotId)
                            lastRelayError = nil
                        } catch { lastRelayError = error }
                    }
                }
                if resumedSub == nil, let relayError = lastRelayError {
                    workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                    nonceSettled = true
                    let doc = await driver.doctor(includeModels: false, includeFolders: false)
                    let docNotes =
                        doc.notes.isEmpty ? "none" : Security.scrubSecrets(doc.notes.joined(separator: " | "))
                    let safeSubmitErr = Security.scrubSecrets(
                        FailureReasonSanitizer.sanitize(
                            relayError.localizedDescription, stage: "auto_resume_relay_submit", runId: current.runId,
                            slotId: slotId, conversationId: current.conversationId))
                    let diag =
                        "slot=\(slotId), attempt=\(attempt)/\(maxAllowed), prev_conv=\(current.conversationId.isEmpty ? "none" : current.conversationId), force_new=\(forceNewConversation), retried=\(didRetryRelay), app_running=\(doc.appRunning), ax_trusted=\(doc.axTrusted), doctor_notes=\(docNotes)"
                    return try await failAndReleaseSlot(
                        current,
                        reason: "auto_resume_submit_failed: \(safeSubmitErr) (cause: \(cleanReason); diag: \(diag))",
                        snapshotTag: "final", fallbackSnapshot: snap,
                        note:
                            "auto_resume_relay_failed (\(attempt)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.",
                        wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
            }
            guard let sub = resumedSub else {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                nonceSettled = true
                return try await failAndReleaseSlot(
                    current, reason: normalizedReason, snapshotTag: "final", note: exhaustedNote,
                    wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            let now = Date().timeIntervalSince1970
            if !sub.conversation.id.isEmpty && sub.conversation.id != current.conversationId {
                workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
            }
            let updated =
                try ledger.mutateRun(current.runId) {
                    $0.status = .running
                    $0.deliveryState = .running
                    $0.conversationId = sub.conversation.id
                    $0.runNonce = newNonce
                    $0.autoResumeCount = attempt
                    $0.ignoredDomDoneCount = 0
                    $0.lastProgressAt = now
                    $0.errorReason = nil
                    $0.elapsedSeconds = wallElapsed
                    $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                    $0.note =
                        didRetryRelay
                        ? "auto_resume \(attempt)/\(maxAllowed) (relay_retried)"
                        : "auto_resume \(attempt)/\(maxAllowed)"
                } ?? current
            nonceSettled = true
            return updated
        }
    }

    private func submitBoundOrThrow(_ req: SubmitRequest, slotId: String) async throws -> SubmitResult {
        let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
        workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
        return sub
    }

    private static func slotOutputsContainAnyFile(slotPath: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(
            atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent(
                "outputs", isDirectory: true
            ).path)) ?? []).contains { !$0.hasPrefix(".") }
    }

    internal static func slotGitHasAnyChanges(slotPath: String, baseCommit: String?) async -> Bool {
        let slotURL = URL(fileURLWithPath: slotPath, isDirectory: true)
        let ws = slotURL.appendingPathComponent("workspace", isDirectory: true)
        guard WorkspaceEngine.isValidIsolatedGitWorktreeRoot(ws, expectedParent: slotURL) else { return false }
        let gitEnv = [
            "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "GIT_TERMINAL_PROMPT": "0",
            "GIT_LITERAL_PATHSPECS": "1", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let baseArgs = [
            "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c",
            "core.quotepath=false",
        ]
        if let base = baseCommit?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
            let headRes = try? await SubprocessRunner.run(
                executable: "/usr/bin/git", arguments: baseArgs + ["rev-parse", "HEAD"], currentDirectory: ws,
                environment: gitEnv, timeoutSeconds: 10), headRes.exitCode == 0
        {
            let head = headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head != base { return true }
        }
        let statusRes = try? await SubprocessRunner.run(
            executable: "/usr/bin/git", arguments: baseArgs + ["status", "--porcelain=v1", "-unormal"],
            currentDirectory: ws, environment: gitEnv, timeoutSeconds: 10)
        return statusRes?.exitCode == 0
            && !(statusRes?.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public static func hasMismatchedBeaconOnDisk(slotPath: String, expectedNonce: String) -> Bool {
        let url = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
            let diskNonce = (try? JSONDecoder().decode(StatusBeacon.self, from: data))?.runNonce?.trimmingCharacters(
                in: .whitespacesAndNewlines), !diskNonce.isEmpty
        else { return false }
        return diskNonce.lowercased() != expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func containsMismatchedRunNonce(in text: String, expectedNonce: String) -> Bool {
        let cleanExpected = expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerText = text.lowercased()
        guard !cleanExpected.isEmpty, !lowerText.contains(cleanExpected) else { return false }
        let uuidPat = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        let nsRange = NSRange(lowerText.startIndex..<lowerText.endIndex, in: lowerText)
        var extracted: Set<String> = []
        for pattern in ["run_nonce[`\"'\\s:=]+[`\"']?(\(uuidPat))", "\\\"run_nonce\\\"\\s*:\\s*\\\"(\(uuidPat))\\\""] {
            for match in (try? NSRegularExpression(pattern: pattern))?.matches(in: lowerText, range: nsRange) ?? []
            where match.numberOfRanges >= 2 {
                if let r = Range(match.range(at: 1), in: lowerText) { extracted.insert(String(lowerText[r])) }
            }
        }
        return !extracted.isEmpty && !extracted.contains(cleanExpected)
    }

    /// Atomically harvests a completed slot, snapshots the stage, runs closed-set verification, and commits `.done`.
    ///
    /// Security invariant (fail-closed): for `.slotGit` runs requiring host build/test verification (`.auto`, `.build`, `.test`),
    /// the isolated `snapshotDir/workspace` MUST pass real-directory integrity checks and `git reset --hard && git clean -fdx`
    /// before `VerifyGate.run` executes; snapshot or sanitization failure fails closed (`nonReworkable: true`) and never
    /// falls back to `VerifyProfile.auto`'s permissive HTML check.
    private func finalizeSlotRun(
        _ current: RunRecord, beaconMarkdown: String?, verifyProfile: VerifyProfile, wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        try await uiActor.runNonCancellableAtomicWrite {
            guard let slotPath = current.folder, let slotId = current.slotId else {
                let doneRec =
                    try ledger.mutateRun(current.runId) {
                        $0.status = .done
                        $0.deliveryState = .pendingDelivery
                        $0.markdown = beaconMarkdown
                        $0.elapsedSeconds = wallElapsed
                    } ?? current
                await schedulePostCompletionSidebarCleanup(for: doneRec)
                return doneRec
            }
            if let latest = ledger.getRun(current.runId), latest.deliveryState != .running { return latest }
            return try await withClaimedHarvest(current) {
                if let latest = ledger.getRun(current.runId), latest.deliveryState != .running { return latest }
                let previousStage = current.stage
                let slotBaseCommit =
                    workspace.slotStatus().first(where: { $0.slotId == slotId })?.baseCommit ?? current.baseCommit
                let harvest: HarvestReport
                do {
                    harvest = try await workspace.harvest(
                        slotPath: slotPath, slotId: slotId, mode: Self.slotMode(for: current.strategy),
                        sourceRepo: current.sourceRepo, baseCommit: slotBaseCommit, branch: current.branch,
                        runId: current.runId, expectedNonce: current.runNonce)
                } catch {
                    return try await failAndReleaseSlot(
                        current, reason: "harvest_failed: \(Security.scrubSecrets(error.localizedDescription))",
                        snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
                let primaryMd =
                    harvest.primaryMarkdown ?? beaconMarkdown ?? harvest.beacon?.summary ?? "Completed in \(slotId)."
                let snapshotDir = try? await workspace.snapshotStage(
                    slotPath: slotPath, runId: current.runId, stage: previousStage)
                let storedVerify =
                    current.requestedVerifyProfile.flatMap(VerifyProfile.init(rawValue:))
                    ?? current.verifyJSON?.data(using: .utf8).flatMap {
                        (try? JSONDecoder().decode(JSONValue.self, from: $0))?["requested"]?.stringValue
                    }.flatMap(VerifyProfile.init(rawValue:))
                let effVerify: VerifyProfile =
                    verifyProfile != .none
                    ? verifyProfile
                    : (storedVerify ?? ((current.reviewGate && current.strategy == .slotGit) ? .auto : .none))
                let verifyDir =
                    snapshotDir.map { current.strategy == .slotGit ? "\($0)/workspace" : $0 } ?? current.workDir
                let verifyOut: VerifyOutcome
                if current.strategy == .slotGit && effVerify != .none && effVerify != .htmlCheck {
                    let sanitized: Bool =
                        if let snap = snapshotDir, let vd = verifyDir {
                            await workspace.sanitizeIsolatedGitWorktree(at: vd, expectedParent: snap)
                        } else { false }
                    if sanitized {
                        verifyOut = await VerifyGate.run(
                            profile: effVerify, workDir: verifyDir, outputFile: current.outputFile,
                            inlineMarkdown: primaryMd, changedFiles: harvest.changedFiles, allowHostBuildExecution: true
                        )
                    } else {
                        verifyOut = VerifyOutcome(
                            profile: effVerify.rawValue, passed: false,
                            summary:
                                "Security redline: failed to snapshot or sanitize isolated git worktree before host verification.",
                            command: nil, exitCode: nil, outputTail: nil,
                            issues: ["Failed to snapshot or sanitize isolated git worktree."], nonReworkable: true,
                            durationSec: 0)
                    }
                } else {
                    verifyOut = await VerifyGate.run(
                        profile: effVerify, workDir: verifyDir, outputFile: current.outputFile,
                        inlineMarkdown: primaryMd, changedFiles: harvest.changedFiles, allowHostBuildExecution: false)
                }
                let harvestStr = harvest.toJSON().prettyPrintedJSONString()
                let verifyStr = verifyOut.toJSON().prettyPrintedJSONString()
                if !verifyOut.passed && !verifyOut.nonReworkable && current.reworkCount < current.maxRework {
                    let nextRound = current.reworkCount + 1
                    let newNonce = UUID().uuidString.lowercased()
                    workspace.removeStaleBeacon(slotPath: slotPath)
                    workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
                    let reworkMsg =
                        "宿主机本地质检未通过（第 \(nextRound) 轮定向修复，仅修以下报错，不要扩大范围）：\n- 校验项：\(verifyOut.profile)\n- 摘要：\(verifyOut.summary)\n- 问题列表：\(verifyOut.issues.joined(separator: "; "))\n- 输出尾部：\n\(verifyOut.outputTail ?? "(none)")\n\n修完后请重新落盘产物，并写入包含新令牌 `run_nonce`: `\(newNonce)` 的 `STATUS.json`。"
                    let req = SubmitRequest(
                        prompt: reworkMsg, mode: .task, model: current.model, level: nil, folder: slotPath,
                        conversation: current.conversationRef)
                    do {
                        let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
                        if !sub.conversation.id.isEmpty && sub.conversation.id != current.conversationId {
                            workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
                        }
                        workspace.renewSlotLease(slotId: slotId, restoreLeased: true, expectedLeaseId: current.leaseId)
                        return try ledger.mutateRun(current.runId) {
                            $0.stage = previousStage
                            $0.status = .running
                            $0.deliveryState = .running
                            $0.reworkCount = nextRound
                            $0.runNonce = newNonce
                            $0.conversationId = sub.conversation.id
                            $0.savedTo = nil
                            $0.ignoredDomDoneCount = 0
                            ($0.requestedVerifyProfile, $0.verifyJSON, $0.note, $0.elapsedSeconds, $0.lastProgressAt) =
                                (
                                    effVerify.rawValue, verifyStr,
                                    "auto_rework_verify round \(nextRound)/\(current.maxRework)", wallElapsed,
                                    Date().timeIntervalSince1970
                                )
                        } ?? current
                    } catch {
                        workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                        return try await failAndReleaseSlot(
                            current,
                            reason:
                                "verify_rework_submit_failed: \(error.localizedDescription) (verify: \(verifyOut.summary))",
                            snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain
                        ) { ($0.markdown, $0.harvestJSON, $0.verifyJSON) = (primaryMd, harvestStr, verifyStr) }
                    }
                }
                if effVerify != .none && !verifyOut.passed {
                    return try await failAndReleaseSlot(
                        current, reason: "VerifyGate (\(verifyOut.profile)) failed: \(verifyOut.summary)",
                        snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain
                    ) {
                        $0.markdown = primaryMd
                        $0.harvestJSON = harvestStr
                        $0.verifyJSON = verifyStr
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                    }
                }
                let matchedBinaryPath: String? = current.outputFile.flatMap { outPath in
                    guard let matched = Self.resolveExplicitSlotOutputPath(targetPath: outPath, harvest: harvest),
                        WorkspaceEngine.isBinaryFile(atPath: matched)
                    else { return nil }
                    return matched
                }
                let (savedTo, writeErr): (String?, String?)
                if let outPath = current.outputFile, let binSrc = matchedBinaryPath {
                    (savedTo, writeErr) = Self.copyExplicitBinaryOutputSafely(
                        from: binSrc, to: outPath, existingSavedTo: current.savedTo)
                } else if let outPath = current.outputFile, WorkspaceEngine.isKnownBinaryExtension(outPath) {
                    (savedTo, writeErr) = (
                        current.savedTo,
                        "output_file_binary_missing: expected binary artifact for '\(outPath)' "
                            + "was not produced in slot outputs."
                    )
                } else {
                    let explicitBody =
                        current.outputFile.map {
                            Self.resolveExplicitSlotOutputContent(
                                targetPath: $0, harvest: harvest, fallbackMarkdown: primaryMd)
                        } ?? primaryMd
                    (savedTo, writeErr) = Self.writeExplicitOutputSafely(
                        to: current.outputFile, existingSavedTo: current.savedTo, content: explicitBody)
                }
                var committed =
                    try ledger.mutateRun(current.runId) {
                        $0.stage = previousStage
                        $0.status = .done
                        $0.deliveryState = .pendingDelivery
                        $0.markdown = primaryMd
                        $0.savedTo = savedTo
                        $0.harvestJSON = harvestStr
                        $0.verifyJSON = verifyStr
                        $0.elapsedSeconds = wallElapsed
                        $0.lastProgressAt = Date().timeIntervalSince1970
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                        if let writeErr { ($0.errorReason, $0.note) = (writeErr, Self.joinNotes($0.note, writeErr)) }
                    } ?? current
                if let lease = current.leaseId ?? current.slotId { _ = try? workspace.releaseSlot(lease, force: true) }
                await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
                await schedulePostCompletionSidebarCleanup(for: committed)
                await autoDrainIfAllowed(autoDrain)
                if current.reviewGate && previousStage == "build" && verifyOut.passed {
                    let reviewModel = ledger.isTierCoolingDown("neon") ? "carbon" : "neon"
                    let patchText =
                        harvest.patchPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }.map {
                            Security.scrubSecrets(String(decoding: $0.prefix(40_000), as: UTF8.self))
                        } ?? ""
                    let reviewPrompt =
                        "【独立无偏见盲审】请仅依据以下真实代码差异与宿主机测试日志，排查阻断级缺陷（崩溃、并发竞态、安全越界、核心需求遗漏）。\n请严格在结尾输出 JSON 块：`{\"verdict\":\"pass|blocker\",\"blocking_issues\":[...]}`（仅命名或风格建议勿列入 blocking_issues）。\n\n### 宿主机验证结果\n\(verifyOut.summary)\n\n### 代码变更补丁\n```diff\n\(patchText.isEmpty ? Security.scrubSecrets(String(primaryMd.prefix(24_000))) : patchText)\n```"
                    let reviewSummaryJSON: String
                    do {
                        let sub = try await uiActor.withSerialUI {
                            try await driver.submit(
                                SubmitRequest(
                                    prompt: reviewPrompt, mode: .ask, model: reviewModel, level: "high"))
                        }
                        let revRec = try upsertAndReturn(
                            RunRecord(
                                conversationId: sub.conversation.id, sessionId: current.sessionId,
                                title: "Independent Blind Review (\(current.runId))", mode: .ask,
                                strategy: .ask, model: sub.appliedModel, level: sub.appliedLevel,
                                status: .running, deliveryState: .running, stage: "blind_review",
                                ownerClientKind: current.ownerClientKind,
                                ownerClientPID: current.ownerClientPID))
                        reviewSummaryJSON = JSONValue.object([
                            "review_run_id": .string(revRec.runId), "review_model": .string(reviewModel),
                            "status": .string("dispatched"),
                            "next_action": .string(
                                "Call continue(wait, job_id: \"\(revRec.runId)\") or gdd wait --job-id \(revRec.runId) to collect blind review verdict."
                            ),
                        ]).prettyPrintedJSONString()
                    } catch {
                        reviewSummaryJSON = JSONValue.object([
                            "review_model": .string(reviewModel), "status": .string("dispatch_failed"),
                            "error": .string(Security.scrubSecrets(error.localizedDescription)),
                        ]).prettyPrintedJSONString()
                    }
                    if let updated = try? ledger.mutateRun(current.runId, { $0.reviewJSON = reviewSummaryJSON }) {
                        committed = updated
                    }
                }
                return committed
            }
        }
    }

    public func resumeRun(
        runId: String, prompt: String? = nil, outputFile: String? = nil, waitSeconds: Int = 100, noWait: Bool = false
    ) async throws -> RunRecord {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        let valid = try Security.validateJobId(runId)
        guard await uiActor.tryClaimHarvest(valid) else {
            throw SecurityError.invalidPath("Job '\(valid)' is currently busy in harvest or resume; retry shortly.")
        }
        let targetRun: RunRecord
        do {
            defer { uiActor.releaseHarvestSync(valid) }
            guard let existing = ledger.getRun(valid) else {
                throw SecurityError.invalidPath("Job '\(valid)' not found.")
            }
            guard existing.strategy.usesSlot else {
                throw SecurityError.invalidPath(
                    "Action 'resume' applies to isolated slot runs; use action='reply' for Ask conversations.")
            }
            guard existing.status == .failed || existing.status == .cancelled else {
                throw SecurityError.invalidPath(
                    "Job '\(valid)' currently has status '\(existing.status.rawValue)'; "
                        + "only failed or cancelled slot runs can be resumed.")
            }
            guard let snapPath = existing.partialSnapshotPath, FileManager.default.fileExists(atPath: snapPath) else {
                throw SecurityError.invalidPath(
                    "Job '\(valid)' has no saved partial_snapshot_path on disk to resume from.")
            }
            let slotMode = Self.slotMode(for: existing.strategy)
            let extraInstruction = prompt.map {
                Security.scrubSecrets($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let authFolders = await currentAuthorizedFolders()
            let newNonce = UUID().uuidString.lowercased()
            if let acq = try await tryAcquireIfIdle(
                sessionId: existing.sessionId, authorizedFolders: authFolders,
                { pref in
                    try await workspace.acquireSlotFromPartialSnapshot(
                        snapshotPath: snapPath, mode: slotMode, runId: existing.runId, oldNonce: existing.runNonce,
                        newNonce: newNonce,
                        fallbackBrief: extraInstruction ?? "Continue interrupted task from restored files.",
                        sourceRepo: existing.sourceRepo, baseCommit: existing.baseCommit, branch: existing.branch,
                        preferredSlot: pref, authorizedFolders: authFolders)
                })
            {
                let req = SubmitRequest(
                    prompt: Self.buildPartialRestoreIgnitionPrompt(nonce: newNonce, extraPrompt: extraInstruction),
                    mode: .task, model: existing.model, level: nil, folder: acq.slotPath)
                await parkStageUnlessApprovalPending()
                targetRun = try await driver.withBatchFocusScope {
                    try await submitBoundSlotRequest(req, workspace: acq) { sub in
                        let now = Date().timeIntervalSince1970
                        return try ledger.mutateRun(existing.runId) { rec in
                            Self.activateSlotRun(
                                &rec, acq: acq, sub: sub, nonce: newNonce, startedAt: now,
                                note: "manual_resume restored into \(acq.slotId)")
                            rec.autoResumeCount = 0
                            rec.reworkCount = 0
                            rec.savedTo = nil
                            if let validatedOut { rec.outputFile = validatedOut }
                        } ?? existing
                    }
                }
            } else {
                let spec = QueuedTaskSpec(
                    prompt: extraInstruction ?? "", files: [], repoDir: existing.sourceRepo,
                    sourceRepo: existing.sourceRepo, diff: nil, slotMode: slotMode,
                    verifyProfile: existing.requestedVerifyProfile ?? "none",
                    reviewGate: existing.reviewGate, roleLabel: existing.roleLabel, attachDiff: false,
                    model: existing.model, mode: .task, strategy: existing.strategy,
                    outputFile: validatedOut ?? existing.outputFile,
                    note: "manual_resume_from_snapshot", restoreSnapshotPath: snapPath)
                let specJSON = try Self.encodeSpec(spec)
                let now = Date().timeIntervalSince1970
                targetRun =
                    try ledger.mutateRun(existing.runId) { rec in
                        rec.status = .queued
                        rec.deliveryState = .running
                        rec.slotId = nil
                        rec.leaseId = nil
                        rec.folder = nil
                        rec.workDir = nil
                        rec.autoResumeCount = 0
                        rec.reworkCount = 0
                        rec.ignoredDomDoneCount = 0
                        rec.errorReason = nil
                        rec.queuedSpecJSON = specJSON
                        rec.createdAt = now
                        rec.lastProgressAt = now
                        rec.elapsedSeconds = 0
                        rec.note = "manual_resume_queued (waiting for idle slot)"
                        rec.savedTo = nil
                        if let validatedOut { rec.outputFile = validatedOut }
                    } ?? existing
            }
        }
        return try await finishOrAwait(targetRun, noWait: noWait, waitSeconds: waitSeconds)
    }

    /// Sends a follow-up prompt or human approval decision to an existing conversation or active slot.
    ///
    /// Concurrency invariant: for slot runs, acquires `harvestLock` before reading/mutating the ledger and
    /// requires the slot to be strictly `"leased"` (rejecting `"harvested"`/`"releasing"`/`"idle"`), then releases
    /// `harvestLock` cleanly BEFORE entering `finishOrAwait` to avoid self-deadlock on completion.
    public func followup(
        runId: String?, conversationId: String?, prompt: String?, approveButton: String?, files: [ContextFileSpec] = [],
        repoDir: String? = nil, diff: String? = nil, outputFile: String? = nil, waitSeconds: Int = 100,
        noWait: Bool = false, inputFiles: [String] = [], aspectRatio: String? = nil
    ) async throws -> RunRecord {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        let initialExisting: RunRecord? =
            if let runId, !runId.isEmpty {
                if let found = ledger.getRun(try Security.validateJobId(runId)) {
                    found
                } else {
                    throw SecurityError.invalidPath("Job '\(runId)' not found.")
                }
            } else if let conversationId, !conversationId.isEmpty {
                ledger.findRun(byConversationId: conversationId)
            } else { throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.") }
        let claimedRunId: String? = (initialExisting?.strategy.usesSlot == true) ? initialExisting?.runId : nil
        var holdsClaim = false
        if let cid = claimedRunId {
            guard await uiActor.tryClaimHarvest(cid) else {
                throw SecurityError.invalidPath(
                    "Job '\(cid)' is currently finalizing or verifying; wait for completion before sending a follow-up."
                )
            }
            holdsClaim = true
        }
        defer { if holdsClaim, let cid = claimedRunId { uiActor.releaseHarvestSync(cid) } }
        let existing = claimedRunId.flatMap { ledger.getRun($0) } ?? initialExisting
        if let ex = existing, ex.status == .queued {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' is currently queued waiting for a slot; wait for it to start or cancel it before sending a follow-up."
            )
        }
        let slotDisowned: Bool =
            if let ex = existing, ex.strategy.usesSlot {
                ex.slotId.flatMap { sid in ledger.loadAllSlots().first(where: { $0.slotId == sid }) }.map {
                    $0.status != "leased" || !Self.slotOwnsRun($0, ex)
                } ?? true
            } else { false }
        let detachReleasedSlot =
            existing.map {
                $0.strategy.usesSlot && ($0.deliveryState != .running || $0.status.isTerminal || slotDisowned)
            } ?? false
        if detachReleasedSlot, let ex = existing {
            let hint =
                (ex.partialSnapshotPath != nil && (ex.status == .failed || ex.status == .cancelled))
                ? "Call continue(action: \"resume\", job_id: \"\(ex.runId)\") to restore from partial snapshot, or start a new conversation."
                : "Start a new conversation instead of sending a task follow-up to a released physical slot."
            throw SecurityError.invalidPath(
                "Slot for job '\(ex.runId)' (status=\(ex.status.rawValue)) has already been released. \(hint)")
        }
        let convRef = existing?.conversationRef ?? ConversationRef(id: conversationId!)
        if (!inputFiles.isEmpty || aspectRatio != nil),
            (existing?.strategy.usesSlot == true || existing?.mode == .task)
        {
            throw SecurityError.invalidPath(
                "Image generation parameters ('input_files'/'aspect_ratio') are not supported on task/slot runs; "
                    + "pass attachments via 'files' instead."
            )
        }
        let mode = existing?.mode ?? .ask
        let model = existing?.model ?? "carbon"
        let level = (mode == .task) ? nil : existing?.level
        let diskBeacon = existing.flatMap { ex in
            ex.strategy.usesSlot
                ? ex.folder.flatMap { workspace.readValidBeacon(slotPath: $0, expectedNonce: ex.runNonce) } : nil
        }
        let isFileBusApproval =
            diskBeacon?.status.map { ["needs_approval", "blocked"].contains($0.lowercased()) } ?? false
        let trimmedApprove = approveButton?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApproveBtn = (trimmedApprove?.isEmpty == false) ? trimmedApprove : nil
        if let ex = existing, cleanApproveBtn != nil, !isFileBusApproval, ex.status != .needsApproval {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' currently has status '\(ex.status.rawValue)'; approval applies only to 'needs_approval' runs."
            )
        }
        let rotatedNonce: String? =
            ((existing?.strategy.usesSlot ?? false) && (cleanApproveBtn == nil || isFileBusApproval))
            ? UUID().uuidString.lowercased() : nil
        var slotTextFiles: [ContextFileSpec] = files
        var injectedBinaryNames: [String] = []
        if let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, !files.isEmpty {
            if Security.isSymlink(slotPath) {
                throw SecurityError.symlinkRejected(slotPath)
            }
            let inputsDir = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("inputs")
            if Security.isSymlink(inputsDir.path) {
                throw SecurityError.symlinkRejected(inputsDir.path)
            }
            try GDDPaths.ensurePrivateDirectory(inputsDir)
            let canonInputsDir = Security.canonicalizePath(inputsDir.path)
            var remainingText: [ContextFileSpec] = []
            var usedNames = Set<String>()
            for spec in files {
                let validSrc = try Security.validateInputFile(spec.path)
                if WorkspaceEngine.isBinaryFile(atPath: validSrc) {
                    let fallbackName = URL(fileURLWithPath: validSrc).lastPathComponent
                    let rawAlias = spec.asName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let safeName = try WorkspaceEngine.validateSafeInputAlias(
                        (rawAlias?.isEmpty == false) ? rawAlias! : fallbackName)
                    var targetName = safeName
                    var suffix = 2
                    while usedNames.contains(targetName) {
                        let stem = URL(fileURLWithPath: safeName).deletingPathExtension().lastPathComponent
                        let ext = URL(fileURLWithPath: safeName).pathExtension
                        targetName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
                        suffix += 1
                    }
                    usedNames.insert(targetName)
                    let dstURL = inputsDir.appendingPathComponent(targetName)
                    let dstPath = dstURL.path
                    if Security.isSymlink(inputsDir.path) || Security.isSymlink(dstPath) {
                        throw SecurityError.invalidPath("Refusing to overwrite symlink in slot inputs: \(targetName)")
                    }
                    let canonParent = Security.canonicalizePath(dstURL.deletingLastPathComponent().path)
                    guard Security.isSubpath(canonParent, of: canonInputsDir) else {
                        throw SecurityError.invalidPath("Escaped slot inputs boundary: \(targetName)")
                    }
                    try? FileManager.default.removeItem(atPath: dstPath)
                    try WorkspaceEngine.copyCoWSync(from: validSrc, to: dstPath)
                    injectedBinaryNames.append("inputs/\(targetName)")
                } else {
                    remainingText.append(spec)
                }
            }
            slotTextFiles = remainingText
        }
        var finalPrompt =
            (prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? (try await WorkspaceEngine.packSmallContext(
                basePrompt: prompt!, files: slotTextFiles, repoDir: repoDir, diff: diff
            ).prompt) : ""
        if !injectedBinaryNames.isEmpty {
            let listing = injectedBinaryNames.map { "- `\($0)`" }.joined(separator: "\n")
            finalPrompt += "\n\n新增附件已写入槽位输入目录：\n\(listing)"
        }
        if isFileBusApproval, let btn = cleanApproveBtn {
            let decisionLine = "人工审批决定：\(Security.scrubSecrets(btn))。请按此确认结果继续在槽位内完成任务。"
            finalPrompt = finalPrompt.isEmpty ? decisionLine : "\(decisionLine)\n\n\(finalPrompt)"
        }
        var backedUpBeacon: (url: URL, data: Data)? = nil
        if let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, let newNonce = rotatedNonce {
            let beaconURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
            if !Security.isSymlink(beaconURL.path), let data = try? Data(contentsOf: beaconURL) {
                backedUpBeacon = (beaconURL, data)
            }
            workspace.removeStaleBeacon(slotPath: slotPath)
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce)
            if !finalPrompt.isEmpty {
                finalPrompt +=
                    "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` 并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）"
            }
        }
        if let ex = existing, ex.strategy.usesSlot, let sid = ex.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: ex.leaseId)
        }
        if !inputFiles.isEmpty {
            _ = try Security.validateReferenceImageFiles(inputFiles)
        }
        let isStrictImageOut = validatedOut.map {
            Security.isSupportedDesktopImageOutputExtension($0)
        } ?? false
        let isExplicitImageOut = validatedOut.map {
            let ext = URL(fileURLWithPath: $0).pathExtension.lowercased()
            return ext.isEmpty || Security.isSupportedDesktopImageOutputExtension($0)
        } ?? false
        let hasExplicitNonImageOut = validatedOut != nil && !isExplicitImageOut
        let shouldConfigureImageGen = (aspectRatio != nil)
            || (existing?.strategy == .askImage && !hasExplicitNonImageOut)
            || (existing == nil && isStrictImageOut)
        let isImageFollowup = (existing?.strategy == .askImage) || shouldConfigureImageGen
        let clearImageGenTool = (existing?.strategy == .askImage && hasExplicitNonImageOut)
        let imgOpts: ImageGenerationOptions? = shouldConfigureImageGen
            ? ImageGenerationOptions(
                aspectRatio: aspectRatio ?? existing?.aspectRatio,
                inputFiles: inputFiles)
            : nil
        let plainRefImages: [String] = shouldConfigureImageGen ? [] : inputFiles
        let req = SubmitRequest(
            prompt: finalPrompt, mode: mode, model: model, level: level, folder: nil, conversation: convRef,
            approvalButton: isFileBusApproval ? nil : cleanApproveBtn, imageGen: imgOpts,
            referenceImages: plainRefImages, clearImageGenTool: clearImageGenTool)
        let wasNeedsApproval = (existing?.status == .needsApproval) || (cleanApproveBtn != nil)
        let wasTerminalBeforeSubmit = existing?.status.isTerminal ?? false
        let wasCancelledBeforeSubmit = (existing?.status == .cancelled)
        let didSubmitBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let target: RunRecord
        do {
            if !inputFiles.isEmpty {
                try await driver.prepareForClipboardOperation()
            }
            target = try await uiActor.withSerialUI {
                if let ex = existing, !wasCancelledBeforeSubmit, ledger.getRun(ex.runId)?.status == .cancelled {
                    throw CancellationError()
                }
                if let ex = existing, cleanApproveBtn != nil, !isFileBusApproval,
                    let latest = ledger.getRun(ex.runId), latest.status != .needsApproval
                {
                    throw SecurityError.invalidPath(
                        "Job '\(ex.runId)' changed to status '\(latest.status.rawValue)' before approval was submitted."
                    )
                }
                let sub = try await driver.submit(req)
                didSubmitBox.withLock { $0 = true }
                let now = Date().timeIntervalSince1970
                if let ex = existing {
                    let resolvedConvId = !sub.conversation.id.isEmpty ? sub.conversation.id : ex.conversationId
                    if ex.strategy.usesSlot, let sid = ex.slotId {
                        if !resolvedConvId.isEmpty && resolvedConvId != ex.conversationId {
                            workspace.bindConversation(slotId: sid, convId: resolvedConvId)
                        }
                        workspace.renewSlotLease(slotId: sid, restoreLeased: true, expectedLeaseId: ex.leaseId)
                    }
                    return try ledger.mutateRun(ex.runId) {
                        // Preserve concurrent cancellation (and terminal transitions on UI approvals); for normal
                        // replies, Turn 2 has already been sent so natural Turn-1 completion must still reopen.
                        if cleanApproveBtn != nil && !isFileBusApproval {
                            if !wasTerminalBeforeSubmit && $0.status.isTerminal { return }
                        } else if !wasCancelledBeforeSubmit && $0.status == .cancelled {
                            return
                        }
                        if !resolvedConvId.isEmpty { $0.conversationId = resolvedConvId }
                        if let t = sub.conversation.title, $0.title == nil || $0.title?.isEmpty == true {
                            $0.title = t
                        }
                        $0.status = .running
                        $0.deliveryState = .running
                        $0.model = sub.appliedModel
                        $0.level = mode == .task ? nil : sub.appliedLevel
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                        $0.errorReason = nil
                        $0.ignoredDomDoneCount = 0
                        $0.sidebarCleanedAt = nil
                        $0.sidebarCleanupState = nil
                        $0.lastProgressAt = now
                        if cleanApproveBtn == nil {
                            $0.elapsedSeconds = 0
                            $0.createdAt = now
                            $0.savedTo = nil
                            if !ex.strategy.usesSlot {
                                $0.markdown = nil
                                $0.steps = []
                            }
                        } else if ex.strategy.usesSlot {
                            $0.savedTo = nil
                        }
                        if let newNonce = rotatedNonce {
                            $0.runNonce = newNonce
                        } else if cleanApproveBtn != nil && !ex.strategy.usesSlot {
                            $0.runNonce = UUID().uuidString.lowercased()
                        }
                        if cleanApproveBtn != nil {
                            uiActor.recordUIApprovalSync(runId: ex.runId, at: now)
                        }
                        if let validatedOut {
                            $0.outputFile = validatedOut
                            $0.savedTo = nil
                        } else if cleanApproveBtn == nil && ex.strategy == .askImage {
                            $0.outputFile = Self.deriveFollowupImageOutputPath(
                                previousOutputFile: $0.outputFile, batchOutputDir: $0.batchOutputDir)
                            $0.savedTo = nil
                        }
                        if isImageFollowup {
                            $0.strategy = .askImage
                            $0.beforeImageCardCount = sub.beforeImageCardCount
                                ?? (($0.beforeImageCardCount ?? 0) + ($0.imageGenerated == true ? 1 : 0))
                            if let aspectRatio { $0.aspectRatio = aspectRatio }
                            $0.imageGenerated = nil
                            $0.imageWidth = nil
                            $0.imageHeight = nil
                            $0.imageByteCount = nil
                            $0.imageSha256Prefix = nil
                        }
                    } ?? ex
                } else {
                    if sub.appliedMode == .task && (!inputFiles.isEmpty || aspectRatio != nil) {
                        throw SecurityError.invalidPath(
                            "Image generation parameters ('input_files'/'aspect_ratio') are not supported on task runs."
                        )
                    }
                    let unrecordedImageStrategy: RunStrategyKind =
                        (sub.appliedMode == .ask && isImageFollowup) ? .askImage : .ask
                    return try upsertAndReturn(
                        RunRecord(
                            conversationId: sub.conversation.id, mode: sub.appliedMode,
                            strategy: unrecordedImageStrategy,
                            model: sub.appliedModel, level: sub.appliedLevel, status: .running,
                            deliveryState: .running,
                            outputFile: validatedOut, lastProgressAt: now,
                            aspectRatio: unrecordedImageStrategy == .askImage ? aspectRatio : nil,
                            beforeImageCardCount: unrecordedImageStrategy == .askImage
                                ? (sub.beforeImageCardCount ?? 0) : nil))
                }
            }
        } catch {
            if !didSubmitBox.withLock({ $0 }),
                let newNonce = rotatedNonce, let ex = existing, let slotPath = ex.folder
            {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: ex.runNonce)
                if let backup = backedUpBeacon, !Security.isSymlink(backup.url.path) {
                    try? GDDPaths.atomicWritePrivate(backup.data, to: backup.url)
                }
            }
            throw error
        }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        if holdsClaim, let cid = claimedRunId {
            uiActor.releaseHarvestSync(cid)
            holdsClaim = false
        }
        return try await finishOrAwait(target, noWait: noWait, waitSeconds: waitSeconds)
    }

    public func cancelRun(_ runId: String) throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let initial = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if initial.status.isTerminal { return initial }
        guard uiActor.tryClaimHarvestSync(valid) else { return ledger.getRun(valid) ?? initial }
        defer { uiActor.releaseHarvestSync(valid) }
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if existing.status.isTerminal { return existing }
        var snap = existing.partialSnapshotPath
        var releaseKey: String? = nil
        if existing.strategy.usesSlot, let sid = existing.slotId, sid != "claiming",
            let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }), slot.status != "idle",
            Self.slotOwnsRun(slot, existing)
        {
            let slotPath = existing.folder ?? slot.path
            let hasWS = FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent(
                    "workspace", isDirectory: true
                ).path)
            if hasWS || Self.slotOutputsContainAnyFile(slotPath: slotPath) {
                snap =
                    (try? workspace.snapshotPartialSync(slotPath: slotPath, runId: existing.runId, tag: "cancelled"))
                    ?? snap
            }
            releaseKey = slot.leaseId ?? existing.leaseId
        }
        let cancelled =
            try ledger.mutateRun(valid) {
                guard !$0.status.isTerminal else { return }
                $0.status = .cancelled
                $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                $0.errorReason = "Cancelled by user."
                $0.queuedSpecJSON = nil
                $0.approvalPrompt = nil
                $0.approvalButtons = []
            } ?? existing
        if cancelled.status == .cancelled, let releaseKey { _ = try? workspace.releaseSlot(releaseKey, force: true) }
        return cancelled
    }

    public func cancelRunAndDrain(_ runId: String) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        for _ in 0..<40 where await uiActor.isHarvestInFlight(valid) { await sleepNs(10_000_000) }
        let wasNeedsApproval = (ledger.getRun(valid)?.status == .needsApproval)
        let cancelled = try cancelRun(valid)
        if cancelled.status == .cancelled {
            await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
            await autoDrainIfAllowed()
        }
        return cancelled
    }

    private static func buildSlotIgnitionPrompt(nonce: String) -> String {
        "请读取当前关联文件夹根目录的 `BRIEF.md`，严格按其中要求在隔离目录内完成任务（运行校验令牌 `run_nonce`: `\(nonce)`）。\n长任务请按阶段及时将已完成进展写入 `outputs/` 或 `workspace/`（20 分钟内完成阶段落盘）；所有交付产物请写入 `outputs/`（代码改动直接提交/写入 `workspace/`），最后一步务必原子写入包含相同 `run_nonce` 的 `STATUS.json`。"
    }

    private static func buildPartialRestoreIgnitionPrompt(nonce: String, extraPrompt: String?) -> String {
        let extra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return
            "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(nonce)`）。\n注意：当前槽位已从上次中断保存的半成品快照完整恢复，请先检查 `outputs/` 与 `workspace/` 中已有进度直接从断点接力完成，切勿重头重做！\(extra.isEmpty ? "" : "\n补充续跑要求：\(extra)")\n完成后最后一步务必在槽位根目录原子写入包含最新 `run_nonce`（`\(nonce)`）的 `STATUS.json`。"
    }
}
