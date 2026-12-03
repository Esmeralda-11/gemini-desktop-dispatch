import Foundation

/// Pure in-memory strict FIFO async mutex for serializing Accessibility UI interactions.
public actor UILock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Current number of tasks waiting to acquire the lock.
    public var pendingCount: Int {
        waiters.count
    }

    /// Acquires the lock, suspending in strict FIFO order if another task currently holds it.
    public func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    /// Releases the lock and hands ownership directly to the next queued waiter, if any.
    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            // Keep `isLocked == true` across handoff so newly arriving callers cannot barge ahead.
            next.resume()
        } else {
            isLocked = false
        }
    }

    /// Executes `operation` while holding the FIFO lock.
    public func withLock<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }
}
