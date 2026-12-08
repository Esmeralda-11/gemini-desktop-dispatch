import Darwin
import Foundation
import GDDCore
import os

// Disambiguate POSIX `flock(2)` from Darwin's `struct flock`.
@_silgen_name("flock")
private func stagePosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Single-instance lightweight Unix-domain socket daemon owning the lifetime of `CGVirtualDisplay`
/// handles and guaranteeing recall-before-destroy window safety on `stop`, `SIGTERM`, and `SIGINT`.
public final class VirtualStageDaemon: Sendable {
    public let socketPath: String
    public let lockPath: String
    public let manager: VirtualStageManager

    private struct RuntimeState {
        var lockFD: Int32 = -1
        var listenFD: Int32 = -1
        var stopRequested: Bool = false
        var shutdownCompleted: Bool = false
    }

    private let state = OSAllocatedUnfairLock<RuntimeState>(initialState: RuntimeState())

    public init(
        stateDir: URL? = nil,
        socketPath: String? = nil,
        lockPath: String? = nil,
        manager: VirtualStageManager? = nil
    ) {
        self.socketPath = socketPath ?? GDDPaths.stageSocketPath(stateDir: stateDir)
        self.lockPath = lockPath ?? GDDPaths.stageLockPath(stateDir: stateDir)
        self.manager = manager ?? VirtualStageManager(daemonPID: Darwin.getpid())
    }

    deinit {
        cleanupDescriptors()
    }

    /// Requests graceful shutdown of the daemon loop (safe to invoke from signal handlers or tests).
    public func requestStop() {
        let listenFD = state.withLock { s -> Int32 in
            s.stopRequested = true
            return s.listenFD
        }
        if listenFD >= 0 {
            _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        }
    }

    /// Runs the single-instance IPC loop until a `stop` command, `SIGTERM`, `SIGINT`, or Task cancellation arrives.
    /// Always recalls `Gemini.app` back to the primary display BEFORE destroying virtual display handles.
    public func run(installSignalHandlers: Bool = true) async throws {
        try acquireSingleInstanceLock()
        do {
            try bindPrivateSocket()
        } catch {
            cleanupDescriptors()
            throw error
        }

        var signalSources: [any DispatchSourceSignal] = []
        if installSignalHandlers {
            signalSources = installTerminationSignalSources()
        }
        defer {
            for src in signalSources {
                src.cancel()
            }
            cleanupDescriptors()
        }

        await withTaskCancellationHandler {
            await serveLoop()
        } onCancel: {
            self.requestStop()
        }

        _ = await performSafeShutdownOnce(reason: "daemon_exit")
    }

    // MARK: - Single-Instance Lock & 0600 Socket Setup

    /// Acquires the exclusive non-blocking `0600` `stage.lock` single-instance lock.
    internal func acquireSingleInstanceLock() throws {
        let lockParent = URL(fileURLWithPath: lockPath).deletingLastPathComponent()
        try GDDPaths.ensurePrivateDirectory(lockParent)

        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw VirtualStageError.daemonAlreadyRunning(
                "Unable to open stage lock file '\(lockPath)' (errno=\(errno))."
            )
        }
        _ = Darwin.fchmod(fd, 0o600)

        guard stagePosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonAlreadyRunning(
                "VirtualStageDaemon is already running (lock '\(lockPath)' busy, errno=\(err))."
            )
        }

        _ = Darwin.ftruncate(fd, 0)
        let pidText = "\(Darwin.getpid())\n"
        _ = pidText.withCString { ptr in
            Darwin.write(fd, ptr, strlen(ptr))
        }

        state.withLock { $0.lockFD = fd }
    }

    private func bindPrivateSocket() throws {
        let sockParent = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try GDDPaths.ensurePrivateDirectory(sockParent)

        // Safe because we already hold the exclusive `stage.lock` single-instance flock.
        _ = Darwin.unlink(socketPath)

        guard var addr = StageClient.makeUnixSockAddr(path: socketPath) else {
            throw VirtualStageError.daemonSocketBindFailed(
                "Stage socket path '\(socketPath)' exceeds Unix domain sun_path limit."
            )
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw VirtualStageError.daemonSocketBindFailed("socket(AF_UNIX) failed (errno=\(errno)).")
        }

        StageClient.configureNoSigPipe(fd)
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        // Parent directory is enforced 0700 (owner-only), so binding without mutating the
        // process-global umask avoids cross-thread directory-permission races while still
        // preventing any non-owner access before `chmod(0600)` completes.
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno

        guard bindRC == 0 else {
            _ = Darwin.close(fd)
            throw VirtualStageError.daemonSocketBindFailed(
                "bind('\(socketPath)') failed (errno=\(bindErrno))."
            )
        }

        _ = Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw VirtualStageError.daemonSocketBindFailed(
                "listen('\(socketPath)') failed (errno=\(err))."
            )
        }

        let origFlags = Darwin.fcntl(fd, F_GETFL, 0)
        if origFlags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
        }

        state.withLock { $0.listenFD = fd }
    }

    private func installTerminationSignalSources() -> [any DispatchSourceSignal] {
        let queue = DispatchQueue(label: "com.gdd.virtual-stage.signals", qos: .userInitiated)
        var sources: [any DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            src.setEventHandler { [weak self] in
                self?.requestStop()
            }
            src.resume()
            sources.append(src)
        }
        return sources
    }

    // MARK: - Lightweight Event Loop & Connection Handler

    private func serveLoop() async {
        while !Task.isCancelled {
            let snapshot = state.withLock { (stop: $0.stopRequested, fd: $0.listenFD) }
            if snapshot.stop || snapshot.fd < 0 {
                break
            }

            let acceptedFD = await pollAndAcceptClient(listenFD: snapshot.fd, pollSliceMs: 150)
            if acceptedFD < 0 {
                continue
            }
            await handleClientConnection(clientFD: acceptedFD)
        }
    }

    private func pollAndAcceptClient(listenFD: Int32, pollSliceMs: Int32) async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
                let rc = Darwin.poll(&pfd, 1, pollSliceMs)
                guard rc > 0, (pfd.revents & Int16(POLLIN)) != 0 else {
                    continuation.resume(returning: -1)
                    return
                }
                var storage = sockaddr_storage()
                var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(listenFD, sockPtr, &len)
                    }
                }
                if clientFD >= 0 {
                    StageClient.configureNoSigPipe(clientFD)
                    _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                }
                continuation.resume(returning: clientFD)
            }
        }
    }

    /// Processes a single connected `AF_UNIX` client socket descriptor (reads request, runs state machine,
    /// writes JSON response, and closes `clientFD`).
    internal func handleClientConnection(clientFD: Int32) async {
        defer { _ = Darwin.close(clientFD) }

        StageClient.configureNoSigPipe(clientFD)
        let origFlags = Darwin.fcntl(clientFD, F_GETFL, 0)
        if origFlags >= 0 {
            _ = Darwin.fcntl(clientFD, F_SETFL, origFlags | O_NONBLOCK)
        }

        let readDeadline = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
        var requestBytes = Data()
        var buf = [UInt8](repeating: 0, count: 4096)

        while requestBytes.count < StageClient.maxPayloadBytes {
            guard StageClient.waitForReady(fd: clientFD, events: Int16(POLLIN), deadlineNs: readDeadline) else {
                break
            }
            let n = Darwin.read(clientFD, &buf, buf.count)
            if n > 0 {
                requestBytes.append(buf, count: n)
                if requestBytes.contains(0x0A) {
                    break
                }
            } else if n == 0 {
                break
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                break
            }
        }

        let lineSlice: Data
        if let nl = requestBytes.firstIndex(of: 0x0A) {
            lineSlice = requestBytes.prefix(upTo: nl)
        } else {
            lineSlice = requestBytes
        }

        let response: StageIPCResponse
        var shouldTerminateAfterReply = false

        if let request = try? JSONDecoder().decode(StageIPCRequest.self, from: lineSlice) {
            if request.action == .stop {
                shouldTerminateAfterReply = true
                response = await performSafeShutdownOnce(reason: request.reason ?? "ipc_stop")
            } else {
                response = await manager.handle(request)
            }
        } else {
            response = StageIPCResponse(
                ok: false,
                status: await manager.statusSnapshot(daemonRunning: true),
                message: "Malformed StageIPCRequest JSON.",
                errorCode: "INVALID_IPC_REQUEST"
            )
        }

        if var encoded = try? JSONEncoder().encode(response) {
            encoded.append(0x0A)
            let writeDeadline = DispatchTime.now().uptimeNanoseconds + 1_500_000_000
            encoded.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var offset = 0
                while offset < rawBuf.count {
                    guard StageClient.waitForReady(fd: clientFD, events: Int16(POLLOUT), deadlineNs: writeDeadline) else {
                        break
                    }
                    let n = Darwin.write(clientFD, base.advanced(by: offset), rawBuf.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                        continue
                    } else {
                        break
                    }
                }
            }
        }

        if shouldTerminateAfterReply {
            requestStop()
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
            let l = s.listenFD
            let k = s.lockFD
            s.listenFD = -1
            s.lockFD = -1
            return (l, k)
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
