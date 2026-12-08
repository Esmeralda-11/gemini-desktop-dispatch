import Darwin
import Foundation
import os

public struct BinaryFingerprint: Sendable, Hashable, Equatable {
    public let dev: dev_t, ino: ino_t, mtimeSec: Int, mtimeNsec: Int, size: off_t
    public init(dev: dev_t, ino: ino_t, mtimeSec: Int, mtimeNsec: Int, size: off_t) {
        self.dev = dev; self.ino = ino; self.mtimeSec = mtimeSec; self.mtimeNsec = mtimeNsec; self.size = size
    }
    public init(stat st: Darwin.stat) {
        self.init(dev: st.st_dev, ino: st.st_ino, mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
    }
    public var mtimeEpochNs: Int64 { Int64(mtimeSec) &* 1_000_000_000 &+ Int64(mtimeNsec) }
}

public enum StatProbeResult: Sendable { case stat(Darwin.stat), errno(Int32) }

public enum HotReloadDecision: Sendable, Equatable {
    case noChange, deferredBusy, deferredCooldown, deferredSettling, rejectedSecurity, skippedFailedGeneration
    case readyToReload(BinaryFingerprint)
}

/// Zero-downtime POSIX `execv` hot-reloader for stateless `gdd mcp` stdio servers.
public final class BinaryHotReloader: Sendable {
    public typealias StatProvider = @Sendable (String) -> StatProbeResult
    public typealias ExecHandler = @Sendable (_ execPath: String, _ arguments: [String]) -> Int32
    public static let cooldownNanoseconds: UInt64 = 2_000_000_000
    public static let settleWindowNanoseconds: Int64 = 250_000_000

    public let execPath: String, bootFingerprint: BinaryFingerprint, startUptimeNs: UInt64
    private let expectedUID: uid_t
    private let bootUID: uid_t?
    private let nowUptimeNs: @Sendable () -> UInt64, nowEpochNs: @Sendable () -> Int64
    private let statProvider: StatProvider, execHandler: ExecHandler
    private let failedFingerprints = OSAllocatedUnfairLock<Set<BinaryFingerprint>>(initialState: [])

    public init(
        execPath: String, bootFingerprint: BinaryFingerprint,
        startUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds,
        expectedUID: uid_t = Darwin.geteuid(), bootUID: uid_t? = nil,
        nowUptimeNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        nowEpochNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) },
        statProvider: @escaping StatProvider = BinaryHotReloader.liveStat,
        execHandler: @escaping ExecHandler = BinaryHotReloader.liveExec
    ) {
        self.execPath = URL(fileURLWithPath: execPath).standardizedFileURL.path
        self.bootFingerprint = bootFingerprint; self.startUptimeNs = startUptimeNs
        self.expectedUID = expectedUID; self.bootUID = bootUID
        self.nowUptimeNs = nowUptimeNs; self.nowEpochNs = nowEpochNs
        self.statProvider = statProvider; self.execHandler = execHandler
    }

    private static func normalizeExecutableCandidate(_ candidate: String?, currentDirectory: String) -> String? {
        guard let raw = candidate, !raw.isEmpty else { return nil }
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL.path
        }
        if raw.contains("/") {
            return URL(fileURLWithPath: currentDirectory, isDirectory: true)
                .appendingPathComponent(raw)
                .standardizedFileURL.path
        }
        return nil
    }

    public static func resolveExecutablePath(
        nsExecPathProvider: (() -> String?)? = nil,
        fallbackArg0: String? = CommandLine.arguments.first,
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> String? {
        let primary: String?
        if let nsExecPathProvider {
            primary = nsExecPathProvider()
        } else {
            var size: UInt32 = 0; _ = _NSGetExecutablePath(nil, &size)
            if size > 0 {
                var buf = [CChar](repeating: 0, count: Int(size))
                primary = (_NSGetExecutablePath(&buf, &size) == 0)
                    ? String(decoding: buf[..<(buf.firstIndex(of: 0) ?? buf.endIndex)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    : nil
            } else {
                primary = nil
            }
        }
        if let resolved = normalizeExecutableCandidate(primary, currentDirectory: currentDirectory) {
            return resolved
        }
        return normalizeExecutableCandidate(fallbackArg0, currentDirectory: currentDirectory)
    }

    public static func liveForCurrentProcess() -> BinaryHotReloader? {
        if ProcessInfo.processInfo.environment["GDD_DISABLE_HOT_RELOAD"] == "1" { return nil }
        guard let path = resolveExecutablePath(),
              case .stat(let st) = liveStat(path),
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & 0o022) == 0 else { return nil }
        return BinaryHotReloader(
            execPath: path,
            bootFingerprint: BinaryFingerprint(stat: st),
            expectedUID: Darwin.geteuid(),
            bootUID: st.st_uid
        )
    }

    public static func liveStat(_ path: String) -> StatProbeResult {
        var st = Darwin.stat()
        return path.withCString { stat($0, &st) } == 0 ? .stat(st) : .errno(errno)
    }

    internal static func openHighFileDescriptors() -> [Int32] {
        if let dirp = Darwin.opendir("/dev/fd") {
            defer { Darwin.closedir(dirp) }
            let scanFD = Darwin.dirfd(dirp)
            var out: [Int32] = []
            while let entry = Darwin.readdir(dirp) {
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(cString: $0)
                    }
                }
                if let fd = Int32(name), fd >= 3, fd != scanFD {
                    out.append(fd)
                }
            }
            return out
        }
        var fallback: [Int32] = []
        for fd: Int32 in 3..<1024 where Darwin.fcntl(fd, F_GETFD, 0) >= 0 {
            fallback.append(fd)
        }
        return fallback
    }

    public static func liveExec(execPath: String, arguments: [String]) -> Int32 {
        let highFDs = openHighFileDescriptors()
        var savedFlags: [(fd: Int32, flags: Int32)] = []
        savedFlags.reserveCapacity(3 + highFDs.count)
        for fd: Int32 in 0...2 {
            let old = Darwin.fcntl(fd, F_GETFD, 0)
            if old >= 0 {
                savedFlags.append((fd, old))
                if (old & FD_CLOEXEC) != 0 {
                    _ = Darwin.fcntl(fd, F_SETFD, old & ~FD_CLOEXEC)
                }
            }
        }
        for fd in highFDs {
            let old = Darwin.fcntl(fd, F_GETFD, 0)
            if old >= 0 {
                savedFlags.append((fd, old))
                if (old & FD_CLOEXEC) == 0 {
                    _ = Darwin.fcntl(fd, F_SETFD, old | FD_CLOEXEC)
                }
            }
        }
        var normalizedArgs = arguments.isEmpty ? [execPath] : arguments
        normalizedArgs[0] = execPath
        var cArgs: [UnsafeMutablePointer<CChar>?] = normalizedArgs.map { strdup($0) } + [nil]
        defer { for ptr in cArgs { if let ptr { free(ptr) } } }
        _ = Darwin.execv(execPath, &cArgs)
        let execErr = errno
        for saved in savedFlags {
            _ = Darwin.fcntl(saved.fd, F_SETFD, saved.flags)
        }
        return execErr
    }

    public func evaluate(inFlightCount: Int, bufferIsEmpty: Bool) -> HotReloadDecision {
        if inFlightCount > 0 || !bufferIsEmpty { return .deferredBusy }
        let uptime = nowUptimeNs()
        if uptime < startUptimeNs || (uptime - startUptimeNs) < Self.cooldownNanoseconds { return .deferredCooldown }
        let st: Darwin.stat
        switch statProvider(execPath) {
        case .errno(let err): return err == ENOENT ? .deferredSettling : .rejectedSecurity
        case .stat(let s): st = s
        }
        let uidAllowed = (st.st_uid == expectedUID) || (bootUID.map { st.st_uid == $0 } ?? false)
        guard (st.st_mode & S_IFMT) == S_IFREG,
              uidAllowed,
              (st.st_mode & 0o022) == 0,
              (st.st_mode & 0o111) != 0,
              st.st_size > 0 else { return .rejectedSecurity }
        let candidate = BinaryFingerprint(stat: st)
        if candidate == bootFingerprint { return .noChange }
        if failedFingerprints.withLock({ $0.contains(candidate) }) { return .skippedFailedGeneration }
        return (nowEpochNs() - candidate.mtimeEpochNs) < Self.settleWindowNanoseconds ? .deferredSettling : .readyToReload(candidate)
    }

    @discardableResult
    public func performExecReload(target: BinaryFingerprint? = nil, arguments: [String] = CommandLine.arguments) -> Bool {
        let resolved: BinaryFingerprint? = target ?? { if case .stat(let s) = statProvider(execPath) { return BinaryFingerprint(stat: s) } else { return nil } }()
        let err = execHandler(execPath, arguments)
        if let resolved { _ = failedFingerprints.withLock { $0.insert(resolved) } }
        StderrLog.write("Hot-reload execv failed on '\(execPath)' (errno=\(err)); blacklisted generation and continuing.")
        return false
    }
}
