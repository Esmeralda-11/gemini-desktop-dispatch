@preconcurrency import AppKit
@preconcurrency import CoreFoundation
import Darwin
import Foundation
import GDDCore
import os

@_silgen_name("flock")
private func daemonPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum GDDDaemonError: Error, LocalizedError, Sendable, Equatable {
    case daemonAlreadyRunning(String)
    case daemonSocketBindFailed(String)

    public var errorDescription: String? {
        switch self {
        case .daemonAlreadyRunning(let m), .daemonSocketBindFailed(let m): m
        }
    }
}

/// Unified macOS single-instance resident daemon hosting `GDDEngine` + `VirtualStageManager`
/// over a private `0600` `AF_UNIX` socket (`gdd.sock`) with bidirectional `getpeereid` UID auth,
/// bounded connection/wait pools (`64` total / `16` reserved control-plane), and `kqueue` disconnect cancel.
public final class GDDDaemon: Sendable {
    public static let maxConcurrentClientConnections = 64
    public static let reservedControlPlaneConnections = 16
    public static let maxConcurrentBlockingWaits = max(
        4, maxConcurrentClientConnections - reservedControlPlaneConnections)
    public static let clientRequestReadTimeoutNanoseconds: UInt64 = 10_000_000_000
    public static let defaultSignalDrainTimeoutNanoseconds: UInt64 = 5_000_000_000
    public static let defaultUpgradeCheckIntervalNanoseconds: UInt64 = DaemonUpgradeWatcher
        .defaultCheckIntervalNanoseconds

    public let stateDir: URL?
    public let socketPath: String
    public let lockPath: String
    public let manager: VirtualStageManager
    public let engine: GDDEngine
    public let automationState: StageAutomationState
    public let powerController: PowerAssertionController
    public let enableBackgroundKeeper: Bool
    public let autoEnsureOnStart: Bool
    public let recoverOnStart: Bool
    public let keeperIntervalNanoseconds: UInt64
    public let upgradeCheckIntervalNanoseconds: UInt64
    public let upgradeDrainTimeoutNanoseconds: UInt64

    private struct RuntimeState {
        var lockFD: Int32 = -1
        var listenFD: Int32 = -1
        var listenSource: (any DispatchSourceRead)?
        var listenSourceSuspended = true
        var listenWaiter: CheckedContinuation<Void, Never>?
        var listenReady = false
        var disconnectKq: Int32 = -1
        var nextDisconnectGen: UInt64 = 1
        var disconnectSource: (any DispatchSourceRead)?
        var disconnectTasks: [Int32: (gen: UInt64, task: Task<(Data, Bool), Never>)] = [:]
        var activeClientConnections = 0
        var activeBlockingWaits = 0
        var activeWorkloadRPCs = 0
        var unreapedServeTasks = 0
        var stopRequested = false
        var signalDrainStarted = false
        var shutdownCompleted = false
        var appKitRunLoopActive = false
        var keeperWakePending = false
        var keeperTask: Task<Void, Never>?
        var keeperSleepTask: Task<Void, Never>?
        var serveTask: Task<Void, Never>?
        var upgradeWatchTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())
    private let eventQueue = DispatchQueue(label: "com.gdd.daemon.events", qos: .userInitiated)

    public init(
        stateDir: URL? = nil, slotsRoot: URL? = nil, socketPath: String? = nil, lockPath: String? = nil,
        manager: VirtualStageManager? = nil, engine: GDDEngine? = nil, driver: (any GeminiDriving)? = nil,
        automationState: StageAutomationState = .shared, powerController: PowerAssertionController? = nil,
        upgradeWatcher: DaemonUpgradeWatcher? = DaemonUpgradeWatcher.liveForCurrentProcess(),
        enableBackgroundKeeper: Bool = true, keeperIntervalSeconds: TimeInterval = 5.0,
        autoEnsureOnStart: Bool = false, recoverOnStart: Bool = true,
        upgradeCheckIntervalNanoseconds: UInt64 = GDDDaemon.defaultUpgradeCheckIntervalNanoseconds,
        upgradeDrainTimeoutNanoseconds: UInt64 = 15_000_000_000
    ) throws {
        self.stateDir = stateDir
        self.socketPath = socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        self.lockPath = lockPath ?? GDDPaths.daemonLockPath(stateDir: stateDir)
        self.automationState = automationState
        let stagePrefsStore = StageUserPrefsStore(stateDir: stateDir)
        let mgr =
            manager
            ?? VirtualStageManager(
                prefsStore: StageWindowPrefsStore(stateDir: stateDir), stagePrefsStore: stagePrefsStore,
                automationState: automationState, daemonPID: Darwin.getpid())
        self.manager = mgr
        self.powerController = powerController ?? PowerAssertionController()
        let resolvedEngine: GDDEngine
        if let engine {
            resolvedEngine = engine
        } else {
            let ledger = try LedgerStore.persistent(stateDir: stateDir)
            let ws = WorkspaceEngine(
                ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL,
                runsRoot: stateDir?.appendingPathComponent("runs", isDirectory: true)
                    ?? GDDPaths.defaultRunsDirectoryURL)
            resolvedEngine = try GDDEngine(
                driver: driver
                    ?? GeminiDriver(
                        stageController: mgr, stagePrefsStore: stagePrefsStore, automationState: automationState),
                ledger: ledger, workspace: ws, stageController: mgr, uiActor: UIActor(),
                automationState: automationState, upgradeWatcher: upgradeWatcher,
                profileStateDir: stateDir, slotsRoot: slotsRoot, daemonPID: Darwin.getpid())
        }
        self.engine = resolvedEngine
        self.enableBackgroundKeeper = enableBackgroundKeeper
        self.autoEnsureOnStart = autoEnsureOnStart
        self.recoverOnStart = recoverOnStart
        self.keeperIntervalNanoseconds = UInt64(max(0.05, keeperIntervalSeconds) * 1_000_000_000)
        self.upgradeCheckIntervalNanoseconds = max(5_000_000, upgradeCheckIntervalNanoseconds)
        self.upgradeDrainTimeoutNanoseconds = max(50_000_000, upgradeDrainTimeoutNanoseconds)
        let pwr = self.powerController
        mgr.setOnSystemSleepFrozenChanged { pwr.setSystemSleepFrozen($0) }
        mgr.setHasPendingApprovalProvider { [weak resolvedEngine] in
            resolvedEngine?.executor.pipeline.ledger.hasPendingApprovalRuns() ?? false
        }
        mgr.setActiveRenderDemandProvider { [weak resolvedEngine] in
            guard let resolvedEngine else { return false }
            let counts = resolvedEngine.executor.pipeline.ledger.activeRunningAndQueuedCounts()
            return (counts.running + counts.queued + resolvedEngine.activeWaiterCount) > 0
        }
        mgr.setOnWakeHeadlessSettled { [weak self] in self?.wakeKeeperImmediately() }
        self.engine.executor.pipeline.setOnQueueEnqueued { [weak self] in
            self?.syncPowerAndWorkloadAssertions()
            self?.wakeKeeperImmediately()
        }
    }

    deinit {
        powerController.shutdown()
        cleanupDescriptors()
    }

    public var activeClientConnectionCount: Int { state.withLock { $0.activeClientConnections } }
    internal var unreapedServeTaskCountForTesting: Int { state.withLock { $0.unreapedServeTasks } }

    private static func classifyRPCRequest(_ req: DaemonRPCRequest?) -> (isLongWait: Bool, isWorkload: Bool) {
        guard let req else { return (false, false) }
        let isWorkload: Bool =
            switch req.method {
            case .dispatch, .continueTool, .gc: true
            case .ping, .health, .stage, .inspect, .shutdown: false
            }
        let obj = req.arguments?.objectValue ?? [:]
        let detach = (obj["detach"]?.boolValue == true)
        let isLongWait: Bool
        switch req.method {
        case .dispatch:
            isLongWait = !detach
        case .continueTool:
            let act = ToolExecutor.resolveEffectiveContinueAction(args: obj)
            if ["wait", "tick", "harvest"].contains(act) {
                isLongWait = true
            } else if ["reply", "approve", "resume"].contains(act) {
                isLongWait = !detach
            } else {
                isLongWait = false
            }
        default:
            isLongWait = false
        }
        return (isLongWait, isWorkload)
    }

    internal func currentInFlightWorkloadCount() -> Int {
        let counts = engine.executor.pipeline.ledger.activeRunningAndQueuedCounts()
        return counts.running + counts.queued + engine.activeWaiterCount + state.withLock { $0.activeWorkloadRPCs }
    }

    internal func syncPowerAndWorkloadAssertions() {
        powerController.setSystemSleepFrozen(manager.isFrozenBySystemSleepOrScreenLock)
        let count = currentInFlightWorkloadCount()
        manager.setObservedWorkloadCount(count)
        powerController.syncInFlightWorkloadCount(count)
    }

    public func requestStop() {
        let (wake, tasks, waiter) = state.withLock {
            s -> (Bool, [Task<Void, Never>], CheckedContinuation<Void, Never>?) in
            s.stopRequested = true
            let list = [s.upgradeWatchTask, s.keeperSleepTask, s.keeperTask, s.serveTask].compactMap { $0 }
            s.upgradeWatchTask = nil
            s.keeperTask = nil
            s.keeperSleepTask = nil
            let cont = s.listenWaiter
            s.listenWaiter = nil
            return (s.appKitRunLoopActive, list, cont)
        }
        waiter?.resume()
        tasks.forEach { $0.cancel() }
        guard wake else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                NSApplication.shared.stop(nil)
                if let ev = NSEvent.otherEvent(
                    with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
                {
                    NSApplication.shared.postEvent(ev, atStart: true)
                }
            }
        }
    }

    public func wakeKeeperImmediately() {
        state.withLock { s -> Task<Void, Never>? in
            if let active = s.keeperSleepTask {
                s.keeperSleepTask = nil
                return active
            }
            s.keeperWakePending = true
            return nil
        }?.cancel()
    }

    private func sleepOrWakeKeeper(nanoseconds: UInt64) async {
        let alreadyPending = state.withLock { s -> Bool in
            guard s.keeperWakePending else { return false }
            s.keeperWakePending = false
            return true
        }
        if alreadyPending { return }
        let sleeper = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: nanoseconds) }
        let cancelledEarly = state.withLock { s -> Bool in
            if s.keeperWakePending || s.stopRequested {
                s.keeperWakePending = false
                return true
            }
            s.keeperSleepTask = sleeper
            return false
        }
        if cancelledEarly {
            sleeper.cancel()
            return
        }
        await withTaskCancellationHandler { await sleeper.value } onCancel: { sleeper.cancel() }
        state.withLock {
            $0.keeperSleepTask = nil
            $0.keeperWakePending = false
        }
    }

    private func spawnPeriodicTask(
        intervalNs: UInt64, step: @escaping @Sendable (GDDDaemon) async -> Bool
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self, !self.state.withLock({ $0.stopRequested }) else { return }
                if await step(self) { return }
            }
        }
    }

    private func spawnWakeableKeeperTask(intervalNs: UInt64) -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sleepOrWakeKeeper(nanoseconds: intervalNs)
                guard !Task.isCancelled, !self.state.withLock({ $0.stopRequested }) else { return }
                self.syncPowerAndWorkloadAssertions()
                _ = await self.engine.tickBackgroundKeeper()
                self.syncPowerAndWorkloadAssertions()
                _ = await self.manager.reclaimHeadlessCanvasIfIdle()
                _ = await self.manager.summonIfFrontmostAndParkedWhileIdle(source: "foreground_parked_keeper")
            }
        }
    }

    private func startDaemonServices(installSignalHandlers: Bool) throws -> (
        signals: [any DispatchSourceSignal], startup: Task<Void, Never>?
    ) {
        try acquireSingleInstanceLock()
        if recoverOnStart { engine.seedInFlightStateBeforeServing() }
        do { try bindPrivateSocket() } catch {
            cleanupDescriptors()
            throw error
        }
        syncPowerAndWorkloadAssertions()
        let signals = installSignalHandlers ? installTerminationSignalSources() : []
        let keeper = enableBackgroundKeeper ? spawnWakeableKeeperTask(intervalNs: keeperIntervalNanoseconds) : nil
        let drainNs = upgradeDrainTimeoutNanoseconds
        let watch =
            (engine.upgradeWatcher != nil)
            ? spawnPeriodicTask(intervalNs: upgradeCheckIntervalNanoseconds) { d in
                guard let up = d.engine.evaluateBinaryUpgrade() else { return false }
                StderrLog.write("Detected upgraded gdd binary (ino=\(up.ino), size=\(up.size)), draining.")
                await d.drainAndStopDaemon(
                    forUpgrade: true, reason: "draining_for_upgrade", timeoutNanoseconds: drainNs)
                return true
            } : nil
        state.withLock {
            $0.keeperTask = keeper
            $0.upgradeWatchTask = watch
        }
        let startup: Task<Void, Never>? =
            (recoverOnStart || autoEnsureOnStart)
            ? Task.detached(priority: .userInitiated) { [self] in
                if self.recoverOnStart, !Task.isCancelled, !self.state.withLock({ $0.stopRequested }) {
                    _ = await self.engine.recoverInFlightRunsOnStartup(triggerContinuation: true)
                    self.syncPowerAndWorkloadAssertions()
                }
                guard self.autoEnsureOnStart, !(await self.manager.isBackendDisabledByPrefs()) else { return }
                for attempt in 0..<5
                where !Task.isCancelled && !self.state.withLock({ $0.stopRequested }) {
                    if await self.manager.isBackendDisabledByPrefs() { break }
                    let cap = SessionExecutionCapability(readiness: await self.manager.sessionReadiness())
                    if !cap.allowsDisplayTopologyMutation { break }
                    let isHeadless = StageTopologyPlanner.isHeadlessEnvironment(
                        displays: self.manager.displayController.onlineDisplays(),
                        ownedStageIDs: self.manager.currentOwnedStageDisplayIDs)
                    if isHeadless && self.currentInFlightWorkloadCount() == 0 { break }
                    let resp = await self.manager.ensureStage(requestedWindowSize: nil)
                    if resp.ok, resp.status?.activeMode == .virtualStage {
                        if resp.status?.geminiWindowFrame != nil {
                            _ = await self.manager.parkGeminiWindow(respectRecallHold: true)
                        }
                        break
                    }
                    if attempt < 4 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                }
            } : nil
        return (signals, startup)
    }

    private func teardownServices(_ signals: [any DispatchSourceSignal]) {
        state.withLock { s -> [Task<Void, Never>] in
            let tasks = [s.upgradeWatchTask, s.keeperTask].compactMap { $0 }
            s.upgradeWatchTask = nil
            s.keeperTask = nil
            s.serveTask = nil
            return tasks
        }.forEach { $0.cancel() }
        signals.forEach { $0.cancel() }
        powerController.shutdown()
        cleanupDescriptors()
    }

    private func finishDaemonServices(startup: Task<Void, Never>?, serveTask: Task<Void, Never>? = nil) async {
        startup?.cancel()
        let upg = engine.isDrainingForUpgrade
        await drainAndStopDaemon(
            forUpgrade: upg, reason: upg ? "draining_for_upgrade" : "daemon_exit",
            timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, upgradeDrainTimeoutNanoseconds))
        serveTask?.cancel()
        await startup?.value
        await serveTask?.value
    }

    public func runSynchronouslyOnMainThread(installSignalHandlers: Bool = true) throws {
        precondition(Thread.isMainThread, "GDDDaemon.runSynchronouslyOnMainThread must run on the OS main thread")
        let svc = try startDaemonServices(installSignalHandlers: installSignalHandlers)
        defer { teardownServices(svc.signals) }
        let serveTask = Task.detached(priority: .userInitiated) { [self] in
            await self.serveLoop()
            self.requestStop()
        }
        state.withLock { $0.serveTask = serveTask }
        let mgr = manager
        let autoState = automationState
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            _ = app.setActivationPolicy(.accessory)
            LiveGeminiWindowPositioner.refreshCachedVisibleMainFrameOnMainThread()
            LiveSystemDisplayController.refreshCachedScreenNamesOnMainThread()
            let monitor = StageEventMonitor(
                manager: mgr, automationState: autoState,
                onSessionWakeOrUnlock: { [weak self] _ in self?.wakeKeeperImmediately() })
            monitor.start()
            DispatchQueue.main.async { [self] in
                if self.state.withLock({ $0.stopRequested }) { self.requestStop() }
            }
            if self.state.withLock({ s -> Bool in
                guard !s.stopRequested else { return false }
                s.appKitRunLoopActive = true
                return true
            }) {
                app.run()
                self.state.withLock { $0.appKitRunLoopActive = false }
            }
            monitor.stop()
        }
        let finished = OSAllocatedUnfairLock(initialState: false)
        Task.detached(priority: .userInitiated) { [self] in
            await self.finishDaemonServices(startup: svc.startup, serveTask: serveTask)
            finished.withLock { $0 = true }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        let dl = DispatchTime.nowNs + 10_000_000_000
        while !finished.withLock({ $0 }) && DispatchTime.nowNs < dl {
            _ = CFRunLoopRunInMode(.defaultMode, 0.02, true)
        }
    }

    public func run(installSignalHandlers: Bool = true) async throws {
        let svc = try startDaemonServices(installSignalHandlers: installSignalHandlers)
        defer { teardownServices(svc.signals) }
        let serveTask = Task { [self] in await self.serveLoop() }
        state.withLock { $0.serveTask = serveTask }
        await withTaskCancellationHandler {
            await serveTask.value
        } onCancel: {
            serveTask.cancel()
            self.engine.beginDraining(forUpgrade: false)
            self.requestStop()
        }
        await finishDaemonServices(startup: svc.startup, serveTask: serveTask)
    }

    private func drainAndStopDaemon(forUpgrade: Bool, reason: String, timeoutNanoseconds: UInt64) async {
        engine.beginDraining(forUpgrade: forUpgrade)
        let keeper = state.withLock { s -> Task<Void, Never>? in
            defer { s.keeperTask = nil }
            return s.keeperTask
        }
        keeper?.cancel()
        _ = await engine.waitForInFlightDrain(timeoutNanoseconds: timeoutNanoseconds)
        await keeper?.value
        _ = await performSafeShutdownOnce(reason: reason)
        powerController.shutdown()
        engine.markStopped()
        requestStop()
    }

    internal func acquireSingleInstanceLock() throws {
        try GDDPaths.ensurePrivateDirectory(lockPath.fileURL.deletingLastPathComponent())
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw GDDDaemonError.daemonAlreadyRunning("Unable to open lock '\(lockPath)' (errno=\(errno)).")
        }
        var locked = false
        defer { if !locked { _ = Darwin.close(fd) } }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            throw GDDDaemonError.daemonSocketBindFailed("fchmod(0600) failed on '\(lockPath)' (errno=\(errno)).")
        }
        guard daemonPosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw GDDDaemonError.daemonAlreadyRunning(
                "gdd daemon already running (lock '\(lockPath)' busy, errno=\(errno)).")
        }
        _ = Darwin.ftruncate(fd, 0)
        _ = "\(Darwin.getpid())\n".withCString { Darwin.write(fd, $0, strlen($0)) }
        locked = true
        state.withLock { $0.lockFD = fd }
    }

    private func bindPrivateSocket() throws {
        try GDDPaths.ensurePrivateDirectory(socketPath.fileURL.deletingLastPathComponent())
        var existing = Darwin.stat()
        if Darwin.lstat(socketPath, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFSOCK else {
                throw GDDDaemonError.daemonSocketBindFailed("Non-socket file at '\(socketPath)'.")
            }
            _ = Darwin.unlink(socketPath)
        }
        guard var addr = UnixSocketIO.makeSockAddr(path: socketPath) else {
            throw GDDDaemonError.daemonSocketBindFailed("Socket path exceeds sun_path.")
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw GDDDaemonError.daemonSocketBindFailed("socket(AF_UNIX) failed (errno=\(errno)).")
        }
        var bound = false
        var ok = false
        defer {
            if !ok {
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
            throw GDDDaemonError.daemonSocketBindFailed("bind('\(socketPath)') failed (errno=\(errno)).")
        }
        bound = true
        guard Darwin.chmod(socketPath, 0o600) == 0,
            Darwin.listen(fd, Int32(Self.maxConcurrentClientConnections)) == 0
        else {
            throw GDDDaemonError.daemonSocketBindFailed("chmod/listen failed on '\(socketPath)' (errno=\(errno)).")
        }
        UnixSocketIO.setNonBlocking(fd)
        ok = true
        state.withLock { $0.listenFD = fd }
    }

    private func ensureDisconnectMultiplexer() -> Int32 {
        let existing = state.withLock { $0.disconnectKq }
        if existing >= 0 { return existing }
        let kq = Darwin.kqueue()
        guard kq >= 0 else { return -1 }
        _ = Darwin.fcntl(kq, F_SETFD, FD_CLOEXEC)
        let src = DispatchSource.makeReadSource(fileDescriptor: kq, queue: eventQueue)
        src.setEventHandler { [weak self] in
            var ev = Darwin.kevent64_s()
            var ts = Darwin.timespec(tv_sec: 0, tv_nsec: 0)
            while Darwin.kevent64(kq, nil, 0, &ev, 1, 0, &ts) > 0 {
                if ev.filter == Int16(EVFILT_WRITE), (ev.flags & UInt16(EV_EOF)) != 0 {
                    self?.cancelDisconnectTaskIfMatching(
                        fd: Int32(truncatingIfNeeded: ev.ident), generation: ev.udata)
                }
            }
        }
        src.setCancelHandler { _ = Darwin.close(kq) }
        src.resume()
        let winner = state.withLock { s -> Int32 in
            if s.disconnectKq >= 0 { return s.disconnectKq }
            s.disconnectKq = kq
            s.disconnectSource = src
            return kq
        }
        if winner != kq { src.cancel() }
        return winner
    }

    internal func cancelDisconnectTaskIfMatching(fd: Int32, generation: UInt64) {
        state.withLock { s -> Task<(Data, Bool), Never>? in
            guard s.disconnectTasks[fd]?.gen == generation else { return nil }
            return s.disconnectTasks.removeValue(forKey: fd)?.task
        }?.cancel()
    }

    internal func registerDisconnectWatch(
        clientFD: Int32, rpcTask: Task<(Data, Bool), Never>, installKevent: Bool = true
    ) -> UInt64 {
        guard !state.withLock({ $0.stopRequested }) else { return 0 }
        let kq = installKevent ? ensureDisconnectMultiplexer() : -1
        if installKevent && kq < 0 { return 0 }
        let gen = state.withLock { s -> UInt64 in
            let g = s.nextDisconnectGen
            s.nextDisconnectGen = (g == UInt64.max) ? 1 : (g + 1)
            s.disconnectTasks[clientFD] = (g, rpcTask)
            return g
        }
        if installKevent {
            var addEv = Darwin.kevent64_s(
                ident: UInt64(UInt(clientFD)), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: 0, data: 0, udata: gen, ext: (0, 0))
            var ts = Darwin.timespec(tv_sec: 0, tv_nsec: 0)
            _ = Darwin.kevent64(kq, &addEv, 1, nil, 0, 0, &ts)
        }
        return gen
    }

    internal func handleTerminationSignal(_ sig: Int32) async {
        guard state.withLock({ s -> Bool in
            guard !s.signalDrainStarted else { return false }
            s.signalDrainStarted = true
            return true
        }) else { return }
        await drainAndStopDaemon(
            forUpgrade: false, reason: "signal_\(sig)",
            timeoutNanoseconds: min(Self.defaultSignalDrainTimeoutNanoseconds, upgradeDrainTimeoutNanoseconds))
    }

    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        Darwin.signal(SIGHUP, SIG_IGN)
        let q = DispatchQueue(label: "com.gdd.daemon.signals", qos: .userInitiated)
        return [SIGTERM, SIGINT].map { sig in
            Darwin.signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
            src.setEventHandler { [weak self] in
                if let self { Task.detached(priority: .userInitiated) { await self.handleTerminationSignal(sig) } }
            }
            src.resume()
            return src
        }
    }

    private func signalListenWaiter() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if let cont = s.listenWaiter {
                s.listenWaiter = nil
                return cont
            }
            s.listenReady = true
            return nil
        }
        waiter?.resume()
    }

    private func ensureListenSource(listenFD: Int32) {
        let needsCreate = state.withLock {
            $0.listenSource == nil && !$0.stopRequested && $0.listenFD == listenFD && listenFD >= 0
        }
        guard needsCreate else { return }
        let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: eventQueue)
        src.setEventHandler { [weak self] in
            let waiter = self?.state.withLock { s -> CheckedContinuation<Void, Never>? in
                if let active = s.listenSource, !s.listenSourceSuspended {
                    s.listenSourceSuspended = true
                    active.suspend()
                }
                if let cont = s.listenWaiter {
                    s.listenWaiter = nil
                    return cont
                }
                s.listenReady = true
                return nil
            }
            waiter?.resume()
        }
        let installed = state.withLock { s -> Bool in
            guard s.listenSource == nil, !s.stopRequested, s.listenFD == listenFD else { return false }
            src.setCancelHandler { _ = Darwin.close(listenFD) }
            s.listenSource = src
            s.listenSourceSuspended = true
            return true
        }
        if !installed {
            src.resume()
            src.cancel()
        }
    }

    private func waitForListenWake(listenFD: Int32) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let shouldResume = state.withLock { s -> Bool in
                    if s.stopRequested || s.listenFD != listenFD || s.listenFD < 0
                        || s.unreapedServeTasks > s.activeClientConnections || s.listenReady
                        || Task.isCancelled
                    {
                        s.listenReady = false
                        return true
                    }
                    s.listenWaiter = cont
                    if let src = s.listenSource, s.listenSourceSuspended {
                        s.listenSourceSuspended = false
                        src.resume()
                    }
                    return false
                }
                if shouldResume { cont.resume() }
            }
        } onCancel: {
            self.signalListenWaiter()
        }
    }

    private func acceptNextClient(listenFD: Int32) async -> Int32 {
        ensureListenSource(listenFD: listenFD)
        while !Task.isCancelled
            && !state.withLock({
                $0.stopRequested || $0.listenFD < 0 || $0.unreapedServeTasks > $0.activeClientConnections
            })
        {
            var storage = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let acc = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listenFD, $0, &len) }
            }
            if acc >= 0 {
                _ = Darwin.fcntl(acc, F_SETFD, FD_CLOEXEC)
                return acc
            }
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EWOULDBLOCK else { return -1 }
            await waitForListenWake(listenFD: listenFD)
        }
        return -1
    }

    internal func serveLoop(acceptOverride: (@Sendable () async -> Int32)? = nil) async {
        await withTaskGroup(of: Void.self) { group in
            var unreapedTasks = 0
            while !Task.isCancelled {
                while !Task.isCancelled,
                    state.withLock({ [unreapedTasks] in
                        !$0.stopRequested
                            && (unreapedTasks > $0.activeClientConnections
                                || $0.activeClientConnections >= Self.maxConcurrentClientConnections)
                    })
                {
                    guard await group.next() != nil else { break }
                    unreapedTasks = max(0, unreapedTasks - 1)
                    state.withLock { [unreapedTasks] in $0.unreapedServeTasks = unreapedTasks }
                }
                let snap = state.withLock { (stop: $0.stopRequested, fd: $0.listenFD) }
                if snap.stop || (acceptOverride == nil && snap.fd < 0) || Task.isCancelled { break }
                let clientFD =
                    if let acceptOverride { await acceptOverride() }
                    else { await acceptNextClient(listenFD: snap.fd) }
                if clientFD >= 0 {
                    unreapedTasks += 1
                    state.withLock { [unreapedTasks] in
                        $0.activeClientConnections += 1
                        $0.unreapedServeTasks = unreapedTasks
                    }
                    group.addTask { [self] in
                        defer {
                            let waiter = self.state.withLock { s -> CheckedContinuation<Void, Never>? in
                                s.activeClientConnections = max(0, s.activeClientConnections - 1)
                                if let cont = s.listenWaiter {
                                    s.listenWaiter = nil
                                    return cont
                                }
                                return nil
                            }
                            waiter?.resume()
                        }
                        await self.handleClientConnection(clientFD: clientFD)
                    }
                }
            }
            group.cancelAll()
            await group.waitForAll()
            state.withLock { $0.unreapedServeTasks = 0 }
        }
    }

    internal func handleClientConnection(clientFD: Int32) async {
        defer { _ = Darwin.close(clientFD) }
        guard UnixSocketIO.verifyPeerUID(clientFD, expectedUID: Darwin.getuid()) else {
            StderrLog.write("Rejected unauthorized peer connection on gdd.sock.")
            return
        }
        UnixSocketIO.setNonBlocking(clientFD)
        let readMs = Int32(min(UInt64(Int32.max), Self.clientRequestReadTimeoutNanoseconds / 1_000_000))
        guard
            case .frame(let lineSlice) = await UnixSocketIO.readLineFrameAsync(
                from: clientFD, maxBytes: DaemonClient.maxPayloadBytes,
                timeoutMilliseconds: readMs, queue: eventQueue),
            !lineSlice.isEmpty
        else { return }
        let decodedReq = try? JSONDecoder().decode(DaemonRPCRequest.self, from: lineSlice)
        let rpcKind = Self.classifyRPCRequest(decodedReq)
        if rpcKind.isLongWait,
            !state.withLock({ s -> Bool in
                guard s.activeBlockingWaits < Self.maxConcurrentBlockingWaits else { return false }
                s.activeBlockingWaits += 1
                return true
            })
        {
            if let req = decodedReq,
                let busy = try? JSONEncoder().encode(
                    DaemonRPCResponse(
                        requestId: req.requestId, ok: false, lifecycleState: engine.lifecycleState,
                        errorCode: "DAEMON_WAIT_POOL_SATURATED", errorMessage: "Too many concurrent blocking waits."))
            {
                _ = await UnixSocketIO.writeLineFrameAsync(
                    busy, to: clientFD, deadlineNs: DispatchTime.nowNs + 2_000_000_000, queue: eventQueue)
            }
            return
        }
        defer {
            if rpcKind.isLongWait {
                state.withLock { $0.activeBlockingWaits = max(0, $0.activeBlockingWaits - 1) }
            }
        }

        let powerLease = rpcKind.isWorkload ? powerController.acquireExecutionLease() : nil
        if rpcKind.isWorkload {
            state.withLock { $0.activeWorkloadRPCs += 1 }
            syncPowerAndWorkloadAssertions()
        }

        let rpcTask = Task { () -> (Data, Bool) in await self.engine.handleWireFrame(lineSlice) }
        let connGen = registerDisconnectWatch(clientFD: clientFD, rpcTask: rpcTask)
        let (responseData, shouldStop) = await withTaskCancellationHandler {
            await rpcTask.value
        } onCancel: { rpcTask.cancel() }

        if rpcKind.isWorkload {
            state.withLock { $0.activeWorkloadRPCs = max(0, $0.activeWorkloadRPCs - 1) }
        }
        if let powerLease { powerController.releaseExecutionLease(powerLease) }
        syncPowerAndWorkloadAssertions()
        if !shouldStop { _ = await manager.reclaimHeadlessCanvasIfIdle() }

        if connGen != 0 {
            state.withLock {
                if $0.disconnectTasks[clientFD]?.gen == connGen {
                    _ = $0.disconnectTasks.removeValue(forKey: clientFD)
                }
            }
        }
        if shouldStop {
            let keeper = state.withLock { s -> Task<Void, Never>? in
                s.shutdownCompleted = true
                defer { s.keeperTask = nil }
                return s.keeperTask
            }
            keeper?.cancel()
            await keeper?.value
            powerController.shutdown()
        }
        _ = await UnixSocketIO.writeLineFrameAsync(
            responseData, to: clientFD, deadlineNs: DispatchTime.nowNs + 5_000_000_000, queue: eventQueue)
        if shouldStop { requestStop() }
    }

    @discardableResult
    internal func performSafeShutdownOnce(reason: String) async -> StageOutcome {
        let alreadyDone = state.withLock { s -> Bool in
            if s.shutdownCompleted { return true }
            s.shutdownCompleted = true
            return false
        }
        powerController.shutdown()
        return alreadyDone
            ? StageOutcome(
                ok: true, status: await manager.statusSnapshot(daemonRunning: false),
                message: "Virtual stage already shut down.")
            : await manager.shutdown(reason: reason)
    }

    internal func cleanupDescriptors() {
        let (lfd, kfd, dsrc, lsrc, lsrcSuspended, waiter) = state.withLock {
            s -> (
                Int32, Int32, (any DispatchSourceRead)?, (any DispatchSourceRead)?, Bool,
                CheckedContinuation<Void, Never>?
            ) in
            defer {
                s.listenFD = -1
                s.listenSource = nil
                s.listenSourceSuspended = true
                s.listenWaiter = nil
                s.listenReady = false
                s.lockFD = -1
                s.disconnectKq = -1
                s.disconnectSource = nil
                s.disconnectTasks.removeAll()
            }
            return (
                s.listenFD, s.lockFD, s.disconnectSource, s.listenSource, s.listenSourceSuspended,
                s.listenWaiter
            )
        }
        waiter?.resume()
        dsrc?.cancel()
        if let lsrc {
            if lsrcSuspended { lsrc.resume() }
            lsrc.cancel()
            if lfd >= 0 { _ = Darwin.unlink(socketPath) }
        } else if lfd >= 0 {
            _ = Darwin.close(lfd)
            _ = Darwin.unlink(socketPath)
        }
        if kfd >= 0 {
            _ = daemonPosixFlock(kfd, LOCK_UN)
            _ = Darwin.close(kfd)
        }
    }
}
