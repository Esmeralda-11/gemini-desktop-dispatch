@preconcurrency import AppKit
@preconcurrency import CoreFoundation
import Darwin
import Foundation
import GDDCore
import os

@_silgen_name("flock")
private func daemonPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Unified V5.0 resident engine host (`gdd daemon`) running inside the single canonical `~/Applications/gdd.app` bundle:
/// 1. Hosts `GDDEngine` (pure in-memory kernel with multi-client `session_id` namespace isolation & startup WAL recovery);
/// 2. Hosts `VirtualStageManager` + single `@MainActor StageEventMonitor` event pump (including the main-display Cursor Electronic Fence);
/// 3. Hosts in-process `QueueKeeper` talking directly to `VirtualStageManager` in memory (zero Unix socket hop);
/// 4. Serves unified `gdd.sock` (`0600` permissions + `gdd.lock` single-instance `flock`) for both `DaemonRPCRequest` and legacy `StageIPCRequest`;
/// 5. Probes its own on-disk executable `inode`/`mtime` every 5 seconds and drains in-flight operations cleanly (`drainingForUpgrade`) before exiting.
public final class GDDDaemon: Sendable {
    public static let maxConcurrentClientConnections = 16
    public static let clientRequestReadTimeoutNanoseconds: UInt64 = 1_500_000_000
    public static let defaultUpgradeCheckIntervalNanoseconds: UInt64 = DaemonUpgradeWatcher.defaultCheckIntervalNanoseconds

    public let stateDir: URL?
    public let socketPath: String
    public let lockPath: String
    public let manager: VirtualStageManager
    public let engine: GDDEngine
    public let queueKeeper: QueueKeeper?
    public let autoEnsureOnStart: Bool
    public let recoverOnStart: Bool
    public let upgradeCheckIntervalNanoseconds: UInt64
    public let upgradeDrainTimeoutNanoseconds: UInt64

    private struct RuntimeState {
        var lockFD: Int32 = -1
        var listenFD: Int32 = -1
        var stopRequested = false
        var shutdownCompleted = false
        var appKitRunLoopActive = false
        var activeKeeper: QueueKeeper?
        var upgradeWatchTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let ioQueue = DispatchQueue(label: "com.gdd.daemon.io", qos: .userInitiated, attributes: .concurrent)

    public init(
        stateDir: URL? = nil,
        slotsRoot: URL? = nil,
        socketPath: String? = nil,
        lockPath: String? = nil,
        manager: VirtualStageManager? = nil,
        engine: GDDEngine? = nil,
        driver: (any GeminiDriving)? = nil,
        upgradeWatcher: DaemonUpgradeWatcher? = DaemonUpgradeWatcher.liveForCurrentProcess(),
        queueKeeper: QueueKeeper? = nil,
        enableDefaultQueueKeeper: Bool = true,
        queueKeeperIntervalSeconds: TimeInterval = 5.0,
        autoEnsureOnStart: Bool = false,
        recoverOnStart: Bool = true,
        upgradeCheckIntervalNanoseconds: UInt64 = GDDDaemon.defaultUpgradeCheckIntervalNanoseconds,
        upgradeDrainTimeoutNanoseconds: UInt64 = 15_000_000_000
    ) throws {
        self.stateDir = stateDir
        self.socketPath = socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        self.lockPath = lockPath ?? GDDPaths.daemonLockPath(stateDir: stateDir)
        let resolvedManager = manager ?? VirtualStageManager(
            prefsStore: StageWindowPrefsStore(stateDir: stateDir),
            daemonPID: Darwin.getpid()
        )
        self.manager = resolvedManager

        let resolvedEngine: GDDEngine
        if let engine {
            resolvedEngine = engine
        } else {
            let resolvedDriver = driver ?? GeminiDriver(stageController: resolvedManager)
            let resolvedLedger = try LedgerStore.persistent(stateDir: stateDir)
            let resolvedWorkspace = WorkspaceEngine(
                ledger: resolvedLedger,
                slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL,
                runsRoot: (stateDir?.appendingPathComponent("runs", isDirectory: true)) ?? GDDPaths.defaultRunsDirectoryURL
            )
            let uiLockPath = (stateDir?.appendingPathComponent("ui.lock").path) ?? GDDPaths.defaultLockFilePath
            resolvedEngine = try GDDEngine(
                driver: resolvedDriver,
                ledger: resolvedLedger,
                workspace: resolvedWorkspace,
                stageController: resolvedManager,
                uiLock: UILock(lockFilePath: uiLockPath),
                upgradeWatcher: upgradeWatcher,
                profileStateDir: stateDir,
                slotsRoot: slotsRoot,
                daemonPID: Darwin.getpid()
            )
        }
        self.engine = resolvedEngine

        if let queueKeeper {
            self.queueKeeper = queueKeeper
        } else if enableDefaultQueueKeeper {
            self.queueKeeper = QueueKeeper(pollIntervalSeconds: queueKeeperIntervalSeconds) { [weak resolvedEngine] in
                guard let resolvedEngine else { return }
                _ = await resolvedEngine.tickBackgroundKeeper()
            }
        } else {
            self.queueKeeper = nil
        }

        self.autoEnsureOnStart = autoEnsureOnStart
        self.recoverOnStart = recoverOnStart
        self.upgradeCheckIntervalNanoseconds = max(5_000_000, upgradeCheckIntervalNanoseconds)
        self.upgradeDrainTimeoutNanoseconds = max(50_000_000, upgradeDrainTimeoutNanoseconds)
    }

    deinit {
        cleanupDescriptors()
    }

    public func requestStop() {
        let (shouldWake, watchTask) = state.withLock { s -> (Bool, Task<Void, Never>?) in
            s.stopRequested = true
            let t = s.upgradeWatchTask
            s.upgradeWatchTask = nil
            return (s.appKitRunLoopActive, t)
        }
        watchTask?.cancel()
        if shouldWake {
            stopAppKitRunLoopOnMain()
        }
    }

    /// Runs synchronously on the OS main thread (`NSApplication.shared.run()` with `.prohibited` activation policy)
    /// so `StageEventMonitor` receives all `NSEvent` Cursor Electronic Fence callbacks, `didChangeScreenParameters`,
    /// `NSWorkspace` focus changes, and `AXObserver` window events on a single deterministic main RunLoop.
    public func runSynchronouslyOnMainThread(installSignalHandlers: Bool = true) throws {
        precondition(Thread.isMainThread, "GDDDaemon.runSynchronouslyOnMainThread must run on the OS main thread")
        let signalSources = try prepareServer(installSignalHandlers: installSignalHandlers)
        let activeKeeper = self.queueKeeper
        state.withLock { $0.activeKeeper = activeKeeper }
        activeKeeper?.start()
        startUpgradeWatchLoopIfNeeded()
        defer {
            state.withLock { s -> Task<Void, Never>? in
                defer { s.upgradeWatchTask = nil }
                return s.upgradeWatchTask
            }?.cancel()
            activeKeeper?.stop()
            state.withLock { $0.activeKeeper = nil }
            teardownServer(signalSources)
        }

        let serveTask = Task.detached(priority: .userInitiated) { [self] in
            await self.serveLoop()
            self.requestStop()
        }
        let startupTask = startBackgroundBootstrapTasks()

        let (gate, mgr) = (StageAutomationGate(stateDir: stateDir), manager)
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            _ = app.setActivationPolicy(.prohibited)
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
            let monitor = StageEventMonitor(manager: mgr, automationGate: gate)
            monitor.start()
            DispatchQueue.main.async { [self] in
                if self.state.withLock({ $0.stopRequested }) {
                    self.stopAppKitRunLoopOnMain()
                }
            }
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
            _ = await self.performSafeShutdownOnce(reason: self.engine.isDrainingForUpgrade ? "draining_for_upgrade" : "daemon_exit")
            self.engine.markStopped()
            shutdownDone.signal()
        }
        _ = shutdownDone.wait(timeout: .now() + .seconds(10))
    }

    /// Async entry point for in-process / temporary-socket integration tests and headless execution.
    public func run(installSignalHandlers: Bool = true, useAppKitRunLoop: Bool = false) async throws {
        Self.refreshMainThreadCachesIfCurrentThreadIsMain()
        let signalSources = try prepareServer(installSignalHandlers: installSignalHandlers)
        let activeKeeper = self.queueKeeper
        state.withLock { $0.activeKeeper = activeKeeper }
        activeKeeper?.start()
        startUpgradeWatchLoopIfNeeded()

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
            state.withLock { s -> Task<Void, Never>? in
                defer { s.upgradeWatchTask = nil }
                return s.upgradeWatchTask
            }?.cancel()
            activeKeeper?.stop()
            state.withLock { $0.activeKeeper = nil }
            teardownServer(signalSources)
        }

        let startupTask = startBackgroundBootstrapTasks()
        await withTaskCancellationHandler {
            await serveLoop()
        } onCancel: {
            self.requestStop()
        }
        startupTask?.cancel()
        if let monitor {
            await MainActor.run { monitor.stop() }
        }
        await Task { [self] in
            await startupTask?.value
            await activeKeeper?.stopAndWait(timeoutSeconds: 3.0)
            _ = await self.performSafeShutdownOnce(reason: self.engine.isDrainingForUpgrade ? "draining_for_upgrade" : "daemon_exit")
            self.engine.markStopped()
        }.value
    }

    // MARK: - Startup WAL Self-Healing, Auto-Ensure & 5s Binary Upgrade Drain

    private func startBackgroundBootstrapTasks() -> Task<Void, Never>? {
        guard recoverOnStart || autoEnsureOnStart else { return nil }
        return Task.detached(priority: .userInitiated) { [self] in
            if self.autoEnsureOnStart {
                await self.performStartupAutoEnsure()
            }
            if self.recoverOnStart, !Task.isCancelled, !self.state.withLock({ $0.stopRequested }) {
                _ = await self.engine.recoverInFlightRunsOnStartup(triggerContinuation: true)
            }
        }
    }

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

    private func startUpgradeWatchLoopIfNeeded() {
        guard engine.upgradeWatcher != nil else { return }
        let intervalNs = upgradeCheckIntervalNanoseconds
        let drainTimeoutNs = upgradeDrainTimeoutNanoseconds
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self else { return }
                if self.state.withLock({ $0.stopRequested }) { return }
                if let upgraded = self.engine.evaluateBinaryUpgrade() {
                    StderrLog.write("Detected upgraded gdd binary on disk (ino=\(upgraded.ino), size=\(upgraded.size)); entering drainingForUpgrade.")
                    let keeper = self.state.withLock { $0.activeKeeper } ?? self.queueKeeper
                    keeper?.stop()
                    _ = await self.engine.waitForInFlightDrain(timeoutNanoseconds: drainTimeoutNs)
                    await keeper?.stopAndWait(timeoutSeconds: 2.0)
                    _ = await self.performSafeShutdownOnce(reason: "draining_for_upgrade")
                    self.engine.markStopped()
                    self.requestStop()
                    return
                }
            }
        }
        state.withLock { $0.upgradeWatchTask = task }
    }

    private static func refreshMainThreadCachesIfCurrentThreadIsMain() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
        }
    }

    // MARK: - Single-Instance Lock (`0600`) & Private Unix Domain Socket (`0600`)

    private func prepareServer(installSignalHandlers: Bool) throws -> [any DispatchSourceSignal] {
        try acquireSingleInstanceLock()
        do {
            try bindPrivateSocket()
        } catch {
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
                if let ev = NSEvent.otherEvent(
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
                    app.postEvent(ev, atStart: true)
                }
            }
        }
    }

    internal func acquireSingleInstanceLock() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: lockPath).deletingLastPathComponent())
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw VirtualStageError.daemonAlreadyRunning("Unable to open gdd daemon lock file '\(lockPath)' (errno=\(errno)).")
        }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonSocketBindFailed("fchmod(0600) failed on gdd daemon lock '\(lockPath)' (errno=\(err)).")
        }
        guard daemonPosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonAlreadyRunning("gdd daemon is already running (lock '\(lockPath)' busy, errno=\(err)).")
        }
        _ = Darwin.ftruncate(fd, 0)
        _ = "\(Darwin.getpid())\n".withCString { Darwin.write(fd, $0, strlen($0)) }
        state.withLock { $0.lockFD = fd }
    }

    private func bindPrivateSocket() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: socketPath).deletingLastPathComponent())
        _ = Darwin.unlink(socketPath)
        guard var addr = StageClient.makeUnixSockAddr(path: socketPath) else {
            throw VirtualStageError.daemonSocketBindFailed("Daemon socket path '\(socketPath)' exceeds Unix domain sun_path limit.")
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw VirtualStageError.daemonSocketBindFailed("socket(AF_UNIX) failed (errno=\(errno)).")
        }
        var bound = false
        var succeeded = false
        defer {
            if !succeeded {
                _ = Darwin.close(fd)
                if bound { _ = Darwin.unlink(socketPath) }
            }
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            throw VirtualStageError.daemonSocketBindFailed("bind('\(socketPath)') failed (errno=\(errno)).")
        }
        bound = true
        guard Darwin.chmod(socketPath, 0o600) == 0 else {
            throw VirtualStageError.daemonSocketBindFailed("chmod(0600) failed on daemon socket '\(socketPath)' (errno=\(errno)).")
        }
        guard Darwin.listen(fd, 32) == 0 else {
            throw VirtualStageError.daemonSocketBindFailed("listen('\(socketPath)') failed (errno=\(errno)).")
        }
        Self.setNonBlocking(fd)
        succeeded = true
        state.withLock { $0.listenFD = fd }
    }

    private static func setNonBlocking(_ fd: Int32) {
        StageClient.configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        Darwin.signal(SIGHUP, SIG_IGN)
        let queue = DispatchQueue(label: "com.gdd.daemon.signals", qos: .userInitiated)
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
                    var storage = sockaddr_storage()
                    var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                    let accepted = withUnsafeMutablePointer(to: &storage) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.accept(snap.fd, $0, &len)
                        }
                    }
                    if accepted >= 0 {
                        _ = Darwin.fcntl(accepted, F_SETFD, FD_CLOEXEC)
                    }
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
        let lineSlice = await runOnIOQueue {
            DaemonClient.readLargeLineFrame(
                from: clientFD,
                deadlineNs: DispatchTime.now().uptimeNanoseconds + readTimeoutNs
            ) ?? Data()
        }

        let (responseData, shouldStop) = await engine.handleWireFrame(lineSlice)
        if shouldStop {
            let keeper = state.withLock { $0.activeKeeper } ?? queueKeeper
            await keeper?.stopAndWait(timeoutSeconds: 3.0)
            _ = state.withLock { s -> Bool in
                let prev = s.shutdownCompleted
                s.shutdownCompleted = true
                return prev
            }
        }
        await runOnIOQueue {
            _ = StageClient.writeLineFrame(
                responseData,
                to: clientFD,
                deadlineNs: DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            )
        }
        if shouldStop {
            requestStop()
        }
    }

    private func runOnIOQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            ioQueue.async {
                cont.resume(returning: work())
            }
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
            defer { (s.listenFD, s.lockFD) = (-1, -1) }
            return (s.listenFD, s.lockFD)
        }
        if listenFD >= 0 {
            _ = Darwin.close(listenFD)
            _ = Darwin.unlink(socketPath)
        }
        if lockFD >= 0 {
            _ = daemonPosixFlock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }
    }
}
