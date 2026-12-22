@preconcurrency import ApplicationServices
import Dispatch
import Foundation
import os

public final class AXAsyncPressToken: Sendable {
    public struct State: Sendable, Equatable {
        public var finished: Bool
        public var error: AXError?
        public var didOverflow: Bool

        public init(finished: Bool = false, error: AXError? = nil, didOverflow: Bool = false) {
            self.finished = finished
            self.error = error
            self.didOverflow = didOverflow
        }
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init() {}

    public var snapshot: State { state.withLock { $0 } }
    public var isFinished: Bool { state.withLock { $0.finished } }
    public var resultError: AXError? { state.withLock { $0.error } }
    public var didOverflow: Bool { state.withLock { $0.didOverflow } }

    public var isPotentiallyDelivered: Bool {
        let snap = snapshot
        guard !snap.didOverflow, let err = snap.error else { return false }
        return AXClient.isActionPotentiallyDelivered(err)
    }

    internal func complete(with error: AXError, didOverflow: Bool = false) {
        state.withLock { current in
            current.finished = true
            current.error = error
            current.didOverflow = didOverflow
        }
    }
}

/// Non-blocking bounded worker pool without `DispatchSemaphore.wait` so Swift cooperative threads
/// never block.
internal final class AXBoundedWorkPool: Sendable {
    internal static let defaultMaxConcurrency = 4
    internal static let defaultMaxPending = 32

    private struct State: @unchecked Sendable {
        var activeCount: Int = 0
        var pending: [@Sendable () -> Void] = []
        var headIndex: Int = 0
    }

    internal let maxConcurrency: Int
    internal let maxPending: Int
    private let label: String
    private let queue: DispatchQueue
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    internal init(
        label: String,
        maxConcurrency: Int = AXBoundedWorkPool.defaultMaxConcurrency,
        maxPending: Int = AXBoundedWorkPool.defaultMaxPending
    ) {
        self.label = label
        self.maxConcurrency = max(1, maxConcurrency)
        self.maxPending = max(0, maxPending)
        self.queue = DispatchQueue(label: label, qos: .userInitiated, attributes: .concurrent)
    }

    @discardableResult
    internal func enqueue(
        _ work: @escaping @Sendable () -> Void,
        onOverflow: (@Sendable () -> Void)? = nil
    ) -> Bool {
        enum EnqueueOutcome {
            case startWorker
            case queued
            case rejected
        }
        let outcome = lock.withLockUnchecked { state -> EnqueueOutcome in
            if state.activeCount < maxConcurrency {
                state.activeCount += 1
                return .startWorker
            }
            if (state.pending.count - state.headIndex) >= maxPending {
                return .rejected
            }
            state.pending.append(work)
            return .queued
        }
        switch outcome {
        case .startWorker:
            queue.async { [self] in self.drainWorker(initial: work) }
            return true
        case .queued:
            return true
        case .rejected:
            let message =
                "[gdd][AXBoundedWorkPool] queue overflow on '\(label)' "
                + "(maxConcurrency=\(maxConcurrency), maxPending=\(maxPending)); "
                + "rejecting async AX action.\n"
            FileHandle.standardError.write(Data(message.utf8))
            onOverflow?()
            return false
        }
    }

    private func drainWorker(initial: @escaping @Sendable () -> Void) {
        var current: (@Sendable () -> Void)? = initial
        while let job = current {
            job()
            current = lock.withLockUnchecked { state -> (@Sendable () -> Void)? in
                guard state.headIndex < state.pending.count else {
                    state.pending.removeAll(keepingCapacity: true)
                    state.headIndex = 0
                    state.activeCount = max(0, state.activeCount - 1)
                    return nil
                }
                let next = state.pending[state.headIndex]
                state.headIndex += 1
                if state.headIndex >= 32 && state.headIndex * 2 >= state.pending.count {
                    state.pending.removeFirst(state.headIndex)
                    state.headIndex = 0
                }
                return next
            }
        }
    }
}
