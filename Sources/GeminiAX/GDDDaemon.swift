@preconcurrency import AppKit
@preconcurrency import CoreFoundation
import Darwin
import Foundation
import GDDCore
import os

@_silgen_name("flock")
private func daemonPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public final class GDDDaemon: Sendable {
    public static let maxConcurrentClientConnections = 64
    public static let reservedControlPlaneConnections = 16
    public static let clientRequestReadTimeoutNanoseconds: UInt64 = 10_000_000_000
    public static let defaultSignalDrainTimeoutNanoseconds: UInt64 = 5_000_000_000
    public static let defaultUpgradeCheckIntervalNanoseconds: UInt64 = DaemonUpgradeWatcher.defaultCheckIntervalNanoseconds

    private static let umaskLock = NSLock()
    public let stateDir: URL?
    public let socketPath, lockPath: String
    public let manager: VirtualStageManager
    public let engine: GDDEngine
    public let enableBackgroundKeeper, autoEnsureOnStart, recoverOnStart: Bool
    public let keeperIntervalNanoseconds, upgradeCheckIntervalNanoseconds, upgradeDrainTimeoutNanoseconds: UInt64

    private struct RuntimeState {
        var lockFD: Int32 = -1, listenFD: Int32 = -1, activeClientConnections = 0
        var stopRequested = false, signalDrainStarted = false, shutdownCompleted = false, appKitRunLoopActive = false
        var keeperTask, serveTask, upgradeWatchTask: Task<Void, Never>?
    }
    private let state = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let ioQueue = DispatchQueue(label: "com.gdd.daemon.io", qos: .userInitiated, attributes: .concurrent)

    public init(
        stateDir: URL? = nil, slotsRoot: URL? = nil, socketPath: String? = nil, lockPath: String? = nil,
        manager: VirtualStageManager? = nil, engine: GDDEngine? = nil, driver: (any GeminiDriving)? = nil,
        automationState: StageAutomationState = .shared,
        upgradeWatcher: DaemonUpgradeWatcher? = DaemonUpgradeWatcher.liveForCurrentProcess(),
        enableBackgroundKeeper: Bool = true, keeperIntervalSeconds: TimeInterval = 5.0,
        autoEnsureOnStart: Bool = false, recoverOnStart: Bool = true,
        upgradeCheckIntervalNanoseconds: UInt64 = GDDDaemon.defaultUpgradeCheckIntervalNanoseconds,
        upgradeDrainTimeoutNanoseconds: UInt64 = 15_000_000_000
    ) throws {
        self.stateDir = stateDir
        self.socketPath = socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        self.lockPath = lockPath ?? GDDPaths.daemonLockPath(stateDir: stateDir)
        let mgr = manager ?? VirtualStageManager(prefsStore: StageWindowPrefsStore(stateDir: stateDir), daemonPID: Darwin.getpid())
        self.manager = mgr
        if let engine {
            self.engine = engine
        } else {
            let drv = driver ?? GeminiDriver(stageController: mgr, automationState: automationState)
            let ledger = try LedgerStore.persistent(stateDir: stateDir)
            let runsDir = stateDir?.appendingPathComponent("runs", isDirectory: true) ?? GDDPaths.defaultRunsDirectoryURL
            let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL, runsRoot: runsDir)
            self.engine = try GDDEngine(driver: drv, ledger: ledger, workspace: ws, stageController: mgr, uiActor: UIActor(), upgradeWatcher: upgradeWatcher, profileStateDir: stateDir, slotsRoot: slotsRoot, daemonPID: Darwin.getpid())
        }
        (self.enableBackgroundKeeper, self.autoEnsureOnStart, self.recoverOnStart) = (enableBackgroundKeeper, autoEnsureOnStart, recoverOnStart)
        self.keeperIntervalNanoseconds = UInt64(max(0.05, keeperIntervalSeconds) * 1_000_000_000)
        self.upgradeCheckIntervalNanoseconds = max(5_000_000, upgradeCheckIntervalNanoseconds)
        self.upgradeDrainTimeoutNanoseconds = max(50_000_000, upgradeDrainTimeoutNanoseconds)
    }

    deinit { cleanupDescriptors() }
    public var activeClientConnectionCount: Int { state.withLock { $0.activeClientConnections } }

    public static func isLockHeld(at path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path), !Security.isSymlink(path) else { return false }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        if daemonPosixFlock(fd, LOCK_EX | LOCK_NB) == 0 { _ = daemonPosixFlock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    public func requestStop() {
        let (wake, watch, keeper, serve) = state.withLock { s -> (Bool, Task<Void, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            s.stopRequested = true; defer { s.upgradeWatchTask = nil; s.keeperTask = nil }
            return (s.appKitRunLoopActive, s.upgradeWatchTask, s.keeperTask, s.serveTask)
        }
        watch?.cancel(); keeper?.cancel(); serve?.cancel()
        guard wake else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let app = NSApplication.shared; app.stop(nil)
                if let ev = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    app.postEvent(ev, atStart: true)
                }
            }
        }
    }

    private func startDaemonServices(installSignalHandlers: Bool) throws -> (signals: [any DispatchSourceSignal], startup: Task<Void, Never>?) {
        try acquireSingleInstanceLock()
        do { try bindPrivateSocket() } catch { cleanupDescriptors(); throw error }
        let signals = installSignalHandlers ? installTerminationSignalSources() : []
        if enableBackgroundKeeper {
            let intervalNs = keeperIntervalNanoseconds
            let t = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNs)
                    guard !Task.isCancelled, let self, !self.state.withLock({ $0.stopRequested }) else { return }
                    _ = await self.engine.tickBackgroundKeeper()
                }
            }
            state.withLock { $0.keeperTask = t }
        }
        if engine.upgradeWatcher != nil {
            let (intervalNs, drainNs) = (upgradeCheckIntervalNanoseconds, upgradeDrainTimeoutNanoseconds)
            let watch = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: intervalNs)
                    guard !Task.isCancelled, let self, !self.state.withLock({ $0.stopRequested }) else { return }
                    if let up = self.engine.evaluateBinaryUpgrade() {
                        StderrLog.write("Detected upgraded gdd binary (ino=\(up.ino), size=\(up.size)); draining.")
                        await self.drainAndStopDaemon(reason: "draining_for_upgrade", timeoutNanoseconds: drainNs); return
                    }
                }
            }
            state.withLock { $0.upgradeWatchTask = watch }
        }
        let startup: Task<Void, Never>? = (recoverOnStart || autoEnsureOnStart) ? Task.detached(priority: .userInitiated) { [self] in
            if self.autoEnsureOnStart {
                for attempt in 0..<5 where !Task.isCancelled && !self.state.withLock({ $0.stopRequested }) {
                    let resp = await self.manager.ensureStage(requestedWindowSize: nil)
                    if resp.ok, resp.status?.activeMode == .virtualStage {
                        if resp.status?.geminiWindowFrame != nil { _ = await self.manager.parkGeminiWindow(respectRecallHold: true) }
                        break
                    }
                    if attempt < 4 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                }
            }
            if self.recoverOnStart, !Task.isCancelled, !self.state.withLock({ $0.stopRequested }) {
                _ = await self.engine.recoverInFlightRunsOnStartup(triggerContinuation: true)
            }
        } : nil
        return (signals, startup)
    }

    public func runSynchronouslyOnMainThread(installSignalHandlers: Bool = true) throws {
        precondition(Thread.isMainThread, "GDDDaemon.runSynchronouslyOnMainThread must run on the OS main thread")
        let svc = try startDaemonServices(installSignalHandlers: installSignalHandlers)
        defer { cancelAuxiliaryTasks(); svc.signals.forEach { $0.cancel() }; cleanupDescriptors() }
        let serveTask = Task.detached(priority: .userInitiated) { [self] in await self.serveLoop(); self.requestStop() }
        state.withLock { $0.serveTask = serveTask }
        let mgr = manager
        MainActor.assumeIsolated {
            let app = NSApplication.shared; _ = app.setActivationPolicy(.prohibited)
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
            let monitor = StageEventMonitor(manager: mgr); monitor.start()
            DispatchQueue.main.async { [self] in if self.state.withLock({ $0.stopRequested }) { self.requestStop() } }
            if self.state.withLock({ s -> Bool in guard !s.stopRequested else { return false }; s.appKitRunLoopActive = true; return true }) {
                app.run(); self.state.withLock { $0.appKitRunLoopActive = false }
            }
            monitor.stop()
        }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [self] in
            svc.startup?.cancel()
            await self.drainAndStopDaemon(reason: self.engine.isDrainingForUpgrade ? "draining_for_upgrade" : "daemon_exit", timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, self.upgradeDrainTimeoutNanoseconds))
            serveTask.cancel(); await svc.startup?.value; await serveTask.value; done.signal()
        }
        _ = done.wait(timeout: .now() + .seconds(10))
    }

    public func run(installSignalHandlers: Bool = true, useAppKitRunLoop: Bool = false) async throws {
        _ = useAppKitRunLoop
        let svc = try startDaemonServices(installSignalHandlers: installSignalHandlers)
        defer { cancelAuxiliaryTasks(); svc.signals.forEach { $0.cancel() }; cleanupDescriptors() }
        await withTaskCancellationHandler { await serveLoop() } onCancel: { self.engine.beginDrainingForUpgrade(); self.requestStop() }
        svc.startup?.cancel()
        await drainAndStopDaemon(reason: engine.isDrainingForUpgrade ? "draining_for_upgrade" : "daemon_exit", timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, upgradeDrainTimeoutNanoseconds))
        await svc.startup?.value
    }

    private func cancelAuxiliaryTasks() {
        let (w, k) = state.withLock { s -> (Task<Void, Never>?, Task<Void, Never>?) in
            defer { s.upgradeWatchTask = nil; s.keeperTask = nil; s.serveTask = nil }
            return (s.upgradeWatchTask, s.keeperTask)
        }
        w?.cancel(); k?.cancel()
    }

    private func drainAndStopDaemon(reason: String, timeoutNanoseconds: UInt64) async {
        engine.beginDrainingForUpgrade()
        let keeper = state.withLock { s -> Task<Void, Never>? in defer { s.keeperTask = nil }; return s.keeperTask }
        keeper?.cancel()
        _ = await engine.waitForInFlightDrain(timeoutNanoseconds: timeoutNanoseconds)
        await keeper?.value
        _ = await performSafeShutdownOnce(reason: reason)
        engine.markStopped(); requestStop()
    }

    internal func acquireSingleInstanceLock() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: lockPath).deletingLastPathComponent())
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw VirtualStageError.daemonAlreadyRunning("Unable to open lock '\(lockPath)' (errno=\(errno)).") }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            let e = errno; _ = Darwin.close(fd); throw VirtualStageError.daemonSocketBindFailed("fchmod(0600) failed on '\(lockPath)' (errno=\(e)).")
        }
        guard daemonPosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let e = errno; _ = Darwin.close(fd); throw VirtualStageError.daemonAlreadyRunning("gdd daemon already running (lock '\(lockPath)' busy, errno=\(e)).")
        }
        _ = Darwin.ftruncate(fd, 0); _ = "\(Darwin.getpid())\n".withCString { Darwin.write(fd, $0, strlen($0)) }
        state.withLock { $0.lockFD = fd }
    }

    internal static func isUnixSocketActivelyListening(at path: String, timeoutMilliseconds: Int32 = 100) -> Bool {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK, var addr = UnixSocketIO.makeSockAddr(path: path) else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC); UnixSocketIO.setNonBlocking(fd)
        if withUnsafePointer(to: &addr, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 { return true }
        guard Darwin.errno == EINPROGRESS, UnixSocketIO.waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: DispatchTime.now().uptimeNanoseconds + UInt64(max(10, timeoutMilliseconds)) * 1_000_000) else { return false }
        var soErr: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
        return Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0
    }

    internal static func withPrivateSocketUmask<T>(_ body: () throws -> T) rethrows -> T {
        umaskLock.lock(); let prev = Darwin.umask(0o177); defer { _ = Darwin.umask(prev); umaskLock.unlock() }
        return try body()
    }

    private func bindPrivateSocket() throws {
        try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: socketPath).deletingLastPathComponent())
        if Self.isUnixSocketActivelyListening(at: socketPath) { throw VirtualStageError.daemonAlreadyRunning("Active listener already bound to '\(socketPath)'.") }
        var existing = Darwin.stat()
        if Darwin.lstat(socketPath, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFSOCK else { throw VirtualStageError.daemonSocketBindFailed("Non-socket file at '\(socketPath)'.") }
            _ = Darwin.unlink(socketPath)
        }
        guard var addr = UnixSocketIO.makeSockAddr(path: socketPath) else { throw VirtualStageError.daemonSocketBindFailed("Socket path exceeds sun_path.") }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VirtualStageError.daemonSocketBindFailed("socket(AF_UNIX) failed (errno=\(errno)).") }
        var bound = false, ok = false
        defer { if !ok { _ = Darwin.close(fd); if bound { _ = Darwin.unlink(socketPath) } } }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC); _ = Darwin.fchmod(fd, 0o600)
        let bindRC = Self.withPrivateSocketUmask {
            withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        }
        guard bindRC == 0 else { throw VirtualStageError.daemonSocketBindFailed("bind('\(socketPath)') failed (errno=\(errno)).") }
        bound = true
        guard Darwin.chmod(socketPath, 0o600) == 0, Darwin.listen(fd, Int32(Self.maxConcurrentClientConnections)) == 0 else {
            throw VirtualStageError.daemonSocketBindFailed("chmod/listen failed on '\(socketPath)' (errno=\(errno)).")
        }
        UnixSocketIO.setNonBlocking(fd); ok = true; state.withLock { $0.listenFD = fd }
    }

    internal func handleTerminationSignal(_ sig: Int32) async {
        guard state.withLock({ s -> Bool in if s.signalDrainStarted { return false }; s.signalDrainStarted = true; return true }) else { return }
        await drainAndStopDaemon(reason: "signal_\(sig)", timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, upgradeDrainTimeoutNanoseconds))
    }

    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        Darwin.signal(SIGHUP, SIG_IGN)
        let q = DispatchQueue(label: "com.gdd.daemon.signals", qos: .userInitiated)
        return [SIGTERM, SIGINT].map { sig in
            Darwin.signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
            src.setEventHandler { [weak self] in guard let self else { return }; Task.detached(priority: .userInitiated) { await self.handleTerminationSignal(sig) } }
            src.resume(); return src
        }
    }

    private static func isLongBlockingWaitFrame(_ slice: Data) -> Bool {
        guard !slice.isEmpty, let req = try? JSONDecoder().decode(DaemonRPCRequest.self, from: slice) else { return false }
        switch req.method {
        case .dispatch: return !((req.arguments?.objectValue?["detach"]?.boolValue ?? req.arguments?.objectValue?["no_wait"]?.boolValue) ?? false)
        case .continueTool: return ["wait", "reply", "approve", "resume"].contains((req.arguments?.objectValue?["action"]?.stringValue ?? "wait").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        default: return false
        }
    }

    private func serveLoop() async {
        await withTaskGroup(of: Void.self) { group in
            while !Task.isCancelled {
                while state.withLock({ !$0.stopRequested && $0.activeClientConnections >= Self.maxConcurrentClientConnections }) {
                    if Task.isCancelled { break }
                    if await group.next() == nil { break }
                }
                let snap = state.withLock { (stop: $0.stopRequested, fd: $0.listenFD) }
                if snap.stop || snap.fd < 0 || Task.isCancelled { break }
                let clientFD = await runOnIOQueue { () -> Int32 in
                    var pfd = pollfd(fd: snap.fd, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&pfd, 1, 80) > 0, (pfd.revents & Int16(POLLIN)) != 0 else { return -1 }
                    var storage = sockaddr_storage(), len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                    let acc = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(snap.fd, $0, &len) } }
                    if acc >= 0 { _ = Darwin.fcntl(acc, F_SETFD, FD_CLOEXEC) }
                    return acc
                }
                if clientFD >= 0 {
                    state.withLock { $0.activeClientConnections += 1 }
                    group.addTask { [self] in
                        defer { self.state.withLock { $0.activeClientConnections = max(0, $0.activeClientConnections - 1) } }
                        await self.handleClientConnection(clientFD: clientFD)
                    }
                }
            }
            group.cancelAll(); await group.waitForAll()
        }
    }

    internal func handleClientConnection(clientFD: Int32) async {
        defer { _ = Darwin.close(clientFD) }
        UnixSocketIO.setNonBlocking(clientFD)
        let readNs = Self.clientRequestReadTimeoutNanoseconds
        let lineSlice = await runOnIOQueue { DaemonClient.readLargeLineFrame(from: clientFD, deadlineNs: DispatchTime.now().uptimeNanoseconds + readNs) ?? Data() }

        if state.withLock({ $0.activeClientConnections }) > max(4, Self.maxConcurrentClientConnections - Self.reservedControlPlaneConnections),
           Self.isLongBlockingWaitFrame(lineSlice), let req = try? JSONDecoder().decode(DaemonRPCRequest.self, from: lineSlice),
           let busy = try? JSONEncoder().encode(DaemonRPCResponse(requestId: req.requestId, ok: false, lifecycleState: engine.lifecycleState, errorCode: "DAEMON_WAIT_POOL_SATURATED", errorMessage: "Too many concurrent blocking waits.")) {
            await runOnIOQueue { _ = UnixSocketIO.writeLineFrame(busy, to: clientFD, deadlineNs: DispatchTime.now().uptimeNanoseconds + 2_000_000_000) }
            return
        }

        let rpcTask = Task { () -> (Data, Bool) in await self.engine.handleWireFrame(lineSlice) }
        let stopWatch = armDisconnectWatch(clientFD: clientFD, rpcTask: rpcTask)
        let (responseData, shouldStop) = await withTaskCancellationHandler { await rpcTask.value } onCancel: { rpcTask.cancel() }
        stopWatch?()

        if shouldStop {
            let keeper = state.withLock { s -> Task<Void, Never>? in s.shutdownCompleted = true; defer { s.keeperTask = nil }; return s.keeperTask }
            keeper?.cancel(); await keeper?.value
        }
        await runOnIOQueue { _ = UnixSocketIO.writeLineFrame(responseData, to: clientFD, deadlineNs: DispatchTime.now().uptimeNanoseconds + 5_000_000_000) }
        if shouldStop { requestStop() }
    }

    private func armDisconnectWatch(clientFD: Int32, rpcTask: Task<(Data, Bool), Never>) -> (@Sendable () -> Void)? {
        let kq = Darwin.kqueue()
        guard kq >= 0 else { return nil }
        _ = Darwin.fcntl(kq, F_SETFD, FD_CLOEXEC)
        let regs = [
            Darwin.kevent64_s(ident: UInt64(UInt(clientFD)), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: 0, ext: (0, 0)),
            Darwin.kevent64_s(ident: 1, filter: Int16(EVFILT_USER), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: 0, ext: (0, 0)),
        ]
        guard regs.withUnsafeBufferPointer({ Darwin.kevent64(kq, $0.baseAddress, Int32($0.count), nil, 0, 0, nil) }) == 0 else { _ = Darwin.close(kq); return nil }
        let doneSem = DispatchSemaphore(value: 0)
        let stopped = OSAllocatedUnfairLock(initialState: false)
        ioQueue.async {
            defer { _ = Darwin.close(kq); doneSem.signal() }
            while !stopped.withLock({ $0 }) {
                var ev = Darwin.kevent64_s()
                let n = Darwin.kevent64(kq, nil, 0, &ev, 1, 0, nil)
                if n < 0 { if Darwin.errno == EINTR { continue }; break }
                if n > 0 && ev.filter == Int16(EVFILT_USER) { break }
                if n > 0 && ev.filter == Int16(EVFILT_WRITE) && (ev.flags & UInt16(EV_EOF)) != 0 { rpcTask.cancel(); break }
            }
        }
        return {
            guard stopped.withLock({ s -> Bool in if s { return false }; s = true; return true }) else { return }
            var wake = Darwin.kevent64_s(ident: 1, filter: Int16(EVFILT_USER), flags: 0, fflags: UInt32(NOTE_TRIGGER), data: 0, udata: 0, ext: (0, 0))
            _ = Darwin.kevent64(kq, &wake, 1, nil, 0, 0, nil)
            doneSem.wait()
        }
    }

    private func runOnIOQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in ioQueue.async { cont.resume(returning: work()) } }
    }
    @discardableResult
    internal func performSafeShutdownOnce(reason: String) async -> StageOutcome {
        let done = state.withLock { s -> Bool in if s.shutdownCompleted { return true }; s.shutdownCompleted = true; return false }
        return done ? StageOutcome(ok: true, status: await manager.statusSnapshot(daemonRunning: false), message: "Virtual stage already shut down.") : await manager.shutdown(reason: reason)
    }
    internal func cleanupDescriptors() {
        let (lfd, kfd) = state.withLock { s -> (Int32, Int32) in defer { (s.listenFD, s.lockFD) = (-1, -1) }; return (s.listenFD, s.lockFD) }
        if lfd >= 0 { _ = Darwin.close(lfd); _ = Darwin.unlink(socketPath) }
        if kfd >= 0 { _ = daemonPosixFlock(kfd, LOCK_UN); _ = Darwin.close(kfd) }
    }
}
