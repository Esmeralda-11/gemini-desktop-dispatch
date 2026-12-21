import Foundation
import os

/// Leaf-lock token registry mapping non-zero opaque pointers to weak target references for C callbacks.
public final class CallbackTokenRegistry<Target: AnyObject>: Sendable {
    private struct WeakEntry {
        weak var target: Target?
    }

    private struct State: @unchecked Sendable {
        var nextToken: UInt
        var entries: [UInt: WeakEntry] = [:]
    }

    private let lock: OSAllocatedUnfairLock<State>

    public init() {
        self.lock = OSAllocatedUnfairLock(initialState: State(nextToken: 1))
    }

    internal init(startingToken: UInt) {
        self.lock = OSAllocatedUnfairLock(
            initialState: State(nextToken: startingToken == 0 ? 1 : startingToken)
        )
    }

    public func register(_ target: Target) -> UnsafeMutableRawPointer {
        let token: UInt = lock.withLockUnchecked { state in
            if state.entries.count >= 64 {
                state.entries = state.entries.filter { $0.value.target != nil }
            }
            var candidate = state.nextToken == 0 ? 1 : state.nextToken
            while state.entries[candidate] != nil {
                candidate = (candidate &+ 1) == 0 ? 1 : (candidate &+ 1)
            }
            let next = candidate &+ 1
            state.nextToken = next == 0 ? 1 : next
            state.entries[candidate] = WeakEntry(target: target)
            return candidate
        }
        guard let rawPtr = UnsafeMutableRawPointer(bitPattern: token) else {
            preconditionFailure("CallbackTokenRegistry allocated invalid zero token")
        }
        return rawPtr
    }

    public func lookup(_ rawPtr: UnsafeMutableRawPointer?) -> Target? {
        guard let rawPtr else { return nil }
        let token = UInt(bitPattern: rawPtr)
        return lock.withLockUnchecked { state in
            if let strong = state.entries[token]?.target {
                return strong
            }
            state.entries.removeValue(forKey: token)
            return nil
        }
    }

    public func unregister(_ rawPtr: UnsafeMutableRawPointer?) {
        guard let rawPtr else { return }
        let token = UInt(bitPattern: rawPtr)
        _ = lock.withLockUnchecked { state in
            state.entries.removeValue(forKey: token)
        }
    }
}
