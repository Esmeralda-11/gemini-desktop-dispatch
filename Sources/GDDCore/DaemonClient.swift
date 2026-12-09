import Darwin
import Foundation
import os

public enum DaemonTransportError: Error, Sendable, Equatable, LocalizedError {
    case socketAbsent(String), connectionRefused(Int32), transientDisconnect(String), drainingForUpgrade(String)
    case securityViolation(String), timeout(String), bootstrapFailed(String), invalidResponse(String)

    public var isBootstrapEligible: Bool {
        switch self {
        case .socketAbsent, .connectionRefused: return true
        default: return false
        }
    }
    public var isTransientReconnectable: Bool {
        switch self {
        case .socketAbsent, .connectionRefused, .transientDisconnect, .drainingForUpgrade: return true
        default: return false
        }
    }
    public var errorDescription: String? {
        switch self {
        case .socketAbsent(let m), .transientDisconnect(let m), .drainingForUpgrade(let m),
             .securityViolation(let m), .timeout(let m), .bootstrapFailed(let m), .invalidResponse(let m): return m
        case .connectionRefused(let c): return "gdd daemon connection refused (errno=\(c))."
        }
    }
}

public struct DaemonClient: Sendable {
    public static let maxPayloadBytes = 32 * 1024 * 1024
    public static let defaultBootstrapIntervalNanoseconds: UInt64 = 15_000_000
    public static let defaultBootstrapBudgetNanoseconds: UInt64 = 2_500_000_000
    public static let defaultReconnectBudgetNanoseconds: UInt64 = 6_000_000_000
    public static let defaultLongWaitSeconds: Int = 1_800
    private static let asyncIOQueue = DispatchQueue(label: "com.gdd.daemon-client.io", qos: .userInitiated, attributes: .concurrent)

    public typealias BootstrapLauncher = @Sendable () throws -> Void
    public typealias SingleAttemptTransport = @Sendable (_ request: DaemonRPCRequest, _ timeoutMs: Int32) async -> Result<DaemonRPCResponse, DaemonTransportError>

    public let stateDir: URL?
    public let socketPath: String
    public let identity: DaemonClientIdentity
    public let timeoutMilliseconds: Int32
    public let bootstrapIntervalNanoseconds, bootstrapBudgetNanoseconds, reconnectBudgetNanoseconds: UInt64
    private let bootstrapLauncher: BootstrapLauncher?
    private let transportOverride: SingleAttemptTransport?

    public init(
        stateDir: URL? = nil, socketPath: String? = nil, identity: DaemonClientIdentity = .resolved(),
        timeoutMilliseconds: Int32 = 30_000,
        bootstrapIntervalNanoseconds: UInt64 = DaemonClient.defaultBootstrapIntervalNanoseconds,
        bootstrapBudgetNanoseconds: UInt64 = DaemonClient.defaultBootstrapBudgetNanoseconds,
        reconnectBudgetNanoseconds: UInt64 = DaemonClient.defaultReconnectBudgetNanoseconds,
        enableAutoBootstrap: Bool = true, bootstrapLauncher: BootstrapLauncher? = nil,
        transportOverride: SingleAttemptTransport? = nil
    ) {
        let sock = socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        (self.stateDir, self.socketPath, self.identity) = (stateDir, sock, identity)
        self.timeoutMilliseconds = max(50, timeoutMilliseconds)
        self.bootstrapIntervalNanoseconds = max(1_000_000, bootstrapIntervalNanoseconds)
        self.bootstrapBudgetNanoseconds = max(self.bootstrapIntervalNanoseconds, bootstrapBudgetNanoseconds)
        self.reconnectBudgetNanoseconds = max(self.bootstrapIntervalNanoseconds, reconnectBudgetNanoseconds)
        self.bootstrapLauncher = bootstrapLauncher ?? (enableAutoBootstrap ? { @Sendable in try Self.defaultBootstrapLaunch(stateDir: stateDir, socketPath: sock) } : nil)
        self.transportOverride = transportOverride
    }

    public static func inMemory(engine: GDDEngine, identity: DaemonClientIdentity = .resolved()) -> DaemonClient {
        DaemonClient(identity: identity, enableAutoBootstrap: false, transportOverride: { req, _ in .success(await engine.handleRPC(req)) })
    }

    public func withIdentity(_ newIdentity: DaemonClientIdentity) -> DaemonClient {
        DaemonClient(
            stateDir: stateDir, socketPath: socketPath, identity: newIdentity, timeoutMilliseconds: timeoutMilliseconds,
            bootstrapIntervalNanoseconds: bootstrapIntervalNanoseconds, bootstrapBudgetNanoseconds: bootstrapBudgetNanoseconds,
            reconnectBudgetNanoseconds: reconnectBudgetNanoseconds, enableAutoBootstrap: bootstrapLauncher != nil,
            bootstrapLauncher: bootstrapLauncher, transportOverride: transportOverride
        )
    }

    public static func buildBootstrapDaemonArguments(stateDir: URL? = nil, socketPath: String? = nil) -> [String] {
        var args = ["daemon"]
        if let stateDir {
            args += ["--state-dir", stateDir.standardizedFileURL.path]
            if let socketPath, socketPath != GDDPaths.daemonSocketPath(stateDir: stateDir) { args += ["--socket", socketPath] }
        } else if let socketPath, socketPath != GDDPaths.defaultDaemonSocketFilePath {
            args += ["--socket", socketPath]
            if !GDDPaths.isShortSocketFallbackPath(socketPath) {
                args += ["--lock", URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("gdd.lock").path]
            }
        }
        return args
    }

    public static func defaultBootstrapLaunch(stateDir: URL? = nil, socketPath: String? = nil) throws {
        let daemonArgs = buildBootstrapDaemonArguments(stateDir: stateDir, socketPath: socketPath)
        let appURL = GDDPaths.canonicalAppBundleURL
        let hasApp = FileManager.default.isExecutableFile(atPath: appURL.appendingPathComponent("Contents/MacOS/gdd").path)
        let curExec = DaemonUpgradeWatcher.resolveExecutablePath().flatMap {
            URL(fileURLWithPath: $0).lastPathComponent == "gdd" && FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        }
        let useAppBundle = hasApp && ((stateDir == nil && (socketPath == nil || socketPath == GDDPaths.defaultDaemonSocketFilePath)) || curExec == nil)
        guard useAppBundle || curExec != nil else { throw DaemonTransportError.bootstrapFailed("Unable to locate ~/Applications/gdd.app or current gdd binary.") }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: useAppBundle ? "/usr/bin/open" : curExec!)
        proc.arguments = useAppBundle ? (["-n", "-g", "-j", appURL.path, "--args"] + daemonArgs) : daemonArgs
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    public func ping() async throws -> DaemonHealthSnapshot {
        guard let h = try await call(DaemonRPCRequest(method: .ping, identity: identity), timeoutOverrideMs: min(timeoutMilliseconds, 2_000)).health else {
            throw DaemonTransportError.invalidResponse("Missing health snapshot.")
        }
        return h
    }

    public func stage(_ directive: StageDirective) async throws -> StageOutcome {
        guard let out = try await call(DaemonRPCRequest(method: .stage, identity: identity, stageDirective: directive), timeoutOverrideMs: min(timeoutMilliseconds, 6_000)).stageOutcome else {
            throw DaemonTransportError.invalidResponse("Missing stage_outcome.")
        }
        return out
    }

    public static func parseRequestedWaitSeconds(from arguments: JSONValue) -> Int? {
        guard let obj = arguments.objectValue else { return nil }
        for key in ["wait_seconds", "timeout", "timeout_seconds"] {
            guard let val = obj[key] else { continue }
            if let i = val.intValue { return max(1, i) }
            if case .double(let d) = val, d.isFinite { return max(1, Int(d.rounded())) }
            if let s = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), let d = Double(s), d.isFinite { return max(1, Int(d.rounded())) }
        }
        return nil
    }

    public static func resolveEffectiveTimeoutMilliseconds(method: DaemonRPCMethod, toolName: String, arguments: JSONValue, baseTimeoutMs: Int32) -> Int32 {
        let obj = arguments.objectValue ?? [:]
        if let sec = parseRequestedWaitSeconds(from: arguments) { return Int32(min(2_100_000, max(Int(baseTimeoutMs), (sec + 60) * 1_000))) }
        let longMs = Int32(min(2_100_000, max(Int(baseTimeoutMs), (defaultLongWaitSeconds + 60) * 1_000)))
        switch method {
        case .dispatch:
            return ((obj["detach"]?.boolValue == true) || (obj["no_wait"]?.boolValue == true)) ? Int32(max(Int(baseTimeoutMs), 130_000)) : longMs
        case .continueTool:
            let noWait = (obj["no_wait"]?.boolValue == true) || (obj["detach"]?.boolValue == true)
            return (!noWait && obj["action"]?.stringValue?.lowercased() != "cancel") ? longMs : Int32(max(Int(baseTimeoutMs), 30_000))
        default:
            return Int32(max(50, Int(baseTimeoutMs)))
        }
    }

    public static func classifyToolMethod(name: String, arguments: JSONValue) -> DaemonRPCMethod {
        _ = arguments
        return name == "dispatch" ? .dispatch : (name == "continue" ? .continueTool : .inspect)
    }

    public func executeTool(name: String, arguments: JSONValue, timeoutOverrideMs: Int32? = nil) async -> ToolCallOutcome {
        let method = Self.classifyToolMethod(name: name, arguments: arguments)
        let req = DaemonRPCRequest(method: method, identity: identity, toolName: name, arguments: arguments)
        let effMs = timeoutOverrideMs ?? Self.resolveEffectiveTimeoutMilliseconds(method: method, toolName: name, arguments: arguments, baseTimeoutMs: timeoutMilliseconds)
        do {
            let resp = try await call(req, timeoutOverrideMs: effMs)
            if let payload = resp.toolPayload { return ToolCallOutcome(payload: payload, isError: resp.toolIsError ?? !resp.ok) }
            return .error(resp.errorMessage ?? "Empty tool payload.", errorCode: resp.errorCode ?? "daemon_rpc_failed", recoverable: resp.errorCode == GDDEngine.drainingErrorCode)
        } catch let err as DaemonTransportError {
            let code = { if case .timeout = err { return "daemon_timeout" }; return "daemon_unavailable" }()
            return .error("Daemon error: \(err.localizedDescription)", errorCode: code, recoverable: err.isTransientReconnectable)
        } catch {
            return .error("Daemon error: \(error.localizedDescription)", errorCode: "daemon_unavailable", recoverable: false)
        }
    }

    public func call(_ request: DaemonRPCRequest, timeoutOverrideMs: Int32? = nil) async throws -> DaemonRPCResponse {
        let effMs = max(50, timeoutOverrideMs ?? timeoutMilliseconds)
        let sendOnce: () async -> Result<DaemonRPCResponse, DaemonTransportError> = {
            let raw = transportOverride != nil ? await transportOverride!(request, effMs) : await Self.sendOverFilesystemSocketAsync(request, socketPath: socketPath, timeoutMilliseconds: effMs)
            if case .success(let r) = raw, r.lifecycleState == .drainingForUpgrade, r.errorCode == GDDEngine.drainingErrorCode {
                return .failure(.drainingForUpgrade(r.errorMessage ?? "Daemon draining."))
            }
            return raw
        }

        var lastError: DaemonTransportError
        switch await sendOnce() {
        case .success(let resp): return resp
        case .failure(let err): lastError = err
        }

        var didBootstrap = false
        if lastError.isBootstrapEligible, let bootstrapLauncher {
            didBootstrap = true
            do { try bootstrapLauncher() } catch { throw DaemonTransportError.bootstrapFailed("Failed to auto-bootstrap gdd daemon: \(error.localizedDescription)") }
        } else if case .socketAbsent = lastError {
            throw lastError
        }
        var zeroSideEffects = { if case .drainingForUpgrade = lastError { return true }; return false }()
        guard didBootstrap || (lastError.isTransientReconnectable && (request.isIdempotent || zeroSideEffects)) else { throw lastError }

        let budget = didBootstrap && !(request.isIdempotent || zeroSideEffects) ? bootstrapBudgetNanoseconds : max(bootstrapBudgetNanoseconds, reconnectBudgetNanoseconds)
        let deadline = DispatchTime.now().uptimeNanoseconds + budget
        var sleepNs = bootstrapIntervalNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            try Task.checkCancellation()
            let now = DispatchTime.now().uptimeNanoseconds
            try await Task.sleep(nanoseconds: max(1_000_000, min(sleepNs, deadline > now ? deadline - now : bootstrapIntervalNanoseconds)))
            if !didBootstrap || !lastError.isBootstrapEligible { sleepNs = min(150_000_000, sleepNs * 2) }
            switch await sendOnce() {
            case .success(let resp): return resp
            case .failure(let err):
                lastError = err
                if case .drainingForUpgrade = err { zeroSideEffects = true }
                else if !err.isBootstrapEligible { zeroSideEffects = false }
                if err.isBootstrapEligible, !didBootstrap, let bootstrapLauncher { didBootstrap = true; try? bootstrapLauncher() }
                if !err.isTransientReconnectable { throw err }
                if !request.isIdempotent && !zeroSideEffects && !(didBootstrap && err.isBootstrapEligible) { throw err }
            }
        }
        throw lastError
    }

    private static func openAndConnect(_ socketPath: String, timeoutMilliseconds: Int32, cancelled: @Sendable () -> Bool = { false }) -> Result<Int32, DaemonTransportError> {
        var st = Darwin.stat()
        guard Darwin.lstat(socketPath, &st) == 0 else {
            return errno == ENOENT ? .failure(.socketAbsent("Socket absent at '\(socketPath)'.")) : .failure(.securityViolation("lstat failed on '\(socketPath)'."))
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == Darwin.geteuid(), (st.st_mode & 0o077) == 0,
              var addr = UnixSocketIO.makeSockAddr(path: socketPath) else {
            return .failure(.securityViolation("Invalid or non-0600 daemon socket at '\(socketPath)'."))
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.transientDisconnect("socket(AF_UNIX) failed.")) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        UnixSocketIO.setNonBlocking(fd)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if rc == 0 { return .success(fd) }
        let err = errno
        guard err == EINPROGRESS else {
            _ = Darwin.close(fd)
            return err == ENOENT ? .failure(.socketAbsent("Socket absent.")) : (err == ECONNREFUSED ? .failure(.connectionRefused(err)) : .failure(.transientDisconnect("Connect error \(err).")))
        }
        let connDl = DispatchTime.now().uptimeNanoseconds + UInt64(min(max(50, timeoutMilliseconds), 1_500)) * 1_000_000
        guard !cancelled(), UnixSocketIO.waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: connDl), !cancelled() else {
            _ = Darwin.close(fd)
            return cancelled() ? .failure(.transientDisconnect("Cancelled.")) : .failure(.timeout("Connect timeout."))
        }
        var soErr: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
            _ = Darwin.close(fd)
            return soErr == ECONNREFUSED ? .failure(.connectionRefused(soErr)) : .failure(.transientDisconnect("Connect error \(soErr)."))
        }
        return .success(fd)
    }

    public static func sendOverFilesystemSocketAsync(_ request: DaemonRPCRequest, socketPath: String, timeoutMilliseconds: Int32) async -> Result<DaemonRPCResponse, DaemonTransportError> {
        var preSt = Darwin.stat()
        if Darwin.lstat(socketPath, &preSt) != 0 && errno == ENOENT { return .failure(.socketAbsent("Socket absent at '\(socketPath)'.")) }
        let box = OSAllocatedUnfairLock<(fd: Int32, cancelled: Bool)>(initialState: (-1, false))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                asyncIOQueue.async {
                    switch openAndConnect(socketPath, timeoutMilliseconds: timeoutMilliseconds, cancelled: { box.withLock { $0.cancelled } }) {
                    case .failure(let err): cont.resume(returning: .failure(err))
                    case .success(let fd):
                        let cancelled = box.withLock { s -> Bool in s.fd = fd; return s.cancelled }
                        if cancelled { _ = Darwin.shutdown(fd, SHUT_RDWR) }
                        let out = cancelled ? .failure(.transientDisconnect("Cancelled.")) : exchange(request, overConnectedFD: fd, timeoutMilliseconds: timeoutMilliseconds)
                        box.withLock { $0.fd = -1 }
                        _ = Darwin.close(fd)
                        cont.resume(returning: out)
                    }
                }
            }
        } onCancel: {
            let fd = box.withLock { s -> Int32 in s.cancelled = true; return s.fd }
            if fd >= 0 { _ = Darwin.shutdown(fd, SHUT_RDWR) }
        }
    }

    public static func sendOverFilesystemSocket(_ request: DaemonRPCRequest, socketPath: String, timeoutMilliseconds: Int32) -> Result<DaemonRPCResponse, DaemonTransportError> {
        switch openAndConnect(socketPath, timeoutMilliseconds: timeoutMilliseconds) {
        case .failure(let err): return .failure(err)
        case .success(let fd):
            defer { _ = Darwin.close(fd) }
            return exchange(request, overConnectedFD: fd, timeoutMilliseconds: timeoutMilliseconds)
        }
    }

    public static func exchange(_ request: DaemonRPCRequest, overConnectedFD fd: Int32, timeoutMilliseconds: Int32 = 5_000) -> Result<DaemonRPCResponse, DaemonTransportError> {
        UnixSocketIO.setNonBlocking(fd)
        let dl = DispatchTime.now().uptimeNanoseconds + UInt64(max(50, timeoutMilliseconds)) * 1_000_000
        guard let payload = try? JSONEncoder().encode(request) else { return .failure(.invalidResponse("Encode failed.")) }
        guard UnixSocketIO.writeLineFrame(payload, to: fd, deadlineNs: dl) else {
            return DispatchTime.now().uptimeNanoseconds >= dl ? .failure(.timeout("Write timeout.")) : .failure(.transientDisconnect("Write failed."))
        }
        _ = Darwin.shutdown(fd, SHUT_WR)
        switch UnixSocketIO.readLineFrame(from: fd, maxBytes: maxPayloadBytes, deadlineNs: dl) {
        case .frame(let s):
            guard !s.isEmpty else { return .failure(.transientDisconnect("Empty response.")) }
            return (try? JSONDecoder().decode(DaemonRPCResponse.self, from: s)).map(Result.success) ?? .failure(.invalidResponse("Malformed JSON."))
        case .timedOut: return .failure(.timeout("Read timeout."))
        case .eofEmpty: return .failure(.transientDisconnect("EOF."))
        case .malformedOrOversized: return .failure(.invalidResponse("Truncated or oversized frame."))
        case .ioError(let c): return .failure(.transientDisconnect("Read error \(c)."))
        }
    }

    public static func readLargeLineFrame(from fd: Int32, deadlineNs: UInt64) -> Data? {
        if case .frame(let s) = UnixSocketIO.readLineFrame(from: fd, maxBytes: maxPayloadBytes, deadlineNs: deadlineNs) { return s }
        return nil
    }
}
