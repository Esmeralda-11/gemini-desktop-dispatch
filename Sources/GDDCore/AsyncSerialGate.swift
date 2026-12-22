import Foundation
import os

/// Unified fair FIFO asynchronous serial mutex with SE-0420 actor isolation inheritance
/// and race-free cancellation support.
///
/// All internal queue mutations execute in O(1)/microsecond critical sections under a single
/// `OSAllocatedUnfairLock`, and every `CheckedContinuation.resume` executes strictly outside the lock.
public final class AsyncSerialGate: Sendable {
    private enum WaiterState {
        case pendingRegistration
        case waiting(CheckedContinuation<Bool, Never>)
        case cancelledBeforeRegistration
    }

    private struct State {
        var isLocked = false
        var nextWaiterID: UInt64 = 0
        var queue: [UInt64] = []
        var waiters: [UInt64: WaiterState] = [:]
    }

    private enum FastAcquireOutcome {
        case acquired
        case enqueue(UInt64)
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    public init() {}

    /// Synchronous read-only probe indicating whether at least one active waiter is queued behind the current holder.
    public var hasPendingWaiters: Bool {
        lock.withLock { state in
            state.queue.contains { id in
                if case .waiting = state.waiters[id] {
                    return true
                }
                return false
            }
        }
    }

    /// Acquires the serial gate without honoring task cancellation while queued, inheriting caller actor isolation.
    public func withUninterruptibleLock<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        await acquireUninterruptible()
        defer { release() }
        return try await operation()
    }

    /// Acquires the serial gate with cooperative cancellation while queued, inheriting caller actor isolation.
    public func withCancellableLock<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let acquired = await acquireCancellable()
        guard acquired else {
            throw CancellationError()
        }
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquireUninterruptible() async {
        let fastAcquired = lock.withLock { state -> Bool in
            if !state.isLocked {
                state.isLocked = true
                return true
            }
            return false
        }
        if fastAcquired {
            return
        }
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let immediate: CheckedContinuation<Bool, Never>? = lock.withLock { state in
                if !state.isLocked {
                    state.isLocked = true
                    return cont
                }
                let id = state.nextWaiterID
                state.nextWaiterID &+= 1
                state.waiters[id] = .waiting(cont)
                state.queue.append(id)
                return nil
            }
            immediate?.resume(returning: true)
        }
    }

    private func acquireCancellable() async -> Bool {
        let fast = lock.withLock { state -> FastAcquireOutcome in
            if !state.isLocked {
                state.isLocked = true
                return .acquired
            }
            let id = state.nextWaiterID
            state.nextWaiterID &+= 1
            state.waiters[id] = .pendingRegistration
            return .enqueue(id)
        }
        let waiterID: UInt64
        switch fast {
        case .acquired:
            return true
        case .enqueue(let id):
            waiterID = id
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let immediateResult: Bool? = lock.withLock { state in
                    if case .cancelledBeforeRegistration = state.waiters[waiterID] {
                        state.waiters.removeValue(forKey: waiterID)
                        return false
                    }
                    if Task.isCancelled {
                        state.waiters.removeValue(forKey: waiterID)
                        return false
                    }
                    if !state.isLocked {
                        state.waiters.removeValue(forKey: waiterID)
                        state.isLocked = true
                        return true
                    }
                    state.waiters[waiterID] = .waiting(cont)
                    state.queue.append(waiterID)
                    return nil
                }
                if let immediateResult {
                    cont.resume(returning: immediateResult)
                }
            }
        } onCancel: {
            self.cancelWaiter(id: waiterID)
        }
    }

    private func cancelWaiter(id: UInt64) {
        let cancelledContinuation: CheckedContinuation<Bool, Never>? = lock.withLock { state in
            switch state.waiters[id] {
            case .pendingRegistration:
                state.waiters[id] = .cancelledBeforeRegistration
                return nil
            case .waiting(let cont):
                state.waiters.removeValue(forKey: id)
                if let idx = state.queue.firstIndex(of: id) {
                    state.queue.remove(at: idx)
                }
                return cont
            case .cancelledBeforeRegistration, .none:
                return nil
            }
        }
        cancelledContinuation?.resume(returning: false)
    }

    private func release() {
        let nextContinuation: CheckedContinuation<Bool, Never>? = lock.withLock { state in
            while !state.queue.isEmpty {
                let nextID = state.queue.removeFirst()
                if case .waiting(let cont) = state.waiters.removeValue(forKey: nextID) {
                    return cont
                }
            }
            state.isLocked = false
            return nil
        }
        nextContinuation?.resume(returning: true)
    }
}
