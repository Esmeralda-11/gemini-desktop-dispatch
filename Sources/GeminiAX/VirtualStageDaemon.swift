@preconcurrency import AppKit
@preconcurrency import CoreFoundation
import Darwin
import Foundation
import GDDCore
import os

// Disambiguate POSIX `flock(2)` from Darwin's `struct flock`.
@_silgen_name("flock")
private func stagePosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Single-instance lightweight Unix-domain socket daemon owning the lifetime of `CGVirtualDisplay`
/// handles, driving main-thread `NSWorkspace`/`AXObserver` events in `gdd stage serve` (`useAppKitRunLoop: true`),
/// and guaranteeing recall-before-destroy window safety on `stop`, `SIGTERM`, and `SIGINT`.
public final class VirtualStageDaemon: Sendable {
    public let stateDir: URL?
    public let socketPath: String
    public let lockPath: String
    public let manager: VirtualStageManager

    private struct RuntimeState {
        var lockFD: Int32 = -1
        var listenFD: Int32 = -1
        var stopRequested: Bool = false
        var shutdownCompleted: Bool = false
        var appKitRunLoopActive: Bool = false
    }

    private let state = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())

    public init(
        stateDir: URL? = nil,
        socketPath: String? = nil,
        lockPath: String? = nil,
        manager: VirtualStageManager? = nil
    ) {
        self.stateDir = stateDir
        self.socketPath = socketPath ?? GDDPaths.stageSocketPath(stateDir: stateDir)
        self.lockPath = lockPath ?? GDDPaths.stageLockPath(stateDir: stateDir)
        self.manager = manager ?? VirtualStageManager(
            prefsStore: StageWindowPrefsStore(stateDir: stateDir),
            daemonPID: Darwin.getpid()
        )
    }

    deinit {
        cleanupDescriptors()
    }

    /// Requests graceful shutdown of the daemon loop (safe to invoke from signal handlers, IPC, or tests).
    public func requestStop() {
        let shouldWakeAppKit = state.withLock { s -> Bool in
            s.stopRequested = true
            return s.appKitRunLoopActive
        }
        if shouldWakeAppKit {
            stopAppKitRunLoopOnMain()
        }
    }

    /// Runs the single-instance daemon synchronously on the real OS main thread (`gdd stage serve`),
    /// pumping `NSApplication.shared` (`setActivationPolicy(.prohibited)`) so `NSWorkspace` and `AXObserver`
    /// events fire with 0ms latency while Unix-domain socket IPC runs concurrently on a background task.
    /// Must be invoked directly on the main thread before Swift's async main takes over `dispatch_main()`.
    public func runSynchronouslyOnMainThread(installSignalHandlers: Bool = true) throws {
        precondition(Thread.isMainThread, "runSynchronouslyOnMainThread must run on the OS main thread")
        try acquireSingleInstanceLock()
        do {
            try bindPrivateSocket()
        } catch {
            cleanupDescriptors()
            throw error
        }

        var signalSources: [any DispatchSourceSignal] = []
        if installSignalHandlers {
            signalSources = installTerminationSignalSources()
        }
        defer {
            for src in signalSources {
                src.cancel()
            }
            cleanupDescriptors()
        }

        let serveTask = Task.detached(priority: .userInitiated) { [self] in
            await self.serveLoop()
            self.requestStop()
        }

        let gate = StageAutomationGate(stateDir: stateDir)
        let mgr = manager
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            _ = app.setActivationPolicy(.prohibited)
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            let monitor = StageEventMonitor(manager: mgr, automationGate: gate)
            monitor.start()

            // First-turn runloop check closes the narrow race window between setting `appKitRunLoopActive`
            // and `app.run()` starting its internal event pump.
            DispatchQueue.main.async { [self] in
                if self.state.withLock({ $0.stopRequested }) {
                    self.stopAppKitRunLoopOnMain()
                }
            }

            let shouldEnterLoop = self.state.withLock { s -> Bool in
                if s.stopRequested {
                    return false
                }
                s.appKitRunLoopActive = true
                return true
            }
            if shouldEnterLoop {
                app.run()
                self.state.withLock { $0.appKitRunLoopActive = false }
            }
            monitor.stop()
        }

        // Wait synchronously (off main event loop now that `app.run()` exited) for IPC drain and recall-before-destroy.
        let shutdownDone = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [self] in
            await serveTask.value
            _ = await self.performSafeShutdownOnce(reason: "daemon_exit")
            shutdownDone.signal()
        }
        _ = shutdownDone.wait(timeout: .now() + .seconds(5))
    }

    /// Runs the single-instance IPC loop until a `stop` command, `SIGTERM`, `SIGINT`, or Task cancellation arrives.
    /// Used by headless unit tests (`useAppKitRunLoop == false`); production `gdd stage serve` uses
    /// `runSynchronouslyOnMainThread(installSignalHandlers:)` directly on the OS main thread.
    public func run(
        installSignalHandlers: Bool = true,
        useAppKitRunLoop: Bool = false
    ) async throws {
        try acquireSingleInstanceLock()
        do {
            try bindPrivateSocket()
        } catch {
            cleanupDescriptors()
            throw error
        }

        var signalSources: [any DispatchSourceSignal] = []
        if installSignalHandlers {
            signalSources = installTerminationSignalSources()
        }
        defer {
            for src in signalSources {
                src.cancel()
            }
            cleanupDescriptors()
        }

        _ = useAppKitRunLoop
        await withTaskCancellationHandler {
            await serveLoop()
        } onCancel: {
            self.requestStop()
        }

        // Run safe shutdown in an unstructured Task so parent Task cancellation never short-circuits
        // the 30ms post-move window recall verification before virtual displays are destroyed.
        _ = await Task {
            await self.performSafeShutdownOnce(reason: "daemon_exit")
        }.value
    }

    // MARK: - Main-Thread AppKit (.prohibited) Stop Helper

    private func stopAppKitRunLoopOnMain() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let app = NSApplication.shared
                app.stop(nil)
                if let wakeup = NSEvent.otherEvent(
                    with: .applicationDefined,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 0,
                    data1: 0,
                    data2: 0
                ) {
                    app.postEvent(wakeup, atStart: true)
                }
            }
        }
    }

    // MARK: - Single-Instance Lock & 0600 Socket Setup

    /// Acquires the exclusive non-blocking `0600` `stage.lock` single-instance lock.
    internal func acquireSingleInstanceLock() throws {
        let lockParent = URL(fileURLWithPath: lockPath).deletingLastPathComponent()
        try GDDPaths.ensurePrivateDirectory(lockParent)

        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw VirtualStageError.daemonAlreadyRunning(
                "Unable to open stage lock file '\(lockPath)' (errno=\(errno))."
            )
        }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonSocketBindFailed(
                "fchmod(0600) failed on stage lock '\(lockPath)' (errno=\(err))."
            )
        }

        guard stagePosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonAlreadyRunning(
                "VirtualStageDaemon is already running (lock '\(lockPath)' busy, errno=\(err))."
            )
        }

        _ = Darwin.ftruncate(fd, 0)
        let pidText = "\(Darwin.getpid())\n"
        _ = pidText.withCString { ptr in
            Darwin.write(fd, ptr, strlen(ptr))
        }

        state.withLock { $0.lockFD = fd }
    }

    private func bindPrivateSocket() throws {
        let sockParent = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try GDDPaths.ensurePrivateDirectory(sockParent)

        // Safe because we already hold the exclusive `stage.lock` single-instance flock.
        _ = Darwin.unlink(socketPath)

        guard var addr = StageClient.makeUnixSockAddr(path: socketPath) else {
            throw VirtualStageError.daemonSocketBindFailed(
                "Stage socket path '\(socketPath)' exceeds Unix domain sun_path limit."
            )
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw VirtualStageError.daemonSocketBindFailed("socket(AF_UNIX) failed (errno=\(errno)).")
        }

        StageClient.configureNoSigPipe(fd)
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno

        guard bindRC == 0 else {
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonSocketBindFailed(
                "bind('\(socketPath)') failed (errno=\(bindErrno))."
            )
        }

        guard Darwin.chmod(socketPath, 0o600) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw VirtualStageError.daemonSocketBindFailed(
                "chmod(0600) failed on stage socket '\(socketPath)' (errno=\(err))."
            )
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw VirtualStageError.daemonSocketBindFailed(
                "listen('\(socketPath)') failed (errno=\(err))."
            )
        }

        let origFlags = Darwin.fcntl(fd, F_GETFL, 0)
        if origFlags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        }

        state.withLock { $0.listenFD = fd }
    }

    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        Darwin.signal(SIGHUP, SIG_IGN)
        let queue = DispatchQueue(label: "com.gdd.virtual-stage.signals", qos: .userInitiated)
        var sources: [any DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            src.setEventHandler { [weak self] in
                self?.requestStop()
            }
            src.resume()
            sources.append(src)
        }
        return sources
    }

    // MARK: - Lightweight Event Loop & Connection Handler

    private func serveLoop() async {
        while !Task.isCancelled {
            let snapshot = state.withLock { (stop: $0.stopRequested, fd: $0.listenFD) }
            if snapshot.stop || snapshot.fd < 0 {
                break
            }

            let acceptedFD = await pollAndAcceptClient(listenFD: snapshot.fd, pollSliceMs: 100)
            if acceptedFD < 0 {
                continue
            }
            await handleClientConnection(clientFD: acceptedFD)
        }
    }

    private func pollAndAcceptClient(listenFD: Int32, pollSliceMs: Int32) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, pollSliceMs)
                guard rc > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
                    continuation.resume(returning: -1)
                    return
                }
                var storage = sockaddr_storage()
                var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(listenFD, sockPtr, &len)
                    }
                }
                if clientFD >= 0 {
                    StageClient.configureNoSigPipe(clientFD)
                    _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                }
                continuation.resume(returning: clientFD)
            }
        }
    }

    internal func handleClientConnection(clientFD: Int32) async {
        defer { _ = Darwin.close(clientFD) }

        StageClient.configureNoSigPipe(clientFD)
        let origFlags = Darwin.fcntl(clientFD, F_GETFL, 0)
        if origFlags >= 0 {
            _ = Darwin.fcntl(clientFD, F_SETFL, origFlags | O_NONBLOCK)
        }

        let lineSlice: Data = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let readDeadline = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
                let frame = StageClient.readLineFrame(from: clientFD, deadlineNs: readDeadline) ?? Data()
                continuation.resume(returning: frame)
            }
        }

        let response: StageIPCResponse
        var shouldTerminateAfterReply = false

        if let request = try? JSONDecoder().decode(StageIPCRequest.self, from: lineSlice) {
            if request.action == .stop {
                shouldTerminateAfterReply = true
                response = await performSafeShutdownOnce(reason: request.reason ?? "ipc_stop")
            } else {
                response = await manager.handle(request)
            }
        } else {
            response = StageIPCResponse(
                ok: false,
                status: await manager.statusSnapshot(daemonRunning: true),
                message: "Malformed StageIPCRequest JSON.",
                errorCode: "INVALID_IPC_REQUEST"
            )
        }

        if let encoded = try? JSONEncoder().encode(response) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let writeDeadline = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
                    _ = StageClient.writeLineFrame(encoded, to: clientFD, deadlineNs: writeDeadline)
                    continuation.resume()
                }
            }
        }

        if shouldTerminateAfterReply {
            requestStop()
        }
    }

    @discardableResult
    internal func performSafeShutdownOnce(reason: String) async -> StageIPCResponse {
        let alreadyDone = state.withLock { s -> Bool in
            if s.shutdownCompleted { return true }
            s.shutdownCompleted = true
            return false
        }
        if alreadyDone {
            return StageIPCResponse(
                ok: true,
                status: await manager.statusSnapshot(daemonRunning: false),
                message: "Virtual stage already shut down."
            )
        }
        return await manager.shutdown(reason: reason)
    }

    internal func cleanupDescriptors() {
        let (listenFD, lockFD) = state.withLock { s -> (Int32, Int32) in
            let l = s.listenFD
            let k = s.lockFD
            s.listenFD = -1
            s.lockFD = -1
            return (l, k)
        }
        if listenFD >= 0 {
            _ = Darwin.close(listenFD)
            _ = Darwin.unlink(socketPath)
        }
        if lockFD >= 0 {
            _ = stagePosixFlock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }
    }
}
