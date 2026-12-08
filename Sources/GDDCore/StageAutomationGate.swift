import Darwin
import Foundation

@_silgen_name("flock")
private func gatePosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum AutomationGateState: String, Codable, Sendable, Equatable {
    case active = "active"
    case tailDebounce = "tail_debounce"
    case idle = "idle"
}

public final class AutomationLease: @unchecked Sendable {
    public let op: String
    public let acquiredMs: Int64
    private let lock = NSLock()
    private var fd: Int32

    internal init(op: String, acquiredMs: Int64, fd: Int32) {
        (self.op, self.acquiredMs, self.fd) = (op, acquiredMs, fd)
    }

    deinit {
        let orphanFD = consumeFD()
        guard orphanFD >= 0 else { return }
        StageAutomationGate.writeReleaseMetadata(op: op, acquiredMs: acquiredMs, releasedMs: StageAutomationGate.currentEpochMs(), toFD: orphanFD)
        _ = gatePosixFlock(orphanFD, LOCK_UN)
        _ = Darwin.close(orphanFD)
    }

    internal func consumeFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let current = fd
        fd = -1
        return current
    }
}

public struct StageAutomationGate: Sendable {
    public static let defaultTailDebounceMs: Int64 = 350

    private struct LockMetadata: Codable {
        var pid: Int32, op: String, acquiredMs: Int64, releasedMs: Int64?
    }
    private struct HumanSummonBeacon: Codable {
        var pid: Int32, summonedAtMs: Int64
    }

    public let lockPath, humanSummonPath, uiLockPath: String

    public init(stateDir: URL? = nil, lockPath: String? = nil, humanSummonPath: String? = nil, uiLockPath: String? = nil) {
        self.lockPath = lockPath ?? GDDPaths.stageAutomationLockPath(stateDir: stateDir)
        self.humanSummonPath = humanSummonPath ?? GDDPaths.stageHumanSummonPath(stateDir: stateDir)
        let dir = stateDir ?? URL(fileURLWithPath: self.lockPath).deletingLastPathComponent()
        self.uiLockPath = uiLockPath ?? dir.appendingPathComponent("ui.lock").path
    }

    public static func currentEpochMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1_000.0).rounded()) }

    public func beginAutomation(op: String, nowMs: Int64 = Self.currentEpochMs()) -> AutomationLease? {
        try? GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: lockPath).deletingLastPathComponent())
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard Darwin.fchmod(fd, 0o600) == 0, gatePosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            _ = Darwin.close(fd)
            return nil
        }
        Self.writeMetadata(LockMetadata(pid: Darwin.getpid(), op: op, acquiredMs: nowMs, releasedMs: nil), toFD: fd)
        return AutomationLease(op: op, acquiredMs: nowMs, fd: fd)
    }

    public func beginAutomationWaiting(op: String, timeoutMs: Int = 4_000) -> AutomationLease? {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while true {
            if let lease = beginAutomation(op: op) { return lease }
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs { return nil }
            Darwin.usleep(12_000)
        }
    }

    internal static func writeReleaseMetadata(op: String, acquiredMs: Int64, releasedMs: Int64, toFD fd: Int32) {
        writeMetadata(LockMetadata(pid: Darwin.getpid(), op: op, acquiredMs: acquiredMs, releasedMs: releasedMs), toFD: fd)
    }

    public func endAutomation(_ lease: AutomationLease, nowMs: Int64 = Self.currentEpochMs()) {
        let fd = lease.consumeFD()
        guard fd >= 0 else { return }
        Self.writeReleaseMetadata(op: lease.op, acquiredMs: lease.acquiredMs, releasedMs: nowMs, toFD: fd)
        _ = gatePosixFlock(fd, LOCK_UN)
        _ = Darwin.close(fd)
    }

    public func probeState(nowMs: Int64 = Self.currentEpochMs(), tailDebounceMs: Int64 = Self.defaultTailDebounceMs) -> AutomationGateState {
        if isLegacyUILockBusy() { return .active }
        let (busy, data) = probeSharedLock(lockPath, readBody: true)
        if busy { return .active }
        guard tailDebounceMs > 0, !data.isEmpty, let meta = try? JSONDecoder().decode(LockMetadata.self, from: data) else { return .idle }
        let elapsedMs = nowMs - (meta.releasedMs ?? meta.acquiredMs)
        return (elapsedMs >= -1_000 && elapsedMs <= tailDebounceMs) ? .tailDebounce : .idle
    }

    private func isLegacyUILockBusy() -> Bool { probeSharedLock(uiLockPath, readBody: false).busy }

    private func probeSharedLock(_ path: String, readBody: Bool) -> (busy: Bool, body: Data) {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return (false, Data()) }
        defer { _ = Darwin.close(fd) }
        if gatePosixFlock(fd, LOCK_SH | LOCK_NB) != 0 { return (errno == EWOULDBLOCK || errno == EAGAIN, Data()) }
        let data = readBody ? Self.readUpTo4KB(fromFD: fd) : Data()
        _ = gatePosixFlock(fd, LOCK_UN)
        return (false, data)
    }

    public func recordHumanSummon(atMs: Int64 = Self.currentEpochMs()) {
        guard let payload = try? JSONEncoder().encode(HumanSummonBeacon(pid: Darwin.getpid(), summonedAtMs: atMs)) else { return }
        try? GDDPaths.atomicWritePrivate(payload, to: URL(fileURLWithPath: humanSummonPath))
    }

    public func latestHumanSummonMs() -> Int64? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: humanSummonPath)),
              let beacon = try? JSONDecoder().decode(HumanSummonBeacon.self, from: data) else { return nil }
        return beacon.summonedAtMs
    }

    private static func writeMetadata(_ meta: LockMetadata, toFD fd: Int32) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        _ = Darwin.ftruncate(fd, 0)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { break }
            }
        }
    }

    private static func readUpTo4KB(fromFD fd: Int32) -> Data {
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        var result = Data(), buf = [UInt8](repeating: 0, count: 1024)
        while result.count < 4096 {
            let n = Darwin.read(fd, &buf, min(buf.count, 4096 - result.count))
            if n > 0 { result.append(buf, count: n) } else if n < 0 && errno == EINTR { continue } else { break }
        }
        return result
    }
}
