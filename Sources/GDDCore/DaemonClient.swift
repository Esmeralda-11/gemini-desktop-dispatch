import Darwin
import Foundation
import os

public enum UnixSocketIO {
    public enum FrameReadOutcome: Sendable {
        case frame(Data), timedOut, eofEmpty, malformedOrOversized, ioError(Int32)
    }

    public static func makeSockAddr(path: String) -> sockaddr_un? {
        let utf8 = Array(path.utf8)
        var addr = sockaddr_un()
        guard !utf8.isEmpty, !utf8.contains(0), utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            return nil
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in utf8.enumerated() { buf[i] = b } }
        return addr
    }

    public static func configureNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func setNonBlocking(_ fd: Int32) {
        configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }

    public static func verifyPeerUID(_ fd: Int32, expectedUID: uid_t = Darwin.geteuid()) -> Bool {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        return Darwin.getpeereid(fd, &peerUID, &peerGID) == 0 && peerUID == expectedUID
    }

    public static func waitForReady(fd: Int32, events: Int16, deadlineNs: UInt64) -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineNs else { return false }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, Int32(min(UInt64(Int32.max), max(1, (deadlineNs - now) / 1_000_000))))
            if rc > 0 { return (pfd.revents & (events | Int16(POLLHUP | POLLERR))) != 0 }
            if rc == 0 || errno != EINTR { return false }
        }
    }

    /// Non-blocking `DispatchSource` read/write waiter that avoids calling synchronous `Darwin.poll`
    /// on Swift's cooperative thread pool while supporting immediate `Task` cancellation and deadlines.
    private static func waitForIOAsync<S: DispatchSourceProtocol & Sendable>(
        makeSource: @escaping @Sendable () -> S, deadlineNs: UInt64, queue: DispatchQueue
    ) async -> (ready: Bool, cancelled: Bool) {
        guard DispatchTime.now().uptimeNanoseconds < deadlineNs else { return (false, false) }
        let box = OSAllocatedUnfairLock<(cancel: (@Sendable () -> Void)?, ready: Bool, cancelled: Bool)>(
            initialState: (nil, false, false))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                queue.async {
                    let src = makeSource()
                    let tm = DispatchSource.makeTimerSource(queue: queue)
                    let finish: @Sendable (Bool) -> Void = { ready in
                        if ready { box.withLock { $0.ready = true } }
                        tm.cancel()
                        src.cancel()
                    }
                    src.setEventHandler { finish(true) }
                    tm.schedule(deadline: DispatchTime(uptimeNanoseconds: deadlineNs))
                    tm.setEventHandler { finish(false) }
                    src.setCancelHandler {
                        let out = box.withLock { s -> (Bool, Bool) in
                            s.cancel = nil
                            return (s.ready, s.cancelled)
                        }
                        cont.resume(returning: out)
                    }
                    src.resume()
                    tm.resume()
                    let alreadyCancelled = box.withLock { s -> Bool in
                        s.cancel = { finish(false) }
                        return s.cancelled
                    }
                    if alreadyCancelled { finish(false) }
                }
            }
        } onCancel: {
            let cancelFn = box.withLock { s -> (@Sendable () -> Void)? in
                s.cancelled = true
                return s.cancel
            }
            cancelFn?()
        }
    }

    public static func waitForReadableAsync(fd: Int32, deadlineNs: UInt64, queue: DispatchQueue) async -> (
        ready: Bool, cancelled: Bool
    ) {
        await waitForIOAsync(
            makeSource: { DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue) }, deadlineNs: deadlineNs,
            queue: queue)
    }

    public static func waitForWritableAsync(fd: Int32, deadlineNs: UInt64, queue: DispatchQueue) async -> (
        ready: Bool, cancelled: Bool
    ) {
        await waitForIOAsync(
            makeSource: { DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue) }, deadlineNs: deadlineNs,
            queue: queue)
    }

    private static func writeNextChunk(_ payload: Data, offset: inout Int, to fd: Int32) -> Int32 {
        while offset < payload.count {
            let n = payload.withUnsafeBytes { raw -> Int in
                raw.baseAddress.map {
                    Darwin.write(fd, $0.assumingMemoryBound(to: UInt8.self).advanced(by: offset), raw.count - offset)
                } ?? -1
            }
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return EAGAIN
            } else {
                return max(1, errno)
            }
        }
        return 0
    }

    private static func writeLineFrameSyncOrAsyncPrefix(_ data: Data) -> Data {
        data.last == 0x0A ? data : (data + Data([0x0A]))
    }
    @discardableResult
    public static func writeLineFrame(_ data: Data, to fd: Int32, deadlineNs: UInt64) -> Bool {
        let payload = writeLineFrameSyncOrAsyncPrefix(data)
        var offset = 0
        while offset < payload.count {
            let rc = writeNextChunk(payload, offset: &offset, to: fd)
            if rc == 0 { return true }
            guard rc == EAGAIN, waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs) else {
                return false
            }
        }
        return true
    }
    @discardableResult
    public static func writeLineFrameAsync(_ data: Data, to fd: Int32, deadlineNs: UInt64, queue: DispatchQueue) async
        -> Bool
    {
        let payload = writeLineFrameSyncOrAsyncPrefix(data)
        var offset = 0
        while offset < payload.count && !Task.isCancelled {
            let rc = writeNextChunk(payload, offset: &offset, to: fd)
            if rc == 0 { return true }
            guard rc == EAGAIN else { return false }
            let w = await waitForWritableAsync(fd: fd, deadlineNs: deadlineNs, queue: queue)
            guard !w.cancelled && !Task.isCancelled && w.ready else { return false }
        }
        return offset >= payload.count && !Task.isCancelled
    }

    private static func drainAvailableBytes(
        from fd: Int32, into buffer: inout Data, chunk: inout [UInt8], maxBytes: Int
    ) -> FrameReadOutcome? {
        while buffer.count <= maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
                    guard buffer.count + nl <= maxBytes else { return .malformedOrOversized }
                    if nl > 0 { buffer.append(chunk, count: nl) }
                    return .frame(buffer)
                }
                guard buffer.count + n <= maxBytes else { return .malformedOrOversized }
                buffer.append(chunk, count: n)
            } else if n == 0 {
                return buffer.isEmpty ? .eofEmpty : .malformedOrOversized
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return nil
            } else {
                return .ioError(errno)
            }
        }
        return .malformedOrOversized
    }

    public static func readLineFrame(from fd: Int32, maxBytes: Int, deadlineNs: UInt64) -> FrameReadOutcome {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let outcome = drainAvailableBytes(from: fd, into: &buffer, chunk: &chunk, maxBytes: maxBytes) {
                return outcome
            }
            guard waitForReady(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs) else { return .timedOut }
        }
    }

    public static func readLineFrameAsync(
        from fd: Int32, maxBytes: Int, timeoutMilliseconds: Int32, queue: DispatchQueue
    ) async -> FrameReadOutcome {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(50, timeoutMilliseconds)) * 1_000_000
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while !Task.isCancelled {
            if let outcome = drainAvailableBytes(from: fd, into: &buffer, chunk: &chunk, maxBytes: maxBytes) {
                return outcome
            }
            let waited = await waitForReadableAsync(fd: fd, deadlineNs: deadlineNs, queue: queue)
            if waited.cancelled || Task.isCancelled { return .ioError(ECANCELED) }
            if !waited.ready && DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                return drainAvailableBytes(from: fd, into: &buffer, chunk: &chunk, maxBytes: maxBytes) ?? .timedOut
            }
        }
        return .ioError(ECANCELED)
    }
}

public enum DaemonTransportError: Error, Sendable, Equatable, LocalizedError {
    case socketAbsent(String)
    case connectionRefused(Int32)
    case transientDisconnect(String)
    case drainingForUpgrade(String)
    case securityViolation(String)
    case timeout(String)
    case bootstrapFailed(String)
    case invalidResponse(String)
    public var isBootstrapEligible: Bool {
        if case .socketAbsent = self {
            return true
        } else if case .connectionRefused = self {
            return true
        } else {
            return false
        }
    }
    public var isTimeout: Bool { if case .timeout = self { return true } else { return false } }
    public var isTransientReconnectable: Bool {
        switch self {
        case .socketAbsent, .connectionRefused, .transientDisconnect, .drainingForUpgrade: return true
        default: return false
        }
    }
    public var errorDescription: String? {
        switch self {
        case .socketAbsent(let m), .transientDisconnect(let m), .drainingForUpgrade(let m), .securityViolation(let m),
            .timeout(let m), .bootstrapFailed(let m), .invalidResponse(let m):
            return m
        case .connectionRefused(let c): return "gdd daemon connection refused (errno=\(c))."
        }
    }
}

/// Thin `AF_UNIX` RPC client for `gdd` CLI and MCP thin shells.
///
/// Auto-bootstraps `~/Applications/gdd.app/Contents/MacOS/gdd` directly (preserving signed bundle TCC
/// identity and explicit bootstrap environment variables without LaunchServices stripping),
/// and retries `DAEMON_DRAINING_FOR_UPGRADE` transparently only when zero side effects occurred.
public struct DaemonClient: Sendable {
    public static let maxPayloadBytes = 32 * 1024 * 1024, defaultLongWaitSeconds = 1_800
    public static let defaultBootstrapIntervalNanoseconds: UInt64 = 15_000_000
    public static let defaultBootstrapBudgetNanoseconds: UInt64 = 2_500_000_000,
        defaultReconnectBudgetNanoseconds: UInt64 = 6_000_000_000
    private static let eventQueue = DispatchQueue(label: "com.gdd.daemon-client.events", qos: .userInitiated)
    public typealias BootstrapLauncher = @Sendable () throws -> Void
    public typealias SingleAttemptTransport =
        @Sendable (_ request: DaemonRPCRequest, _ timeoutMs: Int32) async -> Result<
            DaemonRPCResponse, DaemonTransportError
        >

    public let stateDir: URL?, socketPath: String, identity: DaemonClientIdentity, timeoutMilliseconds: Int32
    public let bootstrapIntervalNanoseconds, bootstrapBudgetNanoseconds, reconnectBudgetNanoseconds: UInt64
    private let bootstrapLauncher: BootstrapLauncher?, transportOverride: SingleAttemptTransport?

    public init(
        stateDir: URL? = nil, socketPath: String? = nil, identity: DaemonClientIdentity = .resolved(),
        timeoutMilliseconds: Int32 = 30_000,
        bootstrapIntervalNanoseconds: UInt64 = DaemonClient.defaultBootstrapIntervalNanoseconds,
        bootstrapBudgetNanoseconds: UInt64 = DaemonClient.defaultBootstrapBudgetNanoseconds,
        reconnectBudgetNanoseconds: UInt64 = DaemonClient.defaultReconnectBudgetNanoseconds,
        enableAutoBootstrap: Bool = true, bootstrapLauncher: BootstrapLauncher? = nil,
        transportOverride: SingleAttemptTransport? = nil
    ) {
        let sock =
            socketPath.map { NSString(string: $0).expandingTildeInPath }
            ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        self.stateDir = stateDir
        self.socketPath = sock
        self.identity = identity
        self.timeoutMilliseconds = max(50, timeoutMilliseconds)
        self.bootstrapIntervalNanoseconds = max(1_000_000, bootstrapIntervalNanoseconds)
        self.bootstrapBudgetNanoseconds = max(self.bootstrapIntervalNanoseconds, bootstrapBudgetNanoseconds)
        self.reconnectBudgetNanoseconds = max(self.bootstrapIntervalNanoseconds, reconnectBudgetNanoseconds)
        self.bootstrapLauncher =
            bootstrapLauncher
            ?? (enableAutoBootstrap
                ? { @Sendable in try Self.defaultBootstrapLaunch(stateDir: stateDir, socketPath: sock) } : nil)
        self.transportOverride = transportOverride
    }

    public static func inMemory(engine: GDDEngine, identity: DaemonClientIdentity = .resolved()) -> DaemonClient {
        DaemonClient(
            identity: identity, enableAutoBootstrap: false,
            transportOverride: { req, _ in .success(await engine.handleRPC(req)) })
    }

    public func withIdentity(_ newIdentity: DaemonClientIdentity) -> DaemonClient {
        DaemonClient(
            stateDir: stateDir, socketPath: socketPath, identity: newIdentity, timeoutMilliseconds: timeoutMilliseconds,
            bootstrapIntervalNanoseconds: bootstrapIntervalNanoseconds,
            bootstrapBudgetNanoseconds: bootstrapBudgetNanoseconds,
            reconnectBudgetNanoseconds: reconnectBudgetNanoseconds, enableAutoBootstrap: bootstrapLauncher != nil,
            bootstrapLauncher: bootstrapLauncher, transportOverride: transportOverride)
    }

    public static func buildBootstrapDaemonArguments(stateDir: URL? = nil, socketPath: String? = nil) -> [String] {
        var args = ["daemon"]
        if let stateDir {
            args += ["--state-dir", stateDir.standardizedFileURL.path]
            if let socketPath, socketPath != GDDPaths.daemonSocketPath(stateDir: stateDir) {
                args += ["--socket", socketPath]
            }
        } else if let socketPath, socketPath != GDDPaths.defaultDaemonSocketFilePath {
            args += ["--socket", socketPath]
            if !GDDPaths.isShortSocketFallbackPath(socketPath) {
                args += [
                    "--lock",
                    URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("gdd.lock")
                        .path,
                ]
            }
        }
        return args
    }

    public static let bootstrapEnvWhitelist: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
        "GDD_STATE_DIR", "GDD_SLOTS_ROOT", "GDD_CLIENT_KIND", "GDD_SESSION_ID",
    ]

    /// Builds a sanitized bootstrap environment carrying only base POSIX keys and the 4 process
    /// bootstrap locators (`GDD_STATE_DIR`, `GDD_SLOTS_ROOT`, `GDD_CLIENT_KIND`, `GDD_SESSION_ID`).
    public static func bootstrapLaunchEnvironment(
        from base: [String: String] = ProcessInfo.processInfo.environment,
        stateDir: URL? = nil
    ) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in base where bootstrapEnvWhitelist.contains(k) {
            out[k] = v
        }
        if let stateDir {
            out["GDD_STATE_DIR"] = stateDir.standardizedFileURL.path
        }
        if out["PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            out["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        }
        return out
    }

    internal static func isRegularNonSymlinkExecutable(_ path: String) -> Bool {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return Darwin.access(path, X_OK) == 0
    }

    /// Keys forwarded via `/usr/bin/open --env KEY=VAL` when launching `~/Applications/gdd.app` through
    /// LaunchServices so the daemon keeps TCC attribution bound to `com.gdd.cli` while preserving GDD locators.
    public static let launchServicesForwardedEnvKeys: [String] = [
        "GDD_CLIENT_KIND",
        "GDD_SESSION_ID",
        "GDD_SLOTS_ROOT",
        "GDD_STATE_DIR",
        "PATH",
    ]

    /// Resolves the bootstrap launch specification for `gdd daemon`.
    ///
    /// Canonical app bundle launches (`~/Applications/gdd.app`) MUST go through LaunchServices
    /// (`/usr/bin/open -n -g -j`) so macOS TCC attributes Accessibility & Input Monitoring trust to
    /// `com.gdd.cli` rather than inheriting an unprivileged caller such as Terminal.app.
    /// Necessary locator variables (`GDD_STATE_DIR`, `GDD_SLOTS_ROOT`, etc.) are preserved via
    /// macOS 14+ `open --env KEY=VAL`. Bare non-bundle fallback binaries spawn directly via `posix_spawn`.
    public static func resolveBootstrapLaunchSpec(
        stateDir: URL? = nil,
        socketPath: String? = nil,
        appBundleURL: URL = GDDPaths.canonicalAppBundleURL,
        currentExecutablePath: String? = DaemonUpgradeWatcher.resolveExecutablePath(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (executablePath: String, arguments: [String]) {
        let daemonArgs = buildBootstrapDaemonArguments(stateDir: stateDir, socketPath: socketPath)
        let appExec = appBundleURL.appendingPathComponent("Contents/MacOS/gdd").path
        let hasApp =
            !Security.isSymlink(appBundleURL.path)
            && !Security.isSymlink(appBundleURL.appendingPathComponent("Contents").path)
            && !Security.isSymlink(appBundleURL.appendingPathComponent("Contents/MacOS").path)
            && isRegularNonSymlinkExecutable(appExec)
        let curExec = currentExecutablePath.flatMap {
            URL(fileURLWithPath: $0).lastPathComponent == "gdd" && isRegularNonSymlinkExecutable($0)
                ? $0 : nil
        }
        let useApp =
            hasApp
            && ((stateDir == nil
                && (socketPath == nil || socketPath == GDDPaths.defaultDaemonSocketFilePath
                    || socketPath.map(GDDPaths.isShortSocketFallbackPath) == true))
                || curExec == nil)
        if useApp {
            let envDict = bootstrapLaunchEnvironment(from: environment, stateDir: stateDir)
            var openArgs = ["-n", "-g", "-j"]
            for key in launchServicesForwardedEnvKeys {
                if let value = envDict[key], !value.isEmpty, !value.contains("\0") {
                    openArgs.append(contentsOf: ["--env", "\(key)=\(value)"])
                }
            }
            openArgs.append(appBundleURL.path)
            openArgs.append("--args")
            openArgs.append(contentsOf: daemonArgs)
            return ("/usr/bin/open", openArgs)
        }
        if let curExec { return (curExec, daemonArgs) }
        throw DaemonTransportError.bootstrapFailed("Unable to locate ~/Applications/gdd.app or current gdd binary.")
    }

    public static func defaultBootstrapLaunch(stateDir: URL? = nil, socketPath: String? = nil) throws {
        let spec = try resolveBootstrapLaunchSpec(stateDir: stateDir, socketPath: socketPath)
        let envDict = bootstrapLaunchEnvironment(stateDir: stateDir)
        let argvStrings = [spec.executablePath] + spec.arguments
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for p in cArgv { if let p { free(p) } }
            for p in cEnvp { if let p { free(p) } }
        }
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw DaemonTransportError.bootstrapFailed("posix_spawnattr_init failed (errno=\(errno)).")
        }
        defer { _ = posix_spawnattr_destroy(&attr) }
        // Detach daemon into its own session/process group so caller Ctrl+C / SIGHUP / host kill(-pgid)
        // can never terminate the shared resident daemon.
        _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw DaemonTransportError.bootstrapFailed("posix_spawn_file_actions_init failed (errno=\(errno)).")
        }
        defer { _ = posix_spawn_file_actions_destroy(&actions) }
        _ = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        var childPID: pid_t = 0
        let rc = spec.executablePath.withCString { execPtr in
            posix_spawn(&childPID, execPtr, &actions, &attr, &cArgv, &cEnvp)
        }
        guard rc == 0 else {
            throw DaemonTransportError.bootstrapFailed(
                "Failed to spawn resident gdd daemon '\(spec.executablePath)' (errno=\(rc)).")
        }
        // Reap spawned child asynchronously so long-lived MCP shells never accumulate zombie (`Z`) processes.
        if childPID > 0 {
            let pidToReap = childPID
            DispatchQueue.global(qos: .background).async {
                var status: Int32 = 0
                while Darwin.waitpid(pidToReap, &status, 0) < 0 && errno == EINTR {}
            }
        }
    }

    public func ping() async throws -> DaemonHealthSnapshot {
        guard
            let h = try await call(
                DaemonRPCRequest(method: .ping, identity: identity), timeoutOverrideMs: min(timeoutMilliseconds, 2_000)
            ).health
        else { throw DaemonTransportError.invalidResponse("Missing health snapshot.") }
        return h
    }

    public func stage(_ directive: StageDirective) async throws -> StageOutcome {
        guard
            let out = try await call(
                DaemonRPCRequest(method: .stage, identity: identity, stageDirective: directive),
                timeoutOverrideMs: min(timeoutMilliseconds, 6_000)
            ).stageOutcome
        else { throw DaemonTransportError.invalidResponse("Missing stage_outcome.") }
        return out
    }

    public static func parseRequestedWaitSeconds(from arguments: JSONValue) -> Int? {
        guard let obj = arguments.objectValue else { return nil }
        for key in ["wait_seconds", "timeout", "timeout_seconds"] {
            guard let val = obj[key] else { continue }
            if let i = val.intValue { return min(max(i, 1), 86_400) }
            if case .double(let d) = val, d.isFinite { return Int(min(max(d, 1.0), 86_400.0).rounded()) }
            if let s = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), let d = Double(s), d.isFinite {
                return Int(min(max(d, 1.0), 86_400.0).rounded())
            }
        }
        return nil
    }

    public static func resolveEffectiveTimeoutMilliseconds(
        method: DaemonRPCMethod, toolName: String, arguments: JSONValue, baseTimeoutMs: Int32
    ) -> Int32 {
        let obj = arguments.objectValue ?? [:]
        if let sec = parseRequestedWaitSeconds(from: arguments) {
            return Int32(min(2_100_000, max(Int(baseTimeoutMs), (sec + 60) * 1_000)))
        }
        let longMs = Int32(min(2_100_000, max(Int(baseTimeoutMs), (defaultLongWaitSeconds + 60) * 1_000)))
        let noWait = (obj["detach"]?.boolValue == true) || (obj["no_wait"]?.boolValue == true)
        switch method {
        case .dispatch: return noWait ? Int32(max(Int(baseTimeoutMs), 130_000)) : longMs
        case .continueTool:
            return (!noWait && obj["action"]?.stringValue?.lowercased() != "cancel")
                ? longMs : Int32(max(Int(baseTimeoutMs), 30_000))
        case .gc:
            if obj["dry_run"]?.boolValue == true {
                return Int32(max(Int(baseTimeoutMs), 30_000))
            }
            let limit = max(1, obj["limit"]?.intValue ?? 100)
            let dynamicMs = min(2_100_000, max(180_000, limit * 8_000 + 30_000))
            return Int32(max(Int(baseTimeoutMs), dynamicMs))
        default: return Int32(max(50, Int(baseTimeoutMs)))
        }
    }

    public static func classifyToolMethod(name: String, arguments: JSONValue) -> DaemonRPCMethod {
        name == "dispatch" ? .dispatch : (name == "continue" ? .continueTool : .inspect)
    }

    public func gc(_ request: SidebarGCRequest, timeoutOverrideMs: Int32? = nil) async -> ToolCallOutcome {
        let args = request.toJSON()
        func runOfflineDryRun() -> ToolCallOutcome {
            let now = Date().timeIntervalSince1970
            let cfg = GDDConfigStore.load(stateDir: stateDir)
            let config = cfg.sidebarGC
            let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir)
            let runs = roLedger?.listAllManagedSidebarRuns() ?? []
            let plan = SidebarGCPlanner.selectCandidates(
                runs: runs, now: now, config: config, request: request,
                isBackgroundAuto: false)
            let snapshotConfig = cfg.snapshotGC
            let diskRes: RunSnapshotGCResult?
            if snapshotConfig.enabled {
                let runsDir = stateDir?.appendingPathComponent("runs", isDirectory: true)
                    ?? GDDPaths.defaultRunsDirectoryURL
                var runsById: [String: RunRecord] = [:]
                for r in roLedger?.listRuns(limit: 10_000) ?? [] { runsById[r.runId] = r }
                for r in roLedger?.listRuns(limit: 10_000, activeOnly: true) ?? [] { runsById[r.runId] = r }
                let activeLeased = Set((roLedger?.loadAllSlots() ?? []).compactMap {
                    $0.status != "idle" ? $0.runId : nil
                })
                diskRes = RunSnapshotGC.execute(
                    runsRoot: runsDir, runsById: runsById, activeLeasedRunIds: activeLeased,
                    now: now, config: snapshotConfig, dryRun: true)
            } else {
                diskRes = nil
            }
            let res = SidebarGCResult(
                dryRun: true,
                candidates: plan.candidates,
                totalEligibleBeforeLimit: plan.totalEligibleBeforeLimit,
                skippedActiveCount: plan.skippedActiveCount,
                skippedPendingDeliveryCount: plan.skippedPendingDeliveryCount,
                skippedProtectedImageCount: plan.skippedProtectedImageCount,
                skippedWithinTTLCount: plan.skippedWithinTTLCount,
                alreadyCleanedCount: plan.alreadyCleanedCount,
                personalChatsUntouched: true,
                diskSnapshots: diskRes
            )
            return ToolCallOutcome(payload: res.toJSON(), isError: false)
        }
        let req = DaemonRPCRequest(method: .gc, identity: identity, toolName: "gc", arguments: args)
        let effMs =
            timeoutOverrideMs
            ?? Self.resolveEffectiveTimeoutMilliseconds(
                method: .gc, toolName: "gc", arguments: args, baseTimeoutMs: timeoutMilliseconds)
        if request.dryRun && transportOverride == nil {
            guard FileManager.default.fileExists(atPath: socketPath) else { return runOfflineDryRun() }
            let probe = await Self.sendOverFilesystemSocketAsync(
                req, socketPath: socketPath, timeoutMilliseconds: effMs)
            switch probe {
            case .success(let resp):
                if let payload = resp.toolPayload {
                    return ToolCallOutcome(payload: payload, isError: resp.toolIsError ?? !resp.ok)
                }
                return runOfflineDryRun()
            case .failure(.socketAbsent), .failure(.connectionRefused):
                return runOfflineDryRun()
            case .failure(let err):
                return .error(
                    "Daemon error: \(err.localizedDescription)",
                    errorCode: err.isTimeout ? "daemon_timeout" : "daemon_unavailable",
                    recoverable: err.isTransientReconnectable)
            }
        }
        do {
            let resp = try await call(req, timeoutOverrideMs: effMs)
            if let payload = resp.toolPayload {
                return ToolCallOutcome(payload: payload, isError: resp.toolIsError ?? !resp.ok)
            }
            return .error(
                resp.errorMessage ?? "Empty gc payload.", errorCode: resp.errorCode ?? "daemon_rpc_failed",
                recoverable: resp.errorCode == GDDEngine.drainingErrorCode)
        } catch let err as DaemonTransportError {
            return .error(
                "Daemon error: \(err.localizedDescription)",
                errorCode: err.isTimeout ? "daemon_timeout" : "daemon_unavailable",
                recoverable: err.isTransientReconnectable)
        } catch {
            return .error(
                "Daemon error: \(error.localizedDescription)", errorCode: "daemon_unavailable", recoverable: false)
        }
    }

    public func executeTool(name: String, arguments: JSONValue, timeoutOverrideMs: Int32? = nil) async
        -> ToolCallOutcome
    {
        let method = Self.classifyToolMethod(name: name, arguments: arguments)
        let req = DaemonRPCRequest(method: method, identity: identity, toolName: name, arguments: arguments)
        let effMs =
            timeoutOverrideMs
            ?? Self.resolveEffectiveTimeoutMilliseconds(
                method: method, toolName: name, arguments: arguments, baseTimeoutMs: timeoutMilliseconds)
        do {
            let resp = try await call(req, timeoutOverrideMs: effMs)
            if let payload = resp.toolPayload {
                return ToolCallOutcome(payload: payload, isError: resp.toolIsError ?? !resp.ok)
            }
            return .error(
                resp.errorMessage ?? "Empty tool payload.", errorCode: resp.errorCode ?? "daemon_rpc_failed",
                recoverable: resp.errorCode == GDDEngine.drainingErrorCode)
        } catch let err as DaemonTransportError {
            return .error(
                "Daemon error: \(err.localizedDescription)",
                errorCode: err.isTimeout ? "daemon_timeout" : "daemon_unavailable",
                recoverable: err.isTransientReconnectable)
        } catch {
            return .error(
                "Daemon error: \(error.localizedDescription)", errorCode: "daemon_unavailable", recoverable: false)
        }
    }

    public func call(_ request: DaemonRPCRequest, timeoutOverrideMs: Int32? = nil) async throws -> DaemonRPCResponse {
        let effMs = max(50, timeoutOverrideMs ?? timeoutMilliseconds)
        var didBootstrap = false
        var zeroSideEffects = false
        var deadline: UInt64?
        var sleepNs = bootstrapIntervalNanoseconds
        var firstAttempt = true
        while true {
            if !firstAttempt {
                guard let dl = deadline, DispatchTime.now().uptimeNanoseconds < dl else { break }
                try Task.checkCancellation()
                let now = DispatchTime.now().uptimeNanoseconds
                try await Task.sleep(
                    nanoseconds: max(1_000_000, min(sleepNs, dl > now ? dl - now : bootstrapIntervalNanoseconds)))
            }
            let raw =
                transportOverride != nil
                ? await transportOverride!(request, effMs)
                : await Self.sendOverFilesystemSocketAsync(request, socketPath: socketPath, timeoutMilliseconds: effMs)
            let res = raw.flatMap { r in
                (r.lifecycleState == .drainingForUpgrade && r.errorCode == GDDEngine.drainingErrorCode)
                    ? .failure(.drainingForUpgrade(r.errorMessage ?? "Daemon draining.")) : .success(r)
            }
            switch res {
            case .success(let resp): return resp
            case .failure(let err):
                if case .drainingForUpgrade = err {
                    zeroSideEffects = true
                } else if !firstAttempt && !err.isBootstrapEligible {
                    zeroSideEffects = false
                }
                if err.isBootstrapEligible, !didBootstrap, let bootstrapLauncher {
                    didBootstrap = true
                    do { try bootstrapLauncher() } catch {
                        StderrLog.write("Failed to auto-bootstrap gdd daemon: \(error.localizedDescription)")
                        throw DaemonTransportError.bootstrapFailed(
                            "Failed to auto-bootstrap gdd daemon: \(error.localizedDescription)")
                    }
                } else if firstAttempt, err.isBootstrapEligible {
                    throw err
                }
                guard
                    err.isTransientReconnectable
                        && (request.isIdempotent || zeroSideEffects || (didBootstrap && err.isBootstrapEligible))
                else { throw err }
                if deadline == nil {
                    let budget =
                        (didBootstrap && !(request.isIdempotent || zeroSideEffects))
                        ? bootstrapBudgetNanoseconds : max(bootstrapBudgetNanoseconds, reconnectBudgetNanoseconds)
                    deadline = DispatchTime.now().uptimeNanoseconds + budget
                } else if !didBootstrap || !err.isBootstrapEligible {
                    sleepNs = min(150_000_000, sleepNs * 2)
                }
                firstAttempt = false
                if let dl = deadline, DispatchTime.now().uptimeNanoseconds >= dl { throw err }
            }
        }
        throw DaemonTransportError.timeout("Daemon call retry budget exhausted.")
    }

    private static func startConnect(
        _ socketPath: String, cancelBox: OSAllocatedUnfairLock<(fd: Int32, cancelled: Bool)>? = nil
    ) -> Result<(fd: Int32, inProgress: Bool), DaemonTransportError> {
        var st = Darwin.stat()
        guard Darwin.lstat(socketPath, &st) == 0 else {
            return errno == ENOENT
                ? .failure(.socketAbsent("Socket absent at '\(socketPath)'."))
                : .failure(.securityViolation("lstat failed on '\(socketPath)'."))
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == Darwin.geteuid(), (st.st_mode & 0o077) == 0,
            var addr = UnixSocketIO.makeSockAddr(path: socketPath)
        else {
            return .failure(.securityViolation("Invalid or non-0600 daemon socket at '\(socketPath)'."))
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.transientDisconnect("socket(AF_UNIX) failed.")) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        UnixSocketIO.setNonBlocking(fd)
        if let cancelBox,
            cancelBox.withLock({ s -> Bool in
                guard !s.cancelled else { return true }
                s.fd = fd
                return false
            })
        {
            _ = Darwin.close(fd)
            return .failure(.transientDisconnect("Cancelled."))
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 { return .success((fd, false)) }
        let err = errno
        if err == EINPROGRESS { return .success((fd, true)) }
        cancelBox?.withLock { $0.fd = -1 }
        _ = Darwin.close(fd)
        return .failure(
            err == ENOENT
                ? .socketAbsent("Socket absent.")
                : (err == ECONNREFUSED ? .connectionRefused(err) : .transientDisconnect("Connect error \(err).")))
    }

    private static func finishConnect(
        fd: Int32, socketPath: String, inProgress: Bool, ready: Bool,
        cancelBox: OSAllocatedUnfairLock<(fd: Int32, cancelled: Bool)>? = nil
    ) -> Result<Int32, DaemonTransportError> {
        func fail(_ err: DaemonTransportError) -> Result<Int32, DaemonTransportError> {
            cancelBox?.withLock { $0.fd = -1 }
            _ = Darwin.close(fd)
            return .failure(err)
        }
        let cancelled = cancelBox?.withLock { $0.cancelled } ?? false
        if inProgress {
            guard !cancelled, ready else {
                return fail(cancelled ? .transientDisconnect("Cancelled.") : .timeout("Connect timeout."))
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
                return fail(
                    soErr == ECONNREFUSED ? .connectionRefused(soErr) : .transientDisconnect("Connect error \(soErr)."))
            }
        }
        return UnixSocketIO.verifyPeerUID(fd, expectedUID: Darwin.geteuid())
            ? .success(fd) : fail(.securityViolation("Daemon socket peer UID mismatch on '\(socketPath)'."))
    }

    private static func writeRequestFrame(_ request: DaemonRPCRequest, to fd: Int32, deadlineNs: UInt64)
        -> DaemonTransportError?
    {
        guard let payload = try? JSONEncoder().encode(request) else { return .invalidResponse("Encode failed.") }
        guard UnixSocketIO.writeLineFrame(payload, to: fd, deadlineNs: deadlineNs) else {
            return DispatchTime.now().uptimeNanoseconds >= deadlineNs
                ? .timeout("Write timeout.") : .transientDisconnect("Write failed.")
        }
        _ = Darwin.shutdown(fd, SHUT_WR)
        return nil
    }

    private static func decodeOutcome(_ outcome: UnixSocketIO.FrameReadOutcome) -> Result<
        DaemonRPCResponse, DaemonTransportError
    > {
        switch outcome {
        case .frame(let s):
            return s.isEmpty
                ? .failure(.transientDisconnect("Empty response."))
                : ((try? JSONDecoder().decode(DaemonRPCResponse.self, from: s)).map(Result.success)
                    ?? .failure(.invalidResponse("Malformed JSON.")))
        case .timedOut: return .failure(.timeout("Read timeout."))
        case .eofEmpty: return .failure(.transientDisconnect("EOF."))
        case .malformedOrOversized: return .failure(.invalidResponse("Truncated or oversized frame."))
        case .ioError(let c): return .failure(.transientDisconnect(c == ECANCELED ? "Cancelled." : "Read error \(c)."))
        }
    }

    public static func sendOverFilesystemSocketAsync(
        _ request: DaemonRPCRequest, socketPath: String, timeoutMilliseconds: Int32
    ) async -> Result<DaemonRPCResponse, DaemonTransportError> {
        var preSt = Darwin.stat()
        if Darwin.lstat(socketPath, &preSt) != 0 && errno == ENOENT {
            return .failure(.socketAbsent("Socket absent at '\(socketPath)'."))
        }
        let box = OSAllocatedUnfairLock<(fd: Int32, cancelled: Bool)>(initialState: (-1, false))
        return await withTaskCancellationHandler {
            let started = startConnect(socketPath, cancelBox: box)
            let connRes: Result<Int32, DaemonTransportError>
            switch started {
            case .failure(let err): connRes = .failure(err)
            case .success(let pair):
                let dl =
                    DispatchTime.now().uptimeNanoseconds + UInt64(min(max(50, timeoutMilliseconds), 1_500)) * 1_000_000
                let w: (ready: Bool, cancelled: Bool) =
                    pair.inProgress
                    ? await UnixSocketIO.waitForWritableAsync(fd: pair.fd, deadlineNs: dl, queue: eventQueue)
                    : (true, false)
                connRes = finishConnect(
                    fd: pair.fd, socketPath: socketPath, inProgress: pair.inProgress, ready: w.ready && !w.cancelled,
                    cancelBox: box)
            }
            guard case .success(let fd) = connRes else {
                return connRes.map { _ in DaemonRPCResponse(ok: false, lifecycleState: .stopped) }
            }
            defer {
                box.withLock { $0.fd = -1 }
                _ = Darwin.close(fd)
            }
            guard let payload = try? JSONEncoder().encode(request) else {
                return .failure(.invalidResponse("Encode failed."))
            }
            let effMs = max(50, timeoutMilliseconds)
            let writeDl = DispatchTime.now().uptimeNanoseconds + UInt64(min(effMs, 5_000)) * 1_000_000
            guard !box.withLock({ $0.cancelled }),
                await UnixSocketIO.writeLineFrameAsync(payload, to: fd, deadlineNs: writeDl, queue: eventQueue)
            else {
                return .failure(
                    box.withLock { $0.cancelled }
                        ? .transientDisconnect("Cancelled.")
                        : (DispatchTime.now().uptimeNanoseconds >= writeDl
                            ? .timeout("Write timeout.") : .transientDisconnect("Write failed.")))
            }
            _ = Darwin.shutdown(fd, SHUT_WR)
            return decodeOutcome(
                await UnixSocketIO.readLineFrameAsync(
                    from: fd, maxBytes: maxPayloadBytes, timeoutMilliseconds: effMs, queue: eventQueue))
        } onCancel: {
            box.withLock { s in
                s.cancelled = true
                if s.fd >= 0 { _ = Darwin.shutdown(s.fd, SHUT_RDWR) }
            }
        }
    }

    public static func sendOverFilesystemSocket(
        _ request: DaemonRPCRequest, socketPath: String, timeoutMilliseconds: Int32
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
        let dl = DispatchTime.now().uptimeNanoseconds + UInt64(min(max(50, timeoutMilliseconds), 1_500)) * 1_000_000
        let connRes = startConnect(socketPath).flatMap { pair in
            finishConnect(
                fd: pair.fd, socketPath: socketPath, inProgress: pair.inProgress,
                ready: !pair.inProgress
                    || UnixSocketIO.waitForReady(fd: pair.fd, events: Int16(POLLOUT), deadlineNs: dl))
        }
        return connRes.flatMap { fd in
            defer { _ = Darwin.close(fd) }
            return exchange(request, overConnectedFD: fd, timeoutMilliseconds: timeoutMilliseconds)
        }
    }

    public static func exchange(
        _ request: DaemonRPCRequest, overConnectedFD fd: Int32, timeoutMilliseconds: Int32 = 5_000
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
        UnixSocketIO.setNonBlocking(fd)
        let dl = DispatchTime.now().uptimeNanoseconds + UInt64(max(50, timeoutMilliseconds)) * 1_000_000
        return writeRequestFrame(request, to: fd, deadlineNs: dl).map(Result.failure)
            ?? decodeOutcome(UnixSocketIO.readLineFrame(from: fd, maxBytes: maxPayloadBytes, deadlineNs: dl))
    }

    public static func readLargeLineFrame(from fd: Int32, deadlineNs: UInt64) -> Data? {
        if case .frame(let s) = UnixSocketIO.readLineFrame(from: fd, maxBytes: maxPayloadBytes, deadlineNs: deadlineNs)
        {
            return s
        }
        return nil
    }
}
