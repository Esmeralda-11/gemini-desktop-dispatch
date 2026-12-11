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
    private nonisolated let drainInFlightLock = OSAllocatedUnfairLock<Bool>(initialState: false)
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

    public nonisolated func tryBeginDrain() -> Bool {
        drainInFlightLock.withLock { active in
            if active { return false }
            active = true
            return true
        }
    }

    public nonisolated func endDrain() { drainInFlightLock.withLock { $0 = false } }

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
