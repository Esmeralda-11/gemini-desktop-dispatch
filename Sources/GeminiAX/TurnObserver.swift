@preconcurrency import ApplicationServices
@preconcurrency import CoreFoundation
import Foundation
import os

/// Event-driven `AXObserver` waiter backed by a single lazily-started resident `CFRunLoop` thread
/// (`com.gdd.ax-observer-shared`), avoiding per-wait OS thread creation/destruction churn (<50ms wakeup).
public enum TurnObserver {
    private final class SharedObserverThread: @unchecked Sendable {
        static let shared = SharedObserverThread()
        private static let spawnCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
        static var spawnedThreadCount: Int { spawnCountLock.withLock { $0 } }

        private let runLoop: CFRunLoop

        private init() {
            final class LoopBox: @unchecked Sendable { var loop: CFRunLoop? }
            let box = LoopBox()
            let ready = DispatchSemaphore(value: 0)
            Self.spawnCountLock.withLock { $0 += 1 }
            let thread = Thread {
                let current = CFRunLoopGetCurrent()
                var ctx = CFRunLoopSourceContext(
                    version: 0, info: nil, retain: nil, release: nil, copyDescription: nil,
                    equal: nil, hash: nil, schedule: nil, cancel: nil, perform: nil)
                if let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx) {
                    CFRunLoopAddSource(current, keepAlive, .defaultMode)
                }
                box.loop = current
                ready.signal()
                CFRunLoopRun()
            }
            thread.name = "com.gdd.ax-observer-shared"
            thread.qualityOfService = .userInitiated
            thread.start()
            ready.wait()
            guard let initializedLoop = box.loop else {
                preconditionFailure("SharedObserverThread failed to acquire CFRunLoop")
            }
            self.runLoop = initializedLoop
        }

        func perform(_ block: @escaping @Sendable () -> Void) {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
            CFRunLoopWakeUp(runLoop)
        }
    }

    internal static var sharedThreadSpawnCountForTesting: Int {
        SharedObserverThread.spawnedThreadCount
    }

    internal final class WaitGate: Sendable {
        private let lock = OSAllocatedUnfairLock<
            (cont: CheckedContinuation<Bool, Never>?, resolved: Bool, result: Bool)
        >(initialState: (nil, false, false))

        func install(_ cont: CheckedContinuation<Bool, Never>) {
            let immediate: Bool? = lock.withLock { state in
                guard !state.resolved else { return state.result }
                state.cont = cont
                return nil
            }
            if let immediate { cont.resume(returning: immediate) }
        }

        func finish(changed: Bool) {
            let cont: CheckedContinuation<Bool, Never>? = lock.withLock { state in
                guard !state.resolved else { return nil }
                state.resolved = true
                state.result = changed
                defer { state.cont = nil }
                return state.cont
            }
            cont?.resume(returning: changed)
        }
    }

    private final class ObserverSession: @unchecked Sendable {
        private static let callbackRegistry = CallbackTokenRegistry<ObserverSession>()
        private static let activeSessions = OSAllocatedUnfairLock<[UInt: ObserverSession]>(
            initialState: [:])

        let gate: WaitGate
        private let cancelLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        // Accessed exclusively on `SharedObserverThread`'s single CFRunLoop thread.
        private var tornDown = false
        private var observer: AXObserver?
        private var source: CFRunLoopSource?
        private var timer: CFRunLoopTimer?
        private var registered: [(handle: AXElementHandle, name: String)] = []
        private var callbackTokenPtr: UnsafeMutableRawPointer?

        init(gate: WaitGate) { self.gate = gate }

        func requestCancel() {
            cancelLock.withLock { $0 = true }
            gate.finish(changed: false)
            SharedObserverThread.shared.perform { [self] in
                teardownOnRunLoop(changed: false)
            }
        }

        func installOnRunLoop(
            pid: pid_t, handles: [AXElementHandle], notifications: [String], timeout: TimeInterval
        ) {
            guard !cancelLock.withLock({ $0 }), !tornDown, let loop = CFRunLoopGetCurrent() else {
                gate.finish(changed: false)
                return
            }
            let ptr = Self.callbackRegistry.register(self)
            let tokenKey = UInt(bitPattern: ptr)
            Self.activeSessions.withLock { $0[tokenKey] = self }
            self.callbackTokenPtr = ptr
            var createdObserver: AXObserver?
            let err = AXObserverCreate(
                pid,
                { _, _, _, refcon in
                    guard let session = ObserverSession.callbackRegistry.lookup(refcon) else {
                        return
                    }
                    session.teardownOnRunLoop(changed: true)
                }, &createdObserver)
            guard err == .success, let obs = createdObserver else {
                teardownOnRunLoop(changed: false)
                return
            }
            self.observer = obs
            let src = AXObserverGetRunLoopSource(obs)
            self.source = src
            CFRunLoopAddSource(loop, src, .defaultMode)
            registered.reserveCapacity(handles.count * notifications.count)
            for handle in handles {
                for name in notifications
                where AXObserverAddNotification(obs, handle.element, name as CFString, ptr)
                    == .success
                {
                    registered.append((handle, name))
                }
            }
            guard !registered.isEmpty, !cancelLock.withLock({ $0 }) else {
                teardownOnRunLoop(changed: false)
                return
            }
            let fireTime = CFAbsoluteTimeGetCurrent() + timeout
            let tmr = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, fireTime, 0, 0, 0) {
                [weak self] _ in
                self?.teardownOnRunLoop(changed: false)
            }
            if let tmr {
                self.timer = tmr
                CFRunLoopAddTimer(loop, tmr, .defaultMode)
            } else {
                teardownOnRunLoop(changed: false)
            }
        }

        func teardownOnRunLoop(changed: Bool) {
            guard !tornDown else { return }
            tornDown = true
            cancelLock.withLock { $0 = true }
            let tokenKey: UInt?
            if let ptr = callbackTokenPtr {
                callbackTokenPtr = nil
                Self.callbackRegistry.unregister(ptr)
                tokenKey = UInt(bitPattern: ptr)
            } else {
                tokenKey = nil
            }
            let loop = CFRunLoopGetCurrent()
            if let tmr = timer {
                CFRunLoopTimerInvalidate(tmr)
                if let loop { CFRunLoopRemoveTimer(loop, tmr, .defaultMode) }
                timer = nil
            }
            if let obs = observer {
                for entry in registered {
                    AXObserverRemoveNotification(obs, entry.handle.element, entry.name as CFString)
                }
                registered.removeAll()
                if let src = source, let loop {
                    CFRunLoopRemoveSource(loop, src, .defaultMode)
                }
                source = nil
                observer = nil
            }
            gate.finish(changed: changed)
            if let tokenKey {
                _ = Self.activeSessions.withLock { $0.removeValue(forKey: tokenKey) }
            }
        }
    }

    public static let defaultNotifications: [String] = [
        kAXValueChangedNotification, kAXTitleChangedNotification, kAXLayoutChangedNotification,
        kAXUIElementDestroyedNotification, kAXCreatedNotification,
    ]

    public static func waitForChange(
        pid: pid_t, element: AXUIElement, notifications: [String] = defaultNotifications,
        timeout: TimeInterval
    ) async -> Bool {
        await waitForChange(
            pid: pid, elements: [element], notifications: notifications, timeout: timeout)
    }

    public static func waitForChange(
        pid: pid_t, elements: [AXUIElement], notifications: [String] = defaultNotifications,
        timeout: TimeInterval
    ) async -> Bool {
        if Task.isCancelled || elements.isEmpty || notifications.isEmpty { return false }
        let uniqueElements = elements.reduce(into: [AXUIElement]()) {
            appendUniqueElement($1, to: &$0)
        }
        let boundedTimeout = max(0.01, timeout)
        let gate = WaitGate()
        let session = ObserverSession(gate: gate)
        let handles = uniqueElements.map(AXElementHandle.init)
        SharedObserverThread.shared.perform {
            session.installOnRunLoop(
                pid: pid, handles: handles, notifications: notifications, timeout: boundedTimeout)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { gate.install($0) }
        } onCancel: {
            session.requestCancel()
        }
    }
}
