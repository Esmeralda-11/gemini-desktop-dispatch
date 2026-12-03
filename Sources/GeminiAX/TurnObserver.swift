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

    private actor WaitGate {
        private var continuation: CheckedContinuation<Bool, Never>?
        private var resolved = false

        func install(_ cont: CheckedContinuation<Bool, Never>) {
            if resolved {
                cont.resume(returning: true)
            } else {
                continuation = cont
            }
        }

        func finish(changed: Bool) {
            guard !resolved else { return }
            resolved = true
            let cont = continuation
            continuation = nil
            cont?.resume(returning: changed)
        }
    }

    private final class ObserverContext: Sendable {
        let gate: WaitGate
        private let stateLock = OSAllocatedUnfairLock<(runLoop: RunLoopBox?, cancelled: Bool)>(
            initialState: (nil, false)
        )

        init(gate: WaitGate) {
            self.gate = gate
        }

        /// Registers the worker thread's `CFRunLoop`; returns `false` if already cancelled.
        func registerRunLoop(_ loop: CFRunLoop) -> Bool {
            stateLock.withLock { state in
                if state.cancelled { return false }
                state.runLoop = RunLoopBox(loop: loop)
                return true
            }
        }

        func signalChanged() {
            let box = stateLock.withLock { $0.runLoop }
            Task {
                await gate.finish(changed: true)
            }
            if let box {
                CFRunLoopStop(box.loop)
            }
        }

        func cancel() {
            let box = stateLock.withLock { state -> RunLoopBox? in
                state.cancelled = true
                return state.runLoop
            }
            if let box {
                CFRunLoopStop(box.loop)
            }
            Task {
                await gate.finish(changed: false)
            }
        }
    }

    /// Waits up to `timeout` seconds for an Accessibility notification on `element`,
    /// returning `true` if a UI change notification arrived or `false` on timeout/failure.
    public static func waitForChange(
        pid: pid_t,
        element: AXUIElement,
        notifications: [String] = [
            kAXValueChangedNotification,
            kAXTitleChangedNotification,
            kAXLayoutChangedNotification,
            kAXUIElementDestroyedNotification,
            kAXCreatedNotification,
        ],
        timeout: TimeInterval
    ) async -> Bool {
        let boundedTimeout = max(0.05, timeout)
        let gate = WaitGate()
        let box = ObserverContext(gate: gate)
        let elementHandle = AXElementHandle(element)

        let thread = Thread {
            let rawPtr = Unmanaged.passUnretained(box).toOpaque()
            var observer: AXObserver?
            let err = AXObserverCreate(pid, { _, _, _, refcon in
                guard let refcon else { return }
                let ctx = Unmanaged<ObserverContext>.fromOpaque(refcon).takeUnretainedValue()
                ctx.signalChanged()
            }, &observer)

            guard err == .success, let observer else {
                Task { await gate.finish(changed: false) }
                return
            }

            let loop = CFRunLoopGetCurrent()
            guard let loop, box.registerRunLoop(loop) else {
                Task { await gate.finish(changed: false) }
                return
            }

            let source = AXObserverGetRunLoopSource(observer)
            CFRunLoopAddSource(loop, source, .defaultMode)

            var registered: [String] = []
            for name in notifications {
                if AXObserverAddNotification(observer, elementHandle.element, name as CFString, rawPtr) == .success {
                    registered.append(name)
                }
            }

            if registered.isEmpty {
                CFRunLoopRemoveSource(loop, source, .defaultMode)
                Task { await gate.finish(changed: false) }
                return
            }

            CFRunLoopRunInMode(.defaultMode, boundedTimeout, false)

            for name in registered {
                AXObserverRemoveNotification(observer, elementHandle.element, name as CFString)
            }
            CFRunLoopRemoveSource(loop, source, .defaultMode)
            Task { await gate.finish(changed: false) }
        }
        thread.name = "com.gdd.ax-observer"
        thread.start()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                Task {
                    await gate.install(cont)
                }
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
