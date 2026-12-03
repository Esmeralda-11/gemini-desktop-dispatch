import Darwin
import Foundation

// Disambiguate C `flock(2)` from Darwin's `struct flock`.
@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Strict FIFO async mutex for serializing Accessibility UI interactions,
/// optionally layered over a cross-process non-blocking POSIX `flock` (`<state_dir>/ui.lock`).
public actor UILock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let lockFilePath: String?
    private let retryIntervalNanoseconds: UInt64
    private var heldLockFD: Int32?

    public init(
        lockFilePath: String? = nil,
        retryIntervalNanoseconds: UInt64 = 25_000_000
    ) {
        self.lockFilePath = lockFilePath
        self.retryIntervalNanoseconds = max(1_000_000, retryIntervalNanoseconds)
    }

    /// Creates a `UILock` backed by `<state_dir>/ui.lock` (honoring `GDD_STATE_DIR` / `GEMINI_DESKTOP_DISPATCH_HOME`).
    public static func persistent(
        stateDir: URL? = nil,
        retryIntervalNanoseconds: UInt64 = 25_000_000
    ) -> UILock {
        let path = stateDir?.appendingPathComponent("ui.lock").path ?? GDDPaths.defaultLockFilePath
        return UILock(lockFilePath: path, retryIntervalNanoseconds: retryIntervalNanoseconds)
    }

    deinit {
        if let fd = heldLockFD {
            _ = posixFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }
    }

    /// Current number of in-process tasks waiting to acquire the lock.
    public var pendingCount: Int {
        waiters.count
    }

    /// Acquires the in-process FIFO lock and (if configured) the cross-process POSIX `flock`.
    public func acquire() async {
        if isLocked {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        } else {
            isLocked = true
        }

        if let lockFilePath {
            await acquireFileLock(at: lockFilePath)
        }
    }

    /// Releases the cross-process POSIX `flock` and hands in-process ownership directly to the next queued waiter.
    public func release() {
        releaseFileLock()
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            // Keep `isLocked == true` across handoff so newly arriving callers cannot barge ahead.
            next.resume()
        } else {
            isLocked = false
        }
    }

    /// Executes `operation` while holding both the in-process FIFO lock and optional cross-process `flock`.
    public func withLock<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    // MARK: - POSIX flock Helpers

    private func acquireFileLock(at path: String) async {
        let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var loggedFailure = false
        while true {
            let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if fd < 0 {
                if !loggedFailure {
                    StderrLog.write("UILock failed to open lock file '\(path)' (errno=\(errno)); continuing in-process only.")
                    loggedFailure = true
                }
                return
            }

            if posixFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                heldLockFD = fd
                return
            }

            let err = errno
            _ = Darwin.close(fd)

            if err == EWOULDBLOCK || err == EAGAIN || err == EINTR {
                await nonSpinningSleep(nanoseconds: retryIntervalNanoseconds)
                continue
            }

            if !loggedFailure {
                StderrLog.write("UILock flock error on '\(path)' (errno=\(err)); continuing in-process only.")
                loggedFailure = true
            }
            return
        }
    }

    private func releaseFileLock() {
        if let fd = heldLockFD {
            heldLockFD = nil
            _ = posixFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }
    }

    private func nonSpinningSleep(nanoseconds: UInt64) async {
        if !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
                return
            } catch {
                // Fall through to GCD delay if cancelled during sleep so we never busy-spin 100% CPU.
            }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .nanoseconds(Int(min(nanoseconds, UInt64(Int.max))))
            ) {
                continuation.resume()
            }
        }
    }
}
