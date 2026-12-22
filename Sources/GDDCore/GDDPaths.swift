import Darwin
import Foundation

public enum GDDPaths {
    private static func envDir(_ keys: [String], fallback: String) -> URL {
        for key in keys {
            if let raw = ProcessInfo.processInfo.environment[key]?.nonEmptyTrimmed {
                return raw.expandedTildePath.dirURL
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(fallback, isDirectory: true)
    }

    internal static func itemURL(_ name: String, _ stateDir: URL? = nil) -> URL {
        (stateDir ?? stateDirectoryURL).standardizedFileURL.appendingPathComponent(name)
    }
    public static var stateDirectoryURL: URL {
        envDir(["GDD_STATE_DIR"], fallback: ".gemini/antigravity/plugin_data/gemini-desktop-dispatch")
    }
    public static var canonicalAppBundleURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Applications/gdd.app", isDirectory: true)
    }
    public static var defaultSlotsRootURL: URL { envDir(["GDD_SLOTS_ROOT"], fallback: "gemini-slots") }
    public static var defaultDaemonLockFilePath: String { daemonLockPath(stateDir: nil) }
    public static var defaultDaemonSocketFilePath: String { daemonSocketPath(stateDir: nil) }
    public static var defaultLedgerDatabaseURL: URL { itemURL("gdd.sqlite3") }
    public static var defaultRunsDirectoryURL: URL {
        stateDirectoryURL.appendingPathComponent("runs", isDirectory: true)
    }

    public static func daemonLockPath(stateDir: URL? = nil) -> String { itemURL("gdd.lock", stateDir).path }

    public static func configFileURL(stateDir: URL? = nil) -> URL { itemURL("config.json", stateDir) }

    public static func stageWindowPrefsPath(stateDir: URL? = nil) -> String {
        itemURL("stage_window_prefs.json", stateDir).path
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
        let parent = socketPath.fileURL.standardizedFileURL.deletingLastPathComponent().path
        if parent == "/tmp/gdd-\(Darwin.getuid())" || parent == "/private/tmp/gdd-\(Darwin.getuid())" { return true }
        let userTmpURL = privateShortSocketDirectoryPath().fileURL
        return parent == userTmpURL.standardizedFileURL.path
            || parent.fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                == userTmpURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func daemonSocketPath(stateDir: URL? = nil) -> String {
        let base = (stateDir ?? stateDirectoryURL).standardizedFileURL
        let direct = base.appendingPathComponent("gdd.sock").path
        if direct.utf8.count < 104 { return direct }
        return "\(privateShortSocketDirectoryPath())/gdd-\(base.path.fnv1a64Hex.prefix(12)).sock"
    }

    @_silgen_name("flock")
    private static func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

    private static func posixError(_ code: Int32, _ message: String? = nil) -> NSError {
        let eff = code != 0 ? code : EIO
        return NSError(
            domain: NSPOSIXErrorDomain, code: Int(eff),
            userInfo: message.map { [NSLocalizedDescriptionKey: "\($0): errno \(eff)"] })
    }

    internal static func withExclusiveFileLock<T>(
        at lockURL: URL, processLock: NSLock, strictOpen: Bool, _ body: () throws -> T
    ) throws -> T {
        processLock.lock()
        defer { processLock.unlock() }
        try ensurePrivateDirectory(lockURL.deletingLastPathComponent())
        if Security.isSymlink(lockURL.path) { throw SecurityError.symlinkRejected(lockURL.path) }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            guard strictOpen else { return try body() }
            if errno == ELOOP { throw SecurityError.symlinkRejected(lockURL.path) }
            throw posixError(errno)
        }
        defer { _ = Darwin.close(fd) }
        if strictOpen {
            var st = Darwin.stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw SecurityError.invalidPath("Lock path is not a regular file: \(lockURL.path)")
            }
        }
        _ = Darwin.fchmod(fd, 0o600)
        while posixFlock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            if strictOpen { throw posixError(errno) }
            break
        }
        defer { _ = posixFlock(fd, LOCK_UN) }
        return try body()
    }

    private static func verifyDirectoryFD(
        atPath path: String, enforce0700: Bool, nonDirMessage: String
    ) throws {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw SecurityError.symlinkRejected(path) }
            if errno == ENOTDIR { throw SecurityError.invalidPath(nonDirMessage) }
            throw posixError(errno, "Failed opening directory '\(path)'")
        }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw SecurityError.invalidPath(nonDirMessage)
        }
        if enforce0700 {
            guard st.st_uid == Darwin.geteuid() else {
                throw SecurityError.invalidPath(
                    "Private directory '\(path)' is owned by UID \(st.st_uid), expected \(Darwin.geteuid()).")
            }
            if (st.st_mode & 0o777) != 0o700 { _ = Darwin.fchmod(fd, 0o700) }
        }
    }

    internal static func ensureDirectory(
        _ url: URL, enforce0700: Bool, nonDirMessage: String
    ) throws {
        var st = Darwin.stat()
        if Darwin.lstat(url.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK { throw SecurityError.symlinkRejected(url.path) }
            guard (st.st_mode & S_IFMT) == S_IFDIR else { throw SecurityError.invalidPath(nonDirMessage) }
            try verifyDirectoryFD(atPath: url.path, enforce0700: enforce0700, nonDirMessage: nonDirMessage)
            return
        }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try verifyDirectoryFD(atPath: url.path, enforce0700: enforce0700, nonDirMessage: nonDirMessage)
    }

    public static func ensurePrivateDirectory(_ url: URL) throws {
        try ensureDirectory(url, enforce0700: true, nonDirMessage: "Expected directory at \(url.path)")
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
            return posixError(code, "Atomic \(op) failed for \(url.path)")
        }
        let fd = Darwin.open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw fail(errno, "open") }
        _ = Darwin.fchmod(fd, 0o600)
        do {
            try writeFD(fd)
        } catch {
            _ = Darwin.close(fd)
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        guard Darwin.close(fd) == 0 else { throw fail(errno, "close") }
        for checkPath in [parent.path, url.path] where Security.isSymlink(checkPath) {
            try? FileManager.default.removeItem(at: tmp)
            throw SecurityError.symlinkRejected(checkPath)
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
                throw posixError(errno, "Atomic write failed for \(targetPath)")
            }
        }
    }

    /// Reads a regular non-symlink file via `O_RDONLY | O_CLOEXEC | O_NOFOLLOW` + `fstat(S_IFREG)`,
    /// avoiding `lstat` -> `Data(contentsOf:)` TOCTOU windows. Returns `nil` on missing, symlink, or oversized file.
    public static func readPrivateRegularFile(atPath path: String, maxBytes: Int = 2 * 1024 * 1024) -> Data? {
        let parentPath = path.fileURL.deletingLastPathComponent().path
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
            if errno == ELOOP { throw SecurityError.symlinkRejected(sourceURL.path) }
            throw posixError(errno, "Failed opening source '\(sourceURL.path)'")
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
                        try writeAll(
                            UnsafeRawBufferPointer(rebasing: raw[0..<count]), to: dstFD, targetPath: targetURL.path)
                    }
                } else if count == 0 {
                    break
                } else if errno != EINTR {
                    throw posixError(errno, "Atomic copy read failed for \(sourceURL.path)")
                }
            }
        }
    }
}
