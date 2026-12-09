import Darwin
import Foundation

/// Shared runtime paths and atomic private file IO for native Swift modules.
public enum GDDPaths {
    public static var stateDirectoryURL: URL {
        for key in ["GDD_STATE_DIR", "GEMINI_DESKTOP_DISPATCH_HOME"] {
            if let override = ProcessInfo.processInfo.environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty {
                return URL(fileURLWithPath: NSString(string: override).expandingTildeInPath, isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/plugin_data/gemini-desktop-dispatch", isDirectory: true)
    }

    public static var defaultDaemonLockFilePath: String { daemonLockPath(stateDir: nil) }
    public static var defaultDaemonSocketFilePath: String { daemonSocketPath(stateDir: nil) }

    /// Canonical signed LSUIElement app bundle (`~/Applications/gdd.app`).
    public static var canonicalAppBundleURL: URL {
        if let override = ProcessInfo.processInfo.environment["GDD_APP_BUNDLE_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: NSString(string: override).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/gdd.app", isDirectory: true)
    }

    /// Resolves `<state_dir>/gdd.lock` for single-instance `gdd daemon` mutual exclusion.
    public static func daemonLockPath(stateDir: URL? = nil) -> String {
        (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent("gdd.lock").path
    }

    /// Resolves `<state_dir>/hook_state.json` for lightweight zero-SQLite-write hook deduplication & turn intents.
    public static func hookStateFileURL(stateDir: URL? = nil) -> URL {
        (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent("hook_state.json")
    }

    /// Resolves `<state_dir>/.hook_state.lock` (`0600`) for cross-process `flock` serialization of `HookStateStore.mutate`.
    public static func hookStateLockFileURL(stateDir: URL? = nil) -> URL {
        (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent(".hook_state.lock")
    }

    /// Resolves `<state_dir>/stage_window_prefs.json` for persisting user's preferred primary-display frame.
    public static func stageWindowPrefsPath(stateDir: URL? = nil) -> String {
        (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent("stage_window_prefs.json").path
    }

    /// Resolves a short per-user private temporary directory (`confstr(_CS_DARWIN_USER_TEMP_DIR)`, fallback `/tmp`)
    /// guaranteed short enough for 103-byte BSD `sockaddr_un.sun_path` fallback sockets.
    public static func privateShortSocketDirectoryPath() -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        if Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 {
            let raw = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            var cleaned = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL.path
            while cleaned.count > 1 && cleaned.hasSuffix("/") { cleaned.removeLast() }
            let candidate = "\(cleaned)/gdd-\(Darwin.getuid())"
            if !cleaned.isEmpty && (candidate.utf8.count + 24) < 104 {
                return candidate
            }
        }
        return "/tmp/gdd-\(Darwin.getuid())"
    }

    /// True when `socketPath` lives inside the long-path short-socket fallback directory rather than `<state_dir>`.
    public static func isShortSocketFallbackPath(_ socketPath: String) -> Bool {
        let std = URL(fileURLWithPath: socketPath).standardizedFileURL.path
        let parent = URL(fileURLWithPath: std).deletingLastPathComponent().path
        if parent == "/tmp/gdd-\(Darwin.getuid())" || parent == "/private/tmp/gdd-\(Darwin.getuid())" {
            return true
        }
        let userTmpURL = URL(fileURLWithPath: privateShortSocketDirectoryPath())
        let userTmp = userTmpURL.standardizedFileURL.path
        let resolvedUserTmp = userTmpURL.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedParent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().standardizedFileURL.path
        return parent == userTmp || resolvedParent == resolvedUserTmp
    }

    /// Resolves `<state_dir>/gdd.sock`, falling back deterministically to a `0700` per-user temporary
    /// directory ONLY when `<state_dir>/gdd.sock` exceeds the 103-byte BSD `sockaddr_un.sun_path` limit.
    public static func daemonSocketPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        let direct = base.appendingPathComponent("gdd.sock").path
        if direct.utf8.count < 104 { return direct }
        var fnv: UInt64 = 14_695_981_039_346_656_037
        for byte in base.path.utf8 {
            fnv ^= UInt64(byte)
            fnv &*= 1_099_511_628_211
        }
        return "\(privateShortSocketDirectoryPath())/gdd-\(String(format: "%016llx", fnv).prefix(12)).sock"
    }

    public static var defaultSlotsRootURL: URL {
        if let override = ProcessInfo.processInfo.environment["GDD_SLOTS_ROOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: NSString(string: override).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("gemini-slots", isDirectory: true)
    }

    public static var defaultLedgerDatabaseURL: URL { stateDirectoryURL.appendingPathComponent("gdd.sqlite3") }
    public static var defaultRunsDirectoryURL: URL { stateDirectoryURL.appendingPathComponent("runs", isDirectory: true) }

    public static func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(url.path, 0o700)
    }

    public static func atomicWritePrivate(_ data: Data, to url: URL) throws {
        try ensurePrivateDirectory(url.deletingLastPathComponent())
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        errno = 0
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            let code = errno != 0 ? errno : EIO
            try? FileManager.default.removeItem(at: tmp)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "Atomic createFile failed for \(url.path): errno \(code)"]
            )
        }
        _ = Darwin.chmod(tmp.path, 0o600)
        if Darwin.rename(tmp.path, url.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "Atomic rename failed for \(url.path): errno \(code)"])
        }
    }
}

/// Result of running a native external binary (e.g., `git`, test runner, `gemini-api`).
public struct SubprocessResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }

    public init(exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool = false) {
        (self.exitCode, self.stdout, self.stderr, self.timedOut) = (exitCode, stdout, stderr, timedOut)
    }
}

/// Non-blocking async `Process` runner with concurrent stdout/stderr draining and hard timeout.
public enum SubprocessRunner {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data(), stderr = Data(), timedOut = false, settled = false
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
        if Task.isCancelled { throw CancellationError() }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let currentDirectory { proc.currentDirectoryURL = currentDirectory }
        if let environment { proc.environment = environment }

        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let inPipe: Pipe? = stdinData != nil ? Pipe() : nil
        if let inPipe { proc.standardInput = inPipe }

        @Sendable func terminateChild() {
            guard proc.isRunning else { return }
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                if proc.isRunning && pid > 0 { _ = Darwin.kill(pid, SIGKILL) }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = State(), ioGroup = DispatchGroup()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))

                @Sendable func settle(_ result: Result<SubprocessResult, Error>) {
                    state.lock.lock()
                    guard !state.settled else { state.lock.unlock(); return }
                    state.settled = true
                    state.lock.unlock()
                    timer.cancel()
                    continuation.resume(with: result)
                }

                timer.schedule(deadline: .now() + max(0.5, timeoutSeconds))
                timer.setEventHandler {
                    state.lock.lock()
                    state.timedOut = true
                    let (outSnap, errSnap) = (state.stdout, state.stderr)
                    state.lock.unlock()
                    terminateChild()
                    settle(.success(SubprocessResult(exitCode: -1, stdout: outSnap, stderr: errSnap, timedOut: true)))
                }

                do { try proc.run() } catch { settle(.failure(error)); return }
                timer.resume()
                if Task.isCancelled { terminateChild(); settle(.failure(CancellationError())); return }

                if let data = stdinData, let p = inPipe {
                    let handle = p.fileHandleForWriting
                    DispatchQueue.global(qos: .userInitiated).async {
                        Darwin.signal(SIGPIPE, SIG_IGN)
                        try? handle.write(contentsOf: data)
                        try? handle.close()
                    }
                }

                func drainPipe(_ handle: FileHandle, isStdout: Bool) {
                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        withExtendedLifetime(handle) {
                            let fd = handle.fileDescriptor
                            var buf = [UInt8](repeating: 0, count: 16_384)
                            while true {
                                let n = Darwin.read(fd, &buf, buf.count)
                                if n > 0 {
                                    state.lock.lock()
                                    if isStdout {
                                        let rem = maxStdoutBytes - state.stdout.count
                                        if rem > 0 { state.stdout.append(contentsOf: buf[0..<min(n, rem)]) }
                                    } else {
                                        let rem = maxStderrBytes - state.stderr.count
                                        if rem > 0 { state.stderr.append(contentsOf: buf[0..<min(n, rem)]) }
                                    }
                                    state.lock.unlock()
                                } else if n == 0 || errno != EINTR {
                                    break
                                }
                            }
                        }
                        ioGroup.leave()
                    }
                }

                drainPipe(outPipe.fileHandleForReading, isStdout: true)
                drainPipe(errPipe.fileHandleForReading, isStdout: false)

                proc.terminationHandler = { terminated in
                    let code = terminated.terminationStatus
                    ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                        state.lock.lock()
                        let (timedOut, out, err) = (state.timedOut, state.stdout, state.stderr)
                        state.lock.unlock()
                        if !timedOut {
                            settle(.success(SubprocessResult(exitCode: code, stdout: out, stderr: err, timedOut: false)))
                        }
                    }
                }
            }
        } onCancel: {
            terminateChild()
        }
    }
}
