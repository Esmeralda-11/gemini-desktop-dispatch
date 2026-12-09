@preconcurrency import AppKit
@preconcurrency import CoreFoundation
import Darwin
import Foundation
import GDDCore
import os

@_silgen_name("flock")
private func stagePosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public final class VirtualStageDaemon: Sendable {
    public static let maxConcurrentClientConnections = 8
    public static let clientRequestReadTimeoutNanoseconds: UInt64 = 300_000_000

    public let stateDir: URL?
    public let socketPath, lockPath: String
    public let manager: VirtualStageManager
    public let queueKeeper: QueueKeeper?
    public let autoEnsureOnStart: Bool

    private struct RuntimeState {
        var lockFD: Int32 = -1, listenFD: Int32 = -1
        var stopRequested = false, shutdownCompleted = false, appKitRunLoopActive = false
        var activeKeeper: QueueKeeper?
    }
    private let state = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let ioQueue = DispatchQueue(label: "com.gdd.virtual-stage.io", qos: .userInitiated, attributes: .concurrent)

    public init(stateDir: URL? = nil, socketPath: String? = nil, lockPath: String? = nil, manager: VirtualStageManager? = nil, queueKeeper: QueueKeeper? = nil, autoEnsureOnStart: Bool = false) {
        self.stateDir = stateDir
        self.socketPath = socketPath ?? GDDPaths.stageSocketPath(stateDir: stateDir)
        self.lockPath = lockPath ?? GDDPaths.stageLockPath(stateDir: stateDir)
        self.manager = manager ?? VirtualStageManager(prefsStore: StageWindowPrefsStore(stateDir: stateDir), daemonPID: Darwin.getpid())
        self.queueKeeper = queueKeeper
        self.autoEnsureOnStart = autoEnsureOnStart
    }
    deinit { cleanupDescriptors() }

    public func requestStop() {
        let shouldWake = state.withLock { s -> Bool in
            s.stopRequested = true
            return s.appKitRunLoopActive
        }
        if shouldWake { stopAppKitRunLoopOnMain() }
    }

    public func runSynchronouslyOnMainThread(installSignalHandlers: Bool = true, queueKeeper: QueueKeeper? = nil) throws {
        precondition(Thread.isMainThread, "runSynchronouslyOnMainThread must run on the OS main thread")
        let signalSources = try prepareServer(installSignalHandlers: installSignalHandlers)
        let activeKeeper = queueKeeper ?? self.queueKeeper
        state.withLock { $0.activeKeeper = activeKeeper }
        activeKeeper?.start()
        defer {
            activeKeeper?.stop()
            state.withLock { $0.activeKeeper = nil }
            teardownServer(signalSources)
        }
        let serveTask = Task.detached(priority: .userInitiated) { [self] in
            await self.serveLoop()
            self.requestStop()
        }
        let startupTask: Task<Void, Never>? = autoEnsureOnStart ? Task.detached(priority: .userInitiated) { [self] in
            await self.performStartupAutoEnsure()
        } : nil
        let (gate, mgr) = (StageAutomationGate(stateDir: stateDir), manager)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            _ = app.setActivationPolicy(.prohibited)
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
            let monitor = StageEventMonitor(manager: mgr, automationGate: gate)
            monitor.start()
            DispatchQueue.main.async { [self] in if self.state.withLock({ $0.stopRequested }) { self.stopAppKitRunLoopOnMain() } }
            let shouldEnter = self.state.withLock { s -> Bool in
                if s.stopRequested { return false }
                s.appKitRunLoopActive = true
                return true
            }
            if shouldEnter {
                app.run()
                self.state.withLock { $0.appKitRunLoopActive = false }
            }
            monitor.stop()
        }
        requestStop()
        startupTask?.cancel()
        let shutdownDone = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [self] in
            await startupTask?.value
            await serveTask.value
            await activeKeeper?.stopAndWait(timeoutSeconds: 3.0)
            _ = await self.performSafeShutdownOnce(reason: "daemon_exit")
            shutdownDone.signal()
        }
        _ = shutdownDone.wait(timeout: .now() + .seconds(10))
    }

    private static func refreshMainThreadCachesIfCurrentThreadIsMain() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
        }
    }

    public func run(installSignalHandlers: Bool = true, useAppKitRunLoop: Bool = false) async throws {
        Self.refreshMainThreadCachesIfCurrentThreadIsMain()
        let signalSources = try prepareServer(installSignalHandlers: installSignalHandlers)
        let activeKeeper = self.queueKeeper
        state.withLock { $0.activeKeeper = activeKeeper }
        activeKeeper?.start()
        var monitor: StageEventMonitor?
        if useAppKitRunLoop {
            let (gate, mgr) = (StageAutomationGate(stateDir: stateDir), manager)
            monitor = await MainActor.run {
                LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
                LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
                let mon = StageEventMonitor(manager: mgr, automationGate: gate)
                mon.start()
                return mon
            }
        }
        defer {
            activeKeeper?.stop()
            state.withLock { $0.activeKeeper = nil }
            teardownServer(signalSources)
        }
        let startupTask: Task<Void, Never>? = autoEnsureOnStart ? Task.detached(priority: .userInitiated) { [self] in
            await self.performStartupAutoEnsure()
        } : nil
        await withTaskCancellationHandler { await serveLoop() } onCancel: { self.requestStop() }
        startupTask?.cancel()
        if let monitor { await MainActor.run { monitor.stop() } }
        await Task { [self] in
            await startupTask?.value
            await activeKeeper?.stopAndWait(timeoutSeconds: 3.0)
            _ = await self.performSafeShutdownOnce(reason: "daemon_exit")
        }.value
    }

    /// Ensures the virtual stage is created at daemon login startup (e.g. LaunchAgent `--auto-ensure`),
    /// retrying briefly while macOS WindowServer finishes initializing after login, and gently parks
    /// an already-open background Gemini.app window while respecting frontmost/recall-hold guards.
    private func performStartupAutoEnsure() async {
        for attempt in 0..<5 {
            guard !Task.isCancelled, !state.withLock({ $0.stopRequested }) else { return }
            let resp = await manager.ensureStage(requestedWindowSize: nil)
            if resp.ok, resp.status?.activeMode == .virtualStage {
                if resp.status?.geminiWindowFrame != nil, !Task.isCancelled, !state.withLock({ $0.stopRequested }) {
                    _ = await manager.parkGeminiWindow(respectRecallHold: true)
                }
                return
            }
            if attempt < 4 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func prepareServer(installSignalHandlers: Bool) throws -> [any DispatchSourceSignal] {
        try acquireSingleInstanceLock()
        do { try bindPrivateSocket() } catch {
            cleanupDescriptors()
            throw error
        }
        return installSignalHandlers ? installTerminationSignalSources() : []
    }
    private func teardownServer(_ sources: [any DispatchSourceSignal]) {
        sources.forEach { $0.cancel() }
        cleanupDescriptors()
    }
    private func stopAppKitRunLoopOnMain() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let app = NSApplication.shared
                app.stop(nil)
                if let ev = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    app.postEvent(ev, atStart: true)
                }
            }
        }
    }

    internal func acquireSingleInstanceLock() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: lockPath).deletingLastPathComponent())
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw VirtualStageError.daemonAlreadyRunning("Unable to open stage lock file '\(lockPath)' (errno=\(errno)).") }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonSocketBindFailed("fchmod(0600) failed on stage lock '\(lockPath)' (errno=\(err)).")
        }
        guard stagePosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonAlreadyRunning("VirtualStageDaemon is already running (lock '\(lockPath)' busy, errno=\(err)).")
        }
        _ = Darwin.ftruncate(fd, 0)
        _ = "\(Darwin.getpid())\n".withCString { Darwin.write(fd, $0, strlen($0)) }
        state.withLock { $0.lockFD = fd }
    }

    private func bindPrivateSocket() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: socketPath).deletingLastPathComponent())
        _ = Darwin.unlink(socketPath)
        guard var addr = StageClient.makeUnixSockAddr(path: socketPath) else {
            throw VirtualStageError.daemonSocketBindFailed("Stage socket path '\(socketPath)' exceeds Unix domain sun_path limit.")
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VirtualStageError.daemonSocketBindFailed("socket(AF_UNIX) failed (errno=\(errno)).") }
        var bound = false, succeeded = false
        defer {
            if !succeeded {
                _ = Darwin.close(fd)
                if bound { _ = Darwin.unlink(socketPath) }
            }
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        let bindRC = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bindRC == 0 else { throw VirtualStageError.daemonSocketBindFailed("bind('\(socketPath)') failed (errno=\(errno)).") }
        bound = true
        guard Darwin.chmod(socketPath, 0o600) == 0 else { throw VirtualStageError.daemonSocketBindFailed("chmod(0600) failed on stage socket '\(socketPath)' (errno=\(errno)).") }
        guard Darwin.listen(fd, 16) == 0 else { throw VirtualStageError.daemonSocketBindFailed("listen('\(socketPath)') failed (errno=\(errno)).") }
        Self.setNonBlocking(fd)
        succeeded = true
        state.withLock { $0.listenFD = fd }
    }

    private static func setNonBlocking(_ fd: Int32) {
        StageClient.configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }
    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        Darwin.signal(SIGHUP, SIG_IGN)
        let queue = DispatchQueue(label: "com.gdd.virtual-stage.signals", qos: .userInitiated)
        return [SIGTERM, SIGINT].map { sig in
            Darwin.signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            src.setEventHandler { [weak self] in self?.requestStop() }
            src.resume()
            return src
        }
    }

    private func serveLoop() async {
        await withTaskGroup(of: Void.self) { group in
            var activeConnections = 0
            while !Task.isCancelled {
                while activeConnections >= Self.maxConcurrentClientConnections {
                    guard await group.next() != nil else { break }
                    activeConnections -= 1
                }
                let snap = state.withLock { (stop: $0.stopRequested, fd: $0.listenFD) }
                if snap.stop || snap.fd < 0 { break }
                let clientFD = await runOnIOQueue { () -> Int32 in
                    var pfd = pollfd(fd: snap.fd, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&pfd, 1, 100) > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return -1 }
                    var storage = sockaddr_storage(), len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                    let accepted = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(snap.fd, $0, &len) } }
                    if accepted >= 0 { _ = Darwin.fcntl(accepted, F_SETFD, FD_CLOEXEC) }
                    return accepted
                }
                if clientFD >= 0 {
                    activeConnections += 1
                    group.addTask { [self] in
                        await self.handleClientConnection(clientFD: clientFD)
                    }
                }
            }
            await group.waitForAll()
        }
    }

    internal func handleClientConnection(clientFD: Int32) async {
        defer { _ = Darwin.close(clientFD) }
        Self.setNonBlocking(clientFD)
        let readTimeoutNs = Self.clientRequestReadTimeoutNanoseconds
        let lineSlice = await runOnIOQueue { StageClient.readLineFrame(from: clientFD, deadlineNs: DispatchTime.now().uptimeNanoseconds + readTimeoutNs) ?? Data() }
        var shouldStop = false
        let response: StageIPCResponse
        if let request = try? JSONDecoder().decode(StageIPCRequest.self, from: lineSlice) {
            shouldStop = (request.action == .stop)
            if shouldStop {
                let keeper = state.withLock { $0.activeKeeper } ?? queueKeeper
                await keeper?.stopAndWait(timeoutSeconds: 3.0)
                response = await performSafeShutdownOnce(reason: request.reason ?? "ipc_stop")
            } else {
                response = await manager.handle(request)
            }
        } else {
            response = StageIPCResponse(ok: false, status: await manager.statusSnapshot(daemonRunning: true), message: "Malformed StageIPCRequest JSON.", errorCode: "INVALID_IPC_REQUEST")
        }
        if let encoded = try? JSONEncoder().encode(response) {
            await runOnIOQueue { _ = StageClient.writeLineFrame(encoded, to: clientFD, deadlineNs: DispatchTime.now().uptimeNanoseconds + 1_500_000_000) }
        }
        if shouldStop { requestStop() }
    }
    private func runOnIOQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in ioQueue.async { cont.resume(returning: work()) } }
    }

    @discardableResult
    internal func performSafeShutdownOnce(reason: String) async -> StageIPCResponse {
        let alreadyDone = state.withLock { s -> Bool in
            if s.shutdownCompleted { return true }
            s.shutdownCompleted = true
            return false
        }
        return alreadyDone ? StageIPCResponse(ok: true, status: await manager.statusSnapshot(daemonRunning: false), message: "Virtual stage already shut down.") : await manager.shutdown(reason: reason)
    }
    internal func cleanupDescriptors() {
        let (listenFD, lockFD) = state.withLock { s -> (Int32, Int32) in
            defer { (s.listenFD, s.lockFD) = (-1, -1) }
            return (s.listenFD, s.lockFD)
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
