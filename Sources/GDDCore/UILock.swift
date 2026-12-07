import Darwin
import Foundation

// Disambiguate C `flock(2)` from Darwin's `struct flock`.
@_silgen_name("flock")
private func posixFlock(_ fd: Int32, _ operation: Int32) -> Int32

public enum UILockError: Error, LocalizedError, Sendable, Equatable {
    case timedOut(path: String, timeoutSeconds: TimeInterval)
    case cancelled
    case lockFileFailed(path: String, errnoCode: Int32)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let path, let sec):
            return "Timed out after \(Int(sec))s waiting for cross-process UI lock '\(path)'."
        case .cancelled:
            return "Cancelled while waiting for UI lock."
        case .lockFileFailed(let path, let code):
            return "Failed to acquire UI lock file '\(path)' (errno=\(code))."
        }
    }
}

/// Strict FIFO async mutex for serializing Accessibility UI interactions,
/// optionally layered over a cross-process non-blocking POSIX `flock` (`<state_dir>/ui.lock`)
/// with bounded timeout and structured Task cancellation.
public actor UILock {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private var isLocked = false
    private var waiters: [Waiter] = []
    private let lockFilePath: String?
    private let retryIntervalNanoseconds: UInt64
    private let defaultTimeoutSeconds: TimeInterval
    private var heldLockFD: Int32?

    public init(
        lockFilePath: String? = nil,
        retryIntervalNanoseconds: UInt64 = 25_000_000,
        defaultTimeoutSeconds: TimeInterval = 60.0
    ) {
        self.lockFilePath = lockFilePath
        self.retryIntervalNanoseconds = max(1_000_000, retryIntervalNanoseconds)
        self.defaultTimeoutSeconds = max(0.05, defaultTimeoutSeconds)
    }

    /// Creates a `UILock` backed by `<state_dir>/ui.lock` (honoring `GDD_STATE_DIR` / `GEMINI_DESKTOP_DISPATCH_HOME`).
    public static func persistent(
        stateDir: URL? = nil,
        retryIntervalNanoseconds: UInt64 = 25_000_000,
        defaultTimeoutSeconds: TimeInterval = 60.0
    ) -> UILock {
        let path = stateDir?.appendingPathComponent("ui.lock").path ?? GDDPaths.defaultLockFilePath
        return UILock(
            lockFilePath: path,
            retryIntervalNanoseconds: retryIntervalNanoseconds,
            defaultTimeoutSeconds: defaultTimeoutSeconds
        )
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
    /// Respects Task cancellation and enforces a bounded wait timeout.
    public func acquire(timeoutSeconds: TimeInterval? = nil) async throws {
        if Task.isCancelled { throw UILockError.cancelled }
        let limit = max(0.05, timeoutSeconds ?? defaultTimeoutSeconds)
        let deadline = Date().addingTimeInterval(limit)

        if isLocked {
            let waiterId = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: UILockError.cancelled)
                        return
                    }
                    let rem = max(0.01, deadline.timeIntervalSinceNow)
                    let timer = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(rem * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        await self?.timeoutWaiter(id: waiterId, timeoutSeconds: limit)
                    }
                    waiters.append(Waiter(id: waiterId, continuation: continuation, timeoutTask: timer))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterId) }
            }
        } else {
            isLocked = true
        }

        if let lockFilePath {
            do {
                try await acquireFileLock(at: lockFilePath, deadline: deadline, timeoutSeconds: limit)
            } catch {
                // Hand off in-process ownership immediately if file lock acquisition failed or timed out.
                releaseInProcessOnly()
                throw error
            }
        }
    }

    /// Releases the cross-process POSIX `flock` and hands in-process ownership directly to the next queued waiter.
    public func release() {
        releaseFileLock()
        releaseInProcessOnly()
    }

    /// Executes `operation` while holding both the in-process FIFO lock and optional cross-process `flock`.
    public func withLock<T: Sendable>(
        timeoutSeconds: TimeInterval? = nil,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquire(timeoutSeconds: timeoutSeconds)
        defer { release() }
        return try await operation()
    }

    // MARK: - Waiter & POSIX flock Helpers

    private func releaseInProcessOnly() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.timeoutTask?.cancel()
            // Keep `isLocked == true` across handoff so newly arriving callers cannot barge ahead.
            next.continuation.resume()
        } else {
            isLocked = false
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let w = waiters.remove(at: idx)
            w.timeoutTask?.cancel()
            w.continuation.resume(throwing: UILockError.cancelled)
        }
    }

    private func timeoutWaiter(id: UUID, timeoutSeconds: TimeInterval) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let w = waiters.remove(at: idx)
            w.timeoutTask?.cancel()
            w.continuation.resume(throwing: UILockError.timedOut(path: lockFilePath ?? "(in-process)", timeoutSeconds: timeoutSeconds))
        }
    }

    private func acquireFileLock(at path: String, deadline: Date, timeoutSeconds: TimeInterval) async throws {
        let parentDir = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        while true {
            if Task.isCancelled { throw UILockError.cancelled }
            let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if fd < 0 {
                throw UILockError.lockFileFailed(path: path, errnoCode: errno)
            }
            _ = Darwin.fchmod(fd, 0o600)

            if posixFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                heldLockFD = fd
                return
            }

            let err = errno
            _ = Darwin.close(fd)

            if err == EWOULDBLOCK || err == EAGAIN || err == EINTR {
                if Date() >= deadline {
                    throw UILockError.timedOut(path: path, timeoutSeconds: timeoutSeconds)
                }
                do {
                    try await Task.sleep(nanoseconds: retryIntervalNanoseconds)
                } catch {
                    throw UILockError.cancelled
                }
                continue
            }

            throw UILockError.lockFileFailed(path: path, errnoCode: err)
        }
    }

    private func releaseFileLock() {
        if let fd = heldLockFD {
            heldLockFD = nil
            _ = posixFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }
    }
}
