import Darwin
import Foundation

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
/// - Performs on-demand silent bootstrap (`open -g -j ~/Applications/gdd.app --args daemon`) on `ENOENT` / `ECONNREFUSED`
///   with 15ms retry backoff (default budget 150ms, configurable).
/// - Automatically reconnects within 1.0s when `gdd daemon` drains and restarts for an upgrade, retrying idempotent
///   requests (and pre-execution `DAEMON_DRAINING_FOR_UPGRADE` rejections) transparently.
public struct DaemonClient: Sendable {
    public static let maxPayloadBytes = 32 * 1024 * 1024
    public static let defaultBootstrapIntervalNanoseconds: UInt64 = 15_000_000
    public static let defaultBootstrapBudgetNanoseconds: UInt64 = 150_000_000
    public static let defaultReconnectBudgetNanoseconds: UInt64 = 1_000_000_000

    public typealias BootstrapLauncher = @Sendable () throws -> Void
    public typealias SingleAttemptTransport = @Sendable (_ request: DaemonRPCRequest, _ timeoutMs: Int32) async -> Result<DaemonRPCResponse, DaemonTransportError>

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

    /// Production default silent on-demand launcher:
    /// Prefers `/usr/bin/open -g -j ~/Applications/gdd.app --args daemon` when the canonical signed app bundle exists,
    /// falling back cleanly to spawning the current `gdd` binary with `daemon` arguments when running unpackaged.
    public static func defaultBootstrapLaunch(stateDir: URL? = nil, socketPath: String? = nil) throws {
        var daemonArgs: [String] = ["daemon"]
        if let socketPath, socketPath != GDDPaths.defaultDaemonSocketFilePath {
            daemonArgs.append(contentsOf: ["--socket", socketPath])
            let derivedLock = URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("gdd.lock").path
            daemonArgs.append(contentsOf: ["--lock", derivedLock])
        } else if let stateDir {
            daemonArgs.append(contentsOf: ["--socket", GDDPaths.daemonSocketPath(stateDir: stateDir)])
            daemonArgs.append(contentsOf: ["--lock", GDDPaths.daemonLockPath(stateDir: stateDir)])
        }

        let appURL = GDDPaths.canonicalAppBundleURL
        let appBinaryURL = appURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent("gdd")

        let proc = Process()
        if stateDir == nil,
           (socketPath == nil || socketPath == GDDPaths.defaultDaemonSocketFilePath),
           FileManager.default.isExecutableFile(atPath: appBinaryURL.path) {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-g", "-j", appURL.path, "--args"] + daemonArgs
        } else if let execPath = BinaryHotReloader.resolveExecutablePath(),
                  FileManager.default.isExecutableFile(atPath: execPath) {
            proc.executableURL = URL(fileURLWithPath: execPath)
            proc.arguments = daemonArgs
        } else if FileManager.default.isExecutableFile(atPath: appBinaryURL.path) {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-g", "-j", appURL.path, "--args"] + daemonArgs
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
        let waitSec = arguments.objectValue?["wait_seconds"]?.intValue ?? 100
        let computedTimeoutMs = Int32(min(1_900_000, max(Int(timeoutMilliseconds), (waitSec + 30) * 1_000)))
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
            return .error(
                "Daemon proxy error: \(err.localizedDescription)",
                errorCode: "daemon_unavailable",
                recoverable: err.isTransientReconnectable
            )
        } catch {
            return .error(
                "Daemon proxy error: \(error.localizedDescription)",
                errorCode: "daemon_unavailable",
                recoverable: true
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

    // MARK: - Resilient RPC Execution (On-Demand Bootstrap + <1s Upgrade Reconnect)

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

        // Phase B: Graceful upgrade / transient socket flash-disconnect reconnect (< 1.0s backoff).
        // Safe to retry whenever `request.isIdempotent` OR the server explicitly rejected pre-execution with `DAEMON_DRAINING_FOR_UPGRADE`.
        let serverGuaranteedZeroSideEffects: Bool = {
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
                    continue
                }
                return resp
            case .failure(let retryErr):
                lastError = retryErr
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

    // MARK: - Low-Level Unix Domain Socket Transport

    private func performSingleAttempt(
        _ request: DaemonRPCRequest,
        timeoutMs: Int32
    ) async -> Result<DaemonRPCResponse, DaemonTransportError> {
        if let transportOverride {
            return await transportOverride(request, timeoutMs)
        }
        let sockPath = socketPath
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.sendOverFilesystemSocket(request, socketPath: sockPath, timeoutMilliseconds: timeoutMs))
            }
        }
    }

    public static func sendOverFilesystemSocket(
        _ request: DaemonRPCRequest,
        socketPath: String,
        timeoutMilliseconds: Int32
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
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
        guard var addr = StageClient.makeUnixSockAddr(path: socketPath) else {
            return .failure(.securityViolation("Daemon socket path exceeds Unix domain sun_path limit."))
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

    private static func exchange(
        _ request: DaemonRPCRequest,
        overConnectedFD fd: Int32,
        deadlineNs: UInt64
    ) -> Result<DaemonRPCResponse, DaemonTransportError> {
        guard let payload = try? JSONEncoder().encode(request) else {
            return .failure(.invalidResponse("Failed to encode DaemonRPCRequest."))
        }
        guard StageClient.writeLineFrame(payload, to: fd, deadlineNs: deadlineNs) else {
            return .failure(.transientDisconnect("Failed writing RPC request to gdd daemon (peer closed)."))
        }
        _ = Darwin.shutdown(fd, SHUT_WR)
        guard let lineSlice = readLargeLineFrame(from: fd, deadlineNs: deadlineNs) else {
            return .failure(.transientDisconnect("Connection closed or timed out reading RPC response from gdd daemon."))
        }
        guard !lineSlice.isEmpty else {
            return .failure(.transientDisconnect("EOF while awaiting RPC response from gdd daemon."))
        }
        guard let decoded = try? JSONDecoder().decode(DaemonRPCResponse.self, from: lineSlice) else {
            return .failure(.invalidResponse("Malformed DaemonRPCResponse JSON from gdd daemon."))
        }
        return .success(decoded)
    }

    public static func readLargeLineFrame(from fd: Int32, deadlineNs: UInt64) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while buffer.count < maxPayloadBytes {
            guard StageClient.waitForReady(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs) else {
                return nil
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(chunk, count: n)
                if buffer.contains(0x0A) { break }
            } else if n == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return nil
            }
        }
        return buffer.firstIndex(of: 0x0A).map { Data(buffer.prefix(upTo: $0)) } ?? buffer
    }

    private static func configureNonBlocking(_ fd: Int32) {
        StageClient.configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
