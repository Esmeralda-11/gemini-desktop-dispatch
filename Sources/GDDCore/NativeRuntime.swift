import Darwin
import Foundation

/// Shared runtime paths and atomic private file IO for native Swift modules.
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

    public static var defaultStageLockFilePath: String {
        stageLockPath(stateDir: nil)
    }

    public static var defaultStageSocketFilePath: String {
        stageSocketPath(stateDir: nil)
    }

    public static var defaultDaemonLockFilePath: String {
        daemonLockPath(stateDir: nil)
    }

    public static var defaultDaemonSocketFilePath: String {
        daemonSocketPath(stateDir: nil)
    }

    /// Canonical signed LSUIElement app bundle (`~/Applications/gdd.app`).
    public static var canonicalAppBundleURL: URL {
        if let override = ProcessInfo.processInfo.environment["GDD_APP_BUNDLE_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = NSString(string: override).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent("gdd.app", isDirectory: true)
    }

    /// Resolves `<state_dir>/gdd.lock` for single-instance `gdd daemon` mutual exclusion.
    public static func daemonLockPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        return base.appendingPathComponent("gdd.lock").path
    }

    /// Resolves a short per-user private temporary directory (`confstr(_CS_DARWIN_USER_TEMP_DIR)`, fallback `/tmp`)
    /// guaranteed short enough for 103-byte BSD `sockaddr_un.sun_path` fallback sockets.
    public static func privateShortSocketDirectoryPath() -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        if len > 0 {
            let raw = String(
                decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
            var cleaned = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL.path
            while cleaned.count > 1 && cleaned.hasSuffix("/") {
                cleaned.removeLast()
            }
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
        let userTmp = URL(fileURLWithPath: privateShortSocketDirectoryPath()).standardizedFileURL.path
        let resolvedUserTmp = URL(fileURLWithPath: privateShortSocketDirectoryPath()).resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedParent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().standardizedFileURL.path
        return parent == userTmp || resolvedParent == resolvedUserTmp
    }

    /// Resolves `<state_dir>/gdd.sock`, falling back deterministically to a `0700` per-user temporary
    /// directory ONLY when `<state_dir>/gdd.sock` exceeds the 103-byte BSD `sockaddr_un.sun_path` limit.
    public static func daemonSocketPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        let direct = base.appendingPathComponent("gdd.sock").path
        if direct.utf8.count < 104 {
            return direct
        }
        var fnv: UInt64 = 14_695_981_039_346_656_037
        for byte in base.path.utf8 {
            fnv ^= UInt64(byte)
            fnv &*= 1_099_511_628_211
        }
        let hex = String(format: "%016llx", fnv)
        return "\(privateShortSocketDirectoryPath())/gdd-\(hex.prefix(12)).sock"
    }

    /// Resolves `<state_dir>/stage.lock` for single-instance `VirtualStageDaemon` mutual exclusion.
    public static func stageLockPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        return base.appendingPathComponent("stage.lock").path
    }

    /// Resolves `<state_dir>/stage_automation.lock` for cross-process AX critical-section gating.
    public static func stageAutomationLockPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        return base.appendingPathComponent("stage_automation.lock").path
    }

    /// Resolves `<state_dir>/stage_human_summon.json` for recording human Dock passthrough summons.
    public static func stageHumanSummonPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        return base.appendingPathComponent("stage_human_summon.json").path
    }

    /// Resolves `<state_dir>/stage_window_prefs.json` for persisting user's preferred primary-display frame.
    public static func stageWindowPrefsPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        return base.appendingPathComponent("stage_window_prefs.json").path
    }

    /// Resolves `<state_dir>/stage.sock`, falling back deterministically to a `0700` per-user temporary
    /// directory ONLY when `<state_dir>/stage.sock` exceeds the 103-byte BSD `sockaddr_un.sun_path` limit.
    public static func stageSocketPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        let direct = base.appendingPathComponent("stage.sock").path
        if direct.utf8.count < 104 {
            return direct
        }
        var fnv: UInt64 = 14_695_981_039_346_656_037
        for byte in base.path.utf8 {
            fnv ^= UInt64(byte)
            fnv &*= 1_099_511_628_211
        }
        let hex = String(format: "%016llx", fnv)
        return "\(privateShortSocketDirectoryPath())/stage-\(hex.prefix(12)).sock"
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

    public static var defaultLedgerDatabaseURL: URL {
        stateDirectoryURL.appendingPathComponent("gdd.sqlite3")
    }

    public static var defaultRunsDirectoryURL: URL {
        stateDirectoryURL.appendingPathComponent("runs", isDirectory: true)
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
}

/// Strangler-fig M1 feature flag (`GDD_DAEMON_PROXY=1`) controlling whether `gdd mcp` / CLI
/// tool execution forwards through `DaemonClient` (`gdd.sock`) or runs directly in-process.
public enum GDDDaemonProxy {
    public static let envKey = "GDD_DAEMON_PROXY"

    public static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        return ["1", "true", "yes", "on"].contains(raw)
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
        if Task.isCancelled {
            throw CancellationError()
        }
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

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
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

                if Task.isCancelled {
                    terminateChild()
                    settle(.failure(CancellationError()))
                    return
                }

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
        } onCancel: {
            terminateChild()
        }
    }
}
