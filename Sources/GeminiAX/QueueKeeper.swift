import Foundation
import GDDCore
import os

/// Lightweight serial background queue & File Bus keeper embedded inside `VirtualStageDaemon`.
public final class QueueKeeper: Sendable {
    public let pollIntervalSeconds: TimeInterval
    private let tickHandler: @Sendable () async -> Void
    private struct TaskState {
        var active: Task<Void, Never>?
        var stopping: Task<Void, Never>?
    }
    private let taskState = OSAllocatedUnfairLock<TaskState>(initialState: TaskState())

    public init(pollIntervalSeconds: TimeInterval = 5.0, tickHandler: (@Sendable () async -> Void)? = nil) {
        self.pollIntervalSeconds = max(0.01, pollIntervalSeconds)
        if let tickHandler {
            self.tickHandler = tickHandler
        } else {
            let driver = GeminiDriver()
            self.tickHandler = {
                let dbURL = GDDPaths.defaultLedgerDatabaseURL
                guard FileManager.default.fileExists(atPath: dbURL.path),
                      let ledger = try? LedgerStore(databaseURL: dbURL, busyTimeoutMs: 500) else { return }
                let c = ledger.activeRunningAndQueuedCounts()
                guard c.running > 0 || c.queued > 0 else { return }
                ledger.setBusyTimeoutMs(5_000)
                _ = await ExecutionPipeline(driver: driver, uiLock: UILock.persistent(), ledger: ledger, workspace: WorkspaceEngine(ledger: ledger)).tickBackgroundKeeper()
            }
        }
    }
    deinit { stop() }

    public var isRunning: Bool { taskState.withLock { $0.active != nil } }

    public func start() {
        taskState.withLock { state in
            guard state.active == nil else { return }
            state.stopping = nil
            let intervalNs = UInt64(pollIntervalSeconds * 1_000_000_000), handler = tickHandler
            state.active = Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    await handler()
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: intervalNs)
                }
            }
        }
    }

    public func stop() {
        taskState.withLock { state -> Task<Void, Never>? in
            guard let running = state.active else { return state.stopping }
            state.active = nil
            state.stopping = running
            return running
        }?.cancel()
    }

    public func stopAndWait(timeoutSeconds: TimeInterval = 3.0) async {
        guard let task = taskState.withLock({ state -> Task<Void, Never>? in
            let target = state.active ?? state.stopping
            state.active = nil
            state.stopping = nil
            return target
        }) else { return }
        task.cancel()
        let timeoutNs = UInt64(max(0.02, timeoutSeconds) * 1_000_000_000)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(nanoseconds: timeoutNs) }
            _ = await group.next()
            group.cancelAll()
        }
    }
}
