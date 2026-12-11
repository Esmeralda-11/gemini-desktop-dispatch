import Darwin
import Foundation
import SQLite3
import os

@_silgen_name("flock")
private func hookPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32
private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum RunStatus: String, Codable, Sendable, Equatable {
    case queued, running
    case needsApproval = "needs_approval"
    case done, failed, cancelled
    public var isTerminal: Bool { self == .done || self == .failed || self == .cancelled }
    public var isInFlight: Bool { self == .running || self == .needsApproval }
}

public enum DeliveryState: String, Codable, Sendable, Equatable {
    case running = "running"
    case pendingDelivery = "pending_delivery"
    case delivered = "delivered"
}

public enum RunStrategyKind: String, Codable, Sendable, Equatable {
    case ask = "ask"
    case askImage = "ask_image"
    case slotGit = "slot_git"
    case slotPack = "slot_pack"
    case slotReadOnly = "slot_readonly"
    case apiMedia = "api"
    public var usesSlot: Bool { self == .slotGit || self == .slotPack || self == .slotReadOnly }
}

public struct QueuedTaskSpec: Codable, Sendable, Equatable {
    public var prompt, slotMode, verifyProfile, model: String, files: [ContextFileSpec], reviewGate, attachDiff: Bool
    public var repoDir, sourceRepo, diff, roleLabel, outputFile, note, restoreSnapshotPath: String?, mode: GeminiMode,
        strategy: RunStrategyKind
    public init(
        prompt: String, files: [ContextFileSpec] = [], repoDir: String? = nil, sourceRepo: String? = nil,
        diff: String? = nil, slotMode: String = "pack", verifyProfile: String = "none", reviewGate: Bool = false,
        roleLabel: String? = nil, attachDiff: Bool = false, model: String = "carbon", mode: GeminiMode = .task,
        strategy: RunStrategyKind = .slotPack, outputFile: String? = nil, note: String? = nil,
        restoreSnapshotPath: String? = nil
    ) {
        self.prompt = prompt
        self.files = files
        self.repoDir = repoDir
        self.sourceRepo = sourceRepo
        self.diff = diff
        self.slotMode = slotMode
        self.verifyProfile = verifyProfile
        self.reviewGate = reviewGate
        self.roleLabel = roleLabel
        self.attachDiff = attachDiff
        self.model = model
        self.mode = mode
        self.strategy = strategy
        self.outputFile = outputFile
        self.note = note
        self.restoreSnapshotPath = restoreSnapshotPath
    }
}

public struct RunRecord: Codable, Sendable, Equatable {
    public var runId, conversationId, model, stage, runNonce: String, mode: GeminiMode, strategy: RunStrategyKind,
        status: RunStatus, deliveryState: DeliveryState
    public var sessionId, batchId, batchOutputFile, title, roleLabel, level, slotId, leaseId, branch, baseCommit,
        folder, sourceRepo, workDir, outputFile, savedTo, approvalPrompt, markdown, errorReason, note,
        requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON, queuedSpecJSON, partialSnapshotPath,
        ownerClientKind: String?
    public var reworkCount, maxRework, autoResumeCount, maxAutoResume, ignoredDomDoneCount: Int, reviewGate, detach,
        keepHistory, isTemporary: Bool
    public var approvalButtons, steps: [String], createdAt, updatedAt, elapsedSeconds: Double, lastProgressAt: Double?,
        ownerClientPID: Int32?
    public var batchOutputDir: String?
    public var trackIndex: Int?
    public var imageGenerated: Bool?
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var imageByteCount: Int?
    public var imageSha256Prefix: String?
    public var aspectRatio: String?
    public var beforeImageCardCount: Int?
    public var sidebarCleanedAt: Double?
    public var sidebarCleanupState: String?
    public var conversationRef: ConversationRef {
        ConversationRef(id: conversationId, title: title)
    }

    public init(
        runId: String = "job-\(UUID().uuidString.prefix(12).lowercased())", conversationId: String = "",
        sessionId: String? = nil, batchId: String? = nil, batchOutputFile: String? = nil,
        batchOutputDir: String? = nil, trackIndex: Int? = nil, title: String? = nil,
        roleLabel: String? = nil, mode: GeminiMode = .ask, strategy: RunStrategyKind = .ask,
        model: String = "carbon", level: String? = nil, status: RunStatus = .running,
        deliveryState: DeliveryState? = nil, stage: String = "primary", reworkCount: Int = 0, maxRework: Int = 1,
        reviewGate: Bool = false, detach: Bool = false, keepHistory: Bool = true, isTemporary: Bool = false,
        slotId: String? = nil, leaseId: String? = nil, branch: String? = nil, baseCommit: String? = nil,
        folder: String? = nil, sourceRepo: String? = nil, workDir: String? = nil, outputFile: String? = nil,
        savedTo: String? = nil, runNonce: String = UUID().uuidString.lowercased(), approvalPrompt: String? = nil,
        approvalButtons: [String] = [], markdown: String? = nil, steps: [String] = [], errorReason: String? = nil,
        note: String? = nil, requestedVerifyProfile: String? = nil, verifyJSON: String? = nil,
        reviewJSON: String? = nil, harvestJSON: String? = nil, createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970, elapsedSeconds: Double = 0, queuedSpecJSON: String? = nil,
        autoResumeCount: Int = 0, maxAutoResume: Int = 2, partialSnapshotPath: String? = nil,
        lastProgressAt: Double? = nil, ownerClientKind: String? = nil, ownerClientPID: Int32? = nil,
        ignoredDomDoneCount: Int = 0, imageGenerated: Bool? = nil, imageWidth: Int? = nil,
        imageHeight: Int? = nil, imageByteCount: Int? = nil, imageSha256Prefix: String? = nil,
        aspectRatio: String? = nil, beforeImageCardCount: Int? = nil,
        sidebarCleanedAt: Double? = nil, sidebarCleanupState: String? = nil
    ) {
        self.runId = runId
        self.conversationId = conversationId
        self.sessionId = sessionId
        self.batchId = batchId
        self.batchOutputFile = batchOutputFile
        self.batchOutputDir = batchOutputDir
        self.trackIndex = trackIndex
        self.title = title
        self.roleLabel = roleLabel
        self.mode = mode
        self.strategy = strategy
        self.model = model
        self.level = level
        self.status = status
        self.deliveryState = deliveryState ?? (status == .done ? .pendingDelivery : .running)
        self.stage = stage
        self.reworkCount = reworkCount
        self.maxRework = maxRework
        self.reviewGate = reviewGate
        self.detach = detach
        self.keepHistory = keepHistory
        self.isTemporary = isTemporary
        self.slotId = slotId
        self.leaseId = leaseId
        self.branch = branch
        self.baseCommit = baseCommit
        self.folder = folder
        self.sourceRepo = sourceRepo
        self.workDir = workDir
        self.outputFile = outputFile
        self.savedTo = savedTo
        self.runNonce = runNonce
        self.approvalPrompt = approvalPrompt
        self.approvalButtons = approvalButtons
        self.markdown = markdown
        self.steps = steps
        self.errorReason = errorReason
        self.note = note
        self.requestedVerifyProfile = requestedVerifyProfile
        self.verifyJSON = verifyJSON
        self.reviewJSON = reviewJSON
        self.harvestJSON = harvestJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.elapsedSeconds = elapsedSeconds
        self.queuedSpecJSON = queuedSpecJSON
        self.autoResumeCount = autoResumeCount
        self.maxAutoResume = maxAutoResume
        self.partialSnapshotPath = partialSnapshotPath
        self.lastProgressAt = lastProgressAt
        self.ownerClientKind = ownerClientKind
        self.ownerClientPID = ownerClientPID
        self.ignoredDomDoneCount = ignoredDomDoneCount
        self.imageGenerated = imageGenerated
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.imageByteCount = imageByteCount
        self.imageSha256Prefix = imageSha256Prefix
        self.aspectRatio = aspectRatio
        self.beforeImageCardCount = beforeImageCardCount
        self.sidebarCleanedAt = sidebarCleanedAt
        self.sidebarCleanupState = sidebarCleanupState
    }

    enum CodingKeys: String, CodingKey {
        case runId, conversationId, sessionId, batchId, batchOutputFile, batchOutputDir, trackIndex, title,
            roleLabel, mode, strategy, model, level, status, deliveryState, stage, reworkCount, maxRework,
            reviewGate, detach, keepHistory, isTemporary, slotId, leaseId, branch, baseCommit, folder, sourceRepo,
            workDir
        case outputFile, savedTo, runNonce, approvalPrompt, approvalButtons, markdown, steps, errorReason, note,
            requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON, createdAt, updatedAt, elapsedSeconds,
            queuedSpecJSON, autoResumeCount, maxAutoResume, partialSnapshotPath, lastProgressAt, ownerClientKind,
            ownerClientPID, ignoredDomDoneCount
        case imageGenerated, imageWidth, imageHeight, imageByteCount, imageSha256Prefix, aspectRatio,
            beforeImageCardCount, sidebarCleanedAt, sidebarCleanupState
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func opt<T: Decodable>(_ k: CodingKeys) throws -> T? { try c.decodeIfPresent(T.self, forKey: k) }

        func val<T: Decodable>(_ k: CodingKeys, _ d: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? d }
        let (st, hj): (RunStatus, String?) = (try val(.status, .running), try opt(.harvestJSON))
        self.runId = try c.decode(String.self, forKey: .runId)
        self.conversationId = try val(.conversationId, "")
        self.sessionId = try opt(.sessionId)
        self.batchId = try opt(.batchId)
        self.batchOutputFile = try opt(.batchOutputFile)
        self.title = try opt(.title)
        self.roleLabel = try opt(.roleLabel)
        self.mode = try val(.mode, .ask)
        self.strategy = try val(.strategy, .ask)
        self.model = try val(.model, "carbon")
        self.level = try opt(.level)
        self.status = st
        self.stage = try val(.stage, "primary")
        self.reworkCount = try val(.reworkCount, 0)
        self.maxRework = try val(.maxRework, 1)
        self.reviewGate = try val(.reviewGate, false)
        self.detach = try val(.detach, false)
        // Keep backward-compatible decoding for historical SQLite rows that stored `keepHistory` / `isTemporary`,
        // defaulting new or omitted records to persistent (`keepHistory: true`, `isTemporary: false`).
        self.keepHistory = try val(.keepHistory, true)
        self.isTemporary = try val(.isTemporary, false)
        self.slotId = try opt(.slotId)
        self.leaseId = try opt(.leaseId)
        self.branch = try opt(.branch)
        self.baseCommit = try opt(.baseCommit)
        self.folder = try opt(.folder)
        self.sourceRepo = try opt(.sourceRepo)
        self.workDir = try opt(.workDir)
        self.outputFile = try opt(.outputFile)
        self.savedTo = try opt(.savedTo)
        self.runNonce = try val(.runNonce, UUID().uuidString.lowercased())
        self.approvalPrompt = try opt(.approvalPrompt)
        self.approvalButtons = try val(.approvalButtons, [])
        self.markdown = try opt(.markdown)
        self.steps = try val(.steps, [])
        self.errorReason = try opt(.errorReason)
        self.note = try opt(.note)
        self.requestedVerifyProfile = try opt(.requestedVerifyProfile)
        self.verifyJSON = try opt(.verifyJSON)
        self.reviewJSON = try opt(.reviewJSON)
        self.harvestJSON = hj
        self.createdAt = try val(.createdAt, 0)
        self.updatedAt = try val(.updatedAt, 0)
        self.elapsedSeconds = try val(.elapsedSeconds, 0)
        self.queuedSpecJSON = try opt(.queuedSpecJSON)
        self.autoResumeCount = try val(.autoResumeCount, 0)
        self.maxAutoResume = try val(.maxAutoResume, 2)
        self.partialSnapshotPath = try opt(.partialSnapshotPath)
        self.lastProgressAt = try opt(.lastProgressAt)
        self.ownerClientKind = try opt(.ownerClientKind)
        self.ownerClientPID = try opt(.ownerClientPID)
        self.ignoredDomDoneCount = try val(.ignoredDomDoneCount, 0)
        self.batchOutputDir = try opt(.batchOutputDir)
        self.trackIndex = try opt(.trackIndex)
        self.imageGenerated = try opt(.imageGenerated)
        self.imageWidth = try opt(.imageWidth)
        self.imageHeight = try opt(.imageHeight)
        self.imageByteCount = try opt(.imageByteCount)
        self.imageSha256Prefix = try opt(.imageSha256Prefix)
        self.aspectRatio = try opt(.aspectRatio)
        self.beforeImageCardCount = try opt(.beforeImageCardCount)
        self.sidebarCleanedAt = try opt(.sidebarCleanedAt)
        self.sidebarCleanupState = try opt(.sidebarCleanupState)

        enum LegacyKeys: String, CodingKey { case backgroundCompleted, notifiedStop, harvested }
        if let explicit: DeliveryState = try opt(.deliveryState) {
            self.deliveryState = st == .done ? explicit : .running
        } else if st != .done {
            self.deliveryState = .running
        } else {
            let leg = try? decoder.container(keyedBy: LegacyKeys.self)
            let (ns, bg, hv) = (
                (try? leg?.decodeIfPresent(Bool.self, forKey: .notifiedStop)) ?? nil,
                (try? leg?.decodeIfPresent(Bool.self, forKey: .backgroundCompleted)) ?? nil,
                (try? leg?.decodeIfPresent(Bool.self, forKey: .harvested)) ?? nil
            )
            self.deliveryState =
                (ns == true)
                ? .delivered
                : ((bg == true)
                    ? .pendingDelivery
                    : (self.strategy.usesSlot
                        ? (hv.map { $0 ? .delivered : .pendingDelivery }
                            ?? ((hj == nil && self.savedTo == nil) ? .pendingDelivery : .delivered))
                        : ((ns == false && self.detach && bg == nil) ? .pendingDelivery : .delivered)))
        }
    }
}

public struct SlotLeaseRecord: Codable, Sendable, Equatable {
    public var slotId, path: String, inode: UInt64?, status: String, leaseId, mode, owner, runId, convId, sourceRepo,
        baseRef, baseCommit, branch, workDir: String?, acquiredAt, expiresAt: Double?
    public init(
        slotId: String, path: String, inode: UInt64? = nil, status: String, leaseId: String? = nil, mode: String? = nil,
        owner: String? = nil, runId: String? = nil, convId: String? = nil, sourceRepo: String? = nil,
        baseRef: String? = nil, baseCommit: String? = nil, branch: String? = nil, workDir: String? = nil,
        acquiredAt: Double? = nil, expiresAt: Double? = nil
    ) {
        self.slotId = slotId
        self.path = path
        self.inode = inode
        self.status = status
        self.leaseId = leaseId
        self.mode = mode
        self.owner = owner
        self.runId = runId
        self.convId = convId
        self.sourceRepo = sourceRepo
        self.baseRef = baseRef
        self.baseCommit = baseCommit
        self.branch = branch
        self.workDir = workDir
        self.acquiredAt = acquiredAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at now: Double = Date().timeIntervalSince1970) -> Bool {
        status != "idle" && expiresAt.map { $0 <= now } ?? false
    }

    public func isClaimable(at now: Double = Date().timeIntervalSince1970) -> Bool {
        status == "idle" || isExpired(at: now)
    }

    public func effectiveState(at now: Double = Date().timeIntervalSince1970) -> String {
        status == "idle" ? "idle" : (isExpired(at: now) ? "expired" : "busy")
    }
}

public struct TurnIntentRecord: Codable, Sendable, Equatable {
    public var conversationId: String, allowDowngrade: Bool, explicitModel, explicitLevel: String?, updatedAt,
        expiresAt: Double
    public init(
        conversationId: String, allowDowngrade: Bool, explicitModel: String? = nil, explicitLevel: String? = nil,
        updatedAt: Double, expiresAt: Double
    ) {
        self.conversationId = conversationId
        self.allowDowngrade = allowDowngrade
        self.explicitModel = explicitModel
        self.explicitLevel = explicitLevel
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
    }
}

public struct SessionStickyRecord: Codable, Sendable, Equatable {
    public var conversationId: String, stickyActive: Bool, lastRunId, lastSlotId, lastDigest, lastGlobalDigest,
        lastStopDigest, phase, midTurnKey: String?, updatedAt: Double
    public init(
        conversationId: String, stickyActive: Bool, lastRunId: String? = nil, lastSlotId: String? = nil,
        lastDigest: String? = nil, lastGlobalDigest: String? = nil, lastStopDigest: String? = nil, phase: String? = nil,
        midTurnKey: String? = nil, updatedAt: Double
    ) {
        self.conversationId = conversationId
        self.stickyActive = stickyActive
        self.lastRunId = lastRunId
        self.lastSlotId = lastSlotId
        self.lastDigest = lastDigest
        self.lastGlobalDigest = lastGlobalDigest
        self.lastStopDigest = lastStopDigest
        self.phase = phase
        self.midTurnKey = midTurnKey
        self.updatedAt = updatedAt
    }
}

/// Cross-process hook intent and sticky-session store protected by per-path in-process locks
/// plus POSIX `flock`, with strict symlink and `(st_dev, st_ino)` identity verification after locking.
public enum HookStateStore {
    public struct Payload: Codable, Sendable, Equatable {
        public var turnIntents: [String: TurnIntentRecord] = [:], stickySessions: [String: SessionStickyRecord] = [:]
        public init(turnIntents: [String: TurnIntentRecord] = [:], stickySessions: [String: SessionStickyRecord] = [:])
        { (self.turnIntents, self.stickySessions) = (turnIntents, stickySessions) }
    }
    private static let pathLocks = OSAllocatedUnfairLock<[String: NSLock]>(initialState: [:]),
        logger = Logger(subsystem: "com.gdd.core", category: "HookStateStore")
    internal static let lastDiagnosticBox = OSAllocatedUnfairLock<String?>(initialState: nil)
    private static func lockFor(_ path: String) -> NSLock {
        pathLocks.withLock { map in
            if let existing = map[path] { return existing }
            let created = NSLock()
            map[path] = created
            return created
        }
    }

    private static func reject(_ message: String, _ error: Error) throws -> Never {
        lastDiagnosticBox.withLock { $0 = message }
        logger.error("\(message, privacy: .public)")
        _ = Data((message + "\n").utf8).withUnsafeBytes { ptr in
            ptr.baseAddress.map { Darwin.write(STDERR_FILENO, $0, ptr.count) }
        }
        throw error
    }
    /// Acquires path-sharded in-process lock + cross-process `flock`, then verifies that neither
    /// the state directory, lock file, nor state file is a symlink and that the open FD's `(st_dev, st_ino)`
    /// still matches the path on disk before running `body` (explicitly rejecting tampering instead of degrading).
    @discardableResult
    internal static func withExclusiveLock<T>(stateDir: URL?, _ body: () throws -> T) throws -> T {
        let (dirURL, lockURL, stateURL) = (
            (stateDir ?? GDDPaths.stateDirectoryURL).standardizedFileURL,
            GDDPaths.hookStateLockFileURL(stateDir: stateDir), GDDPaths.hookStateFileURL(stateDir: stateDir)
        )
        let localLock = lockFor(lockURL.path)
        localLock.lock()
        defer { localLock.unlock() }
        if let sym = [dirURL.path, lockURL.path, stateURL.path].first(where: Security.isSymlink) {
            try reject(
                "[gdd] HookStateStore rejected write: symlink detected at \(sym)", SecurityError.symlinkRejected(sym))
        }
        try GDDPaths.ensurePrivateDirectory(lockURL.deletingLastPathComponent())
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        let cOpen = errno
        guard fd >= 0 else {
            try reject(
                "[gdd] HookStateStore rejected write: failed opening lock \(lockURL.path) safely (errno=\(cOpen))",
                cOpen == ELOOP
                    ? SecurityError.symlinkRejected(lockURL.path)
                    : NSError(
                        domain: NSPOSIXErrorDomain, code: Int(cOpen),
                        userInfo: [NSLocalizedDescriptionKey: "open hook lock failed: \(cOpen)"]))
        }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fd)
            try reject(
                "[gdd] HookStateStore rejected write: non-regular lock file at \(lockURL.path)",
                SecurityError.invalidPath("Non-regular hook lock file: \(lockURL.path)"))
        }
        _ = Darwin.fchmod(fd, 0o600)
        while hookPosixFlock(fd, LOCK_EX) != 0 {
            let c = errno
            guard c == EINTR else {
                _ = Darwin.close(fd)
                try reject(
                    "[gdd] HookStateStore rejected write: flock failed on \(lockURL.path) (errno=\(c))",
                    NSError(
                        domain: NSPOSIXErrorDomain, code: Int(c),
                        userInfo: [NSLocalizedDescriptionKey: "flock failed: \(c)"]))
            }
        }
        defer {
            _ = hookPosixFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }
        if let sym = [dirURL.path, lockURL.path, stateURL.path].first(where: Security.isSymlink) {
            try reject(
                "[gdd] HookStateStore rejected write: post-lock symlink detected at \(sym)",
                SecurityError.symlinkRejected(sym))
        }
        var fdSt = Darwin.stat()
        var pathSt = Darwin.stat()
        guard Darwin.fstat(fd, &fdSt) == 0, Darwin.lstat(lockURL.path, &pathSt) == 0 else {
            try reject(
                "[gdd] HookStateStore rejected write: post-lock stat failed on \(lockURL.path)",
                SecurityError.invalidPath("Post-lock stat failed: \(lockURL.path)"))
        }
        if (pathSt.st_mode & S_IFMT) == S_IFLNK {
            try reject(
                "[gdd] HookStateStore rejected write: post-lock symlink detected at \(lockURL.path)",
                SecurityError.symlinkRejected(lockURL.path))
        }
        guard (pathSt.st_mode & S_IFMT) == S_IFREG, fdSt.st_dev == pathSt.st_dev, fdSt.st_ino == pathSt.st_ino else {
            try reject(
                "[gdd] HookStateStore rejected write: lock file inode mismatch on \(lockURL.path)",
                SecurityError.invalidPath("Hook lock inode mismatch: \(lockURL.path)"))
        }
        return try body()
    }

    public static func load(stateDir: URL? = nil) -> Payload {
        let url = GDDPaths.hookStateFileURL(stateDir: stateDir)
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
            let decoded = try? JSONDecoder().decode(Payload.self, from: data)
        else { return Payload() }
        return decoded
    }

    public static func mutate(
        stateDir: URL? = nil, now: Double = Date().timeIntervalSince1970, _ body: (inout Payload) -> Void
    ) {
        try? withExclusiveLock(stateDir: stateDir) {
            let url = GDDPaths.hookStateFileURL(stateDir: stateDir)
            var current = load(stateDir: stateDir)
            body(&current)
            current.turnIntents = current.turnIntents.filter { $0.value.expiresAt >= (now - 3600) }
            current.stickySessions = current.stickySessions.filter { $0.value.updatedAt >= (now - 7 * 86_400) }
            try GDDPaths.atomicWritePrivate(try JSONEncoder().encode(current), to: url)
        }
    }
}

public struct LedgerSummary: Sendable, Equatable {
    public var totalRuns, queuedRuns, runningRuns, needsApprovalRuns, pendingDeliveryRuns: Int, recentRuns,
        approvalRuns: [RunRecord]
    public init(
        totalRuns: Int, queuedRuns: Int = 0, runningRuns: Int, needsApprovalRuns: Int, pendingDeliveryRuns: Int,
        recentRuns: [RunRecord], approvalRuns: [RunRecord]
    ) {
        self.totalRuns = totalRuns
        self.queuedRuns = queuedRuns
        self.runningRuns = runningRuns
        self.needsApprovalRuns = needsApprovalRuns
        self.pendingDeliveryRuns = pendingDeliveryRuns
        self.recentRuns = recentRuns
        self.approvalRuns = approvalRuns
    }
}

public struct QuickAttentionSummary: Sendable, Equatable {
    public var approvalRuns: [RunRecord], pendingDeliveryRuns: Int, pendingDeliveryRunIds: [String]
    public init(approvalRuns: [RunRecord], pendingDeliveryRuns: Int, pendingDeliveryRunIds: [String] = []) {
        self.approvalRuns = approvalRuns
        self.pendingDeliveryRuns = pendingDeliveryRuns
        self.pendingDeliveryRunIds = pendingDeliveryRunIds
    }
}

private enum SQLValue {
    case text(String)
    case int64(Int64)
    case double(Double)
    case data(Data)
    case null
}

private protocol SQLBindable { var sqlValue: SQLValue { get } }

extension SQLValue: SQLBindable { fileprivate var sqlValue: SQLValue { self } }

extension String: SQLBindable { fileprivate var sqlValue: SQLValue { .text(self) } }

extension Int: SQLBindable { fileprivate var sqlValue: SQLValue { .int64(Int64(self)) } }

extension Int32: SQLBindable { fileprivate var sqlValue: SQLValue { .int64(Int64(self)) } }

extension Int64: SQLBindable { fileprivate var sqlValue: SQLValue { .int64(self) } }

extension Double: SQLBindable { fileprivate var sqlValue: SQLValue { .double(self) } }

extension Bool: SQLBindable { fileprivate var sqlValue: SQLValue { .int64(self ? 1 : 0) } }

extension Data: SQLBindable { fileprivate var sqlValue: SQLValue { .data(self) } }

extension Optional: SQLBindable where Wrapped: SQLBindable {
    fileprivate var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

private struct SQLRow {
    let stmt: OpaquePointer
    func text(_ idx: Int32) -> String? { sqlite3_column_text(stmt, idx).map { String(cString: $0) } }

    func int(_ idx: Int32) -> Int { Int(sqlite3_column_int64(stmt, idx)) }

    func double(_ idx: Int32) -> Double { sqlite3_column_double(stmt, idx) }

    func bool(_ idx: Int32) -> Bool { sqlite3_column_int(stmt, idx) != 0 }

    func json<T: Decodable>(_ type: T.Type = T.self, _ idx: Int32 = 0, decoder: JSONDecoder) -> T? {
        text(idx)?.data(using: .utf8).flatMap { try? decoder.decode(T.self, from: $0) }
    }
}

/// Single-writer, multi-reader SQLite WAL ledger (`runs`, `slots`, `cooldowns`) with generic statement
/// binding/decoding, atomic schema v5 migration (`BEGIN IMMEDIATE` + `DeliveryState` backfill),
/// secret scrubbing on write, and pure read-only open mode for 4ms lifecycle hooks (`-shm` self-healing).
public final class LedgerStore: @unchecked Sendable {
    private static let currentSchemaVersion: Int32 = 5
    public let databaseURL: URL, isReadOnly: Bool
    private let lock = NSLock()
    private var db: OpaquePointer?, walPermissionsTightened = false,
        shmPermissionsTightened = false
    private var siblingStateDir: URL { databaseURL.deletingLastPathComponent() }

    public init(
        databaseURL: URL = GDDPaths.defaultLedgerDatabaseURL, readOnly: Bool = false, busyTimeoutMs: Int32 = 5_000
    ) throws {
        self.databaseURL = databaseURL
        self.isReadOnly = readOnly
        if !readOnly {
            var dirSt = Darwin.stat()
            if Darwin.lstat(databaseURL.deletingLastPathComponent().path, &dirSt) != 0
                || (dirSt.st_mode & S_IFMT) != S_IFDIR || (dirSt.st_mode & 0o777) != 0o700
            {
                try GDDPaths.ensurePrivateDirectory(databaseURL.deletingLastPathComponent())
            }
        }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            databaseURL.path, &handle,
            readOnly
                ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
                : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX), nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        sqlite3_busy_timeout(handle, busyTimeoutMs)
        if readOnly {
            _ = try? execUnlocked(handle, "PRAGMA query_only=ON")
            do {
                let probe = try prepareUnlocked(handle, "SELECT count(*) FROM sqlite_master")
                let stepRC = sqlite3_step(probe)
                sqlite3_finalize(probe)
                if stepRC != SQLITE_ROW && stepRC != SQLITE_DONE { throw sqliteErr(handle, stepRC) }
            } catch {
                sqlite3_close(handle)
                self.db = nil
                throw error
            }
        } else {
            Self.tightenFileModeIfNeeded(path: databaseURL.path, targetMode: 0o600)
            try configureAndMigrate(handle)
            tightenSidecarPermissions()
        }
    }

    deinit { lock.withLock { if let db { sqlite3_close(db) } } }

    private func sqliteErr(_ handle: OpaquePointer, _ code: Int32? = nil) -> NSError {
        NSError(
            domain: "GDDLedger", code: Int(code ?? sqlite3_errcode(handle)),
            userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
    }

    private func prepareUnlocked(_ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []) throws
        -> OpaquePointer
    {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw sqliteErr(handle, rc)
        }
        for (offset, param) in params.enumerated() {
            let idx = Int32(offset + 1)
            let brc: Int32 =
                switch param.sqlValue {
                case .text(let s): s.withCString { sqlite3_bind_text(stmt, idx, $0, -1, sqliteTransient) }
                case .int64(let i): sqlite3_bind_int64(stmt, idx, i)
                case .double(let d): sqlite3_bind_double(stmt, idx, d)
                case .data(let bytes):
                    bytes.withUnsafeBytes {
                        sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32($0.count), sqliteTransient)
                    }
                case .null: sqlite3_bind_null(stmt, idx)
                }
            if brc != SQLITE_OK {
                sqlite3_finalize(stmt)
                throw sqliteErr(handle, brc)
            }
        }
        return stmt
    }

    private func stepDoneUnlocked(_ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []) throws {
        let stmt = try prepareUnlocked(handle, sql, params)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else { throw sqliteErr(handle, rc) }
    }

    private func queryUnlocked<T>(
        _ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = [], _ map: (SQLRow) -> T?
    ) -> [T] {
        guard let stmt = try? prepareUnlocked(handle, sql, params) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { if let item = map(SQLRow(stmt: stmt)) { out.append(item) } }
        return out
    }

    private func queryIntUnlocked(_ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []) -> Int {
        queryUnlocked(handle, sql, params) { $0.int(0) }.first ?? 0
    }

    private func queryJSONUnlocked<T: Decodable>(
        _ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []
    ) -> [T] {
        let dec = JSONDecoder()
        return queryUnlocked(handle, sql, params) { $0.json(T.self, 0, decoder: dec) }
    }

    private func queryRuns(_ sql: String, _ params: [any SQLBindable] = []) -> [RunRecord] {
        (try? withDB { queryJSONUnlocked($0, sql, params) }) ?? []
    }

    private func queryInt(_ sql: String, _ params: [any SQLBindable] = []) -> Int {
        (try? withDB { queryIntUnlocked($0, sql, params) }) ?? 0
    }

    private func execUnlocked(_ handle: OpaquePointer, _ sql: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "sqlite3_exec failed (\(rc))"
            if let errPtr { sqlite3_free(errPtr) }
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try lock.withLock {
            guard let handle = db else {
                throw NSError(domain: "GDDLedger", code: -1, userInfo: [NSLocalizedDescriptionKey: "Database closed."])
            }
            return try body(handle)
        }
    }

    private func writeStep(_ sql: String, _ params: [any SQLBindable]) throws {
        try withDB { handle in
            try stepDoneUnlocked(handle, sql, params)
            tightenSidecarPermissions()
        }
    }

    private func withTransaction<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try withDB { handle in
            try execUnlocked(handle, "BEGIN IMMEDIATE")
            do {
                let result = try body(handle)
                try execUnlocked(handle, "COMMIT")
                tightenSidecarPermissions()
                return result
            } catch {
                try? execUnlocked(handle, "ROLLBACK")
                throw error
            }
        }
    }
    @discardableResult
    private static func tightenFileModeIfNeeded(path: String, targetMode: mode_t) -> Bool {
        var st = Darwin.stat()
        return Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFLNK
            && ((st.st_mode & 0o777) == targetMode || Darwin.chmod(path, targetMode) == 0)
    }

    private func tightenSidecarPermissions() {
        guard !isReadOnly, !(walPermissionsTightened && shmPermissionsTightened) else { return }
        if !walPermissionsTightened, Self.tightenFileModeIfNeeded(path: databaseURL.path + "-wal", targetMode: 0o600) {
            walPermissionsTightened = true
        }
        if !shmPermissionsTightened, Self.tightenFileModeIfNeeded(path: databaseURL.path + "-shm", targetMode: 0o600) {
            shmPermissionsTightened = true
        }
    }

    public static func persistent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 5_000) throws -> LedgerStore {
        try LedgerStore(
            databaseURL: stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL,
            readOnly: false, busyTimeoutMs: busyTimeoutMs)
    }

    internal static func healWalSharedMemoryAndOpenReadOnly(databaseURL url: URL, busyTimeoutMs: Int32) -> LedgerStore?
    {
        let shmPath = url.path + "-shm"
        if FileManager.default.fileExists(atPath: shmPath), !Security.isSymlink(shmPath) {
            _ = tightenFileModeIfNeeded(path: shmPath, targetMode: 0o600)
        }
        var (mapper, probe): (OpaquePointer?, OpaquePointer?) = (nil, nil)
        guard sqlite3_open_v2(url.path, &mapper, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
            let mapper
        else {
            if let mapper { sqlite3_close(mapper) }
            return nil
        }
        defer { sqlite3_close(mapper) }
        sqlite3_busy_timeout(mapper, busyTimeoutMs)
        _ = sqlite3_exec(mapper, "PRAGMA query_only=ON", nil, nil, nil)
        if sqlite3_prepare_v2(mapper, "SELECT count(*) FROM sqlite_master", -1, &probe, nil) == SQLITE_OK {
            _ = sqlite3_step(probe)
        }
        if let probe { sqlite3_finalize(probe) }
        _ = tightenFileModeIfNeeded(path: shmPath, targetMode: 0o600)
        return try? LedgerStore(databaseURL: url, readOnly: true, busyTimeoutMs: busyTimeoutMs)
    }

    public static func openReadOnlyIfPresent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 50) -> LedgerStore? {
        let url = stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL
        guard FileManager.default.fileExists(atPath: url.path), !Security.isSymlink(url.path) else { return nil }
        if FileManager.default.fileExists(atPath: url.path + "-wal"),
            !FileManager.default.fileExists(atPath: url.path + "-shm"),
            let healed = healWalSharedMemoryAndOpenReadOnly(databaseURL: url, busyTimeoutMs: busyTimeoutMs)
        {
            return healed
        }
        do { return try LedgerStore(databaseURL: url, readOnly: true, busyTimeoutMs: busyTimeoutMs) } catch let err
            as NSError where (Int32(err.code) & 0xFF) == SQLITE_CANTOPEN
        { return healWalSharedMemoryAndOpenReadOnly(databaseURL: url, busyTimeoutMs: busyTimeoutMs) } catch {
            return nil
        }
    }

    public func setBusyTimeoutMs(_ ms: Int32) { lock.withLock { if let db { sqlite3_busy_timeout(db, ms) } } }

    private func configureAndMigrate(_ handle: OpaquePointer) throws {
        for p in ["PRAGMA synchronous=NORMAL", "PRAGMA foreign_keys=ON", "PRAGMA journal_mode=WAL"] {
            try execUnlocked(handle, p)
        }
        if Int32(queryIntUnlocked(handle, "PRAGMA user_version")) >= Self.currentSchemaVersion {
            try? execUnlocked(
                handle,
                "CREATE INDEX IF NOT EXISTS idx_runs_status_strategy ON runs(status, strategy, updated_at DESC)")
            return
        }
        try execUnlocked(handle, "BEGIN IMMEDIATE")
        do {
            if Int32(queryIntUnlocked(handle, "PRAGMA user_version")) < Self.currentSchemaVersion {
                for ddl in [
                    "CREATE TABLE IF NOT EXISTS runs (run_id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL, session_id TEXT, batch_id TEXT, status TEXT NOT NULL, delivery_state TEXT NOT NULL DEFAULT 'running', strategy TEXT NOT NULL, model TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status ON runs(status, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_conv ON runs(conversation_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_session ON runs(session_id, updated_at DESC)",
                    "CREATE TABLE IF NOT EXISTS slot_leases (slot_id TEXT PRIMARY KEY, status TEXT NOT NULL, lease_id TEXT, run_id TEXT, updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS turn_intents (conversation_id TEXT PRIMARY KEY, allow_downgrade INTEGER NOT NULL DEFAULT 0, explicit_model TEXT, explicit_level TEXT, updated_at REAL NOT NULL, expires_at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS session_sticky (conversation_id TEXT PRIMARY KEY, sticky_active INTEGER NOT NULL DEFAULT 0, last_run_id TEXT, last_slot_id TEXT, last_digest TEXT, last_global_digest TEXT, last_stop_digest TEXT, phase TEXT, mid_turn_key TEXT, updated_at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS tier_cooldowns (tier TEXT PRIMARY KEY, until_epoch REAL NOT NULL, reason TEXT NOT NULL)",
                ] { try execUnlocked(handle, ddl) }
                for sql in [
                    "ALTER TABLE runs ADD COLUMN batch_id TEXT",
                    "ALTER TABLE runs ADD COLUMN delivery_state TEXT NOT NULL DEFAULT 'running'",
                ] { try? execUnlocked(handle, sql) }
                let cols = Set(queryUnlocked(handle, "PRAGMA table_info(runs)") { $0.text(1) })
                let notifiedExpr =
                    cols.contains("notified_stop")
                    ? "(notified_stop != 0 OR COALESCE(json_extract(payload_json, '$.notifiedStop'), 0) != 0)"
                    : "(COALESCE(json_extract(payload_json, '$.notifiedStop'), 0) != 0)"
                let harvestedBase =
                    "(COALESCE(json_extract(payload_json, '$.harvested'), 0) != 0 OR (json_extract(payload_json, '$.harvested') IS NULL AND (json_extract(payload_json, '$.harvestJSON') IS NOT NULL OR json_extract(payload_json, '$.savedTo') IS NOT NULL)))"
                let harvestedExpr = cols.contains("harvested") ? "(harvested != 0 OR \(harvestedBase))" : harvestedBase
                let caseExpr =
                    "CASE WHEN NOT json_valid(payload_json) THEN 'delivered' WHEN json_extract(payload_json, '$.deliveryState') IN ('pending_delivery', 'delivered') THEN json_extract(payload_json, '$.deliveryState') WHEN \(notifiedExpr) THEN 'delivered' WHEN COALESCE(json_extract(payload_json, '$.backgroundCompleted'), 0) != 0 THEN 'pending_delivery' WHEN strategy IN ('slot_git', 'slot_pack', 'slot_readonly') AND NOT \(harvestedExpr) THEN 'pending_delivery' WHEN json_valid(payload_json) AND COALESCE(json_extract(payload_json, '$.detach'), 0) != 0 AND json_extract(payload_json, '$.notifiedStop') = 0 AND json_extract(payload_json, '$.backgroundCompleted') IS NULL THEN 'pending_delivery' ELSE 'delivered' END"
                try execUnlocked(
                    handle,
                    "UPDATE runs SET delivery_state = (\(caseExpr)), payload_json = CASE WHEN json_valid(payload_json) AND json_extract(payload_json, '$.deliveryState') IS NULL THEN json_set(payload_json, '$.deliveryState', (\(caseExpr))) ELSE payload_json END WHERE status = 'done' AND (delivery_state NOT IN ('pending_delivery', 'delivered') OR (json_valid(payload_json) AND json_extract(payload_json, '$.deliveryState') IS NULL))"
                )
                for sql in [
                    "CREATE INDEX IF NOT EXISTS idx_runs_batch ON runs(batch_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_delivery ON runs(delivery_state, status, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_strategy ON runs(status, strategy, updated_at DESC)",
                    "ALTER TABLE session_sticky ADD COLUMN last_global_digest TEXT",
                    "ALTER TABLE session_sticky ADD COLUMN phase TEXT",
                    "ALTER TABLE session_sticky ADD COLUMN mid_turn_key TEXT",
                ] { try? execUnlocked(handle, sql) }
                try execUnlocked(handle, "PRAGMA user_version = \(Self.currentSchemaVersion)")
            }
            try execUnlocked(handle, "COMMIT")
        } catch {
            try? execUnlocked(handle, "ROLLBACK")
            throw error
        }
    }

    public static func sanitizedForPersistence(_ record: RunRecord) -> RunRecord {
        var safe = record
        if safe.status != .done && safe.deliveryState != .running { safe.deliveryState = .running }
        (safe.title, safe.roleLabel, safe.note) = (
            safe.title.map(Security.scrubSecrets), safe.roleLabel.map(Security.scrubSecrets),
            safe.note.map(Security.scrubSecrets)
        )
        let trimmedErr = safe.errorReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        safe.errorReason =
            (safe.status == .failed || (trimmedErr?.isEmpty == false))
            ? Security.scrubSecrets(
                FailureReasonSanitizer.sanitize(
                    safe.status == .failed ? safe.errorReason : trimmedErr, stage: safe.stage, runId: safe.runId,
                    slotId: safe.slotId, conversationId: safe.conversationId)) : nil
        (safe.approvalPrompt, safe.approvalButtons, safe.markdown, safe.steps) = (
            safe.approvalPrompt.map(Security.scrubSecrets), safe.approvalButtons.map(Security.scrubSecrets),
            safe.markdown.map(Security.scrubSecrets), safe.steps.map(Security.scrubSecrets)
        )
        (safe.verifyJSON, safe.reviewJSON, safe.harvestJSON, safe.queuedSpecJSON) = (
            safe.verifyJSON.map(Security.scrubSecrets), safe.reviewJSON.map(Security.scrubSecrets),
            safe.harvestJSON.map(Security.scrubSecrets), safe.queuedSpecJSON.map(Security.scrubSecrets)
        )
        return safe
    }

    private func writeRunUnlocked(_ handle: OpaquePointer, _ r: RunRecord) throws {
        try stepDoneUnlocked(
            handle,
            "INSERT INTO runs(run_id, conversation_id, session_id, batch_id, status, delivery_state, strategy, model, created_at, updated_at, payload_json) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(run_id) DO UPDATE SET conversation_id=excluded.conversation_id, session_id=excluded.session_id, batch_id=excluded.batch_id, status=excluded.status, delivery_state=excluded.delivery_state, strategy=excluded.strategy, model=excluded.model, updated_at=excluded.updated_at, payload_json=excluded.payload_json",
            [
                r.runId, r.conversationId, r.sessionId, r.batchId, r.status.rawValue, r.deliveryState.rawValue,
                r.strategy.rawValue, r.model, r.createdAt, r.updatedAt,
                String(decoding: try JSONEncoder().encode(r), as: UTF8.self),
            ])
    }

    public func upsertRun(_ record: RunRecord) throws {
        let safe = Self.sanitizedForPersistence(record)
        try withDB { handle in
            try writeRunUnlocked(handle, safe)
            tightenSidecarPermissions()
        }
    }

    /// Periodically prunes expired ledger rows without touching the filesystem inside the DB mutex.
    /// Managed sidebar conversations that have not yet been cleaned from Gemini.app's sidebar retain
    /// their whitelist identity for up to 30 days so deep-sidebar rows never become uncollectable orphans.
    /// Returns `nil` when the database cannot be queried or mutated so callers fail closed.
    @discardableResult
    public func pruneExpiredDatabaseRecords(now: Double = Date().timeIntervalSince1970) -> (
        prunedRunIds: [String], liveRunIds: Set<String>
    )? {
        let sevenDaysAgo = now - (7 * 86_400)
        let thirtyDaysAgo = now - (30 * 86_400)
        let outcome: (prunedRunIds: [String], liveRunIds: Set<String>)? = try? withTransaction { handle in
            let expiredCandidates: [RunRecord] = queryJSONUnlocked(
                handle,
                "SELECT payload_json FROM runs WHERE status IN ('done','failed','cancelled') AND updated_at < ?",
                [sevenDaysAgo]
            )
            var prunedIds: [String] = []
            for rec in expiredCandidates {
                let isManagedSidebar = !rec.isTemporary
                    && SidebarGCPlanner.isManagedSidebarConversationId(rec.conversationId)
                let stillNeedsSidebarGC = isManagedSidebar && rec.sidebarCleanedAt == nil
                if stillNeedsSidebarGC && rec.updatedAt >= thirtyDaysAgo { continue }
                try stepDoneUnlocked(handle, "DELETE FROM runs WHERE run_id = ?", [rec.runId])
                prunedIds.append(rec.runId)
            }
            for (sql, cutoff) in [
                ("DELETE FROM turn_intents WHERE expires_at < ?", now - 3600),
                ("DELETE FROM tier_cooldowns WHERE until_epoch < ?", now),
                ("DELETE FROM session_sticky WHERE updated_at < ?", sevenDaysAgo),
            ] { try stepDoneUnlocked(handle, sql, [cutoff]) }
            let liveIds = Set(queryUnlocked(handle, "SELECT run_id FROM runs") { $0.text(0) })
            return (prunedIds, liveIds)
        }
        if outcome != nil {
            _ = try? withDB { handle in
                _ = sqlite3_exec(handle, "PRAGMA wal_checkpoint(PASSIVE)", nil, nil, nil)
            }
        }
        return outcome
    }

    /// Prunes expired DB records and then removes orphan/expired `runs/<id>/` directories completely
    /// outside the SQLite mutex lock so background cleanup never stalls foreground reads or writes.
    /// Fails closed (deletes nothing) whenever `pruneExpiredDatabaseRecords` cannot verify live run IDs.
    @discardableResult
    public func pruneExpiredRunDirectories(
        runsRoot: URL? = nil,
        now: Double = Date().timeIntervalSince1970,
        protectedRunIds: Set<String> = [],
        isCancelled: @Sendable () -> Bool = { false }
    ) -> Int {
        guard !isCancelled() else { return 0 }
        let sevenDaysAgo = now - (7 * 86_400)
        guard let (_, liveIds) = pruneExpiredDatabaseRecords(now: now) else { return 0 }
        let runsDir = runsRoot ?? siblingStateDir.appendingPathComponent("runs", isDirectory: true)
        guard !isCancelled(), !Security.isSymlink(runsDir.path),
            let entries = try? FileManager.default.contentsOfDirectory(
                at: runsDir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]), !entries.isEmpty
        else { return 0 }
        let canonRoot = Security.canonicalizePath(runsDir.path)
        let prefix = canonRoot.hasSuffix("/") ? canonRoot : (canonRoot + "/")
        var removedCount = 0
        for entry in entries {
            if isCancelled() { break }
            let runId = entry.lastPathComponent
            guard !liveIds.contains(runId), !protectedRunIds.contains(runId), !Security.isSymlink(entry.path) else {
                continue
            }
            let canonEntry = Security.canonicalizePath(entry.path)
            guard canonEntry.hasPrefix(prefix), canonEntry != canonRoot else { continue }
            let vals = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            if vals?.isDirectory == true, let mtime = vals?.contentModificationDate?.timeIntervalSince1970,
                mtime < sevenDaysAgo
            {
                if (try? FileManager.default.removeItem(at: entry)) != nil {
                    removedCount += 1
                }
            }
        }
        return removedCount
    }
    @discardableResult
    public func mutateRun(_ runId: String, _ transform: (inout RunRecord) -> Void) throws -> RunRecord? {
        try withTransaction { handle in
            guard
                var rec: RunRecord = queryJSONUnlocked(
                    handle, "SELECT payload_json FROM runs WHERE run_id = ?", [runId]
                ).first
            else { return nil }
            transform(&rec)
            rec.updatedAt = Date().timeIntervalSince1970
            rec = Self.sanitizedForPersistence(rec)
            try writeRunUnlocked(handle, rec)
            return rec
        }
    }

    public func getRun(_ runId: String) -> RunRecord? {
        queryRuns("SELECT payload_json FROM runs WHERE run_id = ?", [runId]).first
    }

    public func findRun(byConversationId convId: String) -> RunRecord? {
        queryRuns("SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC LIMIT 1", [convId])
            .first
    }

    private func conversationRowsForCleanup(_ convId: String, requireLatestDone: Bool) -> [RunRecord]? {
        let t = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("pending-"), !t.hasPrefix("ephemeral-") else { return nil }
        return
            (try? withDB { handle -> [RunRecord]? in
                guard
                    queryIntUnlocked(
                        handle,
                        "SELECT COUNT(*) FROM runs WHERE conversation_id = ? "
                            + "AND status IN ('queued','running','needs_approval')",
                        [t]) == 0
                else { return nil }
                let rows: [RunRecord] = queryJSONUnlocked(
                    handle,
                    "SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC, rowid DESC", [t])
                guard !rows.isEmpty else { return nil }
                return requireLatestDone ? (rows.first?.status == .done ? rows : nil) : rows
            }) ?? nil
    }

    public func isManagedCompletedConversation(_ convId: String) -> Bool {
        conversationRowsForCleanup(convId, requireLatestDone: true)?.first.map { !$0.isTemporary } ?? false
    }

    public func isManagedAutoDeletableAskConversation(_ convId: String) -> Bool {
        conversationRowsForCleanup(convId, requireLatestDone: true)?.allSatisfy {
            !$0.isTemporary && $0.mode == .ask && !$0.strategy.usesSlot && $0.strategy != .askImage
        } ?? false
    }

    public func isManagedConversationSafeForGC(_ convId: String) -> Bool {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SidebarGCPlanner.isManagedSidebarConversationId(clean) else { return false }
        guard let rows = conversationRowsForCleanup(clean, requireLatestDone: false) else { return false }
        return rows.allSatisfy {
            !$0.isTemporary && $0.status.isTerminal
                && !($0.status == .done && $0.deliveryState == .pendingDelivery)
        }
    }

    public func listAllManagedSidebarRuns(limit: Int = 10_000) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE conversation_id GLOB 'c_*' "
                + "ORDER BY updated_at DESC, rowid DESC LIMIT ?",
            [max(1, limit)])
    }

    /// Fast indexed column-only query for all known `c_*` conversation IDs without decoding `payload_json`.
    public func allKnownManagedConversationIds(excludingRunId: String? = nil) -> Set<String> {
        let rows: [String] =
            (try? withDB { handle in
                if let exclude = excludingRunId, !exclude.isEmpty {
                    return queryUnlocked(
                        handle,
                        "SELECT DISTINCT conversation_id FROM runs WHERE conversation_id GLOB 'c_*' AND run_id != ?",
                        [exclude]
                    ) { $0.text(0) }
                }
                return queryUnlocked(
                    handle,
                    "SELECT DISTINCT conversation_id FROM runs WHERE conversation_id GLOB 'c_*'"
                ) { $0.text(0) }
            }) ?? []
        return Set(rows)
    }

    public func listActiveImageRuns() -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE status = 'running' AND strategy = 'ask_image' "
                + "ORDER BY updated_at DESC, rowid DESC")
    }

    @discardableResult
    public func markConversationSidebarCleaned(
        _ convId: String, state: String, at timestamp: Double = Date().timeIntervalSince1970
    ) -> Int {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SidebarGCPlanner.isManagedSidebarConversationId(clean) else { return 0 }
        return (try? withTransaction { handle in
            let rows: [RunRecord] = queryJSONUnlocked(
                handle, "SELECT payload_json FROM runs WHERE conversation_id = ?", [clean])
            var updated = 0
            for var rec in rows {
                guard rec.status.isTerminal else { continue }
                rec.sidebarCleanedAt = timestamp
                rec.sidebarCleanupState = state
                try writeRunUnlocked(handle, Self.sanitizedForPersistence(rec))
                updated += 1
            }
            return updated
        }) ?? 0
    }

    public func managedUnreadClearableUpdatedAt(_ convId: String) -> Double? {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-"), !clean.hasPrefix("ephemeral-") else { return nil }
        return
            (try? withDB { handle -> Double? in
                let hasActive = queryIntUnlocked(
                    handle,
                    "SELECT 1 FROM runs WHERE conversation_id = ? AND status IN ('queued','running','needs_approval') LIMIT 1",
                    [clean])
                guard hasActive == 0 else { return nil }
                let latest: RunRecord? = queryJSONUnlocked(
                    handle,
                    "SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC, rowid DESC LIMIT 1",
                    [clean]
                ).first
                guard let latest, !latest.isTemporary, latest.status.isTerminal else { return nil }
                return latest.updatedAt
            }) ?? nil
    }

    public func findRuns(byBatchId batchId: String) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE batch_id = ? ORDER BY created_at ASC, rowid ASC LIMIT 32", [batchId])
    }

    public func queuedRunCount() -> Int { queryInt("SELECT COUNT(*) FROM runs WHERE status = 'queued'") }

    public func hasAnyActiveRuns() -> Bool {
        queryInt("SELECT COUNT(*) FROM runs WHERE status IN ('queued','running','needs_approval')") > 0
    }

    public func hasPendingApprovalRuns() -> Bool {
        queryInt("SELECT 1 FROM runs WHERE status = 'needs_approval' LIMIT 1") > 0
    }

    public func listQueuedRuns(limit: Int = 50, sessionId: String? = nil) -> [RunRecord] {
        let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (sid?.isEmpty == false)
            ? queryRuns(
                "SELECT payload_json FROM runs WHERE status = 'queued' AND session_id = ? ORDER BY created_at ASC, rowid ASC LIMIT ?",
                [sid!, max(1, limit)])
            : queryRuns(
                "SELECT payload_json FROM runs WHERE status = 'queued' ORDER BY created_at ASC, rowid ASC LIMIT ?",
                [max(1, limit)])
    }

    public func listStaleRunningAskRuns(olderThanCutoff cutoffEpoch: Double, limit: Int = 100) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE status = 'running' AND strategy IN ('ask', 'ask_image') "
                + "AND updated_at <= ? ORDER BY updated_at ASC LIMIT ?",
            [cutoffEpoch, max(1, limit)])
    }

    public func hasRecentRun(sessionId: String, sinceEpoch: Double) -> Bool {
        queryInt(
            "SELECT COUNT(*) FROM runs WHERE session_id = ? AND (status IN ('queued','running','needs_approval') OR updated_at >= ?) LIMIT 1",
            [sessionId, sinceEpoch]) > 0
    }

    public func listRuns(limit: Int = 50, activeOnly: Bool = false, sessionId: String? = nil) -> [RunRecord] {
        let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSid = (sid?.isEmpty == false)
        let clauses = [
            hasSid ? "session_id = ?" : "", activeOnly ? "status IN ('queued','running','needs_approval')" : "",
        ].filter { !$0.isEmpty }
        return queryRuns(
            "SELECT payload_json FROM runs\(clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")) ORDER BY updated_at DESC LIMIT ?",
            hasSid ? [sid!, max(1, limit)] : [max(1, limit)])
    }

    private func queryScopedStatusRuns(
        status: String, extra: String = "", sessionId: String?, includeNull: Bool, since: Double, limit: Int
    ) -> [RunRecord] {
        if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty, sid != "default" {
            return queryRuns(
                "SELECT payload_json FROM runs WHERE status = ?\(extra) AND updated_at >= ? AND \(includeNull ? "(session_id = ? OR session_id IS NULL)" : "session_id = ?") ORDER BY updated_at DESC LIMIT ?",
                [status, since, sid, max(1, limit)])
        }
        return queryRuns(
            "SELECT payload_json FROM runs WHERE status = ?\(extra) AND updated_at >= ? ORDER BY updated_at DESC LIMIT ?",
            [status, since, max(1, limit)])
    }

    public func listPendingDeliveryRuns(
        sessionId: String? = nil, includeUnscopedNullSession: Bool = false, sinceEpoch: Double = 0, limit: Int = 12
    ) -> [RunRecord] {
        queryScopedStatusRuns(
            status: "done", extra: " AND delivery_state = 'pending_delivery'", sessionId: sessionId,
            includeNull: includeUnscopedNullSession, since: sinceEpoch, limit: limit)
    }

    public func pendingAttentionRuns(
        sessionId: String? = nil, includeUnscopedNullSession: Bool = false,
        sinceEpoch: Double = Date().timeIntervalSince1970 - 86_400, limit: Int = 12
    ) -> (approvalRuns: [RunRecord], pendingDeliveryRuns: [RunRecord]) {
        (
            queryScopedStatusRuns(
                status: "needs_approval", sessionId: sessionId, includeNull: includeUnscopedNullSession,
                since: sinceEpoch, limit: limit),
            listPendingDeliveryRuns(
                sessionId: sessionId, includeUnscopedNullSession: includeUnscopedNullSession, sinceEpoch: sinceEpoch,
                limit: limit)
        )
    }

    public func summary(limit: Int = 20, sessionId: String? = nil) -> LedgerSummary {
        let scoped = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effSid: String? = (scoped?.isEmpty == false) ? scoped : nil
        let (recent, whereScope, sidParams) = (
            listRuns(limit: limit, activeOnly: false, sessionId: effSid), effSid != nil ? " WHERE session_id = ?" : "",
            effSid.map { [$0 as any SQLBindable] } ?? []
        )
        let stats: (Int, Int, Int, Int, [RunRecord]) =
            (try? withDB { handle in
                let c =
                    queryUnlocked(
                        handle,
                        "SELECT COUNT(*), COALESCE(SUM(CASE WHEN status='queued' THEN 1 ELSE 0 END),0), COALESCE(SUM(CASE WHEN status='running' THEN 1 ELSE 0 END),0), COALESCE(SUM(CASE WHEN status='done' AND delivery_state='pending_delivery' THEN 1 ELSE 0 END),0) FROM runs\(whereScope)",
                        sidParams
                    ) { ($0.int(0), $0.int(1), $0.int(2), $0.int(3)) }.first ?? (0, 0, 0, 0)
                return (
                    c.0, c.1, c.2, c.3,
                    queryJSONUnlocked(
                        handle,
                        effSid != nil
                            ? "SELECT payload_json FROM runs WHERE session_id = ? AND status = 'needs_approval' ORDER BY updated_at DESC LIMIT 20"
                            : "SELECT payload_json FROM runs WHERE status = 'needs_approval' ORDER BY updated_at DESC LIMIT 20",
                        sidParams)
                )
            }) ?? (recent.count, 0, 0, 0, [])
        return LedgerSummary(
            totalRuns: stats.0, queuedRuns: stats.1, runningRuns: stats.2, needsApprovalRuns: stats.4.count,
            pendingDeliveryRuns: stats.3, recentRuns: recent, approvalRuns: stats.4)
    }

    public func quickAttentionSummary(sessionId: String?, now: Double = Date().timeIntervalSince1970)
        -> QuickAttentionSummary
    {
        (try? withDB { handle in
            let hasScope = (sessionId?.isEmpty == false && sessionId != "default")
            let nullCutoff = now - 86_400
            let clause =
                hasScope
                ? " AND (session_id = ? OR (session_id IS NULL AND updated_at >= ?))"
                : " AND (session_id IS NOT NULL OR updated_at >= ?)"
            let params: [any SQLBindable] =
                (hasScope && sessionId != nil) ? [sessionId!, nullCutoff] : [nullCutoff]
            return QuickAttentionSummary(
                approvalRuns: queryJSONUnlocked(
                    handle,
                    "SELECT payload_json FROM runs WHERE status = 'needs_approval'\(clause) ORDER BY updated_at DESC LIMIT 5",
                    params),
                pendingDeliveryRuns: queryIntUnlocked(
                    handle,
                    "SELECT COUNT(*) FROM runs WHERE status = 'done' AND delivery_state = 'pending_delivery'\(clause)",
                    params),
                pendingDeliveryRunIds: queryUnlocked(
                    handle,
                    "SELECT run_id FROM runs WHERE status = 'done' AND delivery_state = 'pending_delivery'\(clause) ORDER BY updated_at DESC LIMIT 5",
                    params
                ) { $0.text(0) })
        }) ?? QuickAttentionSummary(approvalRuns: [], pendingDeliveryRuns: 0)
    }

    public func runningSlotRuns(sessionId: String?) -> [RunRecord] {
        guard let sessionId, !sessionId.isEmpty, sessionId != "default" else { return [] }
        return queryRuns(
            "SELECT payload_json FROM runs WHERE session_id = ? AND status = 'running' AND strategy IN ('slot_git','slot_pack','slot_readonly') ORDER BY updated_at DESC LIMIT 12",
            [sessionId])
    }

    public func recentSessionRuns(
        sessionId: String, sinceEpoch: Double = Date().timeIntervalSince1970 - 2700, limit: Int = 24
    ) -> [RunRecord] {
        guard !sessionId.isEmpty, sessionId != "default" else { return [] }
        return queryRuns(
            "SELECT payload_json FROM runs WHERE session_id = ? AND (updated_at >= ? OR created_at >= ?) ORDER BY updated_at DESC LIMIT ?",
            [sessionId, sinceEpoch, sinceEpoch, max(1, limit)])
    }

    public func activeRunningAndQueuedCounts() -> (running: Int, queued: Int) {
        (try? withDB {
            queryUnlocked(
                $0,
                "SELECT COALESCE(SUM(CASE WHEN status='running' THEN 1 ELSE 0 END),0), COALESCE(SUM(CASE WHEN status='queued' THEN 1 ELSE 0 END),0) FROM runs WHERE status IN ('running','queued')"
            ) { ($0.int(0), $0.int(1)) }.first ?? (0, 0)
        }) ?? (0, 0)
    }

    public func listActiveSlotRuns(limit: Int = 24) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE status='running' AND strategy IN ('slot_git','slot_pack','slot_readonly') ORDER BY updated_at ASC LIMIT ?",
            [max(1, limit)])
    }

    public func loadAllSlots() -> [SlotLeaseRecord] {
        (try? withDB { queryJSONUnlocked($0, "SELECT payload_json FROM slot_leases ORDER BY slot_id ASC") }) ?? []
    }
    private static let slotUpsertSQL =
        "INSERT INTO slot_leases(slot_id, status, lease_id, run_id, updated_at, payload_json) VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(slot_id) DO UPDATE SET status=excluded.status, lease_id=excluded.lease_id, run_id=excluded.run_id, updated_at=excluded.updated_at, payload_json=excluded.payload_json"
    public func saveSlot(_ rec: SlotLeaseRecord) throws {
        try writeStep(
            Self.slotUpsertSQL,
            [
                rec.slotId, rec.status, rec.leaseId, rec.runId, Date().timeIntervalSince1970,
                String(decoding: try JSONEncoder().encode(rec), as: UTF8.self),
            ])
    }

    public func withSlotTransaction<T>(_ body: (inout [String: SlotLeaseRecord]) throws -> T) throws -> T {
        try withTransaction { handle in
            let rows: [SlotLeaseRecord] = queryJSONUnlocked(handle, "SELECT payload_json FROM slot_leases")
            var map = Dictionary(uniqueKeysWithValues: rows.map { ($0.slotId, $0) })
            let initialKeys = Set(map.keys)
            let result = try body(&map)
            let now = Date().timeIntervalSince1970
            for removed in initialKeys.subtracting(map.keys) {
                try stepDoneUnlocked(handle, "DELETE FROM slot_leases WHERE slot_id = ?", [removed])
            }
            for (_, rec) in map {
                try stepDoneUnlocked(
                    handle, Self.slotUpsertSQL,
                    [
                        rec.slotId, rec.status, rec.leaseId, rec.runId, now,
                        String(decoding: try JSONEncoder().encode(rec), as: UTF8.self),
                    ])
            }
            return result
        }
    }

    public func upsertTurnIntent(_ i: TurnIntentRecord) throws {
        try writeStep(
            "INSERT INTO turn_intents(conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at) VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(conversation_id) DO UPDATE SET allow_downgrade=excluded.allow_downgrade, explicit_model=excluded.explicit_model, explicit_level=excluded.explicit_level, updated_at=excluded.updated_at, expires_at=excluded.expires_at",
            [i.conversationId, i.allowDowngrade, i.explicitModel, i.explicitLevel, i.updatedAt, i.expiresAt])
    }

    public func latestActiveTurnIntent(conversationId: String? = nil, now: Double = Date().timeIntervalSince1970)
        -> TurnIntentRecord?
    {
        let hp = HookStateStore.load(stateDir: siblingStateDir).turnIntents
        let h =
            conversationId.flatMap { cid in hp[cid].flatMap { $0.expiresAt >= now ? $0 : nil } }
            ?? (conversationId == nil
                ? hp.values.filter { $0.expiresAt >= now }.max(by: { $0.updatedAt < $1.updatedAt }) : nil)
        let sql =
            conversationId != nil
            ? "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE conversation_id = ? AND expires_at >= ? LIMIT 1"
            : "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE expires_at >= ? ORDER BY updated_at DESC LIMIT 1"
        let d: TurnIntentRecord? =
            (try? withDB {
                queryUnlocked($0, sql, conversationId.map { [$0, now] } ?? [now]) {
                    TurnIntentRecord(
                        conversationId: $0.text(0) ?? "", allowDowngrade: $0.bool(1), explicitModel: $0.text(2),
                        explicitLevel: $0.text(3), updatedAt: $0.double(4), expiresAt: $0.double(5))
                }.first
            }) ?? nil
        return (h != nil && d != nil) ? (h!.updatedAt >= d!.updatedAt ? h : d) : (h ?? d)
    }

    public func latestActiveHumanConversationId(
        withinSeconds: Double = 1800, now: Double = Date().timeIntervalSince1970
    ) -> String? {
        let cutoff = now - max(60, withinSeconds)
        let h = HookStateStore.load(stateDir: siblingStateDir).turnIntents.values.filter {
            $0.updatedAt >= cutoff && $0.conversationId != "default" && !$0.conversationId.isEmpty
        }.max(by: { $0.updatedAt < $1.updatedAt })
        let d: (id: String, updatedAt: Double)? =
            (try? withDB {
                queryUnlocked(
                    $0,
                    "SELECT conversation_id, updated_at FROM turn_intents WHERE updated_at >= ? AND conversation_id != 'default' AND length(conversation_id) > 0 ORDER BY updated_at DESC LIMIT 1",
                    [cutoff]
                ) { r in r.text(0).map { ($0, r.double(1)) } }.first
            }) ?? nil
        return (h != nil && d != nil)
            ? (h!.updatedAt >= d!.updatedAt ? h!.conversationId : d!.id) : (h?.conversationId ?? d?.id)
    }

    public func getStickySession(_ conversationId: String) -> SessionStickyRecord? {
        let h = HookStateStore.load(stateDir: siblingStateDir).stickySessions[conversationId]
        let d: SessionStickyRecord? =
            (try? withDB {
                queryUnlocked(
                    $0,
                    "SELECT conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, last_global_digest, last_stop_digest, phase, mid_turn_key, updated_at FROM session_sticky WHERE conversation_id = ? LIMIT 1",
                    [conversationId]
                ) {
                    SessionStickyRecord(
                        conversationId: $0.text(0) ?? conversationId, stickyActive: $0.bool(1), lastRunId: $0.text(2),
                        lastSlotId: $0.text(3), lastDigest: $0.text(4), lastGlobalDigest: $0.text(5),
                        lastStopDigest: $0.text(6), phase: $0.text(7), midTurnKey: $0.text(8), updatedAt: $0.double(9))
                }.first
            }) ?? nil
        guard let h, let d else { return h ?? d }
        let nb = d.updatedAt > h.updatedAt
        return SessionStickyRecord(
            conversationId: conversationId, stickyActive: nb ? d.stickyActive : h.stickyActive,
            lastRunId: nb ? (d.lastRunId ?? h.lastRunId) : (h.lastRunId ?? d.lastRunId),
            lastSlotId: nb ? (d.lastSlotId ?? h.lastSlotId) : (h.lastSlotId ?? d.lastSlotId),
            lastDigest: h.lastDigest ?? d.lastDigest, lastGlobalDigest: nb ? d.lastGlobalDigest : h.lastGlobalDigest,
            lastStopDigest: h.lastStopDigest ?? d.lastStopDigest,
            phase: nb ? (d.phase ?? h.phase) : (h.phase ?? d.phase), midTurnKey: h.midTurnKey ?? d.midTurnKey,
            updatedAt: max(h.updatedAt, d.updatedAt))
    }

    public func upsertStickySession(_ r: SessionStickyRecord) throws {
        try writeStep(
            "INSERT INTO session_sticky(conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, last_global_digest, last_stop_digest, phase, mid_turn_key, updated_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(conversation_id) DO UPDATE SET sticky_active=excluded.sticky_active, last_run_id=excluded.last_run_id, last_slot_id=excluded.last_slot_id, last_digest=excluded.last_digest, last_global_digest=excluded.last_global_digest, last_stop_digest=excluded.last_stop_digest, phase=excluded.phase, mid_turn_key=excluded.mid_turn_key, updated_at=excluded.updated_at",
            [
                r.conversationId, r.stickyActive, r.lastRunId, r.lastSlotId, r.lastDigest, r.lastGlobalDigest,
                r.lastStopDigest, r.phase, r.midTurnKey, r.updatedAt,
            ])
    }

    public func setTierCooldown(tier: String, durationSeconds: Double, reason: String) {
        try? writeStep(
            "INSERT INTO tier_cooldowns(tier, until_epoch, reason) VALUES(?, ?, ?) ON CONFLICT(tier) DO UPDATE SET until_epoch=excluded.until_epoch, reason=excluded.reason",
            [tier.lowercased(), Date().timeIntervalSince1970 + max(1, durationSeconds), Security.scrubSecrets(reason)])
    }

    public func isTierCoolingDown(_ tier: String, now: Double = Date().timeIntervalSince1970) -> Bool {
        ((try? withDB {
            queryUnlocked($0, "SELECT until_epoch FROM tier_cooldowns WHERE tier = ? LIMIT 1", [tier.lowercased()]) {
                $0.double(0)
            }.first
        }) ?? nil).map { $0 > now } ?? false
    }

    public func activeCooldowns(now: Double = Date().timeIntervalSince1970) -> [String: String] {
        (try? withDB {
            Dictionary(
                uniqueKeysWithValues: queryUnlocked(
                    $0, "SELECT tier, reason FROM tier_cooldowns WHERE until_epoch > ?", [now]
                ) { r in (r.text(0) != nil && r.text(1) != nil) ? (r.text(0)!, r.text(1)!) : nil })
        }) ?? [:]
    }
}
