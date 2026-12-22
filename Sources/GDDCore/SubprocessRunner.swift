import Darwin
import Foundation

public struct SubprocessResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool = false
    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

/// Cancellation-safe asynchronous subprocess runner with process-group isolation and non-blocking `DispatchSourceRead`.
///
/// Spawns children in an isolated process group (`POSIX_SPAWN_SETPGROUP`) so timeout or cancellation terminates
/// the entire descendant tree (`SIGTERM` -> `SIGKILL` to `-pgid`) without leaking orphan grandchildren or blocking
/// global GCD reader threads.
public enum SubprocessRunner {
    private static let ioQueue = DispatchQueue(label: "com.gdd.subprocess.io", qos: .userInitiated)
    private static let ignoreSIGPIPEOnce: Void = { _ = Darwin.signal(SIGPIPE, SIG_IGN) }()

    private struct PipeTriple {
        let out: (readFD: Int32, writeFD: Int32)
        let err: (readFD: Int32, writeFD: Int32)
        let input: (readFD: Int32, writeFD: Int32)?

        func closeAll() {
            SubprocessRunner.closePair(out)
            SubprocessRunner.closePair(err)
            if let input { SubprocessRunner.closePair(input) }
        }
        func closeChildSides() {
            _ = Darwin.close(out.writeFD)
            _ = Darwin.close(err.writeFD)
            if let input { _ = Darwin.close(input.readFD) }
        }
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data()
        var stderr = Data()
        var timedOut = false
        var cancelled = false
        var settled = false
        var reaped = false
        var ioFinished = false
        var exitCode: Int32 = -1
        var childPid: pid_t = 0
        var childPgid: pid_t = 0
        var stdinOffset = 0
        var timer: DispatchSourceTimer?
        var reapRetryTimer: DispatchSourceTimer?
        var outSource: (any DispatchSourceRead)?
        var errSource: (any DispatchSourceRead)?
        var stdinSource: (any DispatchSourceWrite)?
        var procSource: (any DispatchSourceProcess)?
        var onCancelSettle: (@Sendable () -> Void)?

        func claimSettle() -> (
            timer: DispatchSourceTimer?, reapRetry: DispatchSourceTimer?,
            stdin: (any DispatchSourceWrite)?, readers: [any DispatchSourceProtocol]
        )? {
            lock.withLock {
                guard !settled else { return nil }
                settled = true
                let claimed = (timer, reapRetryTimer, stdinSource, [outSource, errSource].compactMap { $0 })
                timer = nil
                reapRetryTimer = nil
                stdinSource = nil
                outSource = nil
                errSource = nil
                onCancelSettle = nil
                return claimed
            }
        }

        func append(_ slice: ArraySlice<UInt8>, isOut: Bool, limit: Int) {
            lock.withLock {
                let rem = limit - (isOut ? stdout.count : stderr.count)
                guard rem > 0 else { return }
                if isOut { stdout.append(contentsOf: slice.prefix(rem)) }
                else { stderr.append(contentsOf: slice.prefix(rem)) }
            }
        }
    }

    private static func makePipePair() throws -> (readFD: Int32, writeFD: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        _ = Darwin.fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return (fds[0], fds[1])
    }

    private static func openPipeTriple(needsStdin: Bool) throws -> PipeTriple {
        let outPair = try makePipePair()
        let errPair: (readFD: Int32, writeFD: Int32)
        do { errPair = try makePipePair() } catch {
            closePair(outPair)
            throw error
        }
        guard needsStdin else { return PipeTriple(out: outPair, err: errPair, input: nil) }
        do { return PipeTriple(out: outPair, err: errPair, input: try makePipePair()) } catch {
            closePair(outPair)
            closePair(errPair)
            throw error
        }
    }

    private static func decodeWaitStatus(_ status: Int32) -> Int32 {
        let termSig = status & 0x7f
        return termSig == 0 ? ((status >> 8) & 0xff) : (128 + termSig)
    }

    private static func closePair(_ pair: (readFD: Int32, writeFD: Int32)) {
        _ = Darwin.close(pair.readFD)
        _ = Darwin.close(pair.writeFD)
    }

    private static func isProcessGroupAlive(_ pgid: pid_t) -> Bool {
        Darwin.kill(-pgid, 0) == 0 || errno == EPERM
    }

    private static func terminateChildGroup(_ state: State) {
        let stillAlivePgid: pid_t = state.lock.withLock {
            let pgid = state.childPgid
            guard pgid > 0, pgid != Darwin.getpgrp() else { return 0 }
            _ = Darwin.kill(-pgid, SIGTERM)
            if !isProcessGroupAlive(pgid) {
                state.childPgid = 0
                return 0
            }
            return pgid
        }
        guard stillAlivePgid > 0 else { return }
        ioQueue.asyncAfter(deadline: .now() + 1.5) {
            state.lock.withLock {
                guard state.childPgid == stillAlivePgid else { return }
                if isProcessGroupAlive(stillAlivePgid) { _ = Darwin.kill(-stillAlivePgid, SIGKILL) }
                state.childPgid = 0
            }
        }
    }

    private static func spawnProcess(
        executable: String, arguments: [String], currentDirectory: URL?,
        environment: [String: String]?, pipes: PipeTriple
    ) throws -> pid_t {
        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        _ = posix_spawn_file_actions_adddup2(&fileActions, pipes.out.writeFD, STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&fileActions, pipes.err.writeFD, STDERR_FILENO)
        if let inPair = pipes.input {
            _ = posix_spawn_file_actions_adddup2(&fileActions, inPair.readFD, STDIN_FILENO)
        } else {
            _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        if let dir = currentDirectory?.path, !dir.isEmpty {
            if #available(macOS 26.0, *) { _ = posix_spawn_file_actions_addchdir(&fileActions, dir) }
            else { _ = posix_spawn_file_actions_addchdir_np(&fileActions, dir) }
        }
        var spawnAttr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)
        _ = posix_spawnattr_setflags(&spawnAttr, flags)
        _ = posix_spawnattr_setpgroup(&spawnAttr, 0)
        var sigDef = sigset_t()
        sigemptyset(&sigDef)
        sigaddset(&sigDef, SIGPIPE)
        _ = posix_spawnattr_setsigdefault(&spawnAttr, &sigDef)

        var cArgv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { cArgv.forEach { if let p = $0 { free(p) } } }
        let envDict = environment ?? ProcessInfo.processInfo.environment
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cEnvp.forEach { if let p = $0 { free(p) } } }

        var spawnedPid: pid_t = 0
        let spawnErr = executable.withCString { execCStr in
            cArgv.withUnsafeMutableBufferPointer { argvBuf in
                cEnvp.withUnsafeMutableBufferPointer { envBuf in
                    posix_spawn(
                        &spawnedPid, execCStr, &fileActions, &spawnAttr,
                        argvBuf.baseAddress, envBuf.baseAddress)
                }
            }
        }
        guard spawnErr == 0, spawnedPid > 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: spawnErr != 0 ? Int(spawnErr) : Int(EIO))
        }
        return spawnedPid
    }

    private static func makeStdinSource(
        data: Data?, inPair: (readFD: Int32, writeFD: Int32)?, state: State
    ) -> (any DispatchSourceWrite)? {
        guard let data, let inPair else { return nil }
        if data.isEmpty {
            _ = Darwin.close(inPair.writeFD)
            return nil
        }
        let writeFD = inPair.writeFD
        UnixSocketIO.setNonBlocking(writeFD, isSocket: false)
        let src = DispatchSource.makeWriteSource(fileDescriptor: writeFD, queue: ioQueue)
        src.setEventHandler {
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else {
                    src.cancel()
                    return
                }
                while true {
                    let offset = state.lock.withLock { state.stdinOffset }
                    guard offset < data.count else { break }
                    let n = Darwin.write(writeFD, base.advanced(by: offset), data.count - offset)
                    if n > 0 {
                        let next = offset + n
                        state.lock.withLock { state.stdinOffset = next }
                        if next >= data.count { break }
                    } else if n == -1 && errno == EINTR {
                        continue
                    } else if n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        return
                    } else { break }
                }
                src.cancel()
            }
        }
        src.setCancelHandler { _ = Darwin.close(writeFD) }
        return src
    }

    private static func makePipeReader(
        fd: Int32, isOut: Bool, limit: Int, state: State, ioGroup: DispatchGroup
    ) -> any DispatchSourceRead {
        UnixSocketIO.setNonBlocking(fd, isSocket: false)
        ioGroup.enter()
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        src.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 { state.append(buf[0..<n], isOut: isOut, limit: limit) }
                else if n == -1 && errno == EINTR { continue }
                else if n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
                else { break }
            }
            src.cancel()
        }
        src.setCancelHandler {
            _ = Darwin.close(fd)
            ioGroup.leave()
        }
        return src
    }

    private static func finishIfReady(
        state: State, settle: @Sendable (Result<SubprocessResult, Error>, Bool) -> Void
    ) {
        let ready = state.lock.withLock {
            () -> (timedOut: Bool, cancelled: Bool, out: Data, err: Data, code: Int32)? in
            guard state.reaped && state.ioFinished else { return nil }
            if state.childPgid > 0 && !isProcessGroupAlive(state.childPgid) {
                state.childPgid = 0
            }
            return (state.timedOut, state.cancelled, state.stdout, state.stderr, state.exitCode)
        }
        guard let r = ready else { return }
        if r.cancelled { settle(.failure(CancellationError()), false) }
        else if !r.timedOut {
            settle(.success(SubprocessResult(exitCode: r.code, stdout: r.out, stderr: r.err)), false)
        }
    }

    private static func tryReapChild(
        childPid: pid_t, state: State, settle: @Sendable (Result<SubprocessResult, Error>, Bool) -> Void
    ) {
        let toCancel: (proc: (any DispatchSourceProcess)?, retry: DispatchSourceTimer?)? =
            state.lock.withLock {
                guard !state.reaped else { return nil }
                var status: Int32 = 0
                while true {
                    let w = Darwin.waitpid(childPid, &status, WNOHANG)
                    if w == -1 && errno == EINTR { continue }
                    guard w == childPid || (w == -1 && errno == ECHILD) else { return nil }
                    state.reaped = true
                    state.exitCode = (w == childPid) ? decodeWaitStatus(status) : -1
                    if state.childPgid > 0 && !isProcessGroupAlive(state.childPgid) {
                        state.childPgid = 0
                    }
                    let pair = (state.procSource, state.reapRetryTimer)
                    state.procSource = nil
                    state.reapRetryTimer = nil
                    return pair
                }
            }
        guard let toCancel else { return }
        toCancel.proc?.cancel()
        toCancel.retry?.cancel()
        finishIfReady(state: state, settle: settle)
    }

    /// Covers the Darwin `exit1()` race where `EVFILT_PROC` attaches after `NOTE_EXIT` fired
    /// but microseconds before the kernel marks the exiting process `SZOMB` for `waitpid`.
    private static func scheduleReapFallbackIfStillUnreaped(
        childPid: pid_t, state: State, settle: @escaping @Sendable (Result<SubprocessResult, Error>, Bool) -> Void
    ) {
        let retryTimer = DispatchSource.makeTimerSource(queue: ioQueue)
        let installed = state.lock.withLock { () -> Bool in
            guard !state.reaped, !state.settled, state.reapRetryTimer == nil else { return false }
            state.reapRetryTimer = retryTimer
            return true
        }
        guard installed else {
            retryTimer.cancel()
            retryTimer.resume()
            return
        }
        retryTimer.schedule(
            deadline: .now() + .milliseconds(2), repeating: .milliseconds(50), leeway: .milliseconds(5))
        retryTimer.setEventHandler { tryReapChild(childPid: childPid, state: state, settle: settle) }
        retryTimer.resume()
    }

    public static func run(
        executable: String, arguments: [String], currentDirectory: URL? = nil, environment: [String: String]? = nil,
        stdinData: Data? = nil, timeoutSeconds: TimeInterval = 60.0, maxStdoutBytes: Int = 16 * 1024 * 1024,
        maxStderrBytes: Int = 2 * 1024 * 1024
    ) async throws -> SubprocessResult {
        _ = ignoreSIGPIPEOnce
        if Task.isCancelled { throw CancellationError() }
        let pipes = try openPipeTriple(needsStdin: stdinData != nil)
        let state = State()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ioGroup = DispatchGroup()
                @Sendable func settle(_ res: Result<SubprocessResult, Error>, _ cancelReaders: Bool = false) {
                    guard let claimed = state.claimSettle() else { return }
                    claimed.timer?.cancel()
                    claimed.reapRetry?.cancel()
                    claimed.stdin?.cancel()
                    if cancelReaders { claimed.readers.forEach { $0.cancel() } }
                    continuation.resume(with: res)
                }
                if state.lock.withLock({
                    state.onCancelSettle = { settle(.failure(CancellationError()), true) }
                    return state.cancelled
                }) || Task.isCancelled {
                    pipes.closeAll()
                    return settle(.failure(CancellationError()))
                }
                let childPid: pid_t
                do {
                    childPid = try spawnProcess(
                        executable: executable, arguments: arguments, currentDirectory: currentDirectory,
                        environment: environment, pipes: pipes)
                } catch {
                    pipes.closeAll()
                    return settle(.failure(error))
                }
                state.lock.withLock {
                    state.childPid = childPid
                    state.childPgid = childPid
                }
                pipes.closeChildSides()
                let inSrc = makeStdinSource(data: stdinData, inPair: pipes.input, state: state)
                let outSrc = makePipeReader(
                    fd: pipes.out.readFD, isOut: true, limit: maxStdoutBytes, state: state, ioGroup: ioGroup)
                let errSrc = makePipeReader(
                    fd: pipes.err.readFD, isOut: false, limit: maxStderrBytes, state: state, ioGroup: ioGroup)
                let procSrc = DispatchSource.makeProcessSource(
                    identifier: childPid, eventMask: .exit, queue: ioQueue)
                let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                timer.schedule(deadline: .now() + max(0.5, timeoutSeconds))
                timer.setEventHandler {
                    let (outSnap, errSnap) = state.lock.withLock {
                        state.timedOut = true
                        return (state.stdout, state.stderr)
                    }
                    terminateChildGroup(state)
                    let res = SubprocessResult(exitCode: -1, stdout: outSnap, stderr: errSnap, timedOut: true)
                    settle(.success(res), true)
                }
                let reap: @Sendable () -> Void = { tryReapChild(childPid: childPid, state: state, settle: settle) }
                procSrc.setRegistrationHandler(handler: reap)
                procSrc.setEventHandler(handler: reap)
                let abortedEarly: Bool = state.lock.withLock {
                    if state.settled || state.cancelled || Task.isCancelled {
                        state.cancelled = true
                        state.procSource = procSrc
                        return true
                    }
                    state.outSource = outSrc
                    state.errSource = errSrc
                    state.stdinSource = inSrc
                    state.procSource = procSrc
                    state.timer = timer
                    return false
                }
                if abortedEarly {
                    for src in [outSrc as any DispatchSourceProtocol, errSrc, timer] {
                        src.cancel()
                        src.resume()
                    }
                    inSrc?.cancel()
                    inSrc?.resume()
                    procSrc.resume()
                    terminateChildGroup(state)
                    ioQueue.async(execute: reap)
                    return settle(.failure(CancellationError()), true)
                }
                outSrc.resume()
                errSrc.resume()
                inSrc?.resume()
                procSrc.resume()
                timer.resume()
                ioGroup.notify(queue: ioQueue) {
                    let needsReap = state.lock.withLock { () -> Bool in
                        state.ioFinished = true
                        return !state.reaped && !state.settled
                    }
                    if needsReap {
                        reap()
                        scheduleReapFallbackIfStillUnreaped(childPid: childPid, state: state, settle: settle)
                    } else {
                        finishIfReady(state: state, settle: settle)
                    }
                }
                ioQueue.async(execute: reap)
            }
        } onCancel: {
            let cancelFn = state.lock.withLock {
                state.cancelled = true
                return state.onCancelSettle
            }
            terminateChildGroup(state)
            cancelFn?()
        }
    }
}
