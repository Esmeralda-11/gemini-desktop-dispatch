import Darwin
import Foundation
import os

@_silgen_name("flock")
private func updateStatePosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public struct UpdateCheckState: Codable, Sendable, Equatable {
    public var latestVersion, notifiedVersion, sourceRepoPath: String?
    public var checkedAt: Double?
    public init(
        latestVersion: String? = nil, checkedAt: Double? = nil,
        notifiedVersion: String? = nil, sourceRepoPath: String? = nil
    ) {
        (self.latestVersion, self.checkedAt) = (latestVersion, checkedAt)
        (self.notifiedVersion, self.sourceRepoPath) = (notifiedVersion, sourceRepoPath)
    }
}

public struct UpdateStatusSnapshot: Sendable, Equatable {
    public var enabled, updateAvailable: Bool
    public var currentVersion: String
    public var latestVersion: String?
    public var checkedAt: Double?
    public func toInspectJSON() -> JSONValue {
        let iso = checkedAt.map { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: $0)) }
        return .object([
            "enabled": .bool(enabled), "current_version": .string(currentVersion),
            "latest_version": latestVersion.map(JSONValue.string) ?? .null,
            "update_available": .bool(enabled && updateAvailable),
            "checked_at": iso.map(JSONValue.string) ?? .null, "update_command": .string("gdd update"),
        ])
    }
}

public struct UpdateCLIResult: Sendable, Equatable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public typealias UpdateSubprocessRunner =
    @Sendable (_ executable: String, _ arguments: [String], _ currentDirectory: URL) async throws -> SubprocessResult

public enum UpdateChecker {
    public static let manifestURL = URL(
        string: "https://raw.githubusercontent.com/Esmeralda-11/gemini-desktop-dispatch/main/plugin.json")!
    public static let repoCloneURL = "https://github.com/Esmeralda-11/gemini-desktop-dispatch.git"
    public static let checkIntervalSeconds: Double = 86_400
    public static let maxManifestBytes = 65_536
    private static let systemRootSymlinkExemptions: Set<String> = ["/var", "/tmp", "/etc"]
    private static let officialRepoSlug = "esmeralda-11/gemini-desktop-dispatch"
    private static let stateLock = NSLock()
    internal static let testFetchers =
        OSAllocatedUnfairLock<[String: @Sendable (URL) async throws -> Data]>(initialState: [:])

    public static func stateFileURL(stateDir: URL? = nil) -> URL {
        (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL.appendingPathComponent("update_state.json")
    }

    internal static func stateLockFileURL(stateDir: URL? = nil) -> URL {
        (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL.appendingPathComponent(".update_state.lock")
    }

    public static func parseVersion(_ raw: String) -> (Int, Int, Int)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        if s.first == "v" || s.first == "V" { s.removeFirst() }
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 3, p.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (0x30...0x39).contains($0) } }),
            let major = Int(p[0]), let minor = Int(p[1]), let patch = Int(p[2])
        else { return nil }
        return (major, minor, patch)
    }

    public static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        guard let cand = parseVersion(candidate), let cur = parseVersion(current) else { return false }
        return cand > cur
    }

    public static func isOfficialRemoteOriginURL(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix(".git") { s.removeLast(4) }
        let canonicalHTTPS = String(repoCloneURL.lowercased().dropLast(4))
        let allowed: Set<String> = [
            canonicalHTTPS,
            "git@github.com:\(officialRepoSlug)",
            "ssh://git@github.com/\(officialRepoSlug)",
        ]
        return allowed.contains(s)
    }

    public static func sanitizedUpgradeEnvironment(
        from source: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var out = VerifyGate.sanitizedHostEnvironment(from: source)
        let extraKeys = [
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "https_proxy", "all_proxy", "no_proxy",
            "GDD_CODESIGN_IDENTITY",
        ]
        for key in extraKeys {
            if let val = source[key] { out[key] = val }
        }
        return out
    }

    public static func loadState(stateDir: URL? = nil) -> UpdateCheckState? {
        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        let path = stateFileURL(stateDir: stateDir).path
        return GDDPaths.readPrivateRegularFile(atPath: path, maxBytes: maxManifestBytes)
            .flatMap { try? dec.decode(UpdateCheckState.self, from: $0) }
    }

    private static func withStateWriteLock<T>(stateDir: URL?, _ body: () throws -> T) throws -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        let dir = (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL
        try GDDPaths.ensurePrivateDirectory(dir)
        let lockURL = stateLockFileURL(stateDir: stateDir)
        if Security.isSymlink(lockURL.path) { throw SecurityError.symlinkRejected(lockURL.path) }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            let code = errno != 0 ? errno : EIO
            if code == ELOOP { throw SecurityError.symlinkRejected(lockURL.path) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SecurityError.invalidPath("Lock path is not a regular file: \(lockURL.path)")
        }
        _ = Darwin.fchmod(fd, 0o600)
        while updateStatePosixFlock(fd, LOCK_EX) != 0 {
            if errno != EINTR {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno != 0 ? errno : EIO))
            }
        }
        defer { _ = updateStatePosixFlock(fd, LOCK_UN) }
        return try body()
    }

    @discardableResult
    private static func mutateState(
        stateDir: URL?, _ body: (inout UpdateCheckState) throws -> Void
    ) throws -> UpdateCheckState {
        try withStateWriteLock(stateDir: stateDir) {
            let targetURL = stateFileURL(stateDir: stateDir)
            if Security.isSymlink(targetURL.path) {
                throw SecurityError.symlinkRejected(targetURL.path)
            }
            let prev = loadState(stateDir: stateDir)
            var next = prev ?? UpdateCheckState()
            try body(&next)
            guard prev == nil || next != prev else { return next }
            let enc = JSONEncoder()
            enc.keyEncodingStrategy = .convertToSnakeCase
            let data = try enc.encode(next)
            try GDDPaths.atomicWritePrivate(data, to: targetURL)
            return next
        }
    }

    private static func lstatMode(_ path: String) -> mode_t? {
        var st = Darwin.stat()
        return Darwin.lstat(path, &st) == 0 ? (st.st_mode & S_IFMT) : nil
    }

    private static func resolveNonSymlinkDirectoryPath(_ rawPath: String) -> String? {
        if rawPath.contains("\0") || rawPath.contains("\n") || rawPath.contains("\r") { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        let absPath =
            expanded.hasPrefix("/")
            ? expanded
            : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
        let parts = absPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var stack: [String] = []
        for part in parts {
            if part == "." { continue }
            if part == ".." {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
                continue
            }
            stack.append(part)
            let prefix = "/" + stack.joined(separator: "/")
            var st = Darwin.stat()
            if stack.count == 1 && systemRootSymlinkExemptions.contains(prefix) {
                guard stat(prefix, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            } else {
                guard Darwin.lstat(prefix, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            }
        }
        let resolved = "/" + stack.joined(separator: "/")
        guard !stack.isEmpty, !systemRootSymlinkExemptions.contains(resolved) else { return nil }
        return lstatMode(resolved) == S_IFDIR ? resolved : nil
    }

    private static func hasExistingCheckoutOrTamperedPath(_ rawPath: String) -> Bool {
        if rawPath.contains("\0") || rawPath.contains("\n") || rawPath.contains("\r") { return true }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        let absPath =
            expanded.hasPrefix("/")
            ? expanded
            : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
        let parts = absPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var stack: [String] = []
        for (idx, part) in parts.enumerated() {
            if part == "." { continue }
            if part == ".." {
                if stack.isEmpty { return true }
                stack.removeLast()
                continue
            }
            stack.append(part)
            let prefix = "/" + stack.joined(separator: "/")
            if stack.count == 1 && systemRootSymlinkExemptions.contains(prefix) && idx < parts.count - 1 {
                continue
            }
            var st = Darwin.stat()
            if Darwin.lstat(prefix, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK { return true }
                if idx == parts.count - 1 { return true }
            } else {
                return errno != ENOENT
            }
        }
        return false
    }

    private static func isValidInstallScript(atPath path: String) -> Bool {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0,
            (st.st_mode & S_IFMT) == S_IFREG,
            st.st_uid == Darwin.geteuid(),
            (st.st_mode & 0o022) == 0
        else { return false }
        return true
    }

    public static func isValidCheckout(_ dir: String) -> Bool {
        guard let resolved = resolveNonSymlinkDirectoryPath(dir) else { return false }
        let gitMode = lstatMode((resolved as NSString).appendingPathComponent(".git"))
        guard gitMode == S_IFDIR || gitMode == S_IFREG else { return false }
        guard isValidInstallScript(atPath: (resolved as NSString).appendingPathComponent("install.sh")) else {
            return false
        }
        let manifestPath = (resolved as NSString).appendingPathComponent("plugin.json")
        guard let data = GDDPaths.readPrivateRegularFile(atPath: manifestPath, maxBytes: maxManifestBytes),
            let json = try? JSONDecoder().decode(JSONValue.self, from: data),
            json["name"]?.stringValue == "gemini-desktop-dispatch"
        else { return false }
        return true
    }

    private static func legacyValidSourceRepoPath(stateDir: URL?) -> String? {
        let cfgPath = GDDPaths.configFileURL(stateDir: stateDir).path
        guard let data = GDDPaths.readPrivateRegularFile(atPath: cfgPath, maxBytes: maxManifestBytes),
            let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        let uc = json["update_check"] ?? json["updateCheck"]
        guard let raw = (uc?["source_repo_path"]?.stringValue ?? uc?["sourceRepoPath"]?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            let resolved = resolveNonSymlinkDirectoryPath(raw),
            isValidCheckout(resolved)
        else { return nil }
        return resolved
    }

    public static func resolveEffectiveSourceRepoPath(stateDir: URL? = nil) -> String? {
        if let cur = loadState(stateDir: stateDir)?.sourceRepoPath, !cur.isEmpty {
            return cur
        }
        guard let legacy = legacyValidSourceRepoPath(stateDir: stateDir) else { return nil }
        var effective = legacy
        if let saved = try? mutateState(stateDir: stateDir, { st in
            if let existing = st.sourceRepoPath, !existing.isEmpty {
                effective = existing
            } else {
                st.sourceRepoPath = legacy
            }
        }), let persisted = saved.sourceRepoPath, !persisted.isEmpty {
            return persisted
        }
        return effective
    }

    public static func recordSourceRepoPath(
        _ rawPath: String, stateDir: URL? = nil, ifUnset: Bool = false
    ) throws {
        guard let dir = resolveNonSymlinkDirectoryPath(rawPath), isValidCheckout(dir) else {
            throw CommandParseError.invalidInput("Invalid source repo '\(rawPath)'.")
        }
        try mutateState(stateDir: stateDir) { st in
            if ifUnset {
                if let existing = st.sourceRepoPath, !existing.isEmpty { return }
                if let legacy = legacyValidSourceRepoPath(stateDir: stateDir) {
                    st.sourceRepoPath = legacy
                    return
                }
            }
            st.sourceRepoPath = dir
        }
    }

    public static func cachedSnapshot(
        stateDir: URL? = nil, currentVersion: String = Tools.version
    ) -> UpdateStatusSnapshot {
        let enabled = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.enabled
        let st = loadState(stateDir: stateDir)
        let avail = st?.latestVersion.map { isNewerVersion($0, than: currentVersion) } ?? false
        return UpdateStatusSnapshot(
            enabled: enabled, updateAvailable: avail, currentVersion: currentVersion,
            latestVersion: st?.latestVersion, checkedAt: (st?.checkedAt ?? 0) > 0 ? st?.checkedAt : nil)
    }

    public static func consumeDispatchUpdateNoticeIfDue(
        stateDir: URL? = nil, currentVersion: String = Tools.version
    ) -> String? {
        guard GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.enabled else { return nil }
        var candidateNotice: String?
        do {
            try mutateState(stateDir: stateDir) { st in
                guard let v = st.latestVersion, isNewerVersion(v, than: currentVersion),
                    st.notifiedVersion != v
                else { return }
                st.notifiedVersion = v
                candidateNotice =
                    "请在回复末尾温和提醒用户：检测到 gdd 新版本 v\(v)，直接对我说『帮我升级 gdd』即可自动更新。"
            }
            return candidateNotice
        } catch {
            return nil
        }
    }

    public static func checkRemoteVersionStrict(
        stateDir: URL? = nil,
        now: Double = Date().timeIntervalSince1970,
        currentVersion: String = Tools.version,
        fetcher: (@Sendable (URL) async throws -> Data)? = nil
    ) async throws -> UpdateStatusSnapshot {
        try Task.checkCancellation()
        let custom = fetcher ?? testFetchers.withLock { $0[stateFileURL(stateDir: stateDir).path] }
        let load: @Sendable (URL) async throws -> Data = custom ?? { url in
            let cfg = URLSessionConfiguration.ephemeral
            (cfg.timeoutIntervalForRequest, cfg.timeoutIntervalForResource) = (6.0, 6.0)
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }
            let (data, resp) = try await session.data(from: url)
            try Task.checkCancellation()
            guard let http = resp as? HTTPURLResponse else {
                throw CommandParseError.invalidInput("检查更新失败：远端未返回有效 HTTP 响应。")
            }
            guard http.statusCode == 200 else {
                throw CommandParseError.invalidInput("检查更新失败：远端返回 HTTP \(http.statusCode)。")
            }
            guard data.count <= maxManifestBytes else {
                throw CommandParseError.invalidInput(
                    "检查更新失败：远端清单载荷超限（\(data.count) 字节 > \(maxManifestBytes) 字节）。")
            }
            return data
        }
        let data: Data
        do {
            data = try await load(manifestURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let parseErr as CommandParseError {
            throw parseErr
        } catch {
            throw CommandParseError.invalidInput(
                "检查更新失败：\(Security.scrubSecrets(error.localizedDescription))")
        }
        try Task.checkCancellation()
        guard data.count <= maxManifestBytes else {
            throw CommandParseError.invalidInput(
                "检查更新失败：远端清单载荷超限（\(data.count) 字节 > \(maxManifestBytes) 字节）。")
        }
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw CommandParseError.invalidInput("检查更新失败：远端 plugin.json 不是合法 JSON。")
        }
        if let name = decoded["name"]?.stringValue, name != "gemini-desktop-dispatch" {
            throw CommandParseError.invalidInput("检查更新失败：远端清单名称不匹配（\(name)）。")
        }
        guard let rawVer = decoded["version"]?.stringValue, let v = parseVersion(rawVer) else {
            throw CommandParseError.invalidInput("检查更新失败：远端 plugin.json 缺少合法三位版本号。")
        }
        try Task.checkCancellation()
        let normalizedVer = "\(v.0).\(v.1).\(v.2)"
        try mutateState(stateDir: stateDir) {
            ($0.latestVersion, $0.checkedAt) = (normalizedVer, now)
        }
        let enabled = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.enabled
        return UpdateStatusSnapshot(
            enabled: enabled,
            updateAvailable: isNewerVersion(normalizedVer, than: currentVersion),
            currentVersion: currentVersion,
            latestVersion: normalizedVer,
            checkedAt: now > 0 ? now : nil
        )
    }

    @discardableResult
    public static func refreshIfDue(
        stateDir: URL? = nil, now: Double = Date().timeIntervalSince1970, force: Bool = false,
        currentVersion: String = Tools.version, fetcher: (@Sendable (URL) async throws -> Data)? = nil
    ) async -> UpdateStatusSnapshot {
        let enabled = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.enabled
        let isFresh = loadState(stateDir: stateDir)?.checkedAt.map { now >= $0 && now - $0 < checkIntervalSeconds }
        if !force && (!enabled || isFresh == true) {
            return cachedSnapshot(stateDir: stateDir, currentVersion: currentVersion)
        }
        let custom = fetcher ?? testFetchers.withLock { $0[stateFileURL(stateDir: stateDir).path] }
        let proc = ProcessInfo.processInfo.processName.lowercased()
        if custom == nil && (NSClassFromString("XCTestCase") != nil || proc.contains("testing")) {
            return cachedSnapshot(stateDir: stateDir, currentVersion: currentVersion)
        }
        if !Task.isCancelled,
            let refreshed = try? await checkRemoteVersionStrict(
                stateDir: stateDir, now: now, currentVersion: currentVersion, fetcher: custom)
        {
            return refreshed
        }
        return cachedSnapshot(stateDir: stateDir, currentVersion: currentVersion)
    }

    public static func applyUpdate(
        stateDir: URL? = nil, ledger: LedgerStore? = nil, runner: UpdateSubprocessRunner? = nil
    ) async throws -> String {
        if let stateDir, Security.isSymlink(stateDir.path) {
            throw CommandParseError.invalidInput("状态目录为符号链接。")
        }
        let dbPath = (stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL).path
        let ro = ledger ?? LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 500)
        if ledger == nil && lstatMode(dbPath) != nil && ro == nil {
            throw CommandParseError.invalidInput("拒绝升级：状态账本无法安全只读打开。")
        }
        if let ro {
            try ro.assertIdleForUpgrade()
        }
        let cleanEnv = sanitizedUpgradeEnvironment()
        let exec: UpdateSubprocessRunner = runner ?? { bin, args, cwd in
            try await SubprocessRunner.run(
                executable: bin, arguments: args, currentDirectory: cwd,
                environment: cleanEnv, timeoutSeconds: 600)
        }
        func step(_ bin: String, _ args: [String], _ cwd: URL) async throws -> String {
            let res = try await exec(bin, args, cwd)
            guard !res.timedOut, res.exitCode == 0 else {
                let tail = Security.scrubSecrets(String((res.stderrString + " " + res.stdoutString).suffix(240)))
                throw CommandParseError.invalidInput("升级步骤失败 (\(args.first ?? bin)): \(tail)")
            }
            return res.stdoutString
        }
        if let src = resolveEffectiveSourceRepoPath(stateDir: stateDir), !src.isEmpty,
            hasExistingCheckoutOrTamperedPath(src)
        {
            guard let cleanSrc = resolveNonSymlinkDirectoryPath(src), isValidCheckout(cleanSrc) else {
                throw CommandParseError.invalidInput("源码目录未通过安全校验（软链、权限或清单不合法）。")
            }
            let cwd = URL(fileURLWithPath: cleanSrc, isDirectory: true)
            let origin = try await step("/usr/bin/git", ["config", "--get", "remote.origin.url"], cwd)
            guard isOfficialRemoteOriginURL(origin) else {
                throw CommandParseError.invalidInput(
                    "源码目录远端 origin 非官方仓库 Esmeralda-11/gemini-desktop-dispatch，已拒绝自动升级。")
            }
            let branch = (try await step("/usr/bin/git", ["symbolic-ref", "--short", "-q", "HEAD"], cwd))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let dirty = (try await step("/usr/bin/git", ["--no-optional-locks", "status", "--porcelain=v1"], cwd))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard branch == "main", dirty.isEmpty else {
                throw CommandParseError.invalidInput("本地源码目录必须位于干净的 main 分支才能自动升级。")
            }
            _ = try await step("/usr/bin/git", ["pull", "--ff-only", "origin", "main"], cwd)
            guard isValidCheckout(cleanSrc) else {
                throw CommandParseError.invalidInput("拉取后源码目录或 install.sh 校验异常，已中止升级。")
            }
            _ = try await step("/bin/bash", ["./install.sh", "--upgrade"], cwd)
            return "[gdd] 已在 '\(cleanSrc)' 完成 git pull --ff-only 与 install.sh --upgrade 升级。"
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-up-\(UUID().uuidString)")
        try GDDPaths.ensurePrivateDirectory(tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cloneDir = tmp.appendingPathComponent("repo", isDirectory: true)
        _ = try await step(
            "/usr/bin/git",
            ["clone", "--depth", "1", "--branch", "main", "--single-branch", repoCloneURL, cloneDir.path],
            tmp)
        guard isValidCheckout(cloneDir.path) else {
            throw CommandParseError.invalidInput("临时克隆目录未通过安全校验（软链、权限或清单异常），已中止升级。")
        }
        _ = try await step("/bin/bash", ["./install.sh", "--upgrade"], cloneDir)
        return "[gdd] 已通过官方浅克隆完成 install.sh --upgrade 升级并清理临时目录。"
    }

    public static func runCLI(
        args: [String],
        currentVersion: String = Tools.version,
        fetcher: (@Sendable (URL) async throws -> Data)? = nil,
        runner: UpdateSubprocessRunner? = nil
    ) async -> UpdateCLIResult {
        let wantJSON = args.contains("--json")
        func fail(_ msg: String) -> UpdateCLIResult {
            wantJSON
                ? UpdateCLIResult(
                    exitCode: 1, stdout: ToolCallOutcome.error(msg).payload.prettyPrintedJSONString())
                : UpdateCLIResult(exitCode: 1, stderr: msg)
        }
        do {
            let p = try CLIParser.parse(
                args,
                valued: ["--set-source", "--state-dir"],
                allowedFlags: ["--check", "--apply", "--if-unset", "--json"],
                helpTokens: ["-h", "--help"],
                commandLabel: "`gdd update`"
            )
            if p.helpRequested {
                let usage =
                    "Usage: gdd update [--check | --set-source <dir> [--if-unset]] "
                    + "[--state-dir <path>] [--json]"
                return UpdateCLIResult(exitCode: 0, stdout: usage)
            }
            guard p.positional.isEmpty else {
                return fail("Unexpected argument '\(p.positional[0])' for `gdd update`.")
            }
            let hasSetSource = p.last("--set-source") != nil
            let hasCheck = p.has("--check")
            let hasApply = p.has("--apply")
            let modeCount = (hasSetSource ? 1 : 0) + (hasCheck ? 1 : 0) + (hasApply ? 1 : 0)
            if modeCount > 1 {
                return fail(
                    "Options '--set-source', '--check', and '--apply' are mutually exclusive for `gdd update`.")
            }
            if p.has("--if-unset") && !hasSetSource {
                return fail("Option '--if-unset' requires '--set-source <dir>' for `gdd update`.")
            }
            let stDir = GDDPaths.resolveStateDirURL(stateDirPath: p.expandedPath("--state-dir"))
            if let src = p.expandedPath("--set-source") {
                try recordSourceRepoPath(src, stateDir: stDir, ifUnset: p.has("--if-unset"))
                let saved =
                    resolveEffectiveSourceRepoPath(stateDir: stDir)
                    ?? URL(fileURLWithPath: src).standardizedFileURL.path
                let obj = JSONValue.object(["ok": .bool(true), "source_repo_path": .string(saved)])
                return UpdateCLIResult(
                    exitCode: 0,
                    stdout: p.has("--json")
                        ? obj.prettyPrintedJSONString() : "[gdd] 已登记本地源码仓库路径：\(saved)")
            }
            if hasCheck {
                let snap = try await checkRemoteVersionStrict(
                    stateDir: stDir, currentVersion: currentVersion, fetcher: fetcher)
                let txt =
                    snap.latestVersion.flatMap { snap.updateAvailable ? $0 : nil }
                    .map { "[gdd] 检测到新版本 v\($0)（当前 v\(snap.currentVersion)），运行 `gdd update` 即可自动升级。" }
                    ?? "[gdd] 当前已是最新版本（v\(snap.currentVersion)）。"
                var dict = snap.toInspectJSON().objectValue ?? [:]
                dict["ok"] = .bool(true)
                dict["update_available"] = .bool(snap.updateAvailable)
                return UpdateCLIResult(
                    exitCode: 0,
                    stdout: p.has("--json") ? JSONValue.object(dict).prettyPrintedJSONString() : txt)
            }
            let msg = try await applyUpdate(stateDir: stDir, runner: runner)
            let out = JSONValue.object(["ok": .bool(true), "applied": .bool(true), "message": .string(msg)])
            return UpdateCLIResult(
                exitCode: 0, stdout: p.has("--json") ? out.prettyPrintedJSONString() : msg)
        } catch {
            return fail(error.localizedDescription)
        }
    }
}
