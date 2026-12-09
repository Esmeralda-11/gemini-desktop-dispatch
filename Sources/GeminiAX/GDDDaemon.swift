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
/// 4. Serves unified `gdd.sock` (atomic `0600` creation + `gdd.lock` & `stage.lock` cross-daemon mutual exclusion) for both `DaemonRPCRequest` and legacy `StageIPCRequest`;
/// 5. Probes its own on-disk executable `inode`/`mtime` every 5 seconds and drains atomic in-flight operations cleanly (`drainingForUpgrade`) while cancelling/waking long waiters immediately.
public final class GDDDaemon: Sendable {
    public static let maxConcurrentClientConnections = 64
    public static let reservedControlPlaneConnections = 16
    public static let clientRequestReadTimeoutNanoseconds: UInt64 = 10_000_000_000
    public static let defaultSignalDrainTimeoutNanoseconds: UInt64 = 5_000_000_000
    public static let defaultUpgradeCheckIntervalNanoseconds: UInt64 = DaemonUpgradeWatcher.defaultCheckIntervalNanoseconds

    private static let umaskLock = NSLock()
    private static let disconnectWatchQueue = DispatchQueue(
        label: "com.gdd.daemon.disconnect-watch",
        qos: .utility,
        attributes: .concurrent
    )

    public let stateDir: URL?
    public let socketPath: String
    public let lockPath: String
    public let legacyStageSocketPath: String
    public let legacyStageLockPath: String
    public let manager: VirtualStageManager
    public let engine: GDDEngine
    public let queueKeeper: QueueKeeper?
    public let autoEnsureOnStart: Bool
    public let recoverOnStart: Bool
    public let upgradeCheckIntervalNanoseconds: UInt64
    public let upgradeDrainTimeoutNanoseconds: UInt64

    private struct RuntimeState {
        var lockFD: Int32 = -1
        var stageLockFD: Int32 = -1
        var listenFD: Int32 = -1
        var activeClientConnections: Int = 0
        var stopRequested = false
        var signalDrainStarted = false
        var shutdownCompleted = false
        var appKitRunLoopActive = false
        var activeKeeper: QueueKeeper?
        var serveTask: Task<Void, Never>?
        var upgradeWatchTask: Task<Void, Never>?
    }

    private struct DisconnectWatchState: Sendable {
        var kqFD: Int32
        var finished = false
        var continuation: CheckedContinuation<Void, Never>?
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
        upgradeDrainTimeoutNanoseconds: UInt64 = 15_000_000_000,
        legacyStageSocketPath: String? = nil,
        legacyStageLockPath: String? = nil
    ) throws {
        self.stateDir = stateDir
        let resolvedSocketPath = socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        let resolvedLockPath = lockPath ?? GDDPaths.daemonLockPath(stateDir: stateDir)
        self.socketPath = resolvedSocketPath
        self.lockPath = resolvedLockPath
        let lockSiblingDir = stateDir ?? URL(fileURLWithPath: resolvedLockPath).deletingLastPathComponent()
        self.legacyStageSocketPath = legacyStageSocketPath ?? GDDPaths.stageSocketPath(stateDir: lockSiblingDir)
        self.legacyStageLockPath = legacyStageLockPath ?? GDDPaths.stageLockPath(stateDir: lockSiblingDir)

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

    public var activeClientConnectionCount: Int {
        state.withLock { $0.activeClientConnections }
    }

    public func requestStop() {
        let (shouldWake, watchTask, serveTask) = state.withLock { s -> (Bool, Task<Void, Never>?, Task<Void, Never>?) in
            s.stopRequested = true
            let w = s.upgradeWatchTask
            s.upgradeWatchTask = nil
            return (s.appKitRunLoopActive, w, s.serveTask)
        }
        watchTask?.cancel()
        serveTask?.cancel()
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
                defer {
                    s.upgradeWatchTask = nil
                    s.serveTask = nil
                }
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
        state.withLock { $0.serveTask = serveTask }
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

        // Exit order redline:
        // 1) Wake/cancel long waiters via `beginDrainingForUpgrade` and recall Gemini window onto main display FIRST
        //    so `performSafeShutdownOnce` can NEVER be skipped by a socket-wait timeout!
        // 2) Cancel `serveTask` and drain short atomic operations before `defer` tears down the listening socket.
        engine.beginDrainingForUpgrade()
        requestStop()
        startupTask?.cancel()
        activeKeeper?.stop()
        let shutdownDone = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [self] in
            _ = await self.engine.waitForInFlightDrain(
                timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, self.upgradeDrainTimeoutNanoseconds)
            )
            _ = await self.performSafeShutdownOnce(
                reason: self.engine.isDrainingForUpgrade ? "draining_for_upgrade" : "daemon_exit"
            )
            serveTask.cancel()
            await activeKeeper?.stopAndWait(timeoutSeconds: 2.0)
            await startupTask?.value
            await serveTask.value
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
                defer {
                    s.upgradeWatchTask = nil
                    s.serveTask = nil
                }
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
            self.engine.beginDrainingForUpgrade()
            self.requestStop()
        }
        startupTask?.cancel()
        if let monitor {
            await MainActor.run { monitor.stop() }
        }
        await Task { [self] in
            _ = await self.performSafeShutdownOnce(
                reason: self.engine.isDrainingForUpgrade ? "draining_for_upgrade" : "daemon_exit"
            )
            await activeKeeper?.stopAndWait(timeoutSeconds: 3.0)
            await startupTask?.value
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

    // MARK: - Single-Instance + Legacy Stage Cross-Lock (`0600`) & Zero-Race Private Socket (`0600`)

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

        // Cross-daemon mutual exclusion with legacy `VirtualStageDaemon` (`gdd stage serve`):
        // gracefully stop any live legacy stage daemon holding `stage.lock` and hold `stage.lock`
        // for the full lifetime of `GDDDaemon` so dual virtual displays / dual QueueKeepers never coexist.
        var acquiredStageFD: Int32 = -1
        if legacyStageLockPath != lockPath {
            do {
                acquiredStageFD = try acquireAndTakeOverLegacyStageLock()
            } catch {
                _ = daemonPosixFlock(fd, LOCK_UN)
                _ = Darwin.close(fd)
                throw error
            }
        }

        let frozenStageFD = acquiredStageFD
        state.withLock { s in
            s.lockFD = fd
            s.stageLockFD = frozenStageFD
        }
    }

    private func acquireAndTakeOverLegacyStageLock() throws -> Int32 {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: legacyStageLockPath).deletingLastPathComponent())
        let sfd = Darwin.open(legacyStageLockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard sfd >= 0 else {
            throw VirtualStageError.daemonAlreadyRunning("Unable to open legacy stage lock '\(legacyStageLockPath)' (errno=\(errno)).")
        }
        guard Darwin.fchmod(sfd, 0o600) == 0 else {
            let err = errno
            _ = Darwin.close(sfd)
            throw VirtualStageError.daemonSocketBindFailed("fchmod(0600) failed on legacy stage lock '\(legacyStageLockPath)' (errno=\(err)).")
        }
        if daemonPosixFlock(sfd, LOCK_EX | LOCK_NB) != 0 {
            let legacyClient = StageClient(
                socketPath: legacyStageSocketPath,
                lockPath: legacyStageLockPath,
                timeoutMilliseconds: 1_500
            )
            _ = legacyClient.stop()
            var locked = false
            for _ in 0..<80 {
                if daemonPosixFlock(sfd, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                    break
                }
                usleep(25_000)
            }
            if !locked {
                let err = errno
                _ = Darwin.close(sfd)
                throw VirtualStageError.daemonAlreadyRunning(
                    "Legacy virtual stage daemon is still holding '\(legacyStageLockPath)' after shutdown request (errno=\(err))."
                )
            }
        }
        if legacyStageSocketPath != socketPath, !Self.isUnixSocketActivelyListening(at: legacyStageSocketPath) {
            _ = Darwin.unlink(legacyStageSocketPath)
        }
        _ = Darwin.ftruncate(sfd, 0)
        _ = "\(Darwin.getpid())\n".withCString { Darwin.write(sfd, $0, strlen($0)) }
        return sfd
    }

    /// Probes whether an existing `AF_UNIX` filesystem socket has a live listening process before unlinking.
    internal static func isUnixSocketActivelyListening(
        at path: String,
        timeoutMilliseconds: Int32 = 100
    ) -> Bool {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { return false }
        guard var addr = StageClient.makeUnixSockAddr(path: path) else { return false }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        setNonBlocking(fd)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 {
            return true
        }
        let err = Darwin.errno
        if err == EINPROGRESS {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard Darwin.poll(&pfd, 1, max(10, timeoutMilliseconds)) > 0 else { return false }
            var soError: Int32 = 0
            var optLen = socklen_t(MemoryLayout<Int32>.size)
            guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &optLen) == 0 else { return false }
            return soError == 0
        }
        return false
    }

    /// Executes `body` under process-wide `umaskLock` with temporary `umask(0o177)` so created socket/file inodes
    /// appear on disk with `0600` permissions atomically (zero `0755` race window).
    internal static func withPrivateSocketUmask<T>(_ body: () throws -> T) rethrows -> T {
        umaskLock.lock()
        let previousMask = Darwin.umask(0o177)
        defer {
            _ = Darwin.umask(previousMask)
            umaskLock.unlock()
        }
        return try body()
    }

    private func bindPrivateSocket() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: socketPath).deletingLastPathComponent())
        if Self.isUnixSocketActivelyListening(at: socketPath) {
            throw VirtualStageError.daemonAlreadyRunning(
                "An active daemon listener is already bound to '\(socketPath)'; refusing to unlink live socket."
            )
        }
        var existingSt = Darwin.stat()
        if Darwin.lstat(socketPath, &existingSt) == 0 {
            guard (existingSt.st_mode & S_IFMT) == S_IFSOCK else {
                throw VirtualStageError.daemonSocketBindFailed(
                    "Refusing to unlink non-socket file at daemon socket path '\(socketPath)'."
                )
            }
            _ = Darwin.unlink(socketPath)
        }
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
        _ = Darwin.fchmod(fd, 0o600)
        let bindRC = Self.withPrivateSocketUmask {
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
        guard bindRC == 0 else {
            throw VirtualStageError.daemonSocketBindFailed("bind('\(socketPath)') failed (errno=\(errno)).")
        }
        bound = true
        guard Darwin.chmod(socketPath, 0o600) == 0 else {
            throw VirtualStageError.daemonSocketBindFailed("chmod(0600) failed on daemon socket '\(socketPath)' (errno=\(errno)).")
        }
        guard Darwin.listen(fd, Int32(Self.maxConcurrentClientConnections)) == 0 else {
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

    internal func handleTerminationSignal(_ sig: Int32) async {
        let shouldHandle = state.withLock { s -> Bool in
            if s.signalDrainStarted { return false }
            s.signalDrainStarted = true
            return true
        }
        guard shouldHandle else { return }

        // Enter `.drainingForUpgrade` FIRST so clients immediately receive `DAEMON_DRAINING_FOR_UPGRADE`
        // and short atomic UI/file operations drain within a bounded 5s window before window recall & exit.
        engine.beginDrainingForUpgrade()
        let keeper = state.withLock { $0.activeKeeper } ?? queueKeeper
        keeper?.stop()
        _ = await engine.waitForInFlightDrain(
            timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, upgradeDrainTimeoutNanoseconds)
        )
        await keeper?.stopAndWait(timeoutSeconds: 2.0)
        _ = await performSafeShutdownOnce(reason: "signal_\(sig)")
        engine.markStopped()
        requestStop()
    }

    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        Darwin.signal(SIGHUP, SIG_IGN)
        let queue = DispatchQueue(label: "com.gdd.daemon.signals", qos: .userInitiated)
        return [SIGTERM, SIGINT].map { sig in
            Darwin.signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            src.setEventHandler { [weak self] in
                guard let self else { return }
                Task.detached(priority: .userInitiated) {
                    await self.handleTerminationSignal(sig)
                }
            }
            src.resume()
            return src
        }
    }

    private static func isLongBlockingWaitFrame(_ lineSlice: Data) -> Bool {
        guard !lineSlice.isEmpty,
              let req = try? JSONDecoder().decode(DaemonRPCRequest.self, from: lineSlice) else {
            return false
        }
        switch req.method {
        case .ping, .health, .inspect, .stage, .shutdown:
            return false
        case .dispatch:
            let detach = req.arguments?.objectValue?["detach"]?.boolValue
                ?? req.arguments?.objectValue?["no_wait"]?.boolValue
                ?? false
            return !detach
        case .continueTool:
            let action = (req.arguments?.objectValue?["action"]?.stringValue ?? "wait")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return action == "wait" || action == "reply" || action == "approve" || action == "resume"
        }
    }

    private func serveLoop() async {
        await withTaskGroup(of: Void.self) { group in
            while !Task.isCancelled {
                while state.withLock({ !$0.stopRequested && $0.activeClientConnections >= Self.maxConcurrentClientConnections }) {
                    if Task.isCancelled { break }
                    guard await group.next() != nil else { break }
                }
                let snap = state.withLock { (stop: $0.stopRequested, fd: $0.listenFD) }
                if snap.stop || snap.fd < 0 || Task.isCancelled { break }

                let clientFD = await runOnIOQueue { () -> Int32 in
                    var pfd = pollfd(fd: snap.fd, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&pfd, 1, 80) > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return -1 }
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
                    state.withLock { $0.activeClientConnections += 1 }
                    group.addTask { [self] in
                        defer {
                            self.state.withLock { $0.activeClientConnections = max(0, $0.activeClientConnections - 1) }
                        }
                        await self.handleClientConnection(clientFD: clientFD)
                    }
                }
            }
            group.cancelAll()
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

        // Preserve `reservedControlPlaneConnections` exclusively for short control RPCs (`ping`/`health`/`inspect`/`stage`/`shutdown`)
        // so bursts of long-blocking `continue(wait)` calls can never starve daemon health checks or shutdown.
        let maxBlockingWaitSlots = max(4, Self.maxConcurrentClientConnections - Self.reservedControlPlaneConnections)
        if state.withLock({ $0.activeClientConnections }) > maxBlockingWaitSlots,
           Self.isLongBlockingWaitFrame(lineSlice),
           let req = try? JSONDecoder().decode(DaemonRPCRequest.self, from: lineSlice) {
            let busyResp = DaemonRPCResponse(
                requestId: req.requestId,
                ok: false,
                lifecycleState: engine.lifecycleState,
                errorCode: "DAEMON_WAIT_POOL_SATURATED",
                errorMessage: "Too many concurrent blocking wait connections; retry wait shortly."
            )
            if let encodedBusy = try? JSONEncoder().encode(busyResp) {
                await runOnIOQueue {
                    _ = StageClient.writeLineFrame(
                        encodedBusy,
                        to: clientFD,
                        deadlineNs: DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                    )
                }
                return
            }
        }

        let rpcTask = Task { () -> (Data, Bool) in
            await self.engine.handleWireFrame(lineSlice)
        }

        // Monitor `clientFD` via `kqueue` `EVFILT_WRITE` (`EV_EOF`) so when a client aborts (`Ctrl-C` / `close()`),
        // even after half-closing its write side (`shutdown(SHUT_WR)`), the orphaned server `Task` is cancelled immediately!
        let kq = Darwin.kqueue()
        let watchBox: OSAllocatedUnfairLock<DisconnectWatchState>?
        if kq >= 0 {
            _ = Darwin.fcntl(kq, F_SETFD, FD_CLOEXEC)
            let regs: [Darwin.kevent64_s] = [
                Darwin.kevent64_s(
                    ident: UInt64(UInt(clientFD)),
                    filter: Int16(EVFILT_WRITE),
                    flags: UInt16(EV_ADD | EV_CLEAR),
                    fflags: 0,
                    data: 0,
                    udata: 0,
                    ext: (0, 0)
                ),
                Darwin.kevent64_s(
                    ident: 1,
                    filter: Int16(EVFILT_USER),
                    flags: UInt16(EV_ADD | EV_CLEAR),
                    fflags: 0,
                    data: 0,
                    udata: 0,
                    ext: (0, 0)
                ),
            ]
            let regRC = regs.withUnsafeBufferPointer { buf in
                Darwin.kevent64(kq, buf.baseAddress, Int32(buf.count), nil, 0, 0, nil)
            }
            if regRC == 0 {
                let box = OSAllocatedUnfairLock(initialState: DisconnectWatchState(kqFD: kq))
                watchBox = box
                Self.disconnectWatchQueue.async {
                    while true {
                        let currentKQ = box.withLock { $0.kqFD }
                        if currentKQ < 0 { break }
                        var ev = Darwin.kevent64_s()
                        let n = Darwin.kevent64(currentKQ, nil, 0, &ev, 1, 0, nil)
                        if n < 0 {
                            if Darwin.errno == EINTR { continue }
                            break
                        }
                        if n == 0 { continue }
                        if ev.filter == Int16(EVFILT_USER) {
                            break
                        }
                        if ev.filter == Int16(EVFILT_WRITE) && (ev.flags & UInt16(EV_EOF)) != 0 {
                            rpcTask.cancel()
                            break
                        }
                    }
                    let cont = box.withLock { s -> CheckedContinuation<Void, Never>? in
                        if s.kqFD >= 0 {
                            _ = Darwin.close(s.kqFD)
                            s.kqFD = -1
                        }
                        s.finished = true
                        let c = s.continuation
                        s.continuation = nil
                        return c
                    }
                    cont?.resume()
                }
            } else {
                _ = Darwin.close(kq)
                watchBox = nil
            }
        } else {
            watchBox = nil
        }

        let (responseData, shouldStop) = await withTaskCancellationHandler {
            await rpcTask.value
        } onCancel: {
            rpcTask.cancel()
        }

        if let watchBox {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let alreadyFinished = watchBox.withLock { s -> Bool in
                    if s.finished || s.kqFD < 0 {
                        return true
                    }
                    s.continuation = cont
                    var wake = Darwin.kevent64_s(
                        ident: 1,
                        filter: Int16(EVFILT_USER),
                        flags: 0,
                        fflags: UInt32(NOTE_TRIGGER),
                        data: 0,
                        udata: 0,
                        ext: (0, 0)
                    )
                    _ = Darwin.kevent64(s.kqFD, &wake, 1, nil, 0, 0, nil)
                    return false
                }
                if alreadyFinished {
                    cont.resume()
                }
            }
        }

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
        let (listenFD, lockFD, stageLockFD) = state.withLock { s -> (Int32, Int32, Int32) in
            defer { (s.listenFD, s.lockFD, s.stageLockFD) = (-1, -1, -1) }
            return (s.listenFD, s.lockFD, s.stageLockFD)
        }
        if listenFD >= 0 {
            _ = Darwin.close(listenFD)
            _ = Darwin.unlink(socketPath)
        }
        if stageLockFD >= 0 {
            _ = daemonPosixFlock(stageLockFD, LOCK_UN)
            _ = Darwin.close(stageLockFD)
        }
        if lockFD >= 0 {
            _ = daemonPosixFlock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
        }
    }
}
