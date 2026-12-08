import Darwin
import Foundation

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
        case .nulByteDetected(let label):
            return "Security error: \(label) contains an illegal NUL byte."
        case .invalidControlCharacter(let label):
            return "Security error: \(label) contains illegal control characters."
        case .forbiddenMountPath(let path):
            return "Security redline: refusing to mount forbidden system or user directory (\(path))."
        case .forbiddenOutputPath(let path):
            return "Security redline: refusing to write to sensitive or system configuration path (\(path))."
        case .sensitivePathBlocked(let name):
            return "Security redline: refusing to read or expose credential/secret path (\(name))."
        case .symlinkRejected(let path):
            return "Security redline: refusing symbolic link (\(path))."
        case .outsideRepository(let path):
            return "Security redline: path resolves outside the repository boundary (\(path))."
        case .binaryFileRejected(let name):
            return "Cannot pack binary file as text context: \(name)."
        case .fileNotFound(let path):
            return "File does not exist or is not a regular file: \(path)."
        case .invalidPath(let msg):
            return msg
        }
    }
}

public enum RepoPathKind: Sendable, Equatable {
    case ok
    case sensitive
    case unsafe
}

public enum Security {
    public static let forbiddenMountTrees: [String] = [
        "/System",
        "/etc",
        "/private/etc",
        "/var",
        "/private/var",
        "/usr",
        "/bin",
        "/sbin",
        "/Library",
    ]

    public static let forbiddenMountExact: Set<String> = [
        "/",
        "/Users",
        "/Volumes",
        "/Applications",
    ]

    /// 7 macOS Seatbelt toolchain directories blocked from mounting.
    public static let forbiddenHomeSubdirs: [String] = [
        ".local",
        ".npm",
        ".nvm",
        ".cache",
        ".cargo",
        ".bun",
        ".deno",
    ]

    private static let gitRefRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9_@][A-Za-z0-9_./~^@-]{0,127}$"#
    )

    private static let jobIdRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9_-]{1,64}$"#
    )

    private static let sensitivePathRegex = try! NSRegularExpression(
        pattern: [
            #"(^|[\\/])(\.ssh|\.gnupg|\.aws|\.kube|\.docker[\\/]config\.json|\.gcloud)([\\/]|$)|"#,
            #"(^|[\\/])(\.git[\\/]config$|\.gitconfig$|\.env(?=$|[\\/]|\.(?!(?:example|sample|template)$))|\.envrc$|[^\\/]+\.env$|"#,
            #"\.npmrc$|\.pypirc$|\.netrc$|\.git-credentials$|auth\.json$|"#,
            #"credentials?(\.[^\\/]+)?$|terraform\.tfstate(\.backup)?$|"#,
            #"(gh|github cli)[\\/]hosts\.yml$)|"#,
            #"(^|[\\/])(id_rsa|id_dsa|id_ecdsa|id_ed25519)(\.|$)|"#,
            #"\.(pem|key|p12|pfx|kdbx|keystore|jks)$|"#,
            #"(^|[\\/])(etc[\\/](passwd|shadow|sudoers))|"#,
            #"(^|[\\/_.-])(secret|secrets|api_?key|private_?key|access_?token|auth_?token|refresh_?token|service[_-]?account|keychain)($|[\\/_.-])"#,
        ].joined(),
        options: [.caseInsensitive]
    )

    private static let forbiddenOutputRegex = try! NSRegularExpression(
        pattern: [
            #"(^|[\\/])(\.zshrc|\.zprofile|\.zshenv|\.bashrc|\.bash_profile|\.profile|\.gitconfig|\.ssh|"#,
            #"Library[\\/]LaunchAgents|Library[\\/]LaunchDaemons)([\\/]|$)"#,
        ].joined(),
        options: [.caseInsensitive]
    )

    private static let pemPrivateKeyRegex = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"#,
        options: []
    )

    private static let tokenSecretRegex = try! NSRegularExpression(
        pattern: [
            #"(?<![A-Za-z0-9_-])(?:"#,
            #"AIza[0-9A-Za-z\-_]{16,}|"#,
            #"ya29\.[0-9A-Za-z\-_]+|"#,
            #"sk-[0-9A-Za-z\-_]{16,}|"#,
            #"gh[pousr]_[0-9A-Za-z_]{16,}|"#,
            #"github_pat_[0-9A-Za-z_]{16,}|"#,
            #"(?:AKIA|ASIA)[0-9A-Z]{16}(?![0-9A-Za-z])|"#,
            #"xox[baprs]-[0-9A-Za-z\-]{10,}"#,
            #")|"#,
            #"\b(?i:Bearer)\s+[0-9A-Za-z\-._~+/]+=*|"#,
            #"\b(?i:Authorization)\s*:\s*(?i:Basic)\s+[A-Za-z0-9+/=]{8,}|"#,
            #"\b(?i:x-goog-api-key)\s*[:=]\s*[^\s"'`<>\\]+|"#,
            #"(?<![A-Za-z0-9_-])(?i:x-api-key)\s*[:=]\s*(?:"[^\s"'`<>\\]{8,}"|'[^\s"'`<>\\]{8,}'|[^\s"'`<>\\]{8,})"#,
        ].joined(),
        options: []
    )

    public static func containsNul(_ value: String) -> Bool {
        value.contains("\0")
    }

    public static func validateNoNul(_ value: String, label: String = "input") throws {
        if containsNul(value) {
            throw SecurityError.nulByteDetected(label)
        }
    }

    public static func isValidGitRef(_ ref: String) -> Bool {
        guard !ref.isEmpty, !ref.hasPrefix("-") else { return false }
        let range = NSRange(ref.startIndex..<ref.endIndex, in: ref)
        return gitRefRegex.firstMatch(in: ref, range: range) != nil
    }

    /// Strict validator for `diff` selectors: permits working/staged/cached/true or validated non-flag git refs.
    public static func validateDiffSpec(_ raw: String) throws -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw SecurityError.invalidPath("Diff selector cannot be empty.") }
        try validateNoNul(cleaned, label: "diff")
        if cleaned.contains("\n") || cleaned.contains("\r") {
            throw SecurityError.invalidControlCharacter("diff")
        }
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
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard !cleaned.isEmpty, jobIdRegex.firstMatch(in: cleaned, range: range) != nil else {
            throw SecurityError.invalidPath("Invalid job_id: '\(jobId)'.")
        }
        return cleaned
    }

    public static func isSensitivePath(_ path: String) -> Bool {
        let raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return sensitivePathRegex.firstMatch(in: raw, range: range) != nil
    }

    public static func isForbiddenOutputPath(_ path: String) -> Bool {
        let raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return forbiddenOutputRegex.firstMatch(in: raw, range: range) != nil
    }

    /// Checks whether `path` is a symbolic link using `lstat` (does NOT follow leaf symlinks).
    /// Returns `true` if `path` is a symlink or if `lstat` fails with a non-missing error (fail closed).
    public static func isSymlink(_ path: String) -> Bool {
        var st = Darwin.stat()
        if Darwin.lstat(path, &st) == 0 {
            return (st.st_mode & S_IFMT) == S_IFLNK
        }
        let err = errno
        if err == ENOENT || err == ENOTDIR {
            return false
        }
        return true
    }

    /// Resolves an existing path via `realpath(3)`. Returns `nil` if resolution fails.
    public static func resolveRealPath(_ path: String) -> String? {
        guard let cPtr = Darwin.realpath(path, nil) else {
            return nil
        }
        defer { Darwin.free(cPtr) }
        return String(cString: cPtr)
    }

    /// Expands `~`, makes relative paths absolute against `cwd`, and resolves the deepest existing
    /// ancestor with `realpath(3)` (preserving non-existent trailing components, like Python `Path.resolve()`).
    public static func canonicalizePath(_ rawPath: String) -> String {
        let expanded = NSString(string: rawPath).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let absPath = url.path

        if let real = resolveRealPath(absPath) {
            return real
        }

        // Walk up to deepest existing ancestor
        var current = url
        var tailComponents: [String] = []
        while current.path != "/" {
            let component = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if let realParent = resolveRealPath(parent.path) {
                var result = URL(fileURLWithPath: realParent)
                result.appendPathComponent(component)
                for tail in tailComponents.reversed() {
                    result.appendPathComponent(tail)
                }
                return result.standardizedFileURL.path
            }
            tailComponents.append(component)
            current = parent
        }
        return absPath
    }

    /// Case-insensitive on macOS: returns `true` when `child` equals `parent` or is inside `parent`.
    public static func isSubpath(_ child: String, of parent: String) -> Bool {
        let c = normalizeForMacCompare(child)
        let p = normalizeForMacCompare(parent)
        if c == p { return true }
        if p == "/" { return c.hasPrefix("/") }
        return c.hasPrefix(p + "/")
    }

    /// Case-insensitive on macOS: returns `true` when two paths are equal or one contains the other.
    public static func pathsOverlap(_ pathA: String, _ pathB: String) -> Bool {
        let a = canonicalizePath(pathA)
        let b = canonicalizePath(pathB)
        return isSubpath(a, of: b) || isSubpath(b, of: a)
    }

    /// Single source of truth: returns `true` when standardized/canonicalized `rawPath` contains `/gemini-slots/slot-` (case-insensitive).
    public static func isIsolatedSlotPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let canonical = canonicalizePath(trimmed)
        return normalizeForMacCompare(canonical).contains("/gemini-slots/slot-")
    }

    private static func normalizeForMacCompare(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.lowercased()
    }

    /// Validates a folder path for mounting (`repo` or `Task`-mode `folder`).
    public static func validateMountFolderPath(_ rawPath: String) throws -> String {
        let raw = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw SecurityError.invalidPath("Mount folder path cannot be empty.")
        }
        if raw.contains("\0") {
            throw SecurityError.nulByteDetected("mount folder path")
        }
        if raw.contains("\n") || raw.contains("\r") {
            throw SecurityError.invalidControlCharacter("mount folder path")
        }
        if isSensitivePath(raw) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: raw).lastPathComponent)
        }

        let expanded = NSString(string: raw).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        if isSymlink(standardized) {
            throw SecurityError.symlinkRejected(raw)
        }

        let resolved = canonicalizePath(raw)
        let homeResolved = canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)

        if normalizeForMacCompare(resolved) == normalizeForMacCompare(homeResolved) {
            throw SecurityError.forbiddenMountPath(resolved)
        }
        for exact in forbiddenMountExact {
            if normalizeForMacCompare(resolved) == normalizeForMacCompare(exact) {
                throw SecurityError.forbiddenMountPath(resolved)
            }
        }
        for root in forbiddenMountTrees {
            if isSubpath(resolved, of: root) {
                throw SecurityError.forbiddenMountPath(resolved)
            }
        }
        for sub in forbiddenHomeSubdirs {
            let candidate = (homeResolved as NSString).appendingPathComponent(sub)
            let candidateResolved = canonicalizePath(candidate)
            if isSubpath(resolved, of: candidate) || isSubpath(resolved, of: candidateResolved) {
                throw SecurityError.forbiddenMountPath(resolved)
            }
        }
        if isSensitivePath(resolved) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: resolved).lastPathComponent)
        }
        return resolved
    }

    /// Validates an explicit `files[]` input file path: rejects NUL/control chars, sensitive paths
    /// (both raw and resolved), leaf symlinks (`lstat`), and non-regular files.
    public static func validateInputFile(_ rawPath: String) throws -> String {
        let raw = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw SecurityError.invalidPath("Context file path cannot be empty.")
        }
        if raw.contains("\0") {
            throw SecurityError.nulByteDetected("file path")
        }
        if raw.contains("\n") || raw.contains("\r") {
            throw SecurityError.invalidControlCharacter("file path")
        }
        if isSensitivePath(raw) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: raw).lastPathComponent)
        }

        let expanded = NSString(string: raw).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        if isSymlink(standardized) {
            throw SecurityError.symlinkRejected(raw)
        }

        guard let resolved = resolveRealPath(standardized) else {
            throw SecurityError.fileNotFound(raw)
        }
        if isSensitivePath(resolved) {
            throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: resolved).lastPathComponent)
        }

        var st = Darwin.stat()
        guard Darwin.lstat(resolved, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SecurityError.fileNotFound(resolved)
        }
        return resolved
    }

    /// Classifies a repo-relative path, enforcing `lstat` symlink rejection on every segment
    /// and canonical containment inside `repoRootResolved` (supporting deleted & renamed diff files).
    public static func classifyRepoRelativePath(
        repoRootResolved: String,
        rawRelative: String
    ) -> (relativePath: String?, kind: RepoPathKind) {
        if rawRelative.contains("\0") || rawRelative.contains("\n") || rawRelative.contains("\r") {
            return (nil, .unsafe)
        }

        var rel = rawRelative.replacingOccurrences(of: "\\", with: "/")
        while rel.hasPrefix("./") {
            rel = String(rel.dropFirst(2))
        }
        while rel.hasSuffix("/") {
            rel.removeLast()
        }
        guard !rel.isEmpty else { return (nil, .unsafe) }
        if rel.hasPrefix("/") { return (nil, .unsafe) }

        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.contains("..") || parts.contains(".") || parts.contains("") {
            return (nil, .unsafe)
        }

        if isSensitivePath(rel) {
            return (rel, .sensitive)
        }

        let canonRoot = canonicalizePath(repoRootResolved)
        var current = canonRoot
        var hasSymlink = false
        for part in parts {
            current = (current as NSString).appendingPathComponent(part)
            if isSymlink(current) {
                hasSymlink = true
                break
            }
        }

        let candidate = (canonRoot as NSString).appendingPathComponent(rel)
        let resolved = canonicalizePath(candidate)

        if hasSymlink || !isSubpath(resolved, of: canonRoot) {
            if isSensitivePath(resolved) {
                return (rel, .sensitive)
            }
            return (nil, .unsafe)
        }

        // Compute resolved relative path from canonRoot
        let normRoot = normalizeForMacCompare(canonRoot)
        let normRes = normalizeForMacCompare(resolved)
        let resolvedRel: String
        if normRes == normRoot {
            resolvedRel = ""
        } else if normRoot == "/" {
            resolvedRel = String(resolved.dropFirst())
        } else {
            let prefixLen = canonRoot.hasSuffix("/") ? canonRoot.count : canonRoot.count + 1
            resolvedRel = resolved.count >= prefixLen ? String(resolved.dropFirst(prefixLen)) : ""
        }

        if !resolvedRel.isEmpty && isSensitivePath(resolvedRel) {
            return (rel, .sensitive)
        }

        return (rel, .ok)
    }

    /// Validates an explicit `output_file` path before writing.
    public static func validateOutputPath(_ rawPath: String) throws -> String {
        let raw = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            throw SecurityError.invalidPath("output_file path cannot be empty.")
        }
        if raw.contains("\0") {
            throw SecurityError.nulByteDetected("output_file")
        }
        if raw.contains("\n") || raw.contains("\r") {
            throw SecurityError.invalidControlCharacter("output_file")
        }
        if isSensitivePath(raw) || isForbiddenOutputPath(raw) {
            throw SecurityError.forbiddenOutputPath(raw)
        }

        let expanded = NSString(string: raw).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        if isSymlink(standardized) {
            throw SecurityError.symlinkRejected(raw)
        }

        let resolved = canonicalizePath(raw)
        if isSensitivePath(resolved) || isForbiddenOutputPath(resolved) {
            throw SecurityError.forbiddenOutputPath(resolved)
        }
        for exact in forbiddenMountExact {
            if normalizeForMacCompare(resolved) == normalizeForMacCompare(exact) {
                throw SecurityError.forbiddenOutputPath(resolved)
            }
        }
        for root in forbiddenMountTrees {
            if isSubpath(resolved, of: root) {
                throw SecurityError.forbiddenOutputPath(resolved)
            }
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue {
            throw SecurityError.invalidPath("output_file points to a directory instead of a file: \(resolved)")
        }
        return resolved
    }

    /// Single explicit output-file writer gated by `validateOutputPath` (`0600` private permissions).
    @discardableResult
    public static func writeExplicitOutput(to path: String, content: String) throws -> String {
        let validatedPath = try validateOutputPath(path)
        let url = URL(fileURLWithPath: validatedPath)
        guard let data = content.data(using: .utf8) else {
            throw SecurityError.invalidPath("Failed to encode output as UTF-8.")
        }
        try GDDPaths.atomicWritePrivate(data, to: url)
        return validatedPath
    }

    /// Scrubs API keys, OAuth/Bearer tokens, GitHub PATs, AWS keys, Slack tokens, and PEM/PGP private key blocks.
    public static func scrubSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        let pemRange = NSRange(result.startIndex..<result.endIndex, in: result)
        result = pemPrivateKeyRegex.stringByReplacingMatches(
            in: result,
            range: pemRange,
            withTemplate: "[REDACTED]"
        )
        let tokenRange = NSRange(result.startIndex..<result.endIndex, in: result)
        result = tokenSecretRegex.stringByReplacingMatches(
            in: result,
            range: tokenRange,
            withTemplate: "[REDACTED]"
        )
        return result
    }
}
