import Foundation
import GDDCore
import os

/// Lightweight serial background queue & File Bus keeper embedded inside `VirtualStageDaemon`.
public final class QueueKeeper: Sendable {
    public let pollIntervalSeconds: TimeInterval
    private let tickHandler: @Sendable () async -> Void
    private let taskState = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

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
                _ = await ExecutionPipeline(driver: driver, uiLock: UILock.persistent(), ledger: ledger, workspace: WorkspaceEngine(ledger: ledger)).tickBackgroundKeeper()
            }
        }
    }
    deinit { stop() }

    public var isRunning: Bool { taskState.withLock { $0 != nil } }

    public func start() {
        taskState.withLock { slot in
            guard slot == nil else { return }
            let intervalNs = UInt64(pollIntervalSeconds * 1_000_000_000), handler = tickHandler
            slot = Task.detached(priority: .utility) {
                while !Task.isCancelled {
                    await handler()
                    if Task.isCancelled { break }
                    try? await Task.sleep(nanoseconds: intervalNs)
                }
            }
        }
    }

    public func stop() {
        taskState.withLock { slot -> Task<Void, Never>? in defer { slot = nil }; return slot }?.cancel()
    }
}
