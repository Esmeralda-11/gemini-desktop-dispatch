import Darwin
import Foundation

@_silgen_name("flock")
private func gddAdvisoryFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Common interface for pure-Swift in-process MCP tool modules.
public protocol NativeToolModule: Sendable {
    func execute(args: [String: JSONValue]) async -> ToolCallOutcome
}

/// Shared runtime paths, atomic private file IO, and cross-process advisory file locking for native Swift modules.
public enum GDDPaths {
    public static var stateDirectoryURL: URL {
        if let override = ProcessInfo.processInfo.environment["GDD_STATE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = NSString(string: override).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        if let legacyOverride = ProcessInfo.processInfo.environment["GEMINI_DESKTOP_DISPATCH_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacyOverride.isEmpty {
            let expanded = NSString(string: legacyOverride).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("plugin_data", isDirectory: true)
            .appendingPathComponent("gemini-desktop-dispatch", isDirectory: true)
    }

    public static var defaultLockFilePath: String {
        stateDirectoryURL.appendingPathComponent("ui.lock").path
    }

    public static var defaultJobsDirectoryURL: URL {
        stateDirectoryURL.appendingPathComponent("jobs", isDirectory: true)
    }

    public static var defaultSlotsRootURL: URL {
        if let override = ProcessInfo.processInfo.environment["GDD_SLOTS_ROOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = NSString(string: override).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("gemini-slots", isDirectory: true)
    }

    public static var defaultFactoryDirectoryURL: URL {
        stateDirectoryURL.appendingPathComponent("factory", isDirectory: true)
    }

    public static var defaultSlotsStateURL: URL {
        stateDirectoryURL.appendingPathComponent("slots.json")
    }

    public static var defaultLedgerDatabaseURL: URL {
        stateDirectoryURL.appendingPathComponent("gdd.sqlite3")
    }

    public static var defaultRunsDirectoryURL: URL {
        stateDirectoryURL.appendingPathComponent("runs", isDirectory: true)
    }

    public static var defaultApiUsageURL: URL {
        stateDirectoryURL.appendingPathComponent("api_usage.jsonl")
    }

    public static func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = Darwin.chmod(url.path, 0o700)
    }

    public static func atomicWritePrivate(_ data: Data, to url: URL) throws {
        try ensurePrivateDirectory(url.deletingLastPathComponent())
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: tmp.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        _ = Darwin.chmod(tmp.path, 0o600)
        do {
            if Darwin.rename(tmp.path, url.path) != 0 {
                let code = errno
                try? FileManager.default.removeItem(at: tmp)
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [NSLocalizedDescriptionKey: "Atomic rename failed for \(url.path): errno \(code)"]
                )
            }
        }
    }

    /// Acquire a non-blocking advisory POSIX `flock` (never blocking Swift cooperative threads) around `body`.
    public static func withAdvisoryFileLock<T: Sendable>(
        at lockURL: URL,
        timeoutSeconds: TimeInterval = 30.0,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try ensurePrivateDirectory(lockURL.deletingLastPathComponent())
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            let code = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "Cannot open lock file \(lockURL.path): errno \(code)"]
            )
        }
        _ = Darwin.fchmod(fd, 0o600)
        defer {
            _ = gddAdvisoryFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }

        let deadline = Date().addingTimeInterval(max(0.5, timeoutSeconds))
        while true {
            if gddAdvisoryFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                break
            }
            if errno != EWOULDBLOCK && errno != EINTR {
                let code = errno
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(code),
                    userInfo: [NSLocalizedDescriptionKey: "flock failed for \(lockURL.path): errno \(code)"]
                )
            }
            if Date() >= deadline {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(ETIMEDOUT),
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for lock \(lockURL.path)"]
                )
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return try await body()
    }
}

/// Result of running a native external binary (e.g., `git`, test runner, `gemini-api`).
public struct SubprocessResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    public var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }

    public init(exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

/// Non-blocking async `Process` runner with concurrent stdout/stderr draining and hard timeout.
public enum SubprocessRunner {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data()
        var stderr = Data()
        var timedOut = false
        var settled = false
    }

    public static func run(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeoutSeconds: TimeInterval = 60.0,
        maxStdoutBytes: Int = 16 * 1024 * 1024,
        maxStderrBytes: Int = 2 * 1024 * 1024
    ) async throws -> SubprocessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let currentDirectory {
            proc.currentDirectoryURL = currentDirectory
        }
        if let environment {
            proc.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var inPipe: Pipe? = nil
        if stdinData != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        return try await withCheckedThrowingContinuation { continuation in
            let state = State()
            let ioGroup = DispatchGroup()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))

            @Sendable func settle(_ result: Result<SubprocessResult, Error>) {
                state.lock.lock()
                if state.settled {
                    state.lock.unlock()
                    return
                }
                state.settled = true
                state.lock.unlock()
                timer.cancel()
                continuation.resume(with: result)
            }

            @Sendable func terminateChild() {
                if proc.isRunning {
                    proc.terminate()
                    let pid = proc.processIdentifier
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                        if proc.isRunning && pid > 0 {
                            _ = Darwin.kill(pid, SIGKILL)
                        }
                    }
                }
            }

            timer.schedule(deadline: .now() + max(0.5, timeoutSeconds))
            timer.setEventHandler {
                state.lock.lock()
                state.timedOut = true
                let outSnapshot = state.stdout
                let errSnapshot = state.stderr
                state.lock.unlock()
                terminateChild()
                settle(.success(SubprocessResult(exitCode: -1, stdout: outSnapshot, stderr: errSnapshot, timedOut: true)))
            }

            do {
                try proc.run()
            } catch {
                settle(.failure(error))
                return
            }
            timer.resume()

            if let data = stdinData, let p = inPipe {
                let handle = p.fileHandleForWriting
                DispatchQueue.global(qos: .userInitiated).async {
                    Darwin.signal(SIGPIPE, SIG_IGN)
                    try? handle.write(contentsOf: data)
                    try? handle.close()
                }
            }

            let outHandle = outPipe.fileHandleForReading
            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                withExtendedLifetime(outHandle) {
                    let fd = outHandle.fileDescriptor
                    var buf = [UInt8](repeating: 0, count: 16_384)
                    while true {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n > 0 {
                            state.lock.lock()
                            let rem = maxStdoutBytes - state.stdout.count
                            if rem > 0 {
                                state.stdout.append(contentsOf: buf[0..<min(n, rem)])
                            }
                            state.lock.unlock()
                        } else if n == 0 {
                            break
                        } else if errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                }
                ioGroup.leave()
            }

            let errHandle = errPipe.fileHandleForReading
            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                withExtendedLifetime(errHandle) {
                    let fd = errHandle.fileDescriptor
                    var buf = [UInt8](repeating: 0, count: 16_384)
                    while true {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n > 0 {
                            state.lock.lock()
                            let rem = maxStderrBytes - state.stderr.count
                            if rem > 0 {
                                state.stderr.append(contentsOf: buf[0..<min(n, rem)])
                            }
                            state.lock.unlock()
                        } else if n == 0 {
                            break
                        } else if errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                }
                ioGroup.leave()
            }

            proc.terminationHandler = { terminated in
                let code = terminated.terminationStatus
                ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                    state.lock.lock()
                    let timedOut = state.timedOut
                    let out = state.stdout
                    let err = state.stderr
                    state.lock.unlock()
                    if !timedOut {
                        settle(.success(SubprocessResult(exitCode: code, stdout: out, stderr: err, timedOut: false)))
                    }
                }
            }
        }
    }
}
