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
        let t = s.trimmed
        return !t.isEmpty && hit(r, t, defaultIfNil: true)
    }
    private static let gitRefRegex = rx(#"^[A-Za-z0-9_@][A-Za-z0-9_./~^@-]{0,127}$"#)
    private static let jobIdRegex = rx(#"^[A-Za-z0-9_-]{1,64}$"#)
    private static let sensitivePathRegex = rx(
        #"(^|[\\/])(\.ssh|\.gnupg|\.aws|\.azure|\.kube|\.docker[\\/]config\.json|\.gcloud|\.config[\\/]gcloud)"#
            + #"([\\/]|$)|(^|[\\/])(\.git[\\/]config$|\.gitconfig$|\.env(?=$|[\\/]|\.(?!(?:example|sample|template)$))"#
            + #"|\.envrc$|[^\\/]+\.env$|\.npmrc$|\.pypirc$|\.netrc$|\.git-credentials$|auth\.json$"#
            + #"|credentials?(\.[^\\/]+)?$|application_default_credentials\.json$|terraform\.tfstate(\.backup)?$"#
            + #"|(gh|github cli)[\\/]hosts\.yml$|[^\\/]*_history$|\.claude\.json$|\.claude[\\/]settings\.json$"#
            + #"|\.codex[\\/](?:auth\.json|config\.toml)$|\.cursor[\\/](?:mcp|hooks)\.json$"#
            + #"|\.gemini[\\/](?:settings|oauth_creds|google_accounts)\.json$"#
            + #"|Library[\\/]Application Support[\\/]Claude[\\/]claude_desktop_config\.json$)"#
            + #"|(^|[\\/])(id_rsa|id_dsa|id_ecdsa|id_ed25519)(\.|$)|\.(pem|key|p12|pfx|kdbx|keystore|jks)$"#
            + #"|(^|[\\/])(etc[\\/](passwd|shadow|sudoers))"#
            + #"|(^|[\\/_.-])(secret|secrets|api_?key|private_?key|access_?token|auth_?token"#
            + #"|refresh_?token|service[_-]?account|keychain)($|[\\/_.-])"#,
        ci: true)
    private static let forbiddenOutputRegex = rx(
        #"(^|[\\/])(\.git|\.zshrc|\.zprofile|\.zshenv|\.zlogin|\.zlogout|\.bashrc|\.bash_profile|\.bash_login"#
            + #"|\.bash_logout|\.profile|\.gitconfig|\.envrc|\.ssh|\.config[\\/](?:git|fish|gh|direnv|Code|Cursor)"#
            + #"|Library[\\/]LaunchAgents|Library[\\/]LaunchDaemons"#
            + #"|Library[\\/]Application Support[\\/](?:Code|Cursor)"#
            + #"|Library[\\/]Application Support[\\/]Claude[\\/]claude_desktop_config\.json"#
            + #"|\.gemini[\\/]config[\\/]plugins"#
            + #"|\.gemini[\\/]settings\.json|\.claude(?:\.json)?|\.codex|\.cursor[\\/](?:mcp|hooks)\.json"#
            + #"|\.vscode[\\/](?:tasks|mcp|settings)\.json)([\\/]|$)|\.app[\\/]Contents([\\/]|$)"#,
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
        let raw = rawPath.trimmed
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
        let cleaned = jobId.trimmed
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
        var cleaned = raw.trimmed
        while cleaned.hasPrefix("@") {
            cleaned = String(cleaned.dropFirst()).trimmed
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
        let lower = rawLabel.lowerTrimmed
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
        rawPath.expandedTildePath.fileURL.standardizedFileURL
    }

    public static func canonicalizePath(_ rawPath: String) -> String {
        let url = stdURL(rawPath)
        if let real = resolveRealPath(url.path) { return real }
        var current = url
        var tail: [String] = []
        while current.path != "/" {
            let comp = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if let realParent = resolveRealPath(parent.path) {
                return ([comp] + tail.reversed()).reduce(realParent.fileURL) {
                    $0.appendingPathComponent($1)
                }.standardizedFileURL.path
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

    public static func pathsOverlap(_ pathA: String, _ pathB: String) -> Bool {
        isSubpath(canonicalizePath(pathA), of: canonicalizePath(pathB))
            || isSubpath(canonicalizePath(pathB), of: canonicalizePath(pathA))
    }

    public static func isIsolatedSlotPath(_ rawPath: String) -> Bool {
        let t = rawPath.trimmed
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

    private static var canonicalHomePath: String {
        canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)
    }

    private static func rejectSensitive(_ path: String) throws {
        if isSensitivePath(path) {
            throw SecurityError.sensitivePathBlocked(path.fileURL.lastPathComponent)
        }
    }

    private static func isAllowedRunOutputsPath(_ resolved: String) -> Bool {
        let normRuns = normMac(canonicalizePath(GDDPaths.defaultRunsDirectoryURL.path))
        let normRes = normMac(resolved)
        guard normRes.hasPrefix(normRuns + "/") else { return false }
        let relParts = String(normRes.dropFirst(normRuns.count + 1)).split(separator: "/")
        return relParts.count >= 3 && relParts[1] == "outputs"
    }

    private static func isAllowedAntigravityBrainPath(_ resolved: String, home: String) -> Bool {
        let brain = (home as NSString).appendingPathComponent(".gemini/antigravity/brain")
        return isSubpath(resolved, of: brain) || isSubpath(resolved, of: canonicalizePath(brain))
    }

    private static func isForbiddenWriteTarget(_ resolved: String) -> Bool {
        if isForbiddenSystemTarget(resolved) || isSubpath(resolved, of: "/Applications") { return true }
        let home = canonicalHomePath
        let userApps = (home as NSString).appendingPathComponent("Applications")
        if isSubpath(resolved, of: userApps) || isSubpath(resolved, of: canonicalizePath(userApps)) { return true }
        if hitsForbiddenHomeSubdir(resolved, home: home) { return true }
        let stateRoot = canonicalizePath(GDDPaths.stateDirectoryURL.path)
        if isSubpath(resolved, of: stateRoot) {
            return !isAllowedRunOutputsPath(resolved)
        }
        let agyRoot = (home as NSString).appendingPathComponent(".gemini/antigravity")
        if isSubpath(resolved, of: agyRoot) || isSubpath(resolved, of: canonicalizePath(agyRoot)) {
            return !isAllowedAntigravityBrainPath(resolved, home: home)
        }
        let parentDir = resolved.fileURL.deletingLastPathComponent().path
        if normMac(parentDir) == normMac(home) && resolved.fileURL.lastPathComponent.hasPrefix(".") {
            return true
        }
        return false
    }

    private static func isForbiddenReadTarget(_ resolved: String) -> Bool {
        if isForbiddenSystemTarget(resolved)
            && !isSubpath(resolved, of: "/private/var/folders")
            && !isSubpath(resolved, of: "/var/folders")
        {
            return true
        }
        let stateRoot = canonicalizePath(GDDPaths.stateDirectoryURL.path)
        if isSubpath(resolved, of: stateRoot) && !isAllowedRunOutputsPath(resolved) {
            return true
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
        if !checkForbiddenOut { try rejectSensitive(raw) }
        let std = stdURL(raw).path
        if isSymlink(std) { throw SecurityError.symlinkRejected(raw) }
        return (raw, std)
    }

    public static func validateMountFolderPath(_ rawPath: String) throws -> String {
        let (raw, _) = try precheckPath(
            rawPath, emptyMsg: "Mount folder path cannot be empty.", label: "mount folder path")
        let resolved = canonicalizePath(raw)
        let home = canonicalHomePath
        if normMac(resolved) == normMac(home) || isForbiddenSystemTarget(resolved)
            || hitsForbiddenHomeSubdir(resolved, home: home)
        {
            throw SecurityError.forbiddenMountPath(resolved)
        }
        try rejectSensitive(resolved)
        return resolved
    }

    public static func validateInputFile(_ rawPath: String) throws -> String {
        let (raw, std) = try precheckPath(rawPath, emptyMsg: "Context file path cannot be empty.", label: "file path")
        guard let resolved = resolveRealPath(std) else { throw SecurityError.fileNotFound(raw) }
        try rejectSensitive(resolved)
        if isForbiddenReadTarget(resolved) {
            throw SecurityError.sensitivePathBlocked(resolved.fileURL.lastPathComponent)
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
        _ paths: [String], maxCount: Int = 6, maxBytes: Int = 20 * 1024 * 1024
    ) throws -> [String] {
        if paths.count > maxCount {
            throw SecurityError.invalidPath(
                "At most \(maxCount) reference image files are supported (got \(paths.count)).")
        }
        var validated: [String] = []
        validated.reserveCapacity(paths.count)
        for raw in paths {
            let resolved = try validateInputFile(raw)
            let url = resolved.fileURL
            let ext = url.pathExtension.lowercased()
            guard allowedReferenceImageExtensions.contains(ext) else {
                throw SecurityError.invalidPath(
                    "Unsupported reference image format '.\(ext)' for \(url.lastPathComponent).")
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: resolved)
            let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard byteCount > 0, byteCount <= maxBytes else {
                throw SecurityError.invalidPath(
                    "Reference image \(url.lastPathComponent) size (\(byteCount) bytes) must be 1B..\(maxBytes)B.")
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                CGImageSourceGetType(src) != nil, CGImageSourceGetCount(src) > 0
            else {
                throw SecurityError.invalidPath(
                    "Reference image \(url.lastPathComponent) is corrupted or not a readable image.")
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
        var cur = canonRoot
        var hasSymlink = false
        for part in parts where !hasSymlink {
            cur = (cur as NSString).appendingPathComponent(part)
            hasSymlink = isSymlink(cur)
        }
        let resolved = canonicalizePath((canonRoot as NSString).appendingPathComponent(rel))
        if hasSymlink || !isSubpath(resolved, of: canonRoot) {
            return isSensitivePath(resolved) ? (rel, .sensitive) : (nil, .unsafe)
        }
        let normRoot = normMac(canonRoot)
        let normRes = normMac(resolved)
        let pLen = canonRoot.hasSuffix("/") ? canonRoot.count : canonRoot.count + 1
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
        supportedDesktopImageOutputExtensions.contains(path.fileURL.pathExtension.lowercased())
    }

    private static func validateOutputTarget(_ rawPath: String, expectDirectory: Bool) throws -> String {
        let label = expectDirectory ? "output_dir" : "output_file"
        let (raw, _) = try precheckPath(
            rawPath, emptyMsg: "\(label) path cannot be empty.", label: label, checkForbiddenOut: true)
        if expectDirectory && isSymlink(raw) { throw SecurityError.symlinkRejected(raw) }
        let resolved = canonicalizePath(raw)
        if expectDirectory && isSymlink(resolved) { throw SecurityError.symlinkRejected(resolved) }
        if isSensitivePath(resolved) || isForbiddenOutputPath(resolved) || isForbiddenWriteTarget(resolved) {
            throw SecurityError.forbiddenOutputPath(resolved)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue != expectDirectory {
            let msg =
                expectDirectory
                ? "output_dir points to an existing file instead of a directory: \(resolved)"
                : "output_file points to a directory instead of a file: \(resolved)"
            throw SecurityError.invalidPath(msg)
        }
        return resolved
    }

    public static func validateOutputPath(_ rawPath: String) throws -> String {
        try validateOutputTarget(rawPath, expectDirectory: false)
    }

    public static func validateOutputDirectoryPath(_ rawPath: String) throws -> String {
        try validateOutputTarget(rawPath, expectDirectory: true)
    }

    /// Ensures an explicit user-chosen output directory exists without altering permissions of existing directories.
    public static func ensureExplicitOutputDirectory(_ dirURL: URL) throws {
        try GDDPaths.ensureDirectory(
            dirURL, enforce0700: false, nonDirMessage: "Output parent path is not a directory: \(dirURL.path)")
    }

    @discardableResult
    public static func writeExplicitOutput(to path: String, content: String) throws -> String {
        let validatedPath = try validateOutputPath(path)
        guard let data = content.data(using: .utf8) else {
            throw SecurityError.invalidPath("Failed to encode output as UTF-8.")
        }
        try GDDPaths.atomicWritePrivate(data, to: validatedPath.fileURL, preserveExistingParentPermissions: true)
        return validatedPath
    }

    public static func scrubSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let s1 = pemPrivateKeyRegex?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "[REDACTED]") ?? text
        return tokenSecretRegex?.stringByReplacingMatches(
            in: s1, range: NSRange(s1.startIndex..<s1.endIndex, in: s1), withTemplate: "[REDACTED]") ?? s1
    }
}
