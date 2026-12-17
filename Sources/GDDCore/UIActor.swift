import Darwin
import Foundation
import os

public struct BatchWaitResult: Sendable, Equatable {
    public var runs: [RunRecord]
    public var completedIds: [String]
    public var stillRunningIds: [String]
    public var approvalRuns: [RunRecord]

    public init(runs: [RunRecord], completedIds: [String], stillRunningIds: [String], approvalRuns: [RunRecord]) {
        self.runs = runs
        self.completedIds = completedIds
        self.stillRunningIds = stillRunningIds
        self.approvalRuns = approvalRuns
    }
}

public struct BackgroundKeeperTickReport: Sendable, Equatable {
    public var shortCircuited: Bool
    public var harvestedIds: [String]
    public var approvalIds: [String]
    public var failedIds: [String]
    public var reapedOrphanIds: [String]
    public var dequeuedIds: [String]
    public var diskSnapshotDeletedCount: Int
    public var diskSnapshotReclaimedBytes: UInt64

    public init(
        shortCircuited: Bool = false,
        harvestedIds: [String] = [],
        approvalIds: [String] = [],
        failedIds: [String] = [],
        reapedOrphanIds: [String] = [],
        dequeuedIds: [String] = [],
        diskSnapshotDeletedCount: Int = 0,
        diskSnapshotReclaimedBytes: UInt64 = 0
    ) {
        self.shortCircuited = shortCircuited
        self.harvestedIds = harvestedIds
        self.approvalIds = approvalIds
        self.failedIds = failedIds
        self.reapedOrphanIds = reapedOrphanIds
        self.dequeuedIds = dequeuedIds
        self.diskSnapshotDeletedCount = diskSnapshotDeletedCount
        self.diskSnapshotReclaimedBytes = diskSnapshotReclaimedBytes
    }
}

public actor UIActor {
    private var isBusy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private nonisolated let harvestLock = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private nonisolated let drainInFlightLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private nonisolated let uiApprovalTimestamps = OSAllocatedUnfairLock<[String: Double]>(initialState: [:])
    private struct WriteGuardHooksState: Sendable {
        var begin: (@Sendable () -> Void)?
        var end: (@Sendable () -> Void)?
    }
    private nonisolated let writeGuardHooks = OSAllocatedUnfairLock<WriteGuardHooksState>(
        initialState: WriteGuardHooksState())
    private var lastDiskSnapshotGCAt: Double?

    public init() {}

    public nonisolated func installAtomicWriteHooks(
        begin: @escaping @Sendable () -> Void,
        end: @escaping @Sendable () -> Void
    ) {
        writeGuardHooks.withLock { $0 = WriteGuardHooksState(begin: begin, end: end) }
    }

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
        if waiters.isEmpty {
            isBusy = false
        } else {
            waiters.removeFirst().continuation.resume(returning: true)
        }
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

    public func hasPendingSerialWaiters() -> Bool {
        !waiters.isEmpty
    }

    public func tryClaimHarvest(_ runId: String) -> Bool {
        harvestLock.withLock { $0.insert(runId).inserted }
    }

    public nonisolated func tryClaimHarvestSync(_ runId: String) -> Bool {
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

    public nonisolated func inFlightHarvestRunIds() -> Set<String> {
        harvestLock.withLock { $0 }
    }

    public nonisolated func tryBeginDrain() -> Bool {
        drainInFlightLock.withLock { active in
            if active { return false }
            active = true
            return true
        }
    }

    public nonisolated func endDrain() {
        drainInFlightLock.withLock { $0 = false }
    }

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

    public func canRunDiskSnapshotGC(now: Double, intervalSeconds: TimeInterval) -> Bool {
        guard intervalSeconds > 0, let last = lastDiskSnapshotGCAt else { return true }
        return (now - last) >= intervalSeconds || (last - now) >= 60.0
    }

    public func recordDiskSnapshotGCCompleted(at now: Double) {
        lastDiskSnapshotGCAt = now
    }
}
