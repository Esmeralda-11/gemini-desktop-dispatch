import Darwin
import Foundation

@_silgen_name("flock")
private func stageClientPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum StageClientResult: Sendable, Equatable {
    case response(StageIPCResponse)
    case unavailable(String)

    public static var unavailable: StageClientResult { .unavailable("VirtualStageDaemon is not running.") }
    public var isUnavailable: Bool { if case .unavailable = self { return true } else { return false } }
    public var ipcResponse: StageIPCResponse? { if case .response(let r) = self { return r } else { return nil } }
}

public enum StageShutdownOutcome: Sendable, Equatable {
    case stopped(StageIPCResponse)
    case error(String)
}

public struct StageClient: Sendable {
    public static let maxPayloadBytes = 256 * 1024
    public let socketPath, lockPath: String
    public let fallbackDaemonSocketPath, fallbackDaemonLockPath: String?
    public let timeoutMilliseconds: Int32

    public static func derivedStateDir(socketPath: String?, lockPath: String?) -> URL? {
        if let lockPath, !GDDPaths.isShortSocketFallbackPath(lockPath) {
            return URL(fileURLWithPath: lockPath).deletingLastPathComponent()
        }
        if let socketPath, !GDDPaths.isShortSocketFallbackPath(socketPath) {
            return URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        }
        return nil
    }

    public init(stateDir: URL? = nil, socketPath: String? = nil, lockPath: String? = nil, timeoutMilliseconds: Int32 = 400) {
        let effectiveDir = stateDir ?? Self.derivedStateDir(socketPath: socketPath, lockPath: lockPath)
        self.socketPath = socketPath ?? GDDPaths.stageSocketPath(stateDir: effectiveDir)
        self.lockPath = lockPath ?? GDDPaths.stageLockPath(stateDir: effectiveDir)
        self.fallbackDaemonSocketPath = (socketPath == nil) ? GDDPaths.daemonSocketPath(stateDir: effectiveDir) : nil
        self.fallbackDaemonLockPath = (lockPath == nil) ? GDDPaths.daemonLockPath(stateDir: effectiveDir) : nil
        self.timeoutMilliseconds = max(25, timeoutMilliseconds)
    }

    /// Selects the active IPC endpoint, skipping stale/zombie `stage.sock` files whose `stage.lock` is released
    /// when a healthy `gdd.sock` (`fallbackDaemonSocketPath`) is available.
    public func resolveActiveSocketAndLock() -> (socket: String, lock: String) {
        let stageSockPresent = !Self.isSocketAbsent(socketPath)
        if let daemonSock = fallbackDaemonSocketPath, daemonSock != socketPath {
            let stageLockHeld = (Self.probeLockReleaseState(at: lockPath) == .held)
            let daemonSockPresent = !Self.isSocketAbsent(daemonSock)
            if stageSockPresent && stageLockHeld {
                return (socketPath, lockPath)
            }
            if daemonSockPresent {
                return (daemonSock, fallbackDaemonLockPath ?? lockPath)
            }
        }
        if stageSockPresent {
            return (socketPath, lockPath)
        }
        if let daemonSock = fallbackDaemonSocketPath, !Self.isSocketAbsent(daemonSock) {
            return (daemonSock, fallbackDaemonLockPath ?? lockPath)
        }
        return (socketPath, lockPath)
    }

    public func status() -> StageClientResult { send(.status, timeoutOverrideMs: timeoutMilliseconds) }
    public func ensure(windowSize: StageSize? = nil) -> StageClientResult { send(.ensure(windowSize: windowSize), timeoutOverrideMs: max(timeoutMilliseconds, 6_000)) }
    public func park(respectRecallHold: Bool = false, visibleAreaRatio: Double? = nil) -> StageClientResult { send(.park(respectRecallHold: respectRecallHold, visibleAreaRatio: visibleAreaRatio), timeoutOverrideMs: max(timeoutMilliseconds, 3_000)) }
    public func recall(reason: String? = nil) -> StageClientResult { send(.recall(reason: reason), timeoutOverrideMs: max(timeoutMilliseconds, 3_000)) }
    public func releaseHold(reason: String? = nil) -> StageClientResult { send(.releaseHold(reason: reason), timeoutOverrideMs: max(timeoutMilliseconds, 1_500)) }
    public func summon(source: String? = nil) -> StageClientResult { send(.summon(source: source), timeoutOverrideMs: max(timeoutMilliseconds, 3_000)) }
    public func stop() -> StageClientResult { send(.stop, timeoutOverrideMs: max(timeoutMilliseconds, 4_000)) }

    public func waitUntilReady(
        maxAttempts: Int = 40,
        intervalNanoseconds: UInt64 = 50_000_000,
        statusProbe: (@Sendable () -> StageClientResult)? = nil
    ) async -> Bool {
        let probe = statusProbe ?? { self.status() }
        for _ in 0..<max(1, maxAttempts) {
            if !probe().isUnavailable { return true }
            try? await Task.sleep(nanoseconds: intervalNanoseconds)
        }
        return !probe().isUnavailable
    }

    public static func isSocketAbsent(_ path: String) -> Bool {
        var st = Darwin.stat()
        return Darwin.lstat(path, &st) != 0 && errno == ENOENT
    }

    public static func isLockHeld(at lockPath: String) -> Bool {
        if case .held = probeLockReleaseState(at: lockPath) {
            return true
        }
        return false
    }

    private enum LockProbeState: Equatable {
        case released
        case held
        case invalid(Int32)
    }

    private static func probeLockReleaseState(at lockPath: String) -> LockProbeState {
        while true {
            let fd = Darwin.open(lockPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0 {
                let err = errno
                if err == EINTR { continue }
                return (err == ENOENT) ? .released : .invalid(err)
            }
            var rc: Int32
            var err: Int32
            repeat {
                rc = stageClientPosixFlock(fd, LOCK_EX | LOCK_NB)
                err = (rc == 0) ? 0 : errno
            } while rc != 0 && err == EINTR
            if rc == 0 { _ = stageClientPosixFlock(fd, LOCK_UN) }
            _ = Darwin.close(fd)
            if rc == 0 { return .released }
            if err == EWOULDBLOCK || err == EAGAIN { return .held }
            return .invalid(err)
        }
    }

    public func stopAndAwaitRelease(
        timeoutNanoseconds: UInt64 = 5_500_000_000,
        pollNanoseconds: UInt64 = 50_000_000,
        stopProbe: (@Sendable () -> StageClientResult)? = nil
    ) async -> StageShutdownOutcome {
        let target = resolveActiveSocketAndLock()
        let activeSocketPath = target.socket
        let activeLockPath = target.lock
        let routedToUnifiedDaemon = (fallbackDaemonSocketPath != nil && activeSocketPath == fallbackDaemonSocketPath)
        let resp: StageIPCResponse
        switch (stopProbe ?? { self.stop() })() {
        case .response(let r):
            resp = r
        case .unavailable(let detail):
            var sockSt = Darwin.stat()
            if Darwin.lstat(activeSocketPath, &sockSt) == 0 {
                if (sockSt.st_mode & S_IFMT) != S_IFSOCK || sockSt.st_uid != Darwin.geteuid() {
                    return .error("Failed to stop virtual stage daemon (\(detail)).")
                }
            } else if errno != ENOENT {
                return .error("Unable to inspect stage socket at '\(activeSocketPath)' (errno=\(errno)).")
            }
            switch Self.probeLockReleaseState(at: activeLockPath) {
            case .released:
                return .stopped(StageIPCResponse(ok: true, message: "Virtual stage daemon is already stopped."))
            case .held:
                return .error("Failed to stop active virtual stage daemon (\(detail)).")
            case .invalid(let err):
                return .error("Unable to verify stage lock at '\(activeLockPath)' (errno=\(err)).")
            }
        }

        // Unified `gdd daemon` (`gdd.sock`) degrades virtual stage to `.keepBehind` on `gdd stage off`
        // WITHOUT terminating the multi-session daemon process or unlinking `gdd.sock`!
        if routedToUnifiedDaemon || (resp.status?.daemonRunning == true && resp.status?.activeMode != .virtualStage) {
            return .stopped(resp)
        }

        let deadlineNs = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadlineNs {
            var st = Darwin.stat()
            if Darwin.lstat(activeSocketPath, &st) != 0 {
                let err = errno
                if err == ENOENT { break }
                return .error("Unable to verify stage socket cleanup at '\(activeSocketPath)' (errno=\(err)).")
            }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
        var lockReleased = false
        while true {
            switch Self.probeLockReleaseState(at: activeLockPath) {
            case .released:
                lockReleased = true
            case .invalid(let err):
                return .error("Unable to verify stage lock release at '\(activeLockPath)' (errno=\(err)).")
            case .held:
                break
            }
            if lockReleased || DispatchTime.now().uptimeNanoseconds >= deadlineNs { break }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
        guard Self.isSocketAbsent(activeSocketPath), lockReleased else {
            return .error("Timed out waiting for VirtualStageDaemon to release socket/lock.")
        }
        return .stopped(resp)
    }

    public func send(_ request: StageIPCRequest, timeoutOverrideMs: Int32? = nil) -> StageClientResult {
        let primarySocket = resolveActiveSocketAndLock().socket
        let first = sendToSingleSocket(request, targetSocketPath: primarySocket, timeoutOverrideMs: timeoutOverrideMs)
        if first.isUnavailable,
           let daemonSock = fallbackDaemonSocketPath,
           daemonSock != primarySocket,
           !Self.isSocketAbsent(daemonSock) {
            // Automatic fallback when `stage.sock` is a zombie (`ECONNREFUSED` / dead listener) while `gdd.sock` is healthy.
            return sendToSingleSocket(request, targetSocketPath: daemonSock, timeoutOverrideMs: timeoutOverrideMs)
        }
        return first
    }

    private func sendToSingleSocket(
        _ request: StageIPCRequest,
        targetSocketPath: String,
        timeoutOverrideMs: Int32?
    ) -> StageClientResult {
        var st = Darwin.stat()
        guard Darwin.lstat(targetSocketPath, &st) == 0 else { return .unavailable("Stage socket not found at '\(targetSocketPath)'.") }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { return .unavailable("Path '\(targetSocketPath)' is not a Unix domain socket.") }
        guard st.st_uid == Darwin.geteuid() else { return .unavailable("Stage socket UID mismatch on '\(targetSocketPath)'.") }
        guard var addr = Self.makeUnixSockAddr(path: targetSocketPath) else { return .unavailable("Stage socket path exceeds Unix domain sun_path limit.") }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unavailable("socket(AF_UNIX) failed (errno=\(errno)).") }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        Self.configureNonBlocking(fd)

        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(25, timeoutOverrideMs ?? timeoutMilliseconds)) * 1_000_000
        let connectRC = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if connectRC != 0 {
            let err = errno
            guard err == EINPROGRESS else { return .unavailable("Stage daemon offline (errno=\(err)).") }
            guard Self.waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs) else { return .unavailable("Timed out connecting to stage daemon.") }
            var soErr: Int32 = 0, soLen = socklen_t(MemoryLayout<Int32>.size)
            if Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0 {
                return .unavailable("Stage daemon connection refused (errno=\(soErr)).")
            }
        }
        return Self.exchange(request, overConnectedFD: fd, deadlineNs: deadlineNs)
    }

    public static func exchange(_ request: StageIPCRequest, overConnectedFD fd: Int32, timeoutMilliseconds: Int32 = 1_000) -> StageClientResult {
        configureNonBlocking(fd)
        return exchange(request, overConnectedFD: fd, deadlineNs: DispatchTime.now().uptimeNanoseconds + UInt64(max(25, timeoutMilliseconds)) * 1_000_000)
    }

    private static func exchange(_ request: StageIPCRequest, overConnectedFD fd: Int32, deadlineNs: UInt64) -> StageClientResult {
        guard let payload = try? JSONEncoder().encode(request) else { return .unavailable("Failed to encode StageIPCRequest.") }
        guard writeLineFrame(payload, to: fd, deadlineNs: deadlineNs) else { return .unavailable("Failed to write IPC request to stage daemon.") }
        _ = Darwin.shutdown(fd, SHUT_WR)
        guard let lineSlice = readLineFrame(from: fd, deadlineNs: deadlineNs), !lineSlice.isEmpty,
              let decoded = try? JSONDecoder().decode(StageIPCResponse.self, from: lineSlice) else {
            return .unavailable("Invalid or empty JSON response from stage daemon.")
        }
        return .response(decoded)
    }

    public static func writeLineFrame(_ payload: Data, to fd: Int32, deadlineNs: UInt64) -> Bool {
        var framed = payload
        if framed.last != 0x0A { framed.append(0x0A) }
        return framed.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            var offset = 0
            while offset < rawBuf.count {
                guard waitForReady(fd: fd, events: Int16(POLLOUT), deadlineNs: deadlineNs) else { return false }
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 { offset += n }
                else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                else { return false }
            }
            return true
        }
    }

    public static func readLineFrame(from fd: Int32, deadlineNs: UInt64) -> Data? {
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count <= maxPayloadBytes {
            guard waitForReady(fd: fd, events: Int16(POLLIN), deadlineNs: deadlineNs) else { return nil }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nlOffset = chunk[0..<n].firstIndex(of: 0x0A) {
                    if buffer.count + nlOffset > maxPayloadBytes { return nil }
                    if nlOffset > 0 { buffer.append(chunk, count: nlOffset) }
                    return buffer
                }
                if buffer.count + n > maxPayloadBytes { return nil }
                buffer.append(chunk, count: n)
            } else if n == 0 {
                return nil
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return nil
            }
        }
        return nil
    }

    public static func makeUnixSockAddr(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8), capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard !utf8.isEmpty, utf8.count < capacity else { return nil }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<capacity { buf[i] = 0 }
            for (i, byte) in utf8.enumerated() { buf[i] = byte }
        }
        return addr
    }

    public static func configureNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func configureNonBlocking(_ fd: Int32) {
        configureNoSigPipe(fd)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }

    public static func waitForReady(fd: Int32, events: Int16, deadlineNs: UInt64) -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineNs else { return false }
            let remainingMs = Int32(min(UInt64(Int32.max), max(1, (deadlineNs - now) / 1_000_000)))
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, remainingMs)
            if rc > 0 {
                if (pfd.revents & Int16(POLLNVAL)) != 0 { return false }
                return (pfd.revents & (events | Int16(POLLHUP) | Int16(POLLERR))) != 0
            }
            if rc < 0 && errno == EINTR { continue }
            return false
        }
    }
}
