import Darwin
import Foundation

public enum SecurityError: Error, LocalizedError, Sendable, Equatable {
    case nulByteDetected(String), invalidControlCharacter(String), forbiddenMountPath(String), forbiddenOutputPath(String), sensitivePathBlocked(String)
    case symlinkRejected(String), outsideRepository(String), binaryFileRejected(String), fileNotFound(String), invalidPath(String)
    public var errorDescription: String? {
        switch self {
        case .nulByteDetected(let l): return "Security error: \(l) contains an illegal NUL byte."
        case .invalidControlCharacter(let l): return "Security error: \(l) contains illegal control characters."
        case .forbiddenMountPath(let p): return "Security redline: refusing to mount forbidden system or user directory (\(p))."
        case .forbiddenOutputPath(let p): return "Security redline: refusing to write to sensitive or system configuration path (\(p))."
        case .sensitivePathBlocked(let n): return "Security redline: refusing to read or expose credential/secret path (\(n))."
        case .symlinkRejected(let p): return "Security redline: refusing symbolic link (\(p))."
        case .outsideRepository(let p): return "Security redline: path resolves outside the repository boundary (\(p))."
        case .binaryFileRejected(let n): return "Cannot pack binary file as text context: \(n)."
        case .fileNotFound(let p): return "File does not exist or is not a regular file: \(p)."
        case .invalidPath(let msg): return msg
        }
    }
}
public enum RepoPathKind: Sendable, Equatable { case ok, sensitive, unsafe }
public enum Security {
    public static let forbiddenMountTrees = ["/System", "/etc", "/private/etc", "/var", "/private/var", "/usr", "/bin", "/sbin", "/Library"]
    public static let forbiddenMountExact: Set<String> = ["/", "/Users", "/Volumes", "/Applications"]
    public static let forbiddenHomeSubdirs = [".local", ".npm", ".nvm", ".cache", ".cargo", ".bun", ".deno"]
    private static func rx(_ p: String, ci: Bool = false) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: ci ? [.caseInsensitive] : []) }
    private static func hit(_ r: NSRegularExpression, _ s: String) -> Bool { r.firstMatch(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s)) != nil }
    private static func hitTrimmed(_ r: NSRegularExpression, _ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && hit(r, t)
    }
    private static let gitRefRegex = rx(#"^[A-Za-z0-9_@][A-Za-z0-9_./~^@-]{0,127}$"#)
    private static let jobIdRegex = rx(#"^[A-Za-z0-9_-]{1,64}$"#)
    private static let sensitivePathRegex = rx(#"(^|[\\/])(\.ssh|\.gnupg|\.aws|\.kube|\.docker[\\/]config\.json|\.gcloud)([\\/]|$)|(^|[\\/])(\.git[\\/]config$|\.gitconfig$|\.env(?=$|[\\/]|\.(?!(?:example|sample|template)$))|\.envrc$|[^\\/]+\.env$|\.npmrc$|\.pypirc$|\.netrc$|\.git-credentials$|auth\.json$|credentials?(\.[^\\/]+)?$|terraform\.tfstate(\.backup)?$|(gh|github cli)[\\/]hosts\.yml$)|(^|[\\/])(id_rsa|id_dsa|id_ecdsa|id_ed25519)(\.|$)|\.(pem|key|p12|pfx|kdbx|keystore|jks)$|(^|[\\/])(etc[\\/](passwd|shadow|sudoers))|(^|[\\/_.-])(secret|secrets|api_?key|private_?key|access_?token|auth_?token|refresh_?token|service[_-]?account|keychain)($|[\\/_.-])"#, ci: true)
    private static let forbiddenOutputRegex = rx(#"(^|[\\/])(\.zshrc|\.zprofile|\.zshenv|\.bashrc|\.bash_profile|\.profile|\.gitconfig|\.ssh|Library[\\/]LaunchAgents|Library[\\/]LaunchDaemons)([\\/]|$)"#, ci: true)
    private static let pemPrivateKeyRegex = rx(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#)
    private static let tokenSecretRegex = rx(#"(?<![A-Za-z0-9_-])(?:AIza[0-9A-Za-z\-_]{16,}|ya29\.[0-9A-Za-z\-_]+|sk-[0-9A-Za-z\-_]{16,}|gh[pousr]_[0-9A-Za-z_]{16,}|github_pat_[0-9A-Za-z_]{16,}|(?:AKIA|ASIA)[0-9A-Z]{16}(?![0-9A-Za-z])|xox[baprs]-[0-9A-Za-z\-]{10,})|\b(?i:Bearer)\s+[0-9A-Za-z\-._~+/]+=*|\b(?i:Authorization)\s*:\s*(?i:Basic)\s+[A-Za-z0-9+/=]{8,}|\b(?i:x-goog-api-key)\s*[:=]\s*[^\s"'`<>\\]+|(?<![A-Za-z0-9_-])(?i:x-api-key)\s*[:=]\s*(?:"[^\s"'`<>\\]{8,}"|'[^\s"'`<>\\]{8,}'|[^\s"'`<>\\]{8,})"#)
    public static func containsNul(_ value: String) -> Bool { value.contains("\0") }
    public static func validateNoNul(_ value: String, label: String = "input") throws { if containsNul(value) { throw SecurityError.nulByteDetected(label) } }
    private static func cleanSafe(_ rawPath: String, emptyMsg: String, label: String) throws -> String {
        let raw = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw SecurityError.invalidPath(emptyMsg) }
        try validateNoNul(raw, label: label)
        if raw.contains("\n") || raw.contains("\r") { throw SecurityError.invalidControlCharacter(label) }
        return raw
    }
    public static func isValidGitRef(_ ref: String) -> Bool { !ref.isEmpty && !ref.hasPrefix("-") && hit(gitRefRegex, ref) }
    public static func validateDiffSpec(_ raw: String) throws -> String {
        let cleaned = try cleanSafe(raw, emptyMsg: "Diff selector cannot be empty.", label: "diff")
        let lower = cleaned.lowercased()
        if ["working", "worktree", "staged", "cached", "true"].contains(lower) { return lower == "worktree" ? "working" : lower }
        guard !cleaned.hasPrefix("-"), isValidGitRef(cleaned) else { throw SecurityError.invalidPath("Invalid or unsafe git diff selector '\(cleaned)'.") }
        return cleaned
    }
    public static func validateJobId(_ jobId: String) throws -> String {
        let cleaned = jobId.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateNoNul(cleaned, label: "job_id")
        guard !cleaned.isEmpty, hit(jobIdRegex, cleaned) else { throw SecurityError.invalidPath("Invalid job_id: '\(jobId)'.") }
        return cleaned
    }
    public static func isSensitivePath(_ path: String) -> Bool { hitTrimmed(sensitivePathRegex, path) }
    public static func isForbiddenOutputPath(_ path: String) -> Bool { hitTrimmed(forbiddenOutputRegex, path) }
    public static func isSymlink(_ path: String) -> Bool {
        var st = Darwin.stat()
        return Darwin.lstat(path, &st) == 0 ? ((st.st_mode & S_IFMT) == S_IFLNK) : (errno != ENOENT && errno != ENOTDIR)
    }
    public static func resolveRealPath(_ path: String) -> String? {
        guard let cPtr = Darwin.realpath(path, nil) else { return nil }
        defer { Darwin.free(cPtr) }
        return String(cString: cPtr)
    }
    private static func stdURL(_ rawPath: String) -> URL { URL(fileURLWithPath: NSString(string: rawPath).expandingTildeInPath).standardizedFileURL }
    public static func canonicalizePath(_ rawPath: String) -> String {
        let url = stdURL(rawPath)
        if let real = resolveRealPath(url.path) { return real }
        var (current, tail) = (url, [String]())
        while current.path != "/" {
            let (comp, parent) = (current.lastPathComponent, current.deletingLastPathComponent())
            if let realParent = resolveRealPath(parent.path) {
                return ([comp] + tail.reversed()).reduce(URL(fileURLWithPath: realParent)) { $0.appendingPathComponent($1) }.standardizedFileURL.path
            }
            tail.append(comp)
            current = parent
        }
        return url.path
    }
    private static func normMac(_ path: String) -> String {
        var t = path
        while t.count > 1 && t.hasSuffix("/") { t.removeLast() }
        return t.lowercased()
    }
    public static func isSubpath(_ child: String, of parent: String) -> Bool {
        let (c, p) = (normMac(child), normMac(parent))
        return c == p || (p == "/" ? c.hasPrefix("/") : c.hasPrefix(p + "/"))
    }
    public static func pathsOverlap(_ pathA: String, _ pathB: String) -> Bool { isSubpath(canonicalizePath(pathA), of: canonicalizePath(pathB)) || isSubpath(canonicalizePath(pathB), of: canonicalizePath(pathA)) }
    public static func isIsolatedSlotPath(_ rawPath: String) -> Bool {
        let t = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && normMac(canonicalizePath(t)).contains("/gemini-slots/slot-")
    }
    private static func isForbiddenSystemTarget(_ resolved: String) -> Bool {
        let n = normMac(resolved)
        return forbiddenMountExact.contains { n == normMac($0) } || forbiddenMountTrees.contains { isSubpath(resolved, of: $0) }
    }
    private static func precheckPath(_ rawPath: String, emptyMsg: String, label: String, checkForbiddenOut: Bool = false) throws -> (raw: String, std: String) {
        let raw = try cleanSafe(rawPath, emptyMsg: emptyMsg, label: label)
        if checkForbiddenOut && (isSensitivePath(raw) || isForbiddenOutputPath(raw)) { throw SecurityError.forbiddenOutputPath(raw) }
        if !checkForbiddenOut && isSensitivePath(raw) { throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: raw).lastPathComponent) }
        let std = stdURL(raw).path
        if isSymlink(std) { throw SecurityError.symlinkRejected(raw) }
        return (raw, std)
    }
    public static func validateMountFolderPath(_ rawPath: String) throws -> String {
        let (raw, _) = try precheckPath(rawPath, emptyMsg: "Mount folder path cannot be empty.", label: "mount folder path")
        let (resolved, home) = (canonicalizePath(raw), canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path))
        let hitsSub = forbiddenHomeSubdirs.contains { isSubpath(resolved, of: (home as NSString).appendingPathComponent($0)) || isSubpath(resolved, of: canonicalizePath((home as NSString).appendingPathComponent($0))) }
        if normMac(resolved) == normMac(home) || isForbiddenSystemTarget(resolved) || hitsSub { throw SecurityError.forbiddenMountPath(resolved) }
        if isSensitivePath(resolved) { throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: resolved).lastPathComponent) }
        return resolved
    }
    public static func validateInputFile(_ rawPath: String) throws -> String {
        let (raw, std) = try precheckPath(rawPath, emptyMsg: "Context file path cannot be empty.", label: "file path")
        guard let resolved = resolveRealPath(std) else { throw SecurityError.fileNotFound(raw) }
        if isSensitivePath(resolved) { throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: resolved).lastPathComponent) }
        var st = Darwin.stat()
        guard Darwin.lstat(resolved, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw SecurityError.fileNotFound(resolved) }
        return resolved
    }
    public static func classifyRepoRelativePath(repoRootResolved: String, rawRelative: String) -> (relativePath: String?, kind: RepoPathKind) {
        if rawRelative.contains("\0") || rawRelative.contains("\n") || rawRelative.contains("\r") { return (nil, .unsafe) }
        var rel = rawRelative.replacingOccurrences(of: "\\", with: "/")
        while rel.hasPrefix("./") { rel = String(rel.dropFirst(2)) }
        while rel.hasSuffix("/") { rel.removeLast() }
        guard !rel.isEmpty, !rel.hasPrefix("/") else { return (nil, .unsafe) }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.contains("..") || parts.contains(".") || parts.contains("") { return (nil, .unsafe) }
        if isSensitivePath(rel) { return (rel, .sensitive) }
        let canonRoot = canonicalizePath(repoRootResolved)
        var (cur, hasSymlink) = (canonRoot, false)
        for part in parts where !hasSymlink {
            cur = (cur as NSString).appendingPathComponent(part)
            hasSymlink = isSymlink(cur)
        }
        let resolved = canonicalizePath((canonRoot as NSString).appendingPathComponent(rel))
        if hasSymlink || !isSubpath(resolved, of: canonRoot) { return isSensitivePath(resolved) ? (rel, .sensitive) : (nil, .unsafe) }
        let (normRoot, normRes, pLen) = (normMac(canonRoot), normMac(resolved), canonRoot.hasSuffix("/") ? canonRoot.count : canonRoot.count + 1)
        let resolvedRel = normRes == normRoot ? "" : (normRoot == "/" ? String(resolved.dropFirst()) : (resolved.count >= pLen ? String(resolved.dropFirst(pLen)) : ""))
        return (!resolvedRel.isEmpty && isSensitivePath(resolvedRel)) ? (rel, .sensitive) : (rel, .ok)
    }
    public static func validateOutputPath(_ rawPath: String) throws -> String {
        let (raw, _) = try precheckPath(rawPath, emptyMsg: "output_file path cannot be empty.", label: "output_file", checkForbiddenOut: true)
        let resolved = canonicalizePath(raw)
        if isSensitivePath(resolved) || isForbiddenOutputPath(resolved) || isForbiddenSystemTarget(resolved) { throw SecurityError.forbiddenOutputPath(resolved) }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue { throw SecurityError.invalidPath("output_file points to a directory instead of a file: \(resolved)") }
        return resolved
    }
    @discardableResult
    public static func writeExplicitOutput(to path: String, content: String) throws -> String {
        let validatedPath = try validateOutputPath(path)
        guard let data = content.data(using: .utf8) else { throw SecurityError.invalidPath("Failed to encode output as UTF-8.") }
        try GDDPaths.atomicWritePrivate(data, to: URL(fileURLWithPath: validatedPath))
        return validatedPath
    }
    public static func scrubSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let s1 = pemPrivateKeyRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "[REDACTED]")
        return tokenSecretRegex.stringByReplacingMatches(in: s1, range: NSRange(s1.startIndex..<s1.endIndex, in: s1), withTemplate: "[REDACTED]")
    }
}

public enum GDDPaths {
    private static func envDir(_ keys: [String], fallback: String) -> URL {
        if let v = keys.lazy.compactMap({ ProcessInfo.processInfo.environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
            return URL(fileURLWithPath: NSString(string: v).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(fallback, isDirectory: true)
    }
    private static func item(_ name: String, _ stateDir: URL?) -> URL { (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent(name) }
    public static var stateDirectoryURL: URL { envDir(["GDD_STATE_DIR", "GEMINI_DESKTOP_DISPATCH_HOME"], fallback: ".gemini/antigravity/plugin_data/gemini-desktop-dispatch") }
    public static var canonicalAppBundleURL: URL { envDir(["GDD_APP_BUNDLE_PATH"], fallback: "Applications/gdd.app") }
    public static var defaultSlotsRootURL: URL { envDir(["GDD_SLOTS_ROOT"], fallback: "gemini-slots") }
    public static var defaultDaemonLockFilePath: String { daemonLockPath(stateDir: nil) }
    public static var defaultDaemonSocketFilePath: String { daemonSocketPath(stateDir: nil) }
    public static var defaultLedgerDatabaseURL: URL { stateDirectoryURL.appendingPathComponent("gdd.sqlite3") }
    public static var defaultRunsDirectoryURL: URL { stateDirectoryURL.appendingPathComponent("runs", isDirectory: true) }
    public static func daemonLockPath(stateDir: URL? = nil) -> String { item("gdd.lock", stateDir).path }
    public static func hookStateFileURL(stateDir: URL? = nil) -> URL { item("hook_state.json", stateDir) }
    public static func hookStateLockFileURL(stateDir: URL? = nil) -> URL { item(".hook_state.lock", stateDir) }
    public static func stageWindowPrefsPath(stateDir: URL? = nil) -> String { item("stage_window_prefs.json", stateDir).path }
    public static func privateShortSocketDirectoryPath() -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        if Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 {
            var cleaned = URL(fileURLWithPath: String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), isDirectory: true).standardizedFileURL.path
            while cleaned.count > 1 && cleaned.hasSuffix("/") { cleaned.removeLast() }
            let candidate = "\(cleaned)/gdd-\(Darwin.getuid())"
            if !cleaned.isEmpty && (candidate.utf8.count + 24) < 104 { return candidate }
        }
        return "/tmp/gdd-\(Darwin.getuid())"
    }
    public static func isShortSocketFallbackPath(_ socketPath: String) -> Bool {
        let parent = URL(fileURLWithPath: socketPath).standardizedFileURL.deletingLastPathComponent().path
        if parent == "/tmp/gdd-\(Darwin.getuid())" || parent == "/private/tmp/gdd-\(Darwin.getuid())" { return true }
        let userTmpURL = URL(fileURLWithPath: privateShortSocketDirectoryPath())
        return parent == userTmpURL.standardizedFileURL.path || URL(fileURLWithPath: parent).resolvingSymlinksInPath().standardizedFileURL.path == userTmpURL.resolvingSymlinksInPath().standardizedFileURL.path
    }
    public static func daemonSocketPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        let direct = base.appendingPathComponent("gdd.sock").path
        if direct.utf8.count < 104 { return direct }
        let fnv = base.path.utf8.reduce(14_695_981_039_346_656_037 as UInt64) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return "\(privateShortSocketDirectoryPath())/gdd-\(String(format: "%016llx", fnv).prefix(12)).sock"
    }
    public static func ensurePrivateDirectory(_ url: URL) throws {
        var st = Darwin.stat()
        if Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, (st.st_mode & 0o777) == 0o700 { return }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(url.path, 0o700)
    }
    public static func atomicWritePrivate(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try ensurePrivateDirectory(dir)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        func fail(_ code: Int32, _ op: String) -> NSError {
            try? FileManager.default.removeItem(at: tmp)
            return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "Atomic \(op) failed for \(url.path): errno \(code)"])
        }
        errno = 0
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { throw fail(errno != 0 ? errno : EIO, "createFile") }
        _ = Darwin.chmod(tmp.path, 0o600)
        if Darwin.rename(tmp.path, url.path) != 0 { throw fail(errno, "rename") }
    }
}

public struct SubprocessResult: Sendable, Equatable {
    public var exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool
    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    public init(exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool = false) { (self.exitCode, self.stdout, self.stderr, self.timedOut) = (exitCode, stdout, stderr, timedOut) }
}
public enum SubprocessRunner {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data(), stderr = Data(), timedOut = false, settled = false
        func claimSettle() -> Bool { lock.withLock { settled ? false : ((settled = true) == ()) } }
        func append(_ slice: ArraySlice<UInt8>, isOut: Bool, limit: Int) {
            lock.withLock {
                let rem = limit - (isOut ? stdout.count : stderr.count)
                if rem > 0 { if isOut { stdout.append(contentsOf: slice.prefix(rem)) } else { stderr.append(contentsOf: slice.prefix(rem)) } }
            }
        }
    }
    public static func run(executable: String, arguments: [String], currentDirectory: URL? = nil, environment: [String: String]? = nil, stdinData: Data? = nil, timeoutSeconds: TimeInterval = 60.0, maxStdoutBytes: Int = 16 * 1024 * 1024, maxStderrBytes: Int = 2 * 1024 * 1024) async throws -> SubprocessResult {
        if Task.isCancelled { throw CancellationError() }
        let (proc, outPipe, errPipe, inPipe) = (Process(), Pipe(), Pipe(), stdinData != nil ? Pipe() : nil)
        (proc.executableURL, proc.arguments, proc.currentDirectoryURL, proc.environment) = (URL(fileURLWithPath: executable), arguments, currentDirectory, environment)
        (proc.standardOutput, proc.standardError) = (outPipe, errPipe)
        if let inPipe { proc.standardInput = inPipe }
        @Sendable func terminateChild() {
            guard proc.isRunning else { return }
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { if proc.isRunning && pid > 0 { _ = Darwin.kill(pid, SIGKILL) } }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (state, ioGroup, timer) = (State(), DispatchGroup(), DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility)))
                @Sendable func settle(_ res: Result<SubprocessResult, Error>) {
                    guard state.claimSettle() else { return }
                    timer.cancel()
                    continuation.resume(with: res)
                }
                timer.schedule(deadline: .now() + max(0.5, timeoutSeconds))
                timer.setEventHandler {
                    let (outSnap, errSnap) = state.lock.withLock { () -> (Data, Data) in
                        state.timedOut = true
                        return (state.stdout, state.stderr)
                    }
                    terminateChild()
                    settle(.success(SubprocessResult(exitCode: -1, stdout: outSnap, stderr: errSnap, timedOut: true)))
                }
                do { try proc.run() } catch { return settle(.failure(error)) }
                timer.resume()
                if Task.isCancelled {
                    terminateChild()
                    return settle(.failure(CancellationError()))
                }
                if let data = stdinData, let handle = inPipe?.fileHandleForWriting {
                    DispatchQueue.global(qos: .userInitiated).async {
                        Darwin.signal(SIGPIPE, SIG_IGN)
                        try? handle.write(contentsOf: data)
                        try? handle.close()
                    }
                }
                for (handle, isOut, limit) in [(outPipe.fileHandleForReading, true, maxStdoutBytes), (errPipe.fileHandleForReading, false, maxStderrBytes)] {
                    ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        withExtendedLifetime(handle) {
                            var buf = [UInt8](repeating: 0, count: 16_384)
                            while true {
                                let n = Darwin.read(handle.fileDescriptor, &buf, buf.count)
                                if n > 0 { state.append(buf[0..<n], isOut: isOut, limit: limit) } else if n == 0 || errno != EINTR { break }
                            }
                        }
                        ioGroup.leave()
                    }
                }
                proc.terminationHandler = { terminated in
                    let code = terminated.terminationStatus
                    ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                        let (timedOut, out, err) = state.lock.withLock { (state.timedOut, state.stdout, state.stderr) }
                        if !timedOut { settle(.success(SubprocessResult(exitCode: code, stdout: out, stderr: err, timedOut: false))) }
                    }
                }
            }
        } onCancel: { terminateChild() }
    }
}
