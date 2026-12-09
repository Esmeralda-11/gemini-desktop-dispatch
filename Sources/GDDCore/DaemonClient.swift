import Darwin
import Foundation
import os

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
        switch self {
        case .socketAbsent, .connectionRefused:
            return true
        default:
            return false
        }
    }

    public var isTransientReconnectable: Bool {
        switch self {
        case .socketAbsent, .connectionRefused, .transientDisconnect, .drainingForUpgrade:
            return true
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .socketAbsent(let msg),
             .transientDisconnect(let msg),
             .drainingForUpgrade(let msg),
             .securityViolation(let msg),
             .timeout(let msg),
             .bootstrapFailed(let msg),
             .invalidResponse(let msg):
            return msg
        case .connectionRefused(let code):
            return "gdd daemon connection refused (errno=\(code))."
        }
    }
}

/// Thin local Unix domain socket client (`gdd.sock`) for `gdd mcp` and CLI commands:
/// - Performs on-demand silent bootstrap (`open -n -g -j ~/Applications/gdd.app --args daemon`) on `ENOENT` / `ECONNREFUSED`
///   with 15ms retry cadence (default cold-start budget 2.5s, millisecond return when already warm).
/// - Automatically reconnects within 6.0s when `gdd daemon` drains and restarts for an upgrade, retrying idempotent
///   requests (and strictly pre-execution `DAEMON_DRAINING_FOR_UPGRADE` rejections) without ever double-sending non-idempotent dispatches.
/// - Drives non-blocking socket I/O via dedicated `DispatchSource` queue so long 1800s waits consume zero GCD global worker threads.
public struct DaemonClient: Sendable {
    public static let maxPayloadBytes = 32 * 1024 * 1024
    public static let defaultBootstrapIntervalNanoseconds: UInt64 = 15_000_000
    public static let defaultBootstrapBudgetNanoseconds: UInt64 = 2_500_000_000
    public static let defaultReconnectBudgetNanoseconds: UInt64 = 6_000_000_000
    public static let defaultLongWaitSeconds: Int = 1_800

    private static let asyncIOQueue = DispatchQueue(label: "com.gdd.daemon-client.async-io", qos: .userInitiated)

    public typealias BootstrapLauncher = @Sendable () throws -> Void
    public typealias SingleAttemptTransport = @Sendable (_ request: DaemonRPCRequest, _ timeoutMs: Int32) async -> Result<DaemonRPCResponse, DaemonTransportError>

    public let stateDir: URL?
    public let socketPath: String
    public let identity: DaemonClientIdentity
    public let timeoutMilliseconds: Int32
    public let bootstrapIntervalNanoseconds: UInt64
    public let bootstrapBudgetNanoseconds: UInt64
    public let reconnectBudgetNanoseconds: UInt64
    private let bootstrapLauncher: BootstrapLauncher?
    private let transportOverride: SingleAttemptTransport?

    public init(
        stateDir: URL? = nil,
        socketPath: String? = nil,
        identity: DaemonClientIdentity = .resolved(),
        timeoutMilliseconds: Int32 = 30_000,
        bootstrapIntervalNanoseconds: UInt64 = DaemonClient.defaultBootstrapIntervalNanoseconds,
        bootstrapBudgetNanoseconds: UInt64 = DaemonClient.defaultBootstrapBudgetNanoseconds,
        reconnectBudgetNanoseconds: UInt64 = DaemonClient.defaultReconnectBudgetNanoseconds,
        enableAutoBootstrap: Bool = true,
        bootstrapLauncher: BootstrapLauncher? = nil,
        transportOverride: SingleAttemptTransport? = nil
    ) {
        self.stateDir = stateDir
        self.socketPath = socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        self.identity = identity
        self.timeoutMilliseconds = max(50, timeoutMilliseconds)
        self.bootstrapIntervalNanoseconds = max(1_000_000, bootstrapIntervalNanoseconds)
        self.bootstrapBudgetNanoseconds = max(self.bootstrapIntervalNanoseconds, bootstrapBudgetNanoseconds)
        self.reconnectBudgetNanoseconds = max(self.bootstrapIntervalNanoseconds, reconnectBudgetNanoseconds)
        if let bootstrapLauncher {
            self.bootstrapLauncher = bootstrapLauncher
        } else if enableAutoBootstrap {
            let resolvedStateDir = stateDir
            let resolvedSocket = self.socketPath
            self.bootstrapLauncher = {
                try Self.defaultBootstrapLaunch(stateDir: resolvedStateDir, socketPath: resolvedSocket)
            }
        } else {
            self.bootstrapLauncher = nil
        }
        self.transportOverride = transportOverride
    }

    public func withIdentity(_ newIdentity: DaemonClientIdentity) -> DaemonClient {
        DaemonClient(
            stateDir: stateDir,
            socketPath: socketPath,
            identity: newIdentity,
            timeoutMilliseconds: timeoutMilliseconds,
            bootstrapIntervalNanoseconds: bootstrapIntervalNanoseconds,
            bootstrapBudgetNanoseconds: bootstrapBudgetNanoseconds,
            reconnectBudgetNanoseconds: reconnectBudgetNanoseconds,
            enableAutoBootstrap: bootstrapLauncher != nil,
            bootstrapLauncher: bootstrapLauncher,
            transportOverride: transportOverride
        )
    }

    /// Builds exact `gdd daemon` launch arguments, preserving explicit `--state-dir` so long (>103-byte)
    /// short-socket fallback paths never cause the spawned daemon to split `gdd.sqlite3` into `/tmp`.
    public static func buildBootstrapDaemonArguments(
        stateDir: URL? = nil,
        socketPath: String? = nil
    ) -> [String] {
        var daemonArgs: [String] = ["daemon"]
        if let stateDir {
            let cleanStatePath = stateDir.standardizedFileURL.path
            daemonArgs.append(contentsOf: ["--state-dir", cleanStatePath])
            let expectedSock = GDDPaths.daemonSocketPath(stateDir: stateDir)
            if let socketPath, socketPath != expectedSock {
                daemonArgs.append(contentsOf: ["--socket", socketPath])
            }
        } else if let socketPath, socketPath != GDDPaths.defaultDaemonSocketFilePath {
            daemonArgs.append(contentsOf: ["--socket", socketPath])
            if !GDDPaths.isShortSocketFallbackPath(socketPath) {
                let derivedLock = URL(fileURLWithPath: socketPath)
                    .deletingLastPathComponent()
                    .appendingPathComponent("gdd.lock")
                    .path
                daemonArgs.append(contentsOf: ["--lock", derivedLock])
            }
        }
        return daemonArgs
    }

    /// Production default silent on-demand launcher:
    /// - Gracefully requests legacy `VirtualStageDaemon` (`stage.sock` / `stage.lock`) to release if running alone;
    /// - Uses `/usr/bin/open -n -g -j ~/Applications/gdd.app --args daemon ...` when the canonical signed app bundle exists
    ///   so LaunchServices never silently drops `--args daemon` while an older `gdd.app` process is alive or draining.
    public static func defaultBootstrapLaunch(stateDir: URL? = nil, socketPath: String? = nil) throws {
        let effectiveStateDir = stateDir ?? GDDPaths.stateDirectoryURL
        let stageLock = GDDPaths.stageLockPath(stateDir: effectiveStateDir)
        let daemonLock = GDDPaths.daemonLockPath(stateDir: effectiveStateDir)
        if StageClient.isLockHeld(at: stageLock) && !StageClient.isLockHeld(at: daemonLock) {
            let legacyStageSock = GDDPaths.stageSocketPath(stateDir: effectiveStateDir)
            _ = StageClient(socketPath: legacyStageSock, lockPath: stageLock, timeoutMilliseconds: 500).stop()
        }

        let daemonArgs = buildBootstrapDaemonArguments(stateDir: stateDir, socketPath: socketPath)
        let appURL = GDDPaths.canonicalAppBundleURL
        let appBinaryURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent("gdd")

        let currentExec: String? = {
            guard let candidate = BinaryHotReloader.resolveExecutablePath(),
                  URL(fileURLWithPath: candidate).lastPathComponent == "gdd",
                  FileManager.default.isExecutableFile(atPath: candidate) else {
                return nil
            }
            return candidate
        }()

        let proc = Process()
        if stateDir == nil,
           (socketPath == nil || socketPath == GDDPaths.defaultDaemonSocketFilePath),
           FileManager.default.isExecutableFile(atPath: appBinaryURL.path) {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-n", "-g", "-j", appURL.path, "--args"] + daemonArgs
        } else if let currentExec {
            proc.executableURL = URL(fileURLWithPath: currentExec)
            proc.arguments = daemonArgs
        } else if FileManager.default.isExecutableFile(atPath: appBinaryURL.path) {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-n", "-g", "-j", appURL.path, "--args"] + daemonArgs
        } else {
            throw DaemonTransportError.bootstrapFailed("Unable to locate canonical ~/Applications/gdd.app or current gdd binary for on-demand bootstrap.")
        }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    // MARK: - High-Level Convenience Calls

    public func ping() async throws -> DaemonHealthSnapshot {
        let req = DaemonRPCRequest(method: .ping, identity: identity)
        let resp = try await call(req, timeoutOverrideMs: min(timeoutMilliseconds, 2_000))
        guard let health = resp.health else {
            throw DaemonTransportError.invalidResponse(resp.errorMessage ?? "Missing health snapshot in ping response.")
        }
        return health
    }

    public func stage(_ stageRequest: StageIPCRequest) async throws -> StageIPCResponse {
        let req = DaemonRPCRequest(method: .stage, identity: identity, stageRequest: stageRequest)
        let resp = try await call(req, timeoutOverrideMs: min(timeoutMilliseconds, 6_000))
        guard let stageResp = resp.stageResponse else {
            throw DaemonTransportError.invalidResponse(resp.errorMessage ?? "Missing stage_response from gdd daemon.")
        }
        return stageResp
    }

    /// Extracts an explicit wait budget in seconds across `wait_seconds`, `timeout`, and `timeout_seconds`
    /// supporting both JSON integers and JSON floating-point numbers.
    public static func parseRequestedWaitSeconds(from arguments: JSONValue) -> Int? {
        guard let obj = arguments.objectValue else { return nil }
        for key in ["wait_seconds", "timeout", "timeout_seconds"] {
            guard let val = obj[key] else { continue }
            if let i = val.intValue {
                return max(1, i)
            }
            if case .double(let d) = val, d.isFinite {
                return max(1, Int(d.rounded()))
            }
            if let s = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               let d = Double(s), d.isFinite {
                return max(1, Int(d.rounded()))
            }
        }
        return nil
    }

    /// Computes per-RPC socket timeout in milliseconds, granting a 1800s wait baseline (1860s socket timeout)
    /// to synchronous foreground `dispatch` (`detach != true && no_wait != true`) and blocking `continue` calls.
    public static func resolveEffectiveTimeoutMilliseconds(
        method: DaemonRPCMethod,
        toolName: String,
        arguments: JSONValue,
        baseTimeoutMs: Int32
    ) -> Int32 {
        let obj = arguments.objectValue ?? [:]
        if let explicitSec = parseRequestedWaitSeconds(from: arguments) {
            return Int32(min(2_100_000, max(Int(baseTimeoutMs), (explicitSec + 60) * 1_000)))
        }
        switch method {
        case .dispatch:
            let detached = (obj["detach"]?.boolValue == true) || (obj["no_wait"]?.boolValue == true)
            if !detached {
                return Int32(min(2_100_000, max(Int(baseTimeoutMs), (defaultLongWaitSeconds + 60) * 1_000)))
            }
            return Int32(max(Int(baseTimeoutMs), 130_000))
        case .continueTool:
            let noWait = (obj["no_wait"]?.boolValue == true) || (obj["detach"]?.boolValue == true)
            let action = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !noWait && action != "cancel" {
                return Int32(min(2_100_000, max(Int(baseTimeoutMs), (defaultLongWaitSeconds + 60) * 1_000)))
            }
            return Int32(max(Int(baseTimeoutMs), 30_000))
        default:
            return Int32(max(50, Int(baseTimeoutMs)))
        }
    }

    public func executeTool(
        name: String,
        arguments: JSONValue,
        timeoutOverrideMs: Int32? = nil
    ) async -> ToolCallOutcome {
        let method = Self.classifyToolMethod(name: name, arguments: arguments)
        let req = DaemonRPCRequest(
            method: method,
            identity: identity,
            toolName: name,
            arguments: arguments
        )
        let computedTimeoutMs = Self.resolveEffectiveTimeoutMilliseconds(
            method: method,
            toolName: name,
            arguments: arguments,
            baseTimeoutMs: timeoutMilliseconds
        )
        do {
            let resp = try await call(req, timeoutOverrideMs: timeoutOverrideMs ?? computedTimeoutMs)
            if let payload = resp.toolPayload {
                var enriched = payload
                if var obj = enriched.objectValue {
                    obj["daemon_proxied"] = .bool(true)
                    enriched = .object(obj)
                }
                return ToolCallOutcome(payload: enriched, isError: resp.toolIsError ?? !resp.ok)
            }
            return .error(
                resp.errorMessage ?? "gdd daemon returned empty tool payload.",
                errorCode: resp.errorCode ?? "daemon_rpc_failed",
                recoverable: resp.errorCode == GDDEngine.drainingErrorCode
            )
        } catch let err as DaemonTransportError {
            let errCode: String = {
                if case .timeout = err { return "daemon_timeout" }
                return "daemon_unavailable"
            }()
            return .error(
                "Daemon proxy error: \(err.localizedDescription)",
                errorCode: errCode,
                recoverable: err.isTransientReconnectable
            )
        } catch {
            return .error(
                "Daemon proxy error: \(error.localizedDescription)",
                errorCode: "daemon_unavailable",
                recoverable: false
            )
        }
    }

    public static func classifyToolMethod(name: String, arguments: JSONValue) -> DaemonRPCMethod {
        switch name {
        case "dispatch", "gemini_desktop_batch", "ask":
            return .dispatch
        case "continue", "gemini_desktop_wait", "wait", "gemini_desktop_followup", "reply":
            return .continueTool
        case "inspect", "gemini_desktop_doctor", "status", "gemini_desktop_slot":
            return .inspect
        case "gemini_desktop_factory":
            let act = (arguments.objectValue?["action"]?.stringValue ?? "status").lowercased()
            if act == "enqueue" { return .dispatch }
            if act == "tick" || act == "cancel" || act == "resume" { return .continueTool }
            return .inspect
        case "gemini_api_run":
            let act = (arguments.objectValue?["action"]?.stringValue ?? "status").lowercased()
            return (act == "run") ? .dispatch : .inspect
        default:
            return .inspect
        }
    }

    // MARK: - Resilient RPC Execution (On-Demand Bootstrap + Safe Upgrade Reconnect)

    public func call(
        _ request: DaemonRPCRequest,
        timeoutOverrideMs: Int32? = nil
    ) async throws -> DaemonRPCResponse {
        let effectiveTimeoutMs = max(50, timeoutOverrideMs ?? timeoutMilliseconds)

        // Attempt 1: fast direct connect.
        let initialResult = await performSingleAttempt(request, timeoutMs: effectiveTimeoutMs)
        var lastError: DaemonTransportError

        switch initialResult {
        case .success(let response):
            if response.lifecycleState == .drainingForUpgrade,
               response.errorCode == GDDEngine.drainingErrorCode {
                lastError = .drainingForUpgrade(response.errorMessage ?? "Daemon draining for upgrade.")
            } else {
                return response
            }
        case .failure(let err):
            if err.isBootstrapEligible, let bootstrapLauncher {
                // Phase A: Cold-start on-demand silent bootstrap (`15ms` retry cadence within `bootstrapBudgetNanoseconds`).
                do {
                    try bootstrapLauncher()
                } catch {
                    throw DaemonTransportError.bootstrapFailed("Failed to auto-bootstrap gdd daemon: \(error.localizedDescription)")
                }
                let bootDeadlineNs = DispatchTime.now().uptimeNanoseconds + bootstrapBudgetNanoseconds
                var bootErr = err
                while DispatchTime.now().uptimeNanoseconds < bootDeadlineNs {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: bootstrapIntervalNanoseconds)
                    switch await performSingleAttempt(request, timeoutMs: effectiveTimeoutMs) {
                    case .success(let resp):
                        if resp.lifecycleState == .drainingForUpgrade,
                           resp.errorCode == GDDEngine.drainingErrorCode {
                            bootErr = .drainingForUpgrade(resp.errorMessage ?? "Daemon draining for upgrade.")
                            break
                        }
                        return resp
                    case .failure(let retryErr):
                        bootErr = retryErr
                        if !retryErr.isBootstrapEligible { break }
                    }
                }
                if case .drainingForUpgrade = bootErr {
                    lastError = bootErr
                } else {
                    throw bootErr
                }
            } else {
                lastError = err
            }
        }

        // Phase B: Graceful upgrade / transient socket flash-disconnect reconnect (6.0s default budget).
        // CRITICAL SAFETY: `serverGuaranteedZeroSideEffects` is mutable — for non-idempotent requests (`dispatch`),
        // if any attempt fails AFTER bytes may have reached a non-draining daemon (i.e. anything other than
        // `.drainingForUpgrade`, `.socketAbsent`, or `.connectionRefused`), we MUST clear `serverGuaranteedZeroSideEffects`
        // and immediately abort retries so `dispatch` can NEVER execute twice!
        var serverGuaranteedZeroSideEffects: Bool = {
            if case .drainingForUpgrade = lastError { return true }
            return false
        }()
        guard lastError.isTransientReconnectable,
              (request.isIdempotent || serverGuaranteedZeroSideEffects) else {
            throw lastError
        }

        let reconnectDeadlineNs = DispatchTime.now().uptimeNanoseconds + reconnectBudgetNanoseconds
        var backoffNs = bootstrapIntervalNanoseconds
        var didRebootstrapDuringReconnect = false

        while DispatchTime.now().uptimeNanoseconds < reconnectDeadlineNs {
            try Task.checkCancellation()
            let now = DispatchTime.now().uptimeNanoseconds
            let sleepNs = min(backoffNs, reconnectDeadlineNs > now ? (reconnectDeadlineNs - now) : bootstrapIntervalNanoseconds)
            try await Task.sleep(nanoseconds: max(1_000_000, sleepNs))
            backoffNs = min(150_000_000, backoffNs * 2)

            switch await performSingleAttempt(request, timeoutMs: effectiveTimeoutMs) {
            case .success(let resp):
                if resp.lifecycleState == .drainingForUpgrade,
                   resp.errorCode == GDDEngine.drainingErrorCode {
                    lastError = .drainingForUpgrade(resp.errorMessage ?? "Daemon still draining for upgrade.")
                    serverGuaranteedZeroSideEffects = true
                    continue
                }
                return resp
            case .failure(let retryErr):
                lastError = retryErr
                switch retryErr {
                case .drainingForUpgrade, .socketAbsent, .connectionRefused:
                    break
                default:
                    serverGuaranteedZeroSideEffects = false
                }
                if !request.isIdempotent && !serverGuaranteedZeroSideEffects {
                    throw retryErr
                }
                if retryErr.isBootstrapEligible, !didRebootstrapDuringReconnect, let bootstrapLauncher {
                    didRebootstrapDuringReconnect = true
                    try? bootstrapLauncher()
                }
                if !retryErr.isTransientReconnectable {
                    throw retryErr
                }
            }
        }

        throw lastError
    }

    // MARK: - Non-Blocking Async Unix Domain Socket Transport (Zero Global Thread Pool Occupation)

    private func performSingleAttempt(
        _ request: DaemonRPCRequest,
        timeoutMs: Int32
    ) async -> Result<DaemonRPCResponse, DaemonTransportError> {
        if let transportOverride {
            return await transportOverride(request, timeoutMs)
        }
        return await Self.sendOverFilesystemSocketAsync(
            request,
            socketPath: socketPath,
            timeoutMilliseconds: timeoutMs
        )
    }

    private static func validateAndPrepareSocketAddress(
        socketPath: String
    ) -> Result<sockaddr_un, DaemonTransportError> {
        var st = Darwin.stat()
        guard Darwin.lstat(socketPath, &st) == 0 else {
            let err = errno
            if err == ENOENT {
                return .failure(.socketAbsent("Daemon socket not found at '\(socketPath)'."))
            }
            return .failure(.securityViolation("Unable to stat daemon socket '\(socketPath)' (errno=\(err))."))
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            return .failure(.securityViolation("Path '\(socketPath)' is not a Unix domain socket."))
        }
        guard st.st_uid == Darwin.geteuid() else {
            return .failure(.securityViolation("Daemon socket UID mismatch on '\(socketPath)'."))
        }
        guard (st.st_mode & 0o077) == 0 else {
            return .failure(.securityViolation("Daemon socket '\(socketPath)' must have private 0600 permissions."))
        }
        guard let addr = StageClient.makeUnixSockAddr(path: socketPath) else {
            return .failure(.securityViolation("Daemon socket path exceeds Unix domain sun_path limit."))
        }
        return .success(addr)
    }

    internal enum AsyncFDWaitResult: Sendable {
        case ready
        case timedOut
        case cancelled
    }

    private final class AsyncFDWaitGate: @unchecked Sendable {
        let lock = NSLock()
        var settled = false
        var ioSource: (any DispatchSourceProtocol)?
        var timerSource: DispatchSourceTimer?
        var continuation: CheckedContinuation<AsyncFDWaitResult, Never>?

        func finish(_ outcome: AsyncFDWaitResult) {
            lock.lock()
            guard !settled else {
                lock.unlock()
                return
            }
            settled = true
            let io = ioSource
            let timer = timerSource
            let cont = continuation
            ioSource = nil
            timerSource = nil
            continuation = nil
            lock.unlock()
            timer?.cancel()
            io?.cancel()
            cont?.resume(returning: outcome)
        }
    }

    /// Event-driven non-blocking readiness wait on `asyncIOQueue` (zero blocked GCD threads during 1800s waits).
    private static func waitForFDAsync(
        fd: Int32,
        forWrite: Bool,
        deadlineNs: UInt64
    ) async -> AsyncFDWaitResult {
        if Task.isCancelled { return .cancelled }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadlineNs else { return .timedOut }
        let remainingNs = deadlineNs - now
        let gate = AsyncFDWaitGate()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AsyncFDWaitResult, Never>) in
                gate.lock.lock()
                if gate.settled {
                    gate.lock.unlock()
                    cont.resume(returning: .cancelled)
                    return
                }
                gate.continuation = cont
                let timer = DispatchSource.makeTimerSource(queue: asyncIOQueue)
                timer.schedule(deadline: .now() + .nanoseconds(Int(min(UInt64(Int.max), max(1_000_000, remainingNs)))))
                timer.setEventHandler {
                    gate.finish(.timedOut)
                }
                let src: any DispatchSourceProtocol
                if forWrite {
                    let ws = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: asyncIOQueue)
                    ws.setEventHandler { gate.finish(.ready) }
                    src = ws
                } else {
                    let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: asyncIOQueue)
                    rs.setEventHandler { gate.finish(.ready) }
                    src = rs
                }
                gate.ioSource = src
                gate.timerSource = timer
                gate.lock.unlock()

                timer.resume()
                src.resume()
                if Task.isCancelled {
                    gate.finish(.cancelled)
                }
            }
        } onCancel: {
            gate.finish(.cancelled)
        }
    }

    public static func sendOverFilesystemSocketAsync(
        _ request: DaemonRPCRequest,
        socketPath: String,
        timeoutMilliseconds: Int32
    ) async -> Result<DaemonRPCResponse, DaemonTransportError> {
        var addr: sockaddr_un
        switch validateAndPrepareSocketAddress(socketPath: socketPath) {
        case .failure(let err):
            return .failure(err)
        case .success(let prepared):
            addr = prepared
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(.transientDisconnect("socket(AF_UNIX) failed (errno=\(errno))."))
        }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        configureNonBlocking(fd)

        let connectTimeoutMs = min(max(50, timeoutMilliseconds), 1_500)
        let connectDeadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(connectTimeoutMs) * 1_000_000
        let connectRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRC != 0 {
            let err = errno
            if err == ENOENT {
                return .failure(.socketAbsent("Daemon socket disappeared at '\(socketPath)'."))
            }
            if err == ECONNREFUSED {
                return .failure(.connectionRefused(err))
            }
            guard err == EINPROGRESS else {
                return .failure(.transientDisconnect("Daemon socket connect failed (errno=\(err))."))
            }
            switch await waitForFDAsync(fd: fd, forWrite: true, deadlineNs: connectDeadlineNs) {
            case .timedOut:
                return .failure(.timeout("Timed out connecting to gdd daemon at '\(socketPath)'."))
            case .cancelled:
                return .failure(.transientDisconnect("Cancelled while connecting to gdd daemon."))
            case .ready:
                break
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0 {
                if soErr == ECONNREFUSED {
                    return .failure(.connectionRefused(soErr))
                }
                return .failure(.transientDisconnect("Daemon connection failed (errno=\(soErr))."))
            }
        }

        let ioDeadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(50, timeoutMilliseconds)) * 1_000_000
        return await exchangeAsync(request, overConnectedFD: fd, deadlineNs: ioDeadlineNs)
    }

    private static func exchangeAsync(
        _ request: DaemonRPCRequest,
        overConnectedFD fd: Int32,
        deadlineNs: UInt64
    ) async -> Result<DaemonRPCResponse, DaemonTransportError> {
        guard var payload = try? JSONEncoder().encode(request) else {
            return .failure(.invalidResponse("Failed to encode DaemonRPCRequest."))
        }
        if payload.last != 0x0A {
            payload.append(0x0A)
        }

        var writeOffset = 0
        while writeOffset < payload.count {
            let n = payload.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.write(fd, base.advanced(by: writeOffset), rawBuf.count - writeOffset)
            }
            if n > 0 {
                writeOffset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                switch await waitForFDAsync(fd: fd, forWrite: true, deadlineNs: deadlineNs) {
                case .ready:
                    continue
                case .timedOut:
                    return .failure(.timeout("Timed out writing RPC request to gdd daemon."))
                case .cancelled:
                    return .failure(.transientDisconnect("Cancelled while writing RPC request to gdd daemon."))
                }
            } else {
                return .failure(.transientDisconnect("Failed writing RPC request to gdd daemon (peer closed)."))
            }
        }
        _ = Darwin.shutdown(fd, SHUT_WR)

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while buffer.count <= maxPayloadBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nlOffset = chunk[0..<n].firstIndex(of: 0x0A) {
                    if buffer.count + nlOffset > maxPayloadBytes {
                        return .failure(.invalidResponse("Daemon RPC response exceeded 32MB limit."))
                    }
                    if nlOffset > 0 {
                        buffer.append(chunk, count: nlOffset)
                    }
                    guard !buffer.isEmpty else {
                        return .failure(.transientDisconnect("Empty RPC response line from gdd daemon."))
                    }
                    guard let decoded = try? JSONDecoder().decode(DaemonRPCResponse.self, from: buffer) else {
                        return .failure(.invalidResponse("Malformed DaemonRPCResponse JSON from gdd daemon."))
                    }
                    return .success(decoded)
                }
                if buffer.count + n > maxPayloadBytes {
                    return .failure(.invalidResponse("Daemon RPC response exceeded 32MB frame limit without newline."))
                }
                buffer.append(chunk, count: n)
            } else if n == 0 {
                if buffer.isEmpty {
                    return .failure(.transientDisconnect("EOF while awaiting RPC response from gdd daemon."))
                }
                return .failure(.invalidResponse("Truncated DaemonRPCResponse frame (EOF before newline)."))
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                switch await waitForFDAsync(fd: fd, forWrite: false, deadlineNs: deadlineNs) {
                case .ready:
                    continue
                case .timedOut:
                    return .failure(.timeout("Timed out waiting for RPC response from gdd daemon."))
                case .cancelled:
                    return .failure(.transientDisconnect("Cancelled while waiting for RPC response from gdd daemon."))
                }
            } else {
                return .failure(.transientDisconnect("Socket read error from gdd daemon (errno=\(errno))."))
            }
        }
        return .failure(.invalidResponse("Daemon RPC response exceeded 32MB frame limit."))
    }

    // MARK: - Synchronous Socket Helpers (Used by Synchronous Tests & Server Frame Reader)

    public static func sendOverFilesystemSocket(
        _ request: DaemonRPCRequest,
        socketPath: String,
        timeoutMilliseconds: Int32
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
        var addr: sockaddr_un
        switch validateAndPrepareSocketAddress(socketPath: socketPath) {
        case .failure(let err):
            return .failure(err)
        case .success(let prepared):
            addr = prepared
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(.transientDisconnect("socket(AF_UNIX) failed (errno=\(errno))."))
        }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        configureNonBlocking(fd)

        let connectTimeoutMs = min(max(50, timeoutMilliseconds), 1_500)
        let connectDeadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(connectTimeoutMs) * 1_000_000
        let connectRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectRC != 0 {
            let err = errno
            if err == ENOENT {
                return .failure(.socketAbsent("Daemon socket disappeared at '\(socketPath)'."))
            }
            if err == ECONNREFUSED {
                return .failure(.connectionRefused(err))
            }
            guard err == EINPROGRESS else {
                return .failure(.transientDisconnect("Daemon socket connect failed (errno=\(err))."))
            }
            guard StageClient.waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: connectDeadlineNs) else {
                return .failure(.timeout("Timed out connecting to gdd daemon at '\(socketPath)'."))
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0 {
                if soErr == ECONNREFUSED {
                    return .failure(.connectionRefused(soErr))
                }
                return .failure(.transientDisconnect("Daemon connection failed (errno=\(soErr))."))
            }
        }

        let ioDeadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(50, timeoutMilliseconds)) * 1_000_000
        return exchange(request, overConnectedFD: fd, deadlineNs: ioDeadlineNs)
    }

    public static func exchange(
        _ request: DaemonRPCRequest,
        overConnectedFD fd: Int32,
        timeoutMilliseconds: Int32 = 5_000
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
        configureNonBlocking(fd)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(50, timeoutMilliseconds)) * 1_000_000
        return exchange(request, overConnectedFD: fd, deadlineNs: deadlineNs)
    }

    private enum LineFrameReadOutcome {
        case frame(Data)
        case timedOut
        case eofEmpty
        case truncatedOrOversized
        case ioError(Int32)
    }

    private static func exchange(
        _ request: DaemonRPCRequest,
        overConnectedFD fd: Int32,
        deadlineNs: UInt64
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
        guard let payload = try? JSONEncoder().encode(request) else {
            return .failure(.invalidResponse("Failed to encode DaemonRPCRequest."))
        }
        guard StageClient.writeLineFrame(payload, to: fd, deadlineNs: deadlineNs) else {
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                return .failure(.timeout("Timed out writing RPC request to gdd daemon."))
            }
            return .failure(.transientDisconnect("Failed writing RPC request to gdd daemon (peer closed)."))
        }
        _ = Darwin.shutdown(fd, SHUT_WR)
        switch readLargeLineFrameOutcome(from: fd, deadlineNs: deadlineNs) {
        case .frame(let lineSlice):
            guard !lineSlice.isEmpty else {
                return .failure(.transientDisconnect("Empty RPC response line from gdd daemon."))
            }
            guard let decoded = try? JSONDecoder().decode(DaemonRPCResponse.self, from: lineSlice) else {
                return .failure(.invalidResponse("Malformed DaemonRPCResponse JSON from gdd daemon."))
            }
            return .success(decoded)
        case .timedOut:
            return .failure(.timeout("Timed out reading RPC response from gdd daemon."))
        case .eofEmpty:
            return .failure(.transientDisconnect("EOF while awaiting RPC response from gdd daemon."))
        case .truncatedOrOversized:
            return .failure(.invalidResponse("Truncated or oversized DaemonRPCResponse frame (missing newline)."))
        case .ioError(let code):
            return .failure(.transientDisconnect("Connection closed reading RPC response from gdd daemon (errno=\(code))."))
        }
    }

    private static func readLargeLineFrameOutcome(from fd: Int32, deadlineNs: UInt64) -> LineFrameReadOutcome {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while buffer.count <= maxPayloadBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                // Strictly O(N): scan ONLY the newly appended bytes `chunk[0..<n]` for `0x0A`.
                if let nlOffset = chunk[0..<n].firstIndex(of: 0x0A) {
                    if buffer.count + nlOffset > maxPayloadBytes {
                        return .truncatedOrOversized
                    }
                    if nlOffset > 0 {
                        buffer.append(chunk, count: nlOffset)
                    }
                    return .frame(buffer)
                }
                if buffer.count + n > maxPayloadBytes {
                    return .truncatedOrOversized
                }
                buffer.append(chunk, count: n)
            } else if n == 0 {
                return buffer.isEmpty ? .eofEmpty : .truncatedOrOversized
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                guard StageClient.waitForReady(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs) else {
                    return .timedOut
                }
            } else {
                return .ioError(errno)
            }
        }
        return .truncatedOrOversized
    }

    /// Strict $O(N)$ newline-delimited frame reader up to 32MB:
    /// scans only newly appended chunks for `0x0A` and returns `nil` if `maxPayloadBytes` is exceeded,
    /// `deadlineNs` expires, or EOF arrives before a closing `0x0A` newline.
    public static func readLargeLineFrame(from fd: Int32, deadlineNs: UInt64) -> Data? {
        if case .frame(let slice) = readLargeLineFrameOutcome(from: fd, deadlineNs: deadlineNs) {
            return slice
        }
        return nil
    }

    private static func configureNonBlocking(_ fd: Int32) {
        StageClient.configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
