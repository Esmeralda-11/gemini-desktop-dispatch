@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import Foundation
import os

/// Event-driven `AXObserver` waiter bridged cleanly into Swift concurrency via `CheckedContinuation`.
/// Uses a dedicated `Thread` + `CFRunLoop` and never calls `DispatchSemaphore.wait` inside async contexts.
public enum TurnObserver {
    private struct RunLoopBox: @unchecked Sendable {
        let loop: CFRunLoop
    }

    /// Thread-safe one-shot continuation gate that preserves the real resolution value across all
    /// `install`/`finish` race orderings and never resumes a continuation under a lock.
    internal final class WaitGate: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Bool, Never>?
            var resolved: Bool = false
            var result: Bool = false
        }

        private let lock = OSAllocatedUnfairLock<State>(initialState: State())

        func install(_ cont: CheckedContinuation<Bool, Never>) {
            let immediateResult: Bool? = lock.withLock { state in
                if state.resolved {
                    return state.result
                }
                state.continuation = cont
                return nil
            }
            if let immediateResult {
                cont.resume(returning: immediateResult)
            }
        }

        func finish(changed: Bool) {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock { state in
                guard !state.resolved else { return nil }
                state.resolved = true
                state.result = changed
                let existing = state.continuation
                state.continuation = nil
                return existing
            }
            cont?.resume(returning: changed)
        }
    }

    private final class ObserverContext: Sendable {
        let gate: WaitGate
        private let stateLock = OSAllocatedUnfairLock<(runLoop: RunLoopBox?, stopped: Bool)>(
            initialState: (nil, false)
        )

        init(gate: WaitGate) {
            self.gate = gate
        }

        var isStopped: Bool {
            stateLock.withLock { $0.stopped }
        }

        /// Publishes the worker thread's `CFRunLoop`; returns `false` if already cancelled or signalled.
        func registerRunLoop(_ loop: CFRunLoop) -> Bool {
            stateLock.withLock { state in
                if state.stopped { return false }
                state.runLoop = RunLoopBox(loop: loop)
                return true
            }
        }

        /// Clears the stored `CFRunLoop` reference before the worker thread tears down its run loop.
        func clearRunLoop() {
            stateLock.withLock { state in
                state.runLoop = nil
            }
        }

        func signalChanged() {
            let loopBox = stateLock.withLock { state -> RunLoopBox? in
                state.stopped = true
                return state.runLoop
            }
            gate.finish(changed: true)
            if let loopBox {
                CFRunLoopStop(loopBox.loop)
                CFRunLoopWakeUp(loopBox.loop)
            }
        }

        func cancel() {
            let loopBox = stateLock.withLock { state -> RunLoopBox? in
                state.stopped = true
                return state.runLoop
            }
            if let loopBox {
                CFRunLoopStop(loopBox.loop)
                CFRunLoopWakeUp(loopBox.loop)
            }
            gate.finish(changed: false)
        }
    }

    public static let defaultNotifications: [String] = [
        kAXValueChangedNotification,
        kAXTitleChangedNotification,
        kAXLayoutChangedNotification,
        kAXUIElementDestroyedNotification,
        kAXCreatedNotification,
    ]

    /// Waits up to `timeout` seconds for an Accessibility notification on `element`,
    /// returning `true` if a UI change notification arrived or `false` on timeout/cancellation/failure.
    public static func waitForChange(
        pid: pid_t,
        element: AXUIElement,
        notifications: [String] = defaultNotifications,
        timeout: TimeInterval
    ) async -> Bool {
        await waitForChange(
            pid: pid,
            elements: [element],
            notifications: notifications,
            timeout: timeout
        )
    }

    /// Waits up to `timeout` seconds for any of `notifications` on any of `elements` using a single
    /// `AXObserver` + `CFRunLoop` thread, returning `true` if a UI change arrived or `false` on
    /// timeout, cancellation, or registration failure.
    public static func waitForChange(
        pid: pid_t,
        elements: [AXUIElement],
        notifications: [String] = defaultNotifications,
        timeout: TimeInterval
    ) async -> Bool {
        if Task.isCancelled || elements.isEmpty || notifications.isEmpty {
            return false
        }

        // Deduplicate target elements by CFEqual so we never double-register identical AX refs.
        var uniqueElements: [AXUIElement] = []
        uniqueElements.reserveCapacity(elements.count)
        for el in elements {
            if !uniqueElements.contains(where: { CFEqual($0, el) }) {
                uniqueElements.append(el)
            }
        }

        let boundedTimeout = max(0.01, timeout)
        let gate = WaitGate()
        let box = ObserverContext(gate: gate)
        let elementHandles = uniqueElements.map(AXElementHandle.init)

        let thread = Thread {
            // Balanced +1 retain across the entire AXObserver + CFRunLoopObserver lifetime so `-O`
            // release builds can never release `box` while a C callback still holds `retainedPtr`.
            let retainedPtr = Unmanaged.passRetained(box).toOpaque()
            defer {
                Unmanaged<ObserverContext>.fromOpaque(retainedPtr).release()
            }

            withExtendedLifetime(box) {
                var observer: AXObserver?
                let err = AXObserverCreate(pid, { _, _, _, refcon in
                    guard let refcon else { return }
                    let ctx = Unmanaged<ObserverContext>.fromOpaque(refcon).takeUnretainedValue()
                    ctx.signalChanged()
                }, &observer)

                guard err == .success, let observer, let loop = CFRunLoopGetCurrent() else {
                    gate.finish(changed: false)
                    return
                }

                let source = AXObserverGetRunLoopSource(observer)
                CFRunLoopAddSource(loop, source, .defaultMode)

                var registered: [(handle: AXElementHandle, name: String)] = []
                registered.reserveCapacity(elementHandles.count * notifications.count)
                for handle in elementHandles {
                    for name in notifications {
                        if AXObserverAddNotification(observer, handle.element, name as CFString, retainedPtr) == .success {
                            registered.append((handle, name))
                        }
                    }
                }

                defer {
                    box.clearRunLoop()
                    for entry in registered {
                        AXObserverRemoveNotification(observer, entry.handle.element, entry.name as CFString)
                    }
                    CFRunLoopRemoveSource(loop, source, .defaultMode)
                    gate.finish(changed: false)
                }

                guard !registered.isEmpty else {
                    return
                }

                // Entry observer eliminates the race where `CFRunLoopStop` is invoked after
                // `registerRunLoop` succeeds but before `CFRunLoopRunInMode` enters its wait loop.
                var observerCtx = CFRunLoopObserverContext(
                    version: 0,
                    info: retainedPtr,
                    retain: nil,
                    release: nil,
                    copyDescription: nil
                )
                let entryObserver = CFRunLoopObserverCreate(
                    kCFAllocatorDefault,
                    CFRunLoopActivity.entry.rawValue,
                    false,
                    0,
                    { _, _, info in
                        guard let info else { return }
                        let ctx = Unmanaged<ObserverContext>.fromOpaque(info).takeUnretainedValue()
                        if ctx.isStopped, let current = CFRunLoopGetCurrent() {
                            CFRunLoopStop(current)
                        }
                    },
                    &observerCtx
                )
                if let entryObserver {
                    CFRunLoopAddObserver(loop, entryObserver, .defaultMode)
                }
                defer {
                    if let entryObserver {
                        CFRunLoopRemoveObserver(loop, entryObserver, .defaultMode)
                    }
                }

                guard box.registerRunLoop(loop) else {
                    return
                }

                CFRunLoopRunInMode(.defaultMode, boundedTimeout, false)
            }
        }
        thread.name = "com.gdd.ax-observer"
        thread.start()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                gate.install(cont)
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Exponential backoff schedule (`200ms -> 400ms -> 800ms -> 1.6s`) for callers awaiting AX state transitions.
    public static func backoffDuration(attempt: Int) -> TimeInterval {
        let clamped = max(0, min(attempt, 3))
        return 0.2 * pow(2.0, Double(clamped))
    }
}
