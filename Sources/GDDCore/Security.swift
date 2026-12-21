import Darwin
import Foundation
import ImageIO

public enum SecurityError: Error, LocalizedError, Sendable, Equatable {
    case nulByteDetected(String)
    case invalidControlCharacter(String)
    case forbiddenMountPath(String)
    case forbiddenOutputPath(String)
    case sensitivePathBlocked(String)
    case symlinkRejected(String)
    case outsideRepository(String)
    case binaryFileRejected(String)
    case fileNotFound(String)
    case invalidPath(String)
    public var errorDescription: String? {
        switch self {
        case .nulByteDetected(let l): "Security error: \(l) contains an illegal NUL byte."
        case .invalidControlCharacter(let l): "Security error: \(l) contains illegal control characters."
        case .forbiddenMountPath(let p):
            "Security redline: refusing to mount forbidden system or user directory (\(p))."
        case .forbiddenOutputPath(let p):
            "Security redline: refusing to write to sensitive or system configuration path (\(p))."
        case .sensitivePathBlocked(let n): "Security redline: refusing to read or expose credential/secret path (\(n))."
        case .symlinkRejected(let p): "Security redline: refusing symbolic link (\(p))."
        case .outsideRepository(let p): "Security redline: path resolves outside the repository boundary (\(p))."
        case .binaryFileRejected(let n): "Cannot pack binary file as text context: \(n)."
        case .fileNotFound(let p): "File does not exist or is not a regular file: \(p)."
        case .invalidPath(let msg): msg
        }
    }
}

public enum RepoPathKind: Sendable, Equatable { case ok, sensitive, unsafe }

/// Central security boundary: secret/credential scrubbing, path traversal & symlink guards,
/// sensitive file redlines (`.env`, private keys, package auth configs), and safe subprocess execution.
public enum Security {
    public static let forbiddenMountTrees = [
        "/System", "/etc", "/private/etc", "/var", "/private/var", "/usr", "/bin", "/sbin", "/Library",
    ]
    public static let forbiddenMountExact: Set<String> = ["/", "/Users", "/Volumes", "/Applications"]
    public static let forbiddenHomeSubdirs = [".local", ".npm", ".nvm", ".cache", ".cargo", ".bun", ".deno"]
    private static func rx(_ p: String, ci: Bool = false) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: p, options: ci ? [.caseInsensitive] : [])
    }

    private static func hit(_ r: NSRegularExpression?, _ s: String, defaultIfNil: Bool = false) -> Bool {
        guard let r else { return defaultIfNil }
        return r.firstMatch(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s)) != nil
    }

    private static func hitTrimmed(_ r: NSRegularExpression?, _ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && hit(r, t, defaultIfNil: true)
    }
    private static let gitRefRegex = rx(#"^[A-Za-z0-9_@][A-Za-z0-9_./~^@-]{0,127}$"#),
        jobIdRegex = rx(#"^[A-Za-z0-9_-]{1,64}$"#)
    private static let sensitivePathRegex = rx(
        #"(^|[\\/])(\.ssh|\.gnupg|\.aws|\.kube|\.docker[\\/]config\.json|\.gcloud)([\\/]|$)|(^|[\\/])(\.git[\\/]config$|\.gitconfig$|\.env(?=$|[\\/]|\.(?!(?:example|sample|template)$))|\.envrc$|[^\\/]+\.env$|\.npmrc$|\.pypirc$|\.netrc$|\.git-credentials$|auth\.json$|credentials?(\.[^\\/]+)?$|terraform\.tfstate(\.backup)?$|(gh|github cli)[\\/]hosts\.yml$)|(^|[\\/])(id_rsa|id_dsa|id_ecdsa|id_ed25519)(\.|$)|\.(pem|key|p12|pfx|kdbx|keystore|jks)$|(^|[\\/])(etc[\\/](passwd|shadow|sudoers))|(^|[\\/_.-])(secret|secrets|api_?key|private_?key|access_?token|auth_?token|refresh_?token|service[_-]?account|keychain)($|[\\/_.-])"#,
        ci: true)
    private static let forbiddenOutputRegex = rx(
        #"(^|[\\/])(\.git|\.zshrc|\.zprofile|\.zshenv|\.bashrc|\.bash_profile|\.profile|\.gitconfig|\.ssh|Library[\\/]LaunchAgents|Library[\\/]LaunchDaemons|\.gemini[\\/]config[\\/]plugins|\.gemini[\\/]settings\.json|\.claude(?:\.json)?|\.codex[\\/](?:hooks\.json|config\.toml|skills)|\.cursor[\\/](?:mcp|hooks)\.json|\.vscode[\\/](?:tasks|mcp|settings)\.json|Library[\\/]Application Support[\\/]Claude[\\/]claude_desktop_config\.json)([\\/]|$)|\.app[\\/]Contents([\\/]|$)"#,
        ci: true)
    private static let pemPrivateKeyRegex = rx(
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#)
    private static let tokenSecretRegex = rx(
        #"(?<![A-Za-z0-9_-])(?:AIza[0-9A-Za-z\-_]{16,}|ya29\.[0-9A-Za-z\-_]+|sk-[0-9A-Za-z\-_]{16,}|gh[pousr]_[0-9A-Za-z_]{16,}|github_pat_[0-9A-Za-z_]{16,}|(?:AKIA|ASIA)[0-9A-Z]{16}(?![0-9A-Za-z])|xox[baprs]-[0-9A-Za-z\-]{10,})|\b(?i:Bearer)\s+[0-9A-Za-z\-._~+/]+=*|\b(?i:Authorization)\s*:\s*(?i:Basic)\s+[A-Za-z0-9+/=]{8,}|\b(?i:x-goog-api-key)\s*[:=]\s*[^\s"'`<>\\]+|(?<![A-Za-z0-9_-])(?i:x-api-key)\s*[:=]\s*(?:"[^\s"'`<>\\]{8,}"|'[^\s"'`<>\\]{8,}'|[^\s"'`<>\\]{8,})"#
    )
    public static func containsNul(_ value: String) -> Bool { value.contains("\0") }

    public static func validateNoNul(_ value: String, label: String = "input") throws {
        if containsNul(value) { throw SecurityError.nulByteDetected(label) }
    }

    private static func cleanSafe(_ rawPath: String, emptyMsg: String, label: String) throws -> String {
        if rawPath.contains("\0") { throw SecurityError.nulByteDetected(label) }
        if rawPath.contains("\n") || rawPath.contains("\r") { throw SecurityError.invalidControlCharacter(label) }
        let raw = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw SecurityError.invalidPath(emptyMsg) }
        return raw
    }

    public static func isValidGitRef(_ ref: String) -> Bool {
        !ref.isEmpty && !ref.hasPrefix("-") && hit(gitRefRegex, ref)
    }

    public static func validateDiffSpec(_ raw: String) throws -> String {
        let cleaned = try cleanSafe(raw, emptyMsg: "Diff selector cannot be empty.", label: "diff")
        let lower = cleaned.lowercased()
        if ["working", "worktree", "staged", "cached", "true"].contains(lower) {
            return lower == "worktree" ? "working" : lower
        }
        guard !cleaned.hasPrefix("-"), isValidGitRef(cleaned) else {
            throw SecurityError.invalidPath("Invalid or unsafe git diff selector '\(cleaned)'.")
        }
        return cleaned
    }

    public static func validateJobId(_ jobId: String) throws -> String {
        let cleaned = jobId.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateNoNul(cleaned, label: "job_id")
        guard !cleaned.isEmpty, hit(jobIdRegex, cleaned) else {
            throw SecurityError.invalidPath("Invalid job_id: '\(jobId)'.")
        }
        return cleaned
    }

    public static func validateConnectedAppName(_ raw: String) throws -> String {
        if raw.contains("\0") { throw SecurityError.nulByteDetected("connected_app") }
        if raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw SecurityError.invalidControlCharacter("connected_app")
        }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("@") {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !cleaned.isEmpty else {
            throw SecurityError.invalidPath("Parameter 'connected_app' cannot be empty.")
        }
        guard cleaned.count <= 80 else {
            throw SecurityError.invalidPath("Parameter 'connected_app' is too long (max 80 characters).")
        }
        return cleaned
    }

    public static func isExternalBrowserHandoffButton(_ rawLabel: String) -> Bool {
        let lower = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exact: Set<String> = [
            "open in browser", "open in default browser", "open externally",
            "在浏览器中打开", "在默认浏览器中打开", "前往网页版",
        ]
        return exact.contains(lower)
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

    private static func stdURL(_ rawPath: String) -> URL {
        URL(fileURLWithPath: NSString(string: rawPath).expandingTildeInPath).standardizedFileURL
    }

    public static func canonicalizePath(_ rawPath: String) -> String {
        let url = stdURL(rawPath)
        if let real = resolveRealPath(url.path) { return real }
        var (current, tail) = (url, [String]())
        while current.path != "/" {
            let (comp, parent) = (current.lastPathComponent, current.deletingLastPathComponent())
            if let realParent = resolveRealPath(parent.path) {
                return ([comp] + tail.reversed()).reduce(URL(fileURLWithPath: realParent)) {
                    $0.appendingPathComponent($1)
                }.standardizedFileURL.path
            }
            tail = tail + [comp]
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

    public static func pathsOverlap(_ pathA: String, _ pathB: String) -> Bool {
        isSubpath(canonicalizePath(pathA), of: canonicalizePath(pathB))
            || isSubpath(canonicalizePath(pathB), of: canonicalizePath(pathA))
    }

    public static func isIsolatedSlotPath(_ rawPath: String) -> Bool {
        let t = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && normMac(canonicalizePath(t)).contains("/gemini-slots/slot-")
    }

    private static func isForbiddenSystemTarget(_ resolved: String) -> Bool {
        let n = normMac(resolved)
        return forbiddenMountExact.contains { n == normMac($0) }
            || forbiddenMountTrees.contains { isSubpath(resolved, of: $0) }
    }

    private static func hitsForbiddenHomeSubdir(_ resolved: String, home: String) -> Bool {
        forbiddenHomeSubdirs.contains {
            isSubpath(resolved, of: (home as NSString).appendingPathComponent($0))
                || isSubpath(resolved, of: canonicalizePath((home as NSString).appendingPathComponent($0)))
        }
    }

    private static func isForbiddenWriteTarget(_ resolved: String) -> Bool {
        if isForbiddenSystemTarget(resolved) || isSubpath(resolved, of: "/Applications") { return true }
        let home = canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)
        let userApps = (home as NSString).appendingPathComponent("Applications")
        if isSubpath(resolved, of: userApps) || isSubpath(resolved, of: canonicalizePath(userApps)) { return true }
        if hitsForbiddenHomeSubdir(resolved, home: home) { return true }
        let stateRoot = canonicalizePath(GDDPaths.stateDirectoryURL.path)
        if isSubpath(resolved, of: stateRoot) {
            let runsRoot = canonicalizePath(GDDPaths.defaultRunsDirectoryURL.path)
            let normRuns = normMac(runsRoot)
            let normRes = normMac(resolved)
            guard normRes.hasPrefix(normRuns + "/") else { return true }
            let relParts = String(normRes.dropFirst(normRuns.count + 1)).split(separator: "/")
            guard relParts.count >= 3, relParts[1] == "outputs" else { return true }
        }
        return false
    }

    private static func precheckPath(
        _ rawPath: String, emptyMsg: String, label: String, checkForbiddenOut: Bool = false
    ) throws -> (raw: String, std: String) {
        let raw = try cleanSafe(rawPath, emptyMsg: emptyMsg, label: label)
        if checkForbiddenOut && (isSensitivePath(raw) || isForbiddenOutputPath(raw)) {
            throw SecurityError.forbiddenOutputPath(raw)
        }
        if !checkForbiddenOut && isSensitivePath(raw) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: raw).lastPathComponent)
        }
        let std = stdURL(raw).path
        if isSymlink(std) { throw SecurityError.symlinkRejected(raw) }
        return (raw, std)
    }

    public static func validateMountFolderPath(_ rawPath: String) throws -> String {
        let (raw, _) = try precheckPath(
            rawPath, emptyMsg: "Mount folder path cannot be empty.", label: "mount folder path")
        let (resolved, home) = (
            canonicalizePath(raw), canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)
        )
        let hitsSub = hitsForbiddenHomeSubdir(resolved, home: home)
        if normMac(resolved) == normMac(home) || isForbiddenSystemTarget(resolved) || hitsSub {
            throw SecurityError.forbiddenMountPath(resolved)
        }
        if isSensitivePath(resolved) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: resolved).lastPathComponent)
        }
        return resolved
    }

    public static func validateInputFile(_ rawPath: String) throws -> String {
        let (raw, std) = try precheckPath(rawPath, emptyMsg: "Context file path cannot be empty.", label: "file path")
        guard let resolved = resolveRealPath(std) else { throw SecurityError.fileNotFound(raw) }
        if isSensitivePath(resolved) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: resolved).lastPathComponent)
        }
        var st = Darwin.stat()
        guard Darwin.lstat(resolved, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SecurityError.fileNotFound(resolved)
        }
        return resolved
    }

    private static let allowedReferenceImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff",
    ]

    public static func validateReferenceImageFiles(
        _ paths: [String],
        maxCount: Int = 6,
        maxBytes: Int = 20 * 1024 * 1024
    ) throws -> [String] {
        if paths.count > maxCount {
            throw SecurityError.invalidPath(
                "At most \(maxCount) reference image files are supported (got \(paths.count))."
            )
        }
        var validated: [String] = []
        validated.reserveCapacity(paths.count)
        for raw in paths {
            let resolved = try validateInputFile(raw)
            let url = URL(fileURLWithPath: resolved)
            let ext = url.pathExtension.lowercased()
            guard allowedReferenceImageExtensions.contains(ext) else {
                throw SecurityError.invalidPath(
                    "Unsupported reference image format '.\(ext)' for \(url.lastPathComponent)."
                )
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: resolved)
            let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard byteCount > 0, byteCount <= maxBytes else {
                throw SecurityError.invalidPath(
                    "Reference image \(url.lastPathComponent) size (\(byteCount) bytes) must be 1B..\(maxBytes)B."
                )
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                CGImageSourceGetType(src) != nil,
                CGImageSourceGetCount(src) > 0
            else {
                throw SecurityError.invalidPath(
                    "Reference image \(url.lastPathComponent) is corrupted or not a readable image."
                )
            }
            validated.append(resolved)
        }
        return validated
    }

    public static func classifyRepoRelativePath(repoRootResolved: String, rawRelative: String) -> (
        relativePath: String?, kind: RepoPathKind
    ) {
        if rawRelative.contains("\0") || rawRelative.contains("\n") || rawRelative.contains("\r") {
            return (nil, .unsafe)
        }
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
        if hasSymlink || !isSubpath(resolved, of: canonRoot) {
            return isSensitivePath(resolved) ? (rel, .sensitive) : (nil, .unsafe)
        }
        let (normRoot, normRes, pLen) = (
            normMac(canonRoot), normMac(resolved), canonRoot.hasSuffix("/") ? canonRoot.count : canonRoot.count + 1
        )
        let resolvedRel =
            normRes == normRoot
            ? ""
            : (normRoot == "/"
                ? String(resolved.dropFirst()) : (resolved.count >= pLen ? String(resolved.dropFirst(pLen)) : ""))
        return (!resolvedRel.isEmpty && isSensitivePath(resolvedRel)) ? (rel, .sensitive) : (rel, .ok)
    }

    public static let supportedDesktopImageOutputExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif",
    ]

    public static func isSupportedDesktopImageOutputExtension(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return supportedDesktopImageOutputExtensions.contains(ext)
    }

    public static func validateOutputPath(_ rawPath: String) throws -> String {
        let (raw, _) = try precheckPath(
            rawPath, emptyMsg: "output_file path cannot be empty.", label: "output_file", checkForbiddenOut: true)
        let resolved = canonicalizePath(raw)
        if isSensitivePath(resolved) || isForbiddenOutputPath(resolved) || isForbiddenWriteTarget(resolved) {
            throw SecurityError.forbiddenOutputPath(resolved)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue {
            throw SecurityError.invalidPath("output_file points to a directory instead of a file: \(resolved)")
        }
        return resolved
    }

    public static func validateOutputDirectoryPath(_ rawPath: String) throws -> String {
        let (raw, _) = try precheckPath(
            rawPath, emptyMsg: "output_dir path cannot be empty.", label: "output_dir", checkForbiddenOut: true)
        if isSymlink(raw) { throw SecurityError.symlinkRejected(raw) }
        let resolved = canonicalizePath(raw)
        if isSymlink(resolved) { throw SecurityError.symlinkRejected(resolved) }
        if isSensitivePath(resolved) || isForbiddenOutputPath(resolved) || isForbiddenWriteTarget(resolved) {
            throw SecurityError.forbiddenOutputPath(resolved)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw SecurityError.invalidPath(
                    "output_dir points to an existing file instead of a directory: \(resolved)")
            }
        }
        return resolved
    }
    /// Ensures an explicit user-chosen output directory exists without altering permissions of existing directories.
    public static func ensureExplicitOutputDirectory(_ dirURL: URL) throws {
        var dirSt = Darwin.stat()
        if Darwin.lstat(dirURL.path, &dirSt) == 0 {
            if (dirSt.st_mode & S_IFMT) == S_IFLNK { throw SecurityError.symlinkRejected(dirURL.path) }
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR else {
                throw SecurityError.invalidPath("Output parent path is not a directory: \(dirURL.path)")
            }
            return
        }
        try FileManager.default.createDirectory(
            at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if isSymlink(dirURL.path) { throw SecurityError.symlinkRejected(dirURL.path) }
    }

    @discardableResult
    public static func writeExplicitOutput(to path: String, content: String) throws -> String {
        let validatedPath = try validateOutputPath(path)
        guard let data = content.data(using: .utf8) else {
            throw SecurityError.invalidPath("Failed to encode output as UTF-8.")
        }
        let fileURL = URL(fileURLWithPath: validatedPath)
        try GDDPaths.atomicWritePrivate(data, to: fileURL, preserveExistingParentPermissions: true)
        return validatedPath
    }

    public static func scrubSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let s1 =
            pemPrivateKeyRegex?.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..<text.endIndex, in: text),
                withTemplate: "[REDACTED]"
            ) ?? text
        return tokenSecretRegex?.stringByReplacingMatches(
            in: s1,
            range: NSRange(s1.startIndex..<s1.endIndex, in: s1),
            withTemplate: "[REDACTED]"
        ) ?? s1
    }
}

public enum GDDPaths {
    private static func envDir(_ keys: [String], fallback: String) -> URL {
        for key in keys {
            if let raw = ProcessInfo.processInfo.environment[key]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty
            {
                return URL(
                    fileURLWithPath: NSString(string: raw).expandingTildeInPath,
                    isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            fallback, isDirectory: true)
    }

    private static func item(_ name: String, _ stateDir: URL?) -> URL {
        (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent(name)
    }
    public static var stateDirectoryURL: URL {
        envDir(["GDD_STATE_DIR"], fallback: ".gemini/antigravity/plugin_data/gemini-desktop-dispatch")
    }
    public static var canonicalAppBundleURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/gdd.app", isDirectory: true)
    }
    public static var defaultSlotsRootURL: URL { envDir(["GDD_SLOTS_ROOT"], fallback: "gemini-slots") }
    public static var defaultDaemonLockFilePath: String { daemonLockPath(stateDir: nil) }
    public static var defaultDaemonSocketFilePath: String { daemonSocketPath(stateDir: nil) }
    public static var defaultLedgerDatabaseURL: URL { stateDirectoryURL.appendingPathComponent("gdd.sqlite3") }
    public static var defaultRunsDirectoryURL: URL {
        stateDirectoryURL.appendingPathComponent("runs", isDirectory: true)
    }

    public static func daemonLockPath(stateDir: URL? = nil) -> String { item("gdd.lock", stateDir).path }

    public static func configFileURL(stateDir: URL? = nil) -> URL { item("config.json", stateDir) }

    public static func stageWindowPrefsPath(stateDir: URL? = nil) -> String {
        item("stage_window_prefs.json", stateDir).path
    }

    public static func privateShortSocketDirectoryPath() -> String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        if Darwin.confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 {
            var cleaned = URL(
                fileURLWithPath: String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                isDirectory: true
            ).standardizedFileURL.path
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
        return parent == userTmpURL.standardizedFileURL.path
            || URL(fileURLWithPath: parent).resolvingSymlinksInPath().standardizedFileURL.path
                == userTmpURL.resolvingSymlinksInPath().standardizedFileURL.path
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
        if Darwin.lstat(url.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK { throw SecurityError.symlinkRejected(url.path) }
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw SecurityError.invalidPath("Expected directory at \(url.path)")
            }
            if (st.st_mode & 0o777) != 0o700 { _ = Darwin.chmod(url.path, 0o700) }
            return
        }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if Security.isSymlink(url.path) { throw SecurityError.symlinkRejected(url.path) }
        _ = Darwin.chmod(url.path, 0o700)
    }

    private static func atomicWriteUsingBody(
        to url: URL,
        preserveExistingParentPermissions: Bool,
        _ writeFD: (_ fd: Int32) throws -> Void
    ) throws {
        let parent = url.deletingLastPathComponent()
        if preserveExistingParentPermissions {
            try Security.ensureExplicitOutputDirectory(parent)
        } else {
            try ensurePrivateDirectory(parent)
        }
        if Security.isSymlink(url.path) { throw SecurityError.symlinkRejected(url.path) }
        let tmp = parent.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        func fail(_ code: Int32, _ op: String) -> NSError {
            try? FileManager.default.removeItem(at: tmp)
            return NSError(
                domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "Atomic \(op) failed for \(url.path): errno \(code)"])
        }
        let fd = Darwin.open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw fail(errno != 0 ? errno : EIO, "open") }
        _ = Darwin.fchmod(fd, 0o600)
        do {
            try writeFD(fd)
        } catch {
            _ = Darwin.close(fd)
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        guard Darwin.close(fd) == 0 else { throw fail(errno != 0 ? errno : EIO, "close") }
        if Security.isSymlink(parent.path) {
            try? FileManager.default.removeItem(at: tmp)
            throw SecurityError.symlinkRejected(parent.path)
        }
        if Security.isSymlink(url.path) {
            try? FileManager.default.removeItem(at: tmp)
            throw SecurityError.symlinkRejected(url.path)
        }
        if Darwin.rename(tmp.path, url.path) != 0 { throw fail(errno, "rename") }
    }

    private static func writeAll(_ bytes: UnsafeRawBufferPointer, to fd: Int32, targetPath: String) throws {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return }
        var offset = 0
        while offset < bytes.count {
            let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            if n > 0 {
                offset += n
            } else if errno != EINTR {
                let code = errno != 0 ? errno : EIO
                throw NSError(
                    domain: NSPOSIXErrorDomain, code: Int(code),
                    userInfo: [NSLocalizedDescriptionKey: "Atomic write failed for \(targetPath): errno \(code)"])
            }
        }
    }

    /// Reads a regular non-symlink file via `O_RDONLY | O_CLOEXEC | O_NOFOLLOW` + `fstat(S_IFREG)`,
    /// avoiding `lstat` -> `Data(contentsOf:)` TOCTOU windows. Returns `nil` on missing, symlink, or oversized file.
    public static func readPrivateRegularFile(atPath path: String, maxBytes: Int = 2 * 1024 * 1024) -> Data? {
        let parentPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
        if Security.isSymlink(parentPath) { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        if st.st_size < 0 || Int64(st.st_size) > Int64(maxBytes) { return nil }
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                if data.count + n > maxBytes { return nil }
                data.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno != EINTR {
                return nil
            }
        }
        return data
    }

    public static func atomicWritePrivate(
        _ data: Data, to url: URL, preserveExistingParentPermissions: Bool = false
    ) throws {
        try atomicWriteUsingBody(to: url, preserveExistingParentPermissions: preserveExistingParentPermissions) { fd in
            try data.withUnsafeBytes { raw in
                try writeAll(raw, to: fd, targetPath: url.path)
            }
        }
    }

    /// Streams `sourceURL` into `targetURL` via `O_NOFOLLOW` + `0600` temp file + atomic `rename`,
    /// eliminating symlink TOCTOU races and `FileManager.replaceItemAt` divergences.
    public static func atomicCopyPrivate(
        from sourceURL: URL, to targetURL: URL, preserveExistingParentPermissions: Bool = true
    ) throws {
        if Security.isSymlink(sourceURL.path) { throw SecurityError.symlinkRejected(sourceURL.path) }
        let srcFD = Darwin.open(sourceURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard srcFD >= 0 else {
            let code = errno != 0 ? errno : EIO
            if code == ELOOP { throw SecurityError.symlinkRejected(sourceURL.path) }
            throw NSError(
                domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: "Failed opening source '\(sourceURL.path)': errno \(code)"])
        }
        defer { _ = Darwin.close(srcFD) }
        var srcStat = Darwin.stat()
        guard Darwin.fstat(srcFD, &srcStat) == 0, (srcStat.st_mode & S_IFMT) == S_IFREG else {
            throw SecurityError.invalidPath("Source path is not a regular file: \(sourceURL.path)")
        }
        try atomicWriteUsingBody(
            to: targetURL, preserveExistingParentPermissions: preserveExistingParentPermissions
        ) { dstFD in
            var buffer = [UInt8](repeating: 0, count: 262_144)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(srcFD, $0.baseAddress, $0.count) }
                if count > 0 {
                    try buffer.withUnsafeBytes { raw in
                        try writeAll(UnsafeRawBufferPointer(rebasing: raw[0..<count]), to: dstFD, targetPath: targetURL.path)
                    }
                } else if count == 0 {
                    break
                } else if errno != EINTR {
                    let code = errno != 0 ? errno : EIO
                    throw NSError(
                        domain: NSPOSIXErrorDomain, code: Int(code),
                        userInfo: [NSLocalizedDescriptionKey: "Atomic copy read failed for \(sourceURL.path): errno \(code)"])
                }
            }
        }
    }
}

public struct SubprocessResult: Sendable, Equatable {
    public var exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool
    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }

    public init(exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

/// Cancellation-safe asynchronous subprocess runner with process-group isolation and non-blocking `DispatchSourceRead`.
///
/// Spawns children in an isolated process group (`POSIX_SPAWN_SETPGROUP`) so timeout or cancellation terminates
/// the entire descendant tree (`SIGTERM` -> `SIGKILL` to `-pgid`) without leaking orphan grandchildren or blocking
/// global GCD reader threads.
public enum SubprocessRunner {
    private static let ioQueue = DispatchQueue(label: "com.gdd.subprocess.io", qos: .userInitiated)
    private static let ignoreSIGPIPEOnce: Void = { _ = Darwin.signal(SIGPIPE, SIG_IGN) }()

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stdout = Data(), stderr = Data(), timedOut = false, cancelled = false, settled = false, reaped = false,
            ioFinished = false, exitCode: Int32 = -1, childPid: pid_t = 0, childPgid: pid_t = 0, stdinOffset = 0
        var timer: DispatchSourceTimer?, reapRetryTimer: DispatchSourceTimer?,
            outSource: (any DispatchSourceRead)?, errSource: (any DispatchSourceRead)?,
            stdinSource: (any DispatchSourceWrite)?, procSource: (any DispatchSourceProcess)?,
            onCancelSettle: (@Sendable () -> Void)?

        func claimSettle() -> (
            timer: DispatchSourceTimer?, reapRetry: DispatchSourceTimer?,
            stdin: (any DispatchSourceWrite)?, readers: [any DispatchSourceProtocol]
        )? {
            lock.withLock {
                guard !settled else { return nil }
                settled = true
                let t = timer
                let rr = reapRetryTimer
                let st = stdinSource
                let readers: [any DispatchSourceProtocol] = [outSource, errSource].compactMap { $0 }
                (timer, reapRetryTimer, stdinSource, outSource, errSource, onCancelSettle) = (
                    nil, nil, nil, nil, nil, nil
                )
                return (t, rr, st, readers)
            }
        }

        func append(_ slice: ArraySlice<UInt8>, isOut: Bool, limit: Int) {
            lock.withLock {
                let rem = limit - (isOut ? stdout.count : stderr.count)
                if rem > 0 {
                    if isOut {
                        stdout.append(contentsOf: slice.prefix(rem))
                    } else {
                        stderr.append(contentsOf: slice.prefix(rem))
                    }
                }
            }
        }
    }

    private static func makePipePair() throws -> (readFD: Int32, writeFD: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = Darwin.fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = Darwin.fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return (fds[0], fds[1])
    }

    private static func decodeWaitStatus(_ status: Int32) -> Int32 {
        let termSig = status & 0x7f
        if termSig == 0 {
            return (status >> 8) & 0xff
        }
        return 128 + termSig
    }

    private static func closePair(_ pair: (readFD: Int32, writeFD: Int32)) {
        _ = Darwin.close(pair.readFD)
        _ = Darwin.close(pair.writeFD)
    }

    public static func run(
        executable: String, arguments: [String], currentDirectory: URL? = nil, environment: [String: String]? = nil,
        stdinData: Data? = nil, timeoutSeconds: TimeInterval = 60.0, maxStdoutBytes: Int = 16 * 1024 * 1024,
        maxStderrBytes: Int = 2 * 1024 * 1024
    ) async throws -> SubprocessResult {
        _ = ignoreSIGPIPEOnce
        if Task.isCancelled { throw CancellationError() }
        let outPair = try makePipePair()
        let errPair: (readFD: Int32, writeFD: Int32)
        do {
            errPair = try makePipePair()
        } catch {
            closePair(outPair)
            throw error
        }
        let inPair: (readFD: Int32, writeFD: Int32)?
        if stdinData != nil {
            do {
                inPair = try makePipePair()
            } catch {
                closePair(outPair)
                closePair(errPair)
                throw error
            }
        } else {
            inPair = nil
        }

        let state = State()
        let closeAllPipes: @Sendable () -> Void = {
            closePair(outPair)
            closePair(errPair)
            if let inPair { closePair(inPair) }
        }

        @Sendable func isProcessGroupAlive(_ pgid: pid_t) -> Bool {
            Darwin.kill(-pgid, 0) == 0 || errno == EPERM
        }

        @Sendable func terminateChildGroup() {
            let pgid = state.lock.withLock { state.childPgid }
            guard pgid > 0, pgid != Darwin.getpgrp() else { return }
            _ = Darwin.kill(-pgid, SIGTERM)
            if !isProcessGroupAlive(pgid) {
                state.lock.withLock { if state.childPgid == pgid { state.childPgid = 0 } }
                return
            }
            ioQueue.asyncAfter(deadline: .now() + 1.5) {
                let stillTracked = state.lock.withLock { state.childPgid == pgid }
                guard stillTracked else { return }
                if isProcessGroupAlive(pgid) {
                    _ = Darwin.kill(-pgid, SIGKILL)
                }
                state.lock.withLock { if state.childPgid == pgid { state.childPgid = 0 } }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ioGroup = DispatchGroup()
                @Sendable func settle(_ res: Result<SubprocessResult, Error>, cancelReaders: Bool = false) {
                    guard let claimed = state.claimSettle() else { return }
                    claimed.timer?.cancel()
                    claimed.reapRetry?.cancel()
                    claimed.stdin?.cancel()
                    if cancelReaders {
                        for src in claimed.readers { src.cancel() }
                    }
                    continuation.resume(with: res)
                }
                if state.lock.withLock({
                    state.onCancelSettle = { settle(.failure(CancellationError()), cancelReaders: true) }
                    return state.cancelled
                }) || Task.isCancelled {
                    closeAllPipes()
                    return settle(.failure(CancellationError()))
                }

                var fileActions: posix_spawn_file_actions_t? = nil
                posix_spawn_file_actions_init(&fileActions)
                defer { posix_spawn_file_actions_destroy(&fileActions) }
                _ = posix_spawn_file_actions_adddup2(&fileActions, outPair.writeFD, STDOUT_FILENO)
                _ = posix_spawn_file_actions_adddup2(&fileActions, errPair.writeFD, STDERR_FILENO)
                if let inPair {
                    _ = posix_spawn_file_actions_adddup2(&fileActions, inPair.readFD, STDIN_FILENO)
                } else {
                    _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
                }
                if let dir = currentDirectory?.path, !dir.isEmpty {
                    if #available(macOS 26.0, *) {
                        _ = posix_spawn_file_actions_addchdir(&fileActions, dir)
                    } else {
                        _ = posix_spawn_file_actions_addchdir_np(&fileActions, dir)
                    }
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

                let argvStrings = [executable] + arguments
                var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
                defer { cArgv.forEach { if let p = $0 { free(p) } } }

                let envDict = environment ?? ProcessInfo.processInfo.environment
                let envStrings = envDict.map { "\($0.key)=\($0.value)" }
                var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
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
                    closeAllPipes()
                    let code = spawnErr != 0 ? Int(spawnErr) : Int(EIO)
                    return settle(.failure(NSError(domain: NSPOSIXErrorDomain, code: code)))
                }
                let childPid = spawnedPid

                state.lock.withLock {
                    state.childPid = childPid
                    state.childPgid = childPid
                }
                _ = Darwin.close(outPair.writeFD)
                _ = Darwin.close(errPair.writeFD)
                if let inPair { _ = Darwin.close(inPair.readFD) }

                UnixSocketIO.setNonBlocking(outPair.readFD, isSocket: false)
                UnixSocketIO.setNonBlocking(errPair.readFD, isSocket: false)

                let inSrc: (any DispatchSourceWrite)?
                if let data = stdinData, let inPair {
                    if data.isEmpty {
                        _ = Darwin.close(inPair.writeFD)
                        inSrc = nil
                    } else {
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
                                    if offset >= data.count {
                                        src.cancel()
                                        return
                                    }
                                    let n = Darwin.write(
                                        writeFD, base.advanced(by: offset), data.count - offset)
                                    if n > 0 {
                                        let next = offset + n
                                        state.lock.withLock { state.stdinOffset = next }
                                        if next >= data.count {
                                            src.cancel()
                                            return
                                        }
                                    } else if n == -1 && errno == EINTR {
                                        continue
                                    } else if n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                                        return
                                    } else {
                                        src.cancel()
                                        return
                                    }
                                }
                            }
                        }
                        src.setCancelHandler { _ = Darwin.close(writeFD) }
                        inSrc = src
                    }
                } else {
                    inSrc = nil
                }

                func attachReader(fd: Int32, isOut: Bool, limit: Int) -> any DispatchSourceRead {
                    ioGroup.enter()
                    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
                    src.setEventHandler {
                        var buf = [UInt8](repeating: 0, count: 16_384)
                        while true {
                            let n = Darwin.read(fd, &buf, buf.count)
                            if n > 0 {
                                state.append(buf[0..<n], isOut: isOut, limit: limit)
                            } else if n == 0 {
                                src.cancel()
                                return
                            } else if errno == EINTR {
                                continue
                            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                                return
                            } else {
                                src.cancel()
                                return
                            }
                        }
                    }
                    src.setCancelHandler {
                        _ = Darwin.close(fd)
                        ioGroup.leave()
                    }
                    return src
                }

                let outSrc = attachReader(fd: outPair.readFD, isOut: true, limit: maxStdoutBytes)
                let errSrc = attachReader(fd: errPair.readFD, isOut: false, limit: maxStderrBytes)
                let procSrc = DispatchSource.makeProcessSource(
                    identifier: childPid, eventMask: .exit, queue: ioQueue)
                let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                timer.schedule(deadline: .now() + max(0.5, timeoutSeconds))
                timer.setEventHandler {
                    let (outSnap, errSnap) = state.lock.withLock {
                        state.timedOut = true
                        return (state.stdout, state.stderr)
                    }
                    terminateChildGroup()
                    settle(
                        .success(SubprocessResult(exitCode: -1, stdout: outSnap, stderr: errSnap, timedOut: true)),
                        cancelReaders: true)
                }

                @Sendable func finishIfReady() {
                    let ready = state.lock.withLock {
                        () -> (timedOut: Bool, cancelled: Bool, out: Data, err: Data, code: Int32, pgid: pid_t)? in
                        guard state.reaped && state.ioFinished else { return nil }
                        return (
                            state.timedOut, state.cancelled, state.stdout, state.stderr,
                            state.exitCode, state.childPgid
                        )
                    }
                    guard let r = ready else { return }
                    if !r.timedOut && !r.cancelled && r.pgid > 0 && !isProcessGroupAlive(r.pgid) {
                        state.lock.withLock { if state.childPgid == r.pgid { state.childPgid = 0 } }
                    }
                    if r.cancelled {
                        settle(.failure(CancellationError()))
                    } else if !r.timedOut {
                        settle(
                            .success(SubprocessResult(exitCode: r.code, stdout: r.out, stderr: r.err, timedOut: false))
                        )
                    }
                }

                @Sendable func tryReapChild() {
                    var status: Int32 = 0
                    while true {
                        let w = Darwin.waitpid(childPid, &status, WNOHANG)
                        if w == -1 && errno == EINTR { continue }
                        guard w == childPid || (w == -1 && errno == ECHILD) else { return }
                        let exitCode = (w == childPid) ? decodeWaitStatus(status) : -1
                        let toCancel = state.lock.withLock {
                            () -> (proc: (any DispatchSourceProcess)?, retry: DispatchSourceTimer?)? in
                            guard !state.reaped else { return nil }
                            state.reaped = true
                            state.exitCode = exitCode
                            let existingProc = state.procSource
                            let existingRetry = state.reapRetryTimer
                            state.procSource = nil
                            state.reapRetryTimer = nil
                            return (existingProc, existingRetry)
                        }
                        guard let toCancel else { return }
                        toCancel.proc?.cancel()
                        toCancel.retry?.cancel()
                        finishIfReady()
                        return
                    }
                }

                /// Covers the Darwin `exit1()` race where `EVFILT_PROC` attaches after `NOTE_EXIT` fired
                /// but microseconds before the kernel marks the exiting process `SZOMB` for `waitpid`.
                @Sendable func scheduleReapFallbackIfStillUnreaped() {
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
                    retryTimer.setEventHandler { tryReapChild() }
                    retryTimer.resume()
                }

                procSrc.setRegistrationHandler { tryReapChild() }
                procSrc.setEventHandler { tryReapChild() }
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
                    outSrc.cancel()
                    errSrc.cancel()
                    timer.cancel()
                    inSrc?.cancel()
                    outSrc.resume()
                    errSrc.resume()
                    timer.resume()
                    inSrc?.resume()
                    procSrc.resume()
                    terminateChildGroup()
                    ioQueue.async { tryReapChild() }
                    return settle(.failure(CancellationError()), cancelReaders: true)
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
                        tryReapChild()
                        scheduleReapFallbackIfStillUnreaped()
                    } else {
                        finishIfReady()
                    }
                }
                ioQueue.async { tryReapChild() }
            }
        } onCancel: {
            let cancelFn = state.lock.withLock {
                state.cancelled = true
                return state.onCancelSettle
            }
            terminateChildGroup()
            cancelFn?()
        }
    }
}
