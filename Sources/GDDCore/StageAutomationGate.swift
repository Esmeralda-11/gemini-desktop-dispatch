import Darwin
import Foundation

// Disambiguate C `flock(2)` from Darwin's `struct flock`.
@_silgen_name("flock")
private func gatePosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Instantaneous cross-process Accessibility automation state observed by `StageEventMonitor`.
public enum AutomationGateState: String, Codable, Sendable, Equatable {
    case active = "active"
    case tailDebounce = "tail_debounce"
    case idle = "idle"
}

/// Exclusive cross-process automation critical-section lease backed by an open `0600` file descriptor.
/// Kernel automatically releases the `flock` if the owning process exits or crashes unexpectedly.
public final class AutomationLease: @unchecked Sendable {
    public let op: String
    public let acquiredMs: Int64

    private let lock = NSLock()
    private var fd: Int32

    internal init(op: String, acquiredMs: Int64, fd: Int32) {
        self.op = op
        self.acquiredMs = acquiredMs
        self.fd = fd
    }

    deinit {
        let orphanFD = consumeFD()
        if orphanFD >= 0 {
            // Stamp `releasedMs` even on deinit so the 350ms tail debounce window is never lost.
            StageAutomationGate.writeReleaseMetadata(op: op, acquiredMs: acquiredMs, releasedMs: StageAutomationGate.currentEpochMs(), toFD: orphanFD)
            _ = gatePosixFlock(orphanFD, LOCK_UN)
            _ = Darwin.close(orphanFD)
        }
    }

    internal func consumeFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let current = fd
        fd = -1
        return current
    }
}

/// Zero-dependency cross-process automation critical-section gate (`stage_automation.lock`, `0600`)
/// and human Dock passthrough summon timestamp beacon (`stage_human_summon.json`, `0600`).
public struct StageAutomationGate: Sendable {
    public static let defaultTailDebounceMs: Int64 = 350

    private struct LockMetadata: Codable {
        var pid: Int32
        var op: String
        var acquiredMs: Int64
        var releasedMs: Int64?
    }

    private struct HumanSummonBeacon: Codable {
        var pid: Int32
        var summonedAtMs: Int64
    }

    public let lockPath: String
    public let humanSummonPath: String
    public let uiLockPath: String

    public init(stateDir: URL? = nil, lockPath: String? = nil, humanSummonPath: String? = nil, uiLockPath: String? = nil) {
        self.lockPath = lockPath ?? GDDPaths.stageAutomationLockPath(stateDir: stateDir)
        self.humanSummonPath = humanSummonPath ?? GDDPaths.stageHumanSummonPath(stateDir: stateDir)
        let resolvedDir = stateDir ?? URL(fileURLWithPath: self.lockPath).deletingLastPathComponent()
        self.uiLockPath = uiLockPath ?? resolvedDir.appendingPathComponent("ui.lock").path
    }

    public static func currentEpochMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000.0).rounded())
    }

    /// Acquires a non-blocking exclusive `flock` on `stage_automation.lock` (`0600`, `O_NOFOLLOW`) and stamps `acquiredMs`.
    public func beginAutomation(op: String, nowMs: Int64 = Self.currentEpochMs()) -> AutomationLease? {
        try? GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: lockPath).deletingLastPathComponent())
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            _ = Darwin.close(fd)
            return nil
        }
        guard gatePosixFlock(fd, LOCK_EX | LOCK_NB) == 0 else {
            _ = Darwin.close(fd)
            return nil
        }
        Self.writeMetadata(LockMetadata(pid: Darwin.getpid(), op: op, acquiredMs: nowMs, releasedMs: nil), toFD: fd)
        return AutomationLease(op: op, acquiredMs: nowMs, fd: fd)
    }

    /// Acquires `stage_automation.lock` with bounded backoff polling (call off Swift's cooperative pool),
    /// ensuring concurrent callers wait cleanly instead of running unprotected while another submission holds the lock.
    public func beginAutomationWaiting(op: String, timeoutMs: Int = 4_000) -> AutomationLease? {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutMs)) * 1_000_000
        while true {
            if let lease = beginAutomation(op: op) {
                return lease
            }
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                return nil
            }
            Darwin.usleep(12_000)
        }
    }

    internal static func writeReleaseMetadata(op: String, acquiredMs: Int64, releasedMs: Int64, toFD fd: Int32) {
        writeMetadata(LockMetadata(pid: Darwin.getpid(), op: op, acquiredMs: acquiredMs, releasedMs: releasedMs), toFD: fd)
    }

    /// Stamps `releasedMs` while holding `LOCK_EX`, then unlocks and closes the lease descriptor.
    public func endAutomation(_ lease: AutomationLease, nowMs: Int64 = Self.currentEpochMs()) {
        let fd = lease.consumeFD()
        guard fd >= 0 else { return }
        let meta = LockMetadata(pid: Darwin.getpid(), op: lease.op, acquiredMs: lease.acquiredMs, releasedMs: nowMs)
        Self.writeMetadata(meta, toFD: fd)
        _ = gatePosixFlock(fd, LOCK_UN)
        _ = Darwin.close(fd)
    }

    /// Non-blocking sub-millisecond probe of the automation gate via `flock(LOCK_SH | LOCK_NB)`.
    /// Also checks sibling `ui.lock` so older long-lived `gdd mcp` processes holding `UILock`
    /// (before client restart) are still accurately classified as `.active` background automation.
    public func probeState(
        nowMs: Int64 = Self.currentEpochMs(),
        tailDebounceMs: Int64 = Self.defaultTailDebounceMs
    ) -> AutomationGateState {
        if isLegacyUILockBusy() {
            return .active
        }
        let fd = Darwin.open(lockPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return .idle }
        defer { _ = Darwin.close(fd) }

        if gatePosixFlock(fd, LOCK_SH | LOCK_NB) != 0 {
            let err = errno
            return (err == EWOULDBLOCK || err == EAGAIN) ? .active : .idle
        }
        let data = Self.readUpTo4KB(fromFD: fd)
        _ = gatePosixFlock(fd, LOCK_UN)

        guard tailDebounceMs > 0,
              !data.isEmpty,
              let meta = try? JSONDecoder().decode(LockMetadata.self, from: data) else {
            return .idle
        }
        let elapsedMs = nowMs - (meta.releasedMs ?? meta.acquiredMs)
        return (elapsedMs >= -1_000 && elapsedMs <= tailDebounceMs) ? .tailDebounce : .idle
    }

    private func isLegacyUILockBusy() -> Bool {
        let fd = Darwin.open(uiLockPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        if gatePosixFlock(fd, LOCK_SH | LOCK_NB) != 0 {
            let err = errno
            return err == EWOULDBLOCK || err == EAGAIN
        }
        _ = gatePosixFlock(fd, LOCK_UN)
        return false
    }

    /// Atomically persists a human Dock/notification passthrough summon timestamp (`0600`).
    public func recordHumanSummon(atMs: Int64 = Self.currentEpochMs()) {
        guard let payload = try? JSONEncoder().encode(HumanSummonBeacon(pid: Darwin.getpid(), summonedAtMs: atMs)) else { return }
        try? GDDPaths.atomicWritePrivate(payload, to: URL(fileURLWithPath: humanSummonPath))
    }

    /// Reads the most recent human passthrough summon timestamp (`ms`), or `nil` if absent.
    public func latestHumanSummonMs() -> Int64? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: humanSummonPath)),
              let beacon = try? JSONDecoder().decode(HumanSummonBeacon.self, from: data) else {
            return nil
        }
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
                if n > 0 { offset += n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
        }
    }

    private static func readUpTo4KB(fromFD fd: Int32) -> Data {
        _ = Darwin.lseek(fd, 0, SEEK_SET)
        var result = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while result.count < 4096 {
            let maxRead = min(buf.count, 4096 - result.count)
            let n = Darwin.read(fd, &buf, maxRead)
            if n > 0 {
                result.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        return result
    }
}
