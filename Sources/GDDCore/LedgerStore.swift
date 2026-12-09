import Darwin
import Foundation
import SQLite3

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

/// Single authoritative delivery lifecycle state replacing V4's 3 conflicting completion booleans.
public enum DeliveryState: String, Codable, Sendable, Equatable {
    case running = "running"
    case pendingDelivery = "pending_delivery"
    case delivered = "delivered"
}

public enum RunStrategyKind: String, Codable, Sendable, Equatable {
    case ephemeralAsk = "ask"
    case slotGit = "slot_git"
    case slotPack = "slot_pack"
    case slotReadOnly = "slot_readonly"
    case apiMedia = "api"

    public var usesSlot: Bool { self == .slotGit || self == .slotPack || self == .slotReadOnly }
}

public struct QueuedTaskSpec: Codable, Sendable, Equatable {
    public var prompt: String
    public var files: [ContextFileSpec]
    public var repoDir, sourceRepo, diff: String?
    public var slotMode, verifyProfile: String
    public var reviewGate: Bool
    public var roleLabel: String?
    public var attachDiff: Bool
    public var model: String
    public var mode: GeminiMode
    public var strategy: RunStrategyKind
    public var outputFile, note, restoreSnapshotPath: String?

    public init(
        prompt: String, files: [ContextFileSpec] = [], repoDir: String? = nil, sourceRepo: String? = nil,
        diff: String? = nil, slotMode: String = "pack", verifyProfile: String = "none", reviewGate: Bool = false,
        roleLabel: String? = nil, attachDiff: Bool = false, model: String = "carbon", mode: GeminiMode = .task,
        strategy: RunStrategyKind = .slotPack, outputFile: String? = nil, note: String? = nil, restoreSnapshotPath: String? = nil
    ) {
        self.prompt = prompt; self.files = files; self.repoDir = repoDir; self.sourceRepo = sourceRepo
        self.diff = diff; self.slotMode = slotMode; self.verifyProfile = verifyProfile; self.reviewGate = reviewGate
        self.roleLabel = roleLabel; self.attachDiff = attachDiff; self.model = model; self.mode = mode
        self.strategy = strategy; self.outputFile = outputFile; self.note = note; self.restoreSnapshotPath = restoreSnapshotPath
    }
}

public struct RunRecord: Codable, Sendable, Equatable {
    public var runId: String
    public var conversationId: String
    public var sessionId, batchId, batchOutputFile, title, roleLabel: String?
    public var mode: GeminiMode
    public var strategy: RunStrategyKind
    public var model: String
    public var level: String?
    public var status: RunStatus
    public var deliveryState: DeliveryState
    public var stage: String
    public var reworkCount, maxRework: Int
    public var reviewGate, detach, keepHistory, isTemporary: Bool
    public var slotId, leaseId, branch, baseCommit, folder, sourceRepo, workDir, outputFile, savedTo: String?
    public var runNonce: String
    public var approvalPrompt: String?
    public var approvalButtons: [String]
    public var markdown: String?
    public var steps: [String]
    public var errorReason, note, requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON: String?
    public var createdAt, updatedAt, elapsedSeconds: Double
    public var queuedSpecJSON: String?
    public var autoResumeCount, maxAutoResume: Int
    public var partialSnapshotPath: String?
    public var lastProgressAt: Double?
    public var ownerClientKind: String?
    public var ownerClientPID: Int32?
    public var ignoredDomDoneCount: Int

    public var conversationRef: ConversationRef {
        ConversationRef(id: conversationId, title: title, isTemporary: isTemporary)
    }

    public init(
        runId: String = "job-\(UUID().uuidString.prefix(12).lowercased())",
        conversationId: String = "",
        sessionId: String? = nil,
        batchId: String? = nil,
        batchOutputFile: String? = nil,
        title: String? = nil,
        roleLabel: String? = nil,
        mode: GeminiMode = .ask,
        strategy: RunStrategyKind = .ephemeralAsk,
        model: String = "carbon",
        level: String? = nil,
        status: RunStatus = .running,
        deliveryState: DeliveryState? = nil,
        stage: String = "primary",
        reworkCount: Int = 0,
        maxRework: Int = 1,
        reviewGate: Bool = false,
        detach: Bool = false,
        keepHistory: Bool = false,
        isTemporary: Bool = true,
        slotId: String? = nil,
        leaseId: String? = nil,
        branch: String? = nil,
        baseCommit: String? = nil,
        folder: String? = nil,
        sourceRepo: String? = nil,
        workDir: String? = nil,
        outputFile: String? = nil,
        savedTo: String? = nil,
        runNonce: String = UUID().uuidString.lowercased(),
        approvalPrompt: String? = nil,
        approvalButtons: [String] = [],
        markdown: String? = nil,
        steps: [String] = [],
        errorReason: String? = nil,
        note: String? = nil,
        requestedVerifyProfile: String? = nil,
        verifyJSON: String? = nil,
        reviewJSON: String? = nil,
        harvestJSON: String? = nil,
        createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970,
        elapsedSeconds: Double = 0,
        queuedSpecJSON: String? = nil,
        autoResumeCount: Int = 0,
        maxAutoResume: Int = 2,
        partialSnapshotPath: String? = nil,
        lastProgressAt: Double? = nil,
        ownerClientKind: String? = nil,
        ownerClientPID: Int32? = nil,
        ignoredDomDoneCount: Int = 0
    ) {
        self.runId = runId; self.conversationId = conversationId; self.sessionId = sessionId
        self.batchId = batchId; self.batchOutputFile = batchOutputFile
        self.title = title; self.roleLabel = roleLabel; self.mode = mode; self.strategy = strategy
        self.model = model; self.level = level; self.status = status
        self.deliveryState = deliveryState ?? (status == .done ? .pendingDelivery : .running)
        self.stage = stage; self.reworkCount = reworkCount; self.maxRework = maxRework
        self.reviewGate = reviewGate; self.detach = detach; self.keepHistory = keepHistory; self.isTemporary = isTemporary
        self.slotId = slotId; self.leaseId = leaseId; self.branch = branch; self.baseCommit = baseCommit; self.folder = folder
        self.sourceRepo = sourceRepo; self.workDir = workDir; self.outputFile = outputFile; self.savedTo = savedTo
        self.runNonce = runNonce; self.approvalPrompt = approvalPrompt; self.approvalButtons = approvalButtons
        self.markdown = markdown; self.steps = steps; self.errorReason = errorReason; self.note = note
        self.requestedVerifyProfile = requestedVerifyProfile; self.verifyJSON = verifyJSON
        self.reviewJSON = reviewJSON; self.harvestJSON = harvestJSON
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.elapsedSeconds = elapsedSeconds
        self.queuedSpecJSON = queuedSpecJSON; self.autoResumeCount = autoResumeCount; self.maxAutoResume = maxAutoResume
        self.partialSnapshotPath = partialSnapshotPath; self.lastProgressAt = lastProgressAt
        self.ownerClientKind = ownerClientKind; self.ownerClientPID = ownerClientPID
        self.ignoredDomDoneCount = ignoredDomDoneCount
    }

    enum CodingKeys: String, CodingKey {
        case runId, conversationId, sessionId, batchId, batchOutputFile, title, roleLabel
        case mode, strategy, model, level, status, deliveryState, stage, reworkCount, maxRework, reviewGate
        case detach, keepHistory, isTemporary, slotId, leaseId, branch, baseCommit, folder, sourceRepo
        case workDir, outputFile, savedTo, runNonce, approvalPrompt, approvalButtons, markdown
        case steps, errorReason, note, requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON
        case createdAt, updatedAt, elapsedSeconds
        case queuedSpecJSON, autoResumeCount, maxAutoResume, partialSnapshotPath, lastProgressAt
        case ownerClientKind, ownerClientPID, ignoredDomDoneCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.runId = try c.decode(String.self, forKey: .runId)
        self.conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId) ?? ""
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        self.batchId = try c.decodeIfPresent(String.self, forKey: .batchId)
        self.batchOutputFile = try c.decodeIfPresent(String.self, forKey: .batchOutputFile)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.roleLabel = try c.decodeIfPresent(String.self, forKey: .roleLabel)
        self.mode = try c.decodeIfPresent(GeminiMode.self, forKey: .mode) ?? .ask
        self.strategy = try c.decodeIfPresent(RunStrategyKind.self, forKey: .strategy) ?? .ephemeralAsk
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? "carbon"
        self.level = try c.decodeIfPresent(String.self, forKey: .level)
        let decodedStatus = try c.decodeIfPresent(RunStatus.self, forKey: .status) ?? .running
        self.status = decodedStatus
        self.stage = try c.decodeIfPresent(String.self, forKey: .stage) ?? "primary"
        self.reworkCount = try c.decodeIfPresent(Int.self, forKey: .reworkCount) ?? 0
        self.maxRework = try c.decodeIfPresent(Int.self, forKey: .maxRework) ?? 1
        self.reviewGate = try c.decodeIfPresent(Bool.self, forKey: .reviewGate) ?? false
        self.detach = try c.decodeIfPresent(Bool.self, forKey: .detach) ?? false
        self.keepHistory = try c.decodeIfPresent(Bool.self, forKey: .keepHistory) ?? false
        self.isTemporary = try c.decodeIfPresent(Bool.self, forKey: .isTemporary) ?? true
        self.slotId = try c.decodeIfPresent(String.self, forKey: .slotId)
        self.leaseId = try c.decodeIfPresent(String.self, forKey: .leaseId)
        self.branch = try c.decodeIfPresent(String.self, forKey: .branch)
        self.baseCommit = try c.decodeIfPresent(String.self, forKey: .baseCommit)
        self.folder = try c.decodeIfPresent(String.self, forKey: .folder)
        self.sourceRepo = try c.decodeIfPresent(String.self, forKey: .sourceRepo)
        self.workDir = try c.decodeIfPresent(String.self, forKey: .workDir)
        self.outputFile = try c.decodeIfPresent(String.self, forKey: .outputFile)
        self.savedTo = try c.decodeIfPresent(String.self, forKey: .savedTo)
        self.runNonce = try c.decodeIfPresent(String.self, forKey: .runNonce) ?? UUID().uuidString.lowercased()
        self.approvalPrompt = try c.decodeIfPresent(String.self, forKey: .approvalPrompt)
        self.approvalButtons = try c.decodeIfPresent([String].self, forKey: .approvalButtons) ?? []
        self.markdown = try c.decodeIfPresent(String.self, forKey: .markdown)
        self.steps = try c.decodeIfPresent([String].self, forKey: .steps) ?? []
        self.errorReason = try c.decodeIfPresent(String.self, forKey: .errorReason)
        self.note = try c.decodeIfPresent(String.self, forKey: .note)
        self.requestedVerifyProfile = try c.decodeIfPresent(String.self, forKey: .requestedVerifyProfile)
        self.verifyJSON = try c.decodeIfPresent(String.self, forKey: .verifyJSON)
        self.reviewJSON = try c.decodeIfPresent(String.self, forKey: .reviewJSON)
        let decodedHarvestJSON = try c.decodeIfPresent(String.self, forKey: .harvestJSON)
        self.harvestJSON = decodedHarvestJSON
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        self.elapsedSeconds = try c.decodeIfPresent(Double.self, forKey: .elapsedSeconds) ?? 0
        self.queuedSpecJSON = try c.decodeIfPresent(String.self, forKey: .queuedSpecJSON)
        self.autoResumeCount = try c.decodeIfPresent(Int.self, forKey: .autoResumeCount) ?? 0
        self.maxAutoResume = try c.decodeIfPresent(Int.self, forKey: .maxAutoResume) ?? 2
        self.partialSnapshotPath = try c.decodeIfPresent(String.self, forKey: .partialSnapshotPath)
        self.lastProgressAt = try c.decodeIfPresent(Double.self, forKey: .lastProgressAt)
        self.ownerClientKind = try c.decodeIfPresent(String.self, forKey: .ownerClientKind)
        self.ownerClientPID = try c.decodeIfPresent(Int32.self, forKey: .ownerClientPID)
        self.ignoredDomDoneCount = try c.decodeIfPresent(Int.self, forKey: .ignoredDomDoneCount) ?? 0

        enum LegacyCodingKeys: String, CodingKey {
            case backgroundCompleted, notifiedStop, harvested
        }
        if let explicitDelivery = try c.decodeIfPresent(DeliveryState.self, forKey: .deliveryState) {
            self.deliveryState = decodedStatus == .done ? explicitDelivery : .running
        } else if decodedStatus != .done {
            self.deliveryState = .running
        } else {
            let legacy = try? decoder.container(keyedBy: LegacyCodingKeys.self)
            let notifiedStop = (try? legacy?.decodeIfPresent(Bool.self, forKey: .notifiedStop)) ?? nil
            let backgroundCompleted = (try? legacy?.decodeIfPresent(Bool.self, forKey: .backgroundCompleted)) ?? nil
            let harvested = (try? legacy?.decodeIfPresent(Bool.self, forKey: .harvested)) ?? nil
            if notifiedStop == true {
                self.deliveryState = .delivered
            } else if backgroundCompleted == true {
                self.deliveryState = .pendingDelivery
            } else if self.strategy.usesSlot {
                if let harvested {
                    self.deliveryState = harvested ? .delivered : .pendingDelivery
                } else {
                    self.deliveryState = (decodedHarvestJSON == nil && self.savedTo == nil) ? .pendingDelivery : .delivered
                }
            } else if notifiedStop == false && self.detach && backgroundCompleted == nil {
                self.deliveryState = .pendingDelivery
            } else {
                self.deliveryState = .delivered
            }
        }
    }
}

public struct SlotLeaseRecord: Codable, Sendable, Equatable {
    public var slotId, path: String
    public var inode: UInt64?
    public var status: String // idle | acquiring | leased | completed | releasing
    public var leaseId, mode, owner, runId, convId, sourceRepo, baseRef, baseCommit, branch, workDir: String?
    public var acquiredAt, expiresAt: Double?

    public func isExpired(at now: Double = Date().timeIntervalSince1970) -> Bool {
        status != "idle" && expiresAt.map { $0 <= now } ?? false
    }

    public func effectiveState(at now: Double = Date().timeIntervalSince1970) -> String {
        status == "idle" ? "idle" : (isExpired(at: now) ? "expired" : "busy")
    }
}

public struct TurnIntentRecord: Codable, Sendable, Equatable {
    public var conversationId: String
    public var allowDowngrade: Bool
    public var explicitModel, explicitLevel: String?
    public var updatedAt, expiresAt: Double

    public init(conversationId: String, allowDowngrade: Bool, explicitModel: String? = nil, explicitLevel: String? = nil, updatedAt: Double, expiresAt: Double) {
        self.conversationId = conversationId; self.allowDowngrade = allowDowngrade
        self.explicitModel = explicitModel; self.explicitLevel = explicitLevel
        self.updatedAt = updatedAt; self.expiresAt = expiresAt
    }
}

public struct SessionStickyRecord: Codable, Sendable, Equatable {
    public var conversationId: String
    public var stickyActive: Bool
    public var lastRunId, lastSlotId, lastDigest, lastGlobalDigest, lastStopDigest, phase, midTurnKey: String?
    public var updatedAt: Double

    public init(
        conversationId: String, stickyActive: Bool, lastRunId: String? = nil, lastSlotId: String? = nil,
        lastDigest: String? = nil, lastGlobalDigest: String? = nil, lastStopDigest: String? = nil,
        phase: String? = nil, midTurnKey: String? = nil, updatedAt: Double
    ) {
        self.conversationId = conversationId; self.stickyActive = stickyActive
        self.lastRunId = lastRunId; self.lastSlotId = lastSlotId; self.lastDigest = lastDigest
        self.lastGlobalDigest = lastGlobalDigest; self.lastStopDigest = lastStopDigest
        self.phase = phase; self.midTurnKey = midTurnKey; self.updatedAt = updatedAt
    }
}

/// Independent lightweight private JSON file (`<state_dir>/hook_state.json`, `0600`) allowing `gdd hook`
/// to deduplicate hints/stops and capture human bracket overrides with ZERO writes to `gdd.sqlite3`.
public enum HookStateStore {
    public struct Payload: Codable, Sendable, Equatable {
        public var turnIntents: [String: TurnIntentRecord] = [:]
        public var stickySessions: [String: SessionStickyRecord] = [:]
        public init(turnIntents: [String: TurnIntentRecord] = [:], stickySessions: [String: SessionStickyRecord] = [:]) {
            self.turnIntents = turnIntents; self.stickySessions = stickySessions
        }
    }

    private static let fileLock = NSLock()

    private static func withExclusiveLock<T>(stateDir: URL?, _ body: () -> T) -> T {
        fileLock.lock()
        defer { fileLock.unlock() }
        let lockURL = GDDPaths.hookStateLockFileURL(stateDir: stateDir)
        try? GDDPaths.ensurePrivateDirectory(lockURL.deletingLastPathComponent())
        guard !Security.isSymlink(lockURL.path) else { return body() }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return body() }
        _ = Darwin.fchmod(fd, 0o600)
        while hookPosixFlock(fd, LOCK_EX) != 0 {
            if errno != EINTR {
                _ = Darwin.close(fd)
                return body()
            }
        }
        defer {
            _ = hookPosixFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
        }
        return body()
    }

    public static func load(stateDir: URL? = nil) -> Payload {
        let url = GDDPaths.hookStateFileURL(stateDir: stateDir)
        guard !Security.isSymlink(url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              let decoded = try? JSONDecoder().decode(Payload.self, from: data) else {
            return Payload()
        }
        return decoded
    }

    public static func mutate(stateDir: URL? = nil, now: Double = Date().timeIntervalSince1970, _ body: (inout Payload) -> Void) {
        withExclusiveLock(stateDir: stateDir) {
            let url = GDDPaths.hookStateFileURL(stateDir: stateDir)
            var current = load(stateDir: stateDir)
            body(&current)
            let sevenDaysAgo = now - (7 * 86_400)
            current.turnIntents = current.turnIntents.filter { $0.value.expiresAt >= (now - 3600) }
            current.stickySessions = current.stickySessions.filter { $0.value.updatedAt >= sevenDaysAgo }
            if let encoded = try? JSONEncoder().encode(current) {
                try? GDDPaths.atomicWritePrivate(encoded, to: url)
            }
        }
    }
}

public struct LedgerSummary: Sendable, Equatable {
    public var totalRuns, queuedRuns, runningRuns, needsApprovalRuns, pendingDeliveryRuns: Int
    public var recentRuns, approvalRuns: [RunRecord]

    public init(
        totalRuns: Int, queuedRuns: Int = 0, runningRuns: Int, needsApprovalRuns: Int,
        pendingDeliveryRuns: Int, recentRuns: [RunRecord], approvalRuns: [RunRecord]
    ) {
        self.totalRuns = totalRuns; self.queuedRuns = queuedRuns; self.runningRuns = runningRuns
        self.needsApprovalRuns = needsApprovalRuns; self.pendingDeliveryRuns = pendingDeliveryRuns
        self.recentRuns = recentRuns; self.approvalRuns = approvalRuns
    }
}

/// Lightweight SQL aggregate snapshot for 3~5ms `gdd hook` fast checks.
public struct QuickAttentionSummary: Sendable, Equatable {
    public var approvalRuns: [RunRecord]
    public var pendingDeliveryRuns: Int

    public init(approvalRuns: [RunRecord], pendingDeliveryRuns: Int) {
        self.approvalRuns = approvalRuns
        self.pendingDeliveryRuns = pendingDeliveryRuns
    }
}

/// Single-writer / multi-reader macOS SQLite3 WAL ledger (`0600`):
/// - `gdd daemon` (`GDDEngine`) is the sole runtime SQLite writer.
/// - `gdd hook` opens strictly `SQLITE_OPEN_READONLY` (`PRAGMA query_only=ON`) with missing `-shm` self-heal.
public final class LedgerStore: @unchecked Sendable {
    private static let currentSchemaVersion: Int32 = 5
    public let databaseURL: URL
    public let isReadOnly: Bool
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var didPruneExpired = false
    private var walPermissionsTightened = false
    private var shmPermissionsTightened = false

    private var siblingStateDir: URL { databaseURL.deletingLastPathComponent() }

    public init(databaseURL: URL = GDDPaths.defaultLedgerDatabaseURL, readOnly: Bool = false, busyTimeoutMs: Int32 = 5_000) throws {
        self.databaseURL = databaseURL
        self.isReadOnly = readOnly
        if !readOnly {
            let parentDir = databaseURL.deletingLastPathComponent()
            var dirSt = Darwin.stat()
            if Darwin.lstat(parentDir.path, &dirSt) != 0 || (dirSt.st_mode & S_IFMT) != S_IFDIR || (dirSt.st_mode & 0o777) != 0o700 {
                try GDDPaths.ensurePrivateDirectory(parentDir)
            }
        }
        var handle: OpaquePointer?
        let flags = readOnly
            ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        sqlite3_busy_timeout(handle, busyTimeoutMs)
        if readOnly {
            _ = try? execUnlocked(handle, sql: "PRAGMA query_only=ON;")
            var probeStmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(handle, "SELECT count(*) FROM sqlite_master;", -1, &probeStmt, nil)
            var stepRC: Int32 = SQLITE_OK
            if prepRC == SQLITE_OK, let probeStmt {
                stepRC = sqlite3_step(probeStmt)
                sqlite3_finalize(probeStmt)
            } else if let probeStmt {
                sqlite3_finalize(probeStmt)
            }
            let failedRC = (prepRC != SQLITE_OK) ? prepRC : ((stepRC != SQLITE_ROW && stepRC != SQLITE_DONE) ? stepRC : SQLITE_OK)
            if failedRC != SQLITE_OK {
                let msg = String(cString: sqlite3_errmsg(handle))
                sqlite3_close(handle)
                self.db = nil
                throw NSError(domain: "GDDLedger", code: Int(failedRC), userInfo: [NSLocalizedDescriptionKey: msg])
            }
        } else {
            Self.tightenFileModeIfNeeded(path: databaseURL.path, targetMode: 0o600)
            try configureAndMigrate(handle)
            tightenSidecarPermissions()
        }
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        lock.unlock()
    }

    @discardableResult
    private static func tightenFileModeIfNeeded(path: String, targetMode: mode_t) -> Bool {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return false }
        return (st.st_mode & 0o777) == targetMode ? true : (Darwin.chmod(path, targetMode) == 0)
    }

    private func tightenSidecarPermissions() {
        if isReadOnly || (walPermissionsTightened && shmPermissionsTightened) { return }
        if !walPermissionsTightened, Self.tightenFileModeIfNeeded(path: databaseURL.path + "-wal", targetMode: 0o600) {
            walPermissionsTightened = true
        }
        if !shmPermissionsTightened, Self.tightenFileModeIfNeeded(path: databaseURL.path + "-shm", targetMode: 0o600) {
            shmPermissionsTightened = true
        }
    }

    public static func persistent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 5_000) throws -> LedgerStore {
        let url = stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL
        return try LedgerStore(databaseURL: url, readOnly: false, busyTimeoutMs: busyTimeoutMs)
    }

    /// Maps missing WAL `-shm` index sidecar via a temporary `query_only=ON` mapper (ZERO SQLite database writes!)
    /// and returns a pure `SQLITE_OPEN_READONLY` reader handle while `-shm` remains mapped (`nRef >= 1`).
    internal static func healWalSharedMemoryAndOpenReadOnly(databaseURL url: URL, busyTimeoutMs: Int32) -> LedgerStore? {
        let shmPath = url.path + "-shm"
        if FileManager.default.fileExists(atPath: shmPath), !Security.isSymlink(shmPath) {
            _ = tightenFileModeIfNeeded(path: shmPath, targetMode: 0o600)
        }
        var mapper: OpaquePointer?
        guard sqlite3_open_v2(url.path, &mapper, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let mapper else {
            if let mapper { sqlite3_close(mapper) }
            return nil
        }
        defer { sqlite3_close(mapper) }
        sqlite3_busy_timeout(mapper, busyTimeoutMs)
        _ = sqlite3_exec(mapper, "PRAGMA query_only=ON;", nil, nil, nil)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(mapper, "SELECT count(*) FROM sqlite_master;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        } else if let stmt {
            sqlite3_finalize(stmt)
        }
        _ = tightenFileModeIfNeeded(path: shmPath, targetMode: 0o600)
        return try? LedgerStore(databaseURL: url, readOnly: true, busyTimeoutMs: busyTimeoutMs)
    }

    /// Pure `SQLITE_OPEN_READONLY` WAL reader for 3~5ms `gdd hook` fast paths (never creates or writes `gdd.sqlite3`;
    /// automatically self-heals missing `-shm` shared-memory index when `-wal` exists).
    public static func openReadOnlyIfPresent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 50) -> LedgerStore? {
        let url = stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL
        guard FileManager.default.fileExists(atPath: url.path), !Security.isSymlink(url.path) else { return nil }
        if FileManager.default.fileExists(atPath: url.path + "-wal") && !FileManager.default.fileExists(atPath: url.path + "-shm") {
            if let healed = healWalSharedMemoryAndOpenReadOnly(databaseURL: url, busyTimeoutMs: busyTimeoutMs) {
                return healed
            }
        }
        do {
            return try LedgerStore(databaseURL: url, readOnly: true, busyTimeoutMs: busyTimeoutMs)
        } catch let err as NSError where (Int32(err.code) & 0xFF) == SQLITE_CANTOPEN {
            return healWalSharedMemoryAndOpenReadOnly(databaseURL: url, busyTimeoutMs: busyTimeoutMs)
        } catch {
            return nil
        }
    }

    private func queryInt32Unlocked(_ handle: OpaquePointer, sql: String, bind: ((OpaquePointer) -> Void)? = nil) -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private func configureAndMigrate(_ handle: OpaquePointer) throws {
        try execUnlocked(handle, sql: "PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        let existingVer = queryInt32Unlocked(handle, sql: "PRAGMA user_version;")
        if existingVer >= Self.currentSchemaVersion { return }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS runs (
            run_id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL,
            session_id TEXT,
            batch_id TEXT,
            status TEXT NOT NULL,
            delivery_state TEXT NOT NULL DEFAULT 'running',
            strategy TEXT NOT NULL,
            model TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            payload_json TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_runs_status ON runs(status, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_runs_conv ON runs(conversation_id, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_runs_session ON runs(session_id, updated_at DESC);
        CREATE TABLE IF NOT EXISTS slot_leases (
            slot_id TEXT PRIMARY KEY,
            status TEXT NOT NULL,
            lease_id TEXT,
            run_id TEXT,
            updated_at REAL NOT NULL,
            payload_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS turn_intents (
            conversation_id TEXT PRIMARY KEY,
            allow_downgrade INTEGER NOT NULL DEFAULT 0,
            explicit_model TEXT,
            explicit_level TEXT,
            updated_at REAL NOT NULL,
            expires_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS session_sticky (
            conversation_id TEXT PRIMARY KEY,
            sticky_active INTEGER NOT NULL DEFAULT 0,
            last_run_id TEXT,
            last_slot_id TEXT,
            last_digest TEXT,
            last_global_digest TEXT,
            last_stop_digest TEXT,
            phase TEXT,
            mid_turn_key TEXT,
            updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS tier_cooldowns (
            tier TEXT PRIMARY KEY,
            until_epoch REAL NOT NULL,
            reason TEXT NOT NULL
        );
        """
        try execUnlocked(handle, sql: sql)
        try? execUnlocked(handle, sql: "ALTER TABLE runs ADD COLUMN batch_id TEXT;")
        try? execUnlocked(handle, sql: "ALTER TABLE runs ADD COLUMN delivery_state TEXT NOT NULL DEFAULT 'running';")
        try backfillLegacyDoneDeliveryStatesUnlocked(handle)
        try? execUnlocked(handle, sql: "CREATE INDEX IF NOT EXISTS idx_runs_batch ON runs(batch_id, updated_at DESC);")
        try? execUnlocked(handle, sql: "CREATE INDEX IF NOT EXISTS idx_runs_delivery ON runs(delivery_state, status, updated_at DESC);")
        try? execUnlocked(handle, sql: "ALTER TABLE session_sticky ADD COLUMN last_global_digest TEXT;")
        try? execUnlocked(handle, sql: "ALTER TABLE session_sticky ADD COLUMN phase TEXT;")
        try? execUnlocked(handle, sql: "ALTER TABLE session_sticky ADD COLUMN mid_turn_key TEXT;")
        try execUnlocked(handle, sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
    }

    private func tableColumnNamesUnlocked(_ handle: OpaquePointer, table: String) -> Set<String> {
        var cols: Set<String> = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK, let stmt else { return cols }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = colText(stmt, 1) { cols.insert(name) }
        }
        return cols
    }

    private func backfillLegacyDoneDeliveryStatesUnlocked(_ handle: OpaquePointer) throws {
        let cols = tableColumnNamesUnlocked(handle, table: "runs")
        let notifiedExpr = cols.contains("notified_stop")
            ? "(notified_stop != 0 OR COALESCE(json_extract(payload_json, '$.notifiedStop'), 0) != 0)"
            : "(COALESCE(json_extract(payload_json, '$.notifiedStop'), 0) != 0)"
        let bgCompletedExpr = "(COALESCE(json_extract(payload_json, '$.backgroundCompleted'), 0) != 0)"
        let harvestedExpr = cols.contains("harvested")
            ? "(harvested != 0 OR COALESCE(json_extract(payload_json, '$.harvested'), 0) != 0 OR (json_extract(payload_json, '$.harvested') IS NULL AND (json_extract(payload_json, '$.harvestJSON') IS NOT NULL OR json_extract(payload_json, '$.savedTo') IS NOT NULL)))"
            : "(COALESCE(json_extract(payload_json, '$.harvested'), 0) != 0 OR (json_extract(payload_json, '$.harvested') IS NULL AND (json_extract(payload_json, '$.harvestJSON') IS NOT NULL OR json_extract(payload_json, '$.savedTo') IS NOT NULL)))"
        let caseExpr = """
        CASE
            WHEN NOT json_valid(payload_json)
                THEN 'delivered'
            WHEN json_extract(payload_json, '$.deliveryState') IN ('pending_delivery', 'delivered')
                THEN json_extract(payload_json, '$.deliveryState')
            WHEN \(notifiedExpr)
                THEN 'delivered'
            WHEN \(bgCompletedExpr)
                THEN 'pending_delivery'
            WHEN strategy IN ('slot_git', 'slot_pack', 'slot_readonly') AND NOT \(harvestedExpr)
                THEN 'pending_delivery'
            WHEN json_valid(payload_json)
                 AND COALESCE(json_extract(payload_json, '$.detach'), 0) != 0
                 AND json_extract(payload_json, '$.notifiedStop') = 0
                 AND json_extract(payload_json, '$.backgroundCompleted') IS NULL
                THEN 'pending_delivery'
            ELSE 'delivered'
        END
        """
        try execUnlocked(handle, sql: """
        UPDATE runs
        SET delivery_state = (\(caseExpr)),
            payload_json = CASE
                WHEN json_valid(payload_json) AND json_extract(payload_json, '$.deliveryState') IS NULL
                    THEN json_set(payload_json, '$.deliveryState', (\(caseExpr)))
                ELSE payload_json
            END
        WHERE status = 'done' AND (delivery_state NOT IN ('pending_delivery', 'delivered') OR (json_valid(payload_json) AND json_extract(payload_json, '$.deliveryState') IS NULL));
        """)
    }

    private func execUnlocked(_ handle: OpaquePointer, sql: String) throws {
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? "sqlite3_exec failed (\(rc))"
            if let errPtr { sqlite3_free(errPtr) }
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else {
            throw NSError(domain: "GDDLedger", code: -1, userInfo: [NSLocalizedDescriptionKey: "Database closed."])
        }
        return try body(handle)
    }

    public func setBusyTimeoutMs(_ ms: Int32) {
        lock.lock()
        if let db { sqlite3_busy_timeout(db, ms) }
        lock.unlock()
    }

    // MARK: - Runs

    public static func sanitizedForPersistence(_ record: RunRecord) -> RunRecord {
        var safe = record
        if safe.status != .done && safe.deliveryState != .running {
            safe.deliveryState = .running
        }
        safe.title = safe.title.map(Security.scrubSecrets)
        safe.note = safe.note.map(Security.scrubSecrets)
        if safe.status == .failed {
            safe.errorReason = Security.scrubSecrets(FailureReasonSanitizer.sanitize(
                safe.errorReason, stage: safe.stage, runId: safe.runId, slotId: safe.slotId, conversationId: safe.conversationId
            ))
        } else if let rawErr = safe.errorReason {
            let trimmed = rawErr.trimmingCharacters(in: .whitespacesAndNewlines)
            safe.errorReason = trimmed.isEmpty ? nil : Security.scrubSecrets(FailureReasonSanitizer.sanitize(
                trimmed, stage: safe.stage, runId: safe.runId, slotId: safe.slotId, conversationId: safe.conversationId
            ))
        }
        safe.approvalPrompt = safe.approvalPrompt.map(Security.scrubSecrets)
        safe.markdown = safe.markdown.map(Security.scrubSecrets)
        safe.steps = safe.steps.map(Security.scrubSecrets)
        safe.verifyJSON = safe.verifyJSON.map(Security.scrubSecrets)
        safe.reviewJSON = safe.reviewJSON.map(Security.scrubSecrets)
        safe.harvestJSON = safe.harvestJSON.map(Security.scrubSecrets)
        safe.queuedSpecJSON = safe.queuedSpecJSON.map(Security.scrubSecrets)
        return safe
    }

    private func writeRunUnlocked(_ handle: OpaquePointer, record: RunRecord) throws {
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        let sql = """
        INSERT INTO runs(run_id, conversation_id, session_id, batch_id, status, delivery_state, strategy, model, created_at, updated_at, payload_json)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(run_id) DO UPDATE SET
          conversation_id=excluded.conversation_id,
          session_id=excluded.session_id,
          batch_id=excluded.batch_id,
          status=excluded.status,
          delivery_state=excluded.delivery_state,
          strategy=excluded.strategy,
          model=excluded.model,
          updated_at=excluded.updated_at,
          payload_json=excluded.payload_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.runId)
        bindText(stmt, 2, record.conversationId)
        bindOptionalText(stmt, 3, record.sessionId)
        bindOptionalText(stmt, 4, record.batchId)
        bindText(stmt, 5, record.status.rawValue)
        bindText(stmt, 6, record.deliveryState.rawValue)
        bindText(stmt, 7, record.strategy.rawValue)
        bindText(stmt, 8, record.model)
        sqlite3_bind_double(stmt, 9, record.createdAt)
        sqlite3_bind_double(stmt, 10, record.updatedAt)
        bindText(stmt, 11, json)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
    }

    public func upsertRun(_ record: RunRecord) throws {
        let safe = Self.sanitizedForPersistence(record)
        try withDB { handle in
            try writeRunUnlocked(handle, record: safe)
            if !didPruneExpired {
                didPruneExpired = true
                pruneExpiredUnlocked(handle, now: safe.updatedAt)
            }
            tightenSidecarPermissions()
        }
    }

    private func pruneExpiredUnlocked(_ handle: OpaquePointer, now: Double) {
        let sevenDaysAgo = now - (7 * 86_400)
        for (sql, cutoff) in [
            ("DELETE FROM runs WHERE status IN ('done','failed','cancelled') AND updated_at < ?;", sevenDaysAgo),
            ("DELETE FROM turn_intents WHERE expires_at < ?;", now - 3600),
            ("DELETE FROM tier_cooldowns WHERE until_epoch < ?;", now),
            ("DELETE FROM session_sticky WHERE updated_at < ?;", sevenDaysAgo),
        ] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, cutoff)
                _ = sqlite3_step(stmt)
            }
        }
        let runsDir = siblingStateDir.appendingPathComponent("runs", isDirectory: true)
        let fm = FileManager.default
        guard !Security.isSymlink(runsDir.path),
              let entries = try? fm.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]),
              !entries.isEmpty else { return }
        var liveIds: Set<String> = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT run_id FROM runs;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) { liveIds.insert(String(cString: ptr)) }
            }
        }
        for entry in entries where !Security.isSymlink(entry.path) && !liveIds.contains(entry.lastPathComponent) {
            let vals = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            if vals?.isDirectory == true, let mtime = vals?.contentModificationDate?.timeIntervalSince1970, mtime < sevenDaysAgo {
                try? fm.removeItem(at: entry)
            }
        }
    }

    @discardableResult
    public func mutateRun(_ runId: String, _ transform: (inout RunRecord) -> Void) throws -> RunRecord? {
        try withDB { handle in
            try execUnlocked(handle, sql: "BEGIN IMMEDIATE;")
            do {
                guard var rec = querySingleRunUnlocked(handle, whereClause: "run_id = ?", bindValue: runId) else {
                    try? execUnlocked(handle, sql: "COMMIT;")
                    return nil
                }
                transform(&rec)
                rec.updatedAt = Date().timeIntervalSince1970
                rec = Self.sanitizedForPersistence(rec)
                try writeRunUnlocked(handle, record: rec)
                try execUnlocked(handle, sql: "COMMIT;")
                tightenSidecarPermissions()
                return rec
            } catch {
                try? execUnlocked(handle, sql: "ROLLBACK;")
                throw error
            }
        }
    }

    public func getRun(_ runId: String) -> RunRecord? {
        (try? withDB { querySingleRunUnlocked($0, whereClause: "run_id = ?", bindValue: runId) }) ?? nil
    }

    public func findRun(byConversationId convId: String) -> RunRecord? {
        (try? withDB { querySingleRunUnlocked($0, whereClause: "conversation_id = ? ORDER BY updated_at DESC LIMIT 1", bindValue: convId) }) ?? nil
    }

    /// True iff `convId` is a non-temporary managed conversation with ZERO active runs and latest run `.done`.
    public func isManagedCompletedConversation(_ convId: String) -> Bool {
        let trimmed = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("pending-"), !trimmed.hasPrefix("ephemeral-") else { return false }
        return (try? withDB { handle in
            let activeCount = queryInt32Unlocked(
                handle,
                sql: "SELECT COUNT(*) FROM runs WHERE conversation_id = ? AND status IN ('queued','running','needs_approval');",
                bind: { self.bindText($0, 1, trimmed) }
            )
            guard activeCount == 0 else { return false }
            let sql = "SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC, rowid DESC LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, trimmed)
            guard let rec = decodeRunRows(stmt).first else { return false }
            return rec.status == .done && !rec.isTemporary
        }) ?? false
    }

    /// True iff `convId` has zero active runs, latest run `.done`, and EVERY run in `convId` is non-temporary pure Ask (`!usesSlot`).
    public func isManagedAutoDeletableAskConversation(_ convId: String) -> Bool {
        let trimmed = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("pending-"), !trimmed.hasPrefix("ephemeral-") else { return false }
        return (try? withDB { handle in
            let activeCount = queryInt32Unlocked(
                handle,
                sql: "SELECT COUNT(*) FROM runs WHERE conversation_id = ? AND status IN ('queued','running','needs_approval');",
                bind: { self.bindText($0, 1, trimmed) }
            )
            guard activeCount == 0 else { return false }
            let sql = "SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC, rowid DESC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, trimmed)
            let rows = decodeRunRows(stmt)
            guard let latest = rows.first, latest.status == .done else { return false }
            return rows.allSatisfy { !$0.isTemporary && $0.mode == .ask && !$0.strategy.usesSlot }
        }) ?? false
    }

    /// Returns completed, inactive, non-temporary managed `conversation_id`s eligible as safe bounce-away targets.
    public func managedCompletedConversationIds(excluding excludedConvId: String? = nil, limit: Int = 32) -> Set<String> {
        let excluded = excludedConvId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates: [String] = (try? withDB { handle in
            let sql = """
            SELECT DISTINCT conversation_id FROM runs
            WHERE status = 'done'
              AND length(conversation_id) > 0
              AND conversation_id NOT LIKE 'pending-%'
              AND conversation_id NOT LIKE 'ephemeral-%'
              AND conversation_id NOT IN (
                  SELECT conversation_id FROM runs WHERE status IN ('queued','running','needs_approval')
              )
            ORDER BY updated_at DESC LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            var ids: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cid = colText(stmt, 0), cid != excluded { ids.append(cid) }
            }
            return ids
        }) ?? []
        return Set(candidates.filter { isManagedCompletedConversation($0) })
    }

    public func findRuns(byBatchId batchId: String) -> [RunRecord] {
        (try? withDB { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT payload_json FROM runs WHERE batch_id = ? ORDER BY created_at ASC, rowid ASC LIMIT 32;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, batchId)
            return decodeRunRows(stmt)
        }) ?? []
    }

    public func queuedRunCount() -> Int {
        (try? withDB { Int(queryInt32Unlocked($0, sql: "SELECT COUNT(*) FROM runs WHERE status = 'queued';")) }) ?? 0
    }

    public func hasAnyActiveRuns() -> Bool {
        (try? withDB { handle in
            queryInt32Unlocked(handle, sql: "SELECT COUNT(*) FROM runs WHERE status IN ('queued','running','needs_approval');") > 0
        }) ?? false
    }

    /// Lightweight indexed O(1) approval existence check (`SELECT 1 FROM runs WHERE status = 'needs_approval' LIMIT 1`).
    public func hasPendingApprovalRuns() -> Bool {
        (try? withDB { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT 1 FROM runs WHERE status = 'needs_approval' LIMIT 1;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW
        }) ?? false
    }

    public func listQueuedRuns(limit: Int = 50, sessionId: String? = nil) -> [RunRecord] {
        (try? withDB { handle in
            let scoped = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSession = (scoped?.isEmpty == false)
            let sql = hasSession
                ? "SELECT payload_json FROM runs WHERE status = 'queued' AND session_id = ? ORDER BY created_at ASC, rowid ASC LIMIT ?;"
                : "SELECT payload_json FROM runs WHERE status = 'queued' ORDER BY created_at ASC, rowid ASC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            if hasSession, let sid = scoped {
                bindText(stmt, 1, sid)
                sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
            } else {
                sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            }
            return decodeRunRows(stmt)
        }) ?? []
    }

    public func listStaleRunningAskRuns(olderThanCutoff cutoffEpoch: Double, limit: Int = 100) -> [RunRecord] {
        (try? withDB { handle in
            let sql = "SELECT payload_json FROM runs WHERE status = 'running' AND strategy = 'ask' AND updated_at <= ? ORDER BY updated_at ASC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, cutoffEpoch)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
            return decodeRunRows(stmt)
        }) ?? []
    }

    public func hasRecentRun(sessionId: String, sinceEpoch: Double) -> Bool {
        (try? withDB { handle in
            let sql = "SELECT 1 FROM runs WHERE session_id = ? AND (status IN ('queued','running','needs_approval') OR updated_at >= ?) LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sessionId)
            sqlite3_bind_double(stmt, 2, sinceEpoch)
            return sqlite3_step(stmt) == SQLITE_ROW
        }) ?? false
    }

    public func listRuns(limit: Int = 50, activeOnly: Bool = false, sessionId: String? = nil) -> [RunRecord] {
        (try? withDB { handle in
            let scoped = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSession = (scoped?.isEmpty == false)
            let sql: String
            switch (activeOnly, hasSession) {
            case (true, true): sql = "SELECT payload_json FROM runs WHERE session_id = ? AND status IN ('queued','running','needs_approval') ORDER BY updated_at DESC LIMIT ?;"
            case (true, false): sql = "SELECT payload_json FROM runs WHERE status IN ('queued','running','needs_approval') ORDER BY updated_at DESC LIMIT ?;"
            case (false, true): sql = "SELECT payload_json FROM runs WHERE session_id = ? ORDER BY updated_at DESC LIMIT ?;"
            case (false, false): sql = "SELECT payload_json FROM runs ORDER BY updated_at DESC LIMIT ?;"
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            if hasSession, let sid = scoped {
                bindText(stmt, 1, sid)
                sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
            } else {
                sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            }
            return decodeRunRows(stmt)
        }) ?? []
    }

    /// Queries completed runs in `.pendingDelivery` state (optionally strictly scoped to `sessionId`).
    public func listPendingDeliveryRuns(
        sessionId: String? = nil,
        includeUnscopedNullSession: Bool = false,
        sinceEpoch: Double = 0,
        limit: Int = 12
    ) -> [RunRecord] {
        let cleanSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSid = (cleanSid?.isEmpty == false && cleanSid != "default")
        return (try? withDB { handle in
            let scopeClause: String
            if hasSid {
                scopeClause = includeUnscopedNullSession ? " AND (session_id = ? OR session_id IS NULL)" : " AND session_id = ?"
            } else {
                scopeClause = ""
            }
            let sql = "SELECT payload_json FROM runs WHERE status = 'done' AND delivery_state = 'pending_delivery' AND updated_at >= ?\(scopeClause) ORDER BY updated_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, sinceEpoch)
            if hasSid, let sid = cleanSid {
                bindText(stmt, 2, sid)
                sqlite3_bind_int(stmt, 3, Int32(max(1, limit)))
            } else {
                sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
            }
            return decodeRunRows(stmt)
        }) ?? []
    }

    /// Queries runs needing human attention (`status == .needsApproval` or `deliveryState == .pendingDelivery`).
    public func pendingAttentionRuns(
        sessionId: String? = nil,
        includeUnscopedNullSession: Bool = false,
        sinceEpoch: Double = Date().timeIntervalSince1970 - 86_400,
        limit: Int = 12
    ) -> (approvalRuns: [RunRecord], pendingDeliveryRuns: [RunRecord]) {
        let cleanSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSid = (cleanSid?.isEmpty == false && cleanSid != "default")
        let approvals: [RunRecord] = (try? withDB { handle in
            let scopeClause: String
            if hasSid {
                scopeClause = includeUnscopedNullSession ? " AND (session_id = ? OR session_id IS NULL)" : " AND session_id = ?"
            } else {
                scopeClause = ""
            }
            let sql = "SELECT payload_json FROM runs WHERE status = 'needs_approval' AND updated_at >= ?\(scopeClause) ORDER BY updated_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, sinceEpoch)
            if hasSid, let sid = cleanSid {
                bindText(stmt, 2, sid)
                sqlite3_bind_int(stmt, 3, Int32(max(1, limit)))
            } else {
                sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
            }
            return decodeRunRows(stmt)
        }) ?? []
        let pendingDone = listPendingDeliveryRuns(
            sessionId: sessionId,
            includeUnscopedNullSession: includeUnscopedNullSession,
            sinceEpoch: sinceEpoch,
            limit: limit
        )
        return (approvals, pendingDone)
    }

    public func summary(limit: Int = 20, sessionId: String? = nil) -> LedgerSummary {
        let scoped = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effSid: String? = (scoped?.isEmpty == false) ? scoped : nil
        let recent = listRuns(limit: limit, activeOnly: false, sessionId: effSid)
        let stats: (total: Int, queued: Int, running: Int, pendingDelivery: Int, approvals: [RunRecord]) = (try? withDB { handle in
            let whereScope = effSid != nil ? " WHERE session_id = ?" : ""
            let aggSQL = """
            SELECT COUNT(*),
                   COALESCE(SUM(CASE WHEN status = 'queued' THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN status = 'running' THEN 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN status = 'done' AND delivery_state = 'pending_delivery' THEN 1 ELSE 0 END), 0)
            FROM runs\(whereScope);
            """
            var total = 0, queued = 0, running = 0, pendingDelivery = 0
            var aggStmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, aggSQL, -1, &aggStmt, nil) == SQLITE_OK, let aggStmt {
                defer { sqlite3_finalize(aggStmt) }
                if let sid = effSid { bindText(aggStmt, 1, sid) }
                if sqlite3_step(aggStmt) == SQLITE_ROW {
                    total = Int(sqlite3_column_int(aggStmt, 0))
                    queued = Int(sqlite3_column_int(aggStmt, 1))
                    running = Int(sqlite3_column_int(aggStmt, 2))
                    pendingDelivery = Int(sqlite3_column_int(aggStmt, 3))
                }
            }
            let apprSQL = effSid != nil
                ? "SELECT payload_json FROM runs WHERE session_id = ? AND status = 'needs_approval' ORDER BY updated_at DESC LIMIT 20;"
                : "SELECT payload_json FROM runs WHERE status = 'needs_approval' ORDER BY updated_at DESC LIMIT 20;"
            var approvals: [RunRecord] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, apprSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                if let sid = effSid { bindText(stmt, 1, sid) }
                approvals = decodeRunRows(stmt)
            }
            return (total, queued, running, pendingDelivery, approvals)
        }) ?? (recent.count, 0, 0, 0, [])
        return LedgerSummary(
            totalRuns: stats.total,
            queuedRuns: stats.queued,
            runningRuns: stats.running,
            needsApprovalRuns: stats.approvals.count,
            pendingDeliveryRuns: stats.pendingDelivery,
            recentRuns: recent,
            approvalRuns: stats.approvals
        )
    }

    public func quickAttentionSummary(sessionId: String?) -> QuickAttentionSummary {
        (try? withDB { handle in
            let hasScope = (sessionId?.isEmpty == false && sessionId != "default")
            let scopeClause = hasScope ? " AND (session_id = ? OR session_id IS NULL)" : ""
            var approvals: [RunRecord] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "SELECT payload_json FROM runs WHERE status = 'needs_approval'\(scopeClause) ORDER BY updated_at DESC LIMIT 5;", -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                if hasScope, let sid = sessionId { bindText(stmt, 1, sid) }
                approvals = decodeRunRows(stmt)
            }
            let pendingCount = Int(queryInt32Unlocked(
                handle,
                sql: "SELECT COUNT(*) FROM runs WHERE status = 'done' AND delivery_state = 'pending_delivery'\(scopeClause);"
            ) { cStmt in
                if hasScope, let sid = sessionId { self.bindText(cStmt, 1, sid) }
            })
            return QuickAttentionSummary(approvalRuns: approvals, pendingDeliveryRuns: pendingCount)
        }) ?? QuickAttentionSummary(approvalRuns: [], pendingDeliveryRuns: 0)
    }

    public func runningSlotRuns(sessionId: String?) -> [RunRecord] {
        guard let sessionId, !sessionId.isEmpty, sessionId != "default" else { return [] }
        return (try? withDB { handle in
            let sql = "SELECT payload_json FROM runs WHERE session_id = ? AND status = 'running' AND strategy IN ('slot_git','slot_pack','slot_readonly') ORDER BY updated_at DESC LIMIT 12;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sessionId)
            return decodeRunRows(stmt)
        }) ?? []
    }

    public func recentSessionRuns(sessionId: String, sinceEpoch: Double = Date().timeIntervalSince1970 - 2700, limit: Int = 24) -> [RunRecord] {
        guard !sessionId.isEmpty, sessionId != "default" else { return [] }
        return (try? withDB { handle in
            let sql = "SELECT payload_json FROM runs WHERE session_id = ? AND (updated_at >= ? OR created_at >= ?) ORDER BY updated_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sessionId)
            sqlite3_bind_double(stmt, 2, sinceEpoch)
            sqlite3_bind_double(stmt, 3, sinceEpoch)
            sqlite3_bind_int(stmt, 4, Int32(max(1, limit)))
            return decodeRunRows(stmt)
        }) ?? []
    }

    public func activeRunningAndQueuedCounts() -> (running: Int, queued: Int) {
        (try? withDB { handle in
            let sql = "SELECT COALESCE(SUM(CASE WHEN status='running' THEN 1 ELSE 0 END),0), COALESCE(SUM(CASE WHEN status='queued' THEN 1 ELSE 0 END),0) FROM runs WHERE status IN ('running','queued');"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return (0, 0) }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0) }
            return (Int(sqlite3_column_int(stmt, 0)), Int(sqlite3_column_int(stmt, 1)))
        }) ?? (0, 0)
    }

    public func listActiveSlotRuns(limit: Int = 24) -> [RunRecord] {
        (try? withDB { handle in
            let sql = "SELECT payload_json FROM runs WHERE status='running' AND strategy IN ('slot_git','slot_pack','slot_readonly') ORDER BY updated_at ASC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            return decodeRunRows(stmt)
        }) ?? []
    }

    // MARK: - Slots (ACID Transactions)

    public func loadAllSlots() -> [SlotLeaseRecord] {
        (try? withDB { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT payload_json FROM slot_leases ORDER BY slot_id ASC;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [SlotLeaseRecord] = []
            let dec = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0), let data = String(cString: ptr).data(using: .utf8),
                   let rec = try? dec.decode(SlotLeaseRecord.self, from: data) {
                    out.append(rec)
                }
            }
            return out
        }) ?? []
    }

    private func writeSlotUnlocked(_ handle: OpaquePointer, rec: SlotLeaseRecord, now: Double) throws {
        let json = String(decoding: try JSONEncoder().encode(rec), as: UTF8.self)
        let sql = """
        INSERT INTO slot_leases(slot_id, status, lease_id, run_id, updated_at, payload_json)
        VALUES(?, ?, ?, ?, ?, ?)
        ON CONFLICT(slot_id) DO UPDATE SET
          status=excluded.status, lease_id=excluded.lease_id, run_id=excluded.run_id,
          updated_at=excluded.updated_at, payload_json=excluded.payload_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, rec.slotId)
        bindText(stmt, 2, rec.status)
        bindOptionalText(stmt, 3, rec.leaseId)
        bindOptionalText(stmt, 4, rec.runId)
        sqlite3_bind_double(stmt, 5, now)
        bindText(stmt, 6, json)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
    }

    public func saveSlot(_ rec: SlotLeaseRecord) throws {
        let now = Date().timeIntervalSince1970
        try withDB { handle in
            try writeSlotUnlocked(handle, rec: rec, now: now)
            tightenSidecarPermissions()
        }
    }

    public func withSlotTransaction<T>(_ body: (inout [String: SlotLeaseRecord]) throws -> T) throws -> T {
        try withDB { handle in
            try execUnlocked(handle, sql: "BEGIN IMMEDIATE;")
            do {
                var map: [String: SlotLeaseRecord] = [:]
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, "SELECT payload_json FROM slot_leases;", -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    let dec = JSONDecoder()
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let ptr = sqlite3_column_text(stmt, 0), let data = String(cString: ptr).data(using: .utf8),
                           let rec = try? dec.decode(SlotLeaseRecord.self, from: data) {
                            map[rec.slotId] = rec
                        }
                    }
                }
                let initialKeys = Set(map.keys)
                let result = try body(&map)
                for removedKey in initialKeys.subtracting(map.keys) {
                    var dstmt: OpaquePointer?
                    guard sqlite3_prepare_v2(handle, "DELETE FROM slot_leases WHERE slot_id = ?;", -1, &dstmt, nil) == SQLITE_OK, let dstmt else {
                        throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
                    }
                    defer { sqlite3_finalize(dstmt) }
                    bindText(dstmt, 1, removedKey)
                    guard sqlite3_step(dstmt) == SQLITE_DONE else {
                        throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
                    }
                }
                let now = Date().timeIntervalSince1970
                for (_, rec) in map {
                    try writeSlotUnlocked(handle, rec: rec, now: now)
                }
                try execUnlocked(handle, sql: "COMMIT;")
                tightenSidecarPermissions()
                return result
            } catch {
                try? execUnlocked(handle, sql: "ROLLBACK;")
                throw error
            }
        }
    }

    // MARK: - Turn Intents, Sticky Sessions (Merged with HookStateStore) & Cooldowns

    public func upsertTurnIntent(_ intent: TurnIntentRecord) throws {
        try withDB { handle in
            let sql = """
            INSERT INTO turn_intents(conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at)
            VALUES(?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id) DO UPDATE SET
              allow_downgrade=excluded.allow_downgrade, explicit_model=excluded.explicit_model,
              explicit_level=excluded.explicit_level, updated_at=excluded.updated_at, expires_at=excluded.expires_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, intent.conversationId)
            sqlite3_bind_int(stmt, 2, intent.allowDowngrade ? 1 : 0)
            bindOptionalText(stmt, 3, intent.explicitModel)
            bindOptionalText(stmt, 4, intent.explicitLevel)
            sqlite3_bind_double(stmt, 5, intent.updatedAt)
            sqlite3_bind_double(stmt, 6, intent.expiresAt)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
            tightenSidecarPermissions()
        }
    }

    public func latestActiveTurnIntent(conversationId: String? = nil, now: Double = Date().timeIntervalSince1970) -> TurnIntentRecord? {
        let hookPayload = HookStateStore.load(stateDir: siblingStateDir)
        let hookCandidate: TurnIntentRecord? = {
            if let cid = conversationId {
                guard let hit = hookPayload.turnIntents[cid], hit.expiresAt >= now else { return nil }
                return hit
            }
            return hookPayload.turnIntents.values.filter { $0.expiresAt >= now }.max(by: { $0.updatedAt < $1.updatedAt })
        }()

        let dbCandidate: TurnIntentRecord? = (try? withDB { handle in
            let sql = conversationId != nil
                ? "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE conversation_id = ? AND expires_at >= ? LIMIT 1;"
                : "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE expires_at >= ? ORDER BY updated_at DESC LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            if let cid = conversationId {
                bindText(stmt, 1, cid); sqlite3_bind_double(stmt, 2, now)
            } else {
                sqlite3_bind_double(stmt, 1, now)
            }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return TurnIntentRecord(
                conversationId: colText(stmt, 0) ?? "",
                allowDowngrade: sqlite3_column_int(stmt, 1) != 0,
                explicitModel: colText(stmt, 2),
                explicitLevel: colText(stmt, 3),
                updatedAt: sqlite3_column_double(stmt, 4),
                expiresAt: sqlite3_column_double(stmt, 5)
            )
        }) ?? nil

        switch (hookCandidate, dbCandidate) {
        case (let h?, let d?): return h.updatedAt >= d.updatedAt ? h : d
        case (let h?, nil): return h
        case (nil, let d?): return d
        case (nil, nil): return nil
        }
    }

    public func latestActiveHumanConversationId(withinSeconds: Double = 1800, now: Double = Date().timeIntervalSince1970) -> String? {
        let cutoff = now - max(60, withinSeconds)
        let hookCandidate = HookStateStore.load(stateDir: siblingStateDir).turnIntents.values
            .filter { $0.updatedAt >= cutoff && $0.conversationId != "default" && !$0.conversationId.isEmpty }
            .max(by: { $0.updatedAt < $1.updatedAt })

        let dbCandidate: (id: String, updatedAt: Double)? = (try? withDB { handle in
            let sql = "SELECT conversation_id, updated_at FROM turn_intents WHERE updated_at >= ? AND conversation_id != 'default' AND length(conversation_id) > 0 ORDER BY updated_at DESC LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, cutoff)
            guard sqlite3_step(stmt) == SQLITE_ROW, let cid = colText(stmt, 0) else { return nil }
            return (cid, sqlite3_column_double(stmt, 1))
        }) ?? nil

        switch (hookCandidate, dbCandidate) {
        case (let h?, let d?): return h.updatedAt >= d.updatedAt ? h.conversationId : d.id
        case (let h?, nil): return h.conversationId
        case (nil, let d?): return d.id
        case (nil, nil): return nil
        }
    }

    public func getStickySession(_ conversationId: String) -> SessionStickyRecord? {
        let hookSticky = HookStateStore.load(stateDir: siblingStateDir).stickySessions[conversationId]
        let dbSticky: SessionStickyRecord? = (try? withDB { handle in
            let sql = "SELECT conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, last_global_digest, last_stop_digest, phase, mid_turn_key, updated_at FROM session_sticky WHERE conversation_id = ? LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, conversationId)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return SessionStickyRecord(
                conversationId: colText(stmt, 0) ?? conversationId,
                stickyActive: sqlite3_column_int(stmt, 1) != 0,
                lastRunId: colText(stmt, 2),
                lastSlotId: colText(stmt, 3),
                lastDigest: colText(stmt, 4),
                lastGlobalDigest: colText(stmt, 5),
                lastStopDigest: colText(stmt, 6),
                phase: colText(stmt, 7),
                midTurnKey: colText(stmt, 8),
                updatedAt: sqlite3_column_double(stmt, 9)
            )
        }) ?? nil

        switch (hookSticky, dbSticky) {
        case (let h?, let d?):
            let newerIsDB = d.updatedAt > h.updatedAt
            return SessionStickyRecord(
                conversationId: conversationId,
                stickyActive: newerIsDB ? d.stickyActive : h.stickyActive,
                lastRunId: newerIsDB ? (d.lastRunId ?? h.lastRunId) : (h.lastRunId ?? d.lastRunId),
                lastSlotId: newerIsDB ? (d.lastSlotId ?? h.lastSlotId) : (h.lastSlotId ?? d.lastSlotId),
                lastDigest: h.lastDigest ?? d.lastDigest,
                lastGlobalDigest: h.lastGlobalDigest ?? d.lastGlobalDigest,
                lastStopDigest: h.lastStopDigest ?? d.lastStopDigest,
                phase: newerIsDB ? (d.phase ?? h.phase) : (h.phase ?? d.phase),
                midTurnKey: h.midTurnKey ?? d.midTurnKey,
                updatedAt: max(h.updatedAt, d.updatedAt)
            )
        case (let h?, nil): return h
        case (nil, let d?): return d
        case (nil, nil): return nil
        }
    }

    public func upsertStickySession(_ rec: SessionStickyRecord) throws {
        try withDB { handle in
            let sql = """
            INSERT INTO session_sticky(conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, last_global_digest, last_stop_digest, phase, mid_turn_key, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id) DO UPDATE SET
              sticky_active=excluded.sticky_active, last_run_id=excluded.last_run_id,
              last_slot_id=excluded.last_slot_id, last_digest=excluded.last_digest,
              last_global_digest=excluded.last_global_digest,
              last_stop_digest=excluded.last_stop_digest, phase=excluded.phase,
              mid_turn_key=excluded.mid_turn_key, updated_at=excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, rec.conversationId)
            sqlite3_bind_int(stmt, 2, rec.stickyActive ? 1 : 0)
            bindOptionalText(stmt, 3, rec.lastRunId)
            bindOptionalText(stmt, 4, rec.lastSlotId)
            bindOptionalText(stmt, 5, rec.lastDigest)
            bindOptionalText(stmt, 6, rec.lastGlobalDigest)
            bindOptionalText(stmt, 7, rec.lastStopDigest)
            bindOptionalText(stmt, 8, rec.phase)
            bindOptionalText(stmt, 9, rec.midTurnKey)
            sqlite3_bind_double(stmt, 10, rec.updatedAt)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
            tightenSidecarPermissions()
        }
    }

    public func setTierCooldown(tier: String, durationSeconds: Double, reason: String) {
        let until = Date().timeIntervalSince1970 + max(1, durationSeconds)
        try? withDB { handle in
            let sql = "INSERT INTO tier_cooldowns(tier, until_epoch, reason) VALUES(?, ?, ?) ON CONFLICT(tier) DO UPDATE SET until_epoch=excluded.until_epoch, reason=excluded.reason;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tier.lowercased())
            sqlite3_bind_double(stmt, 2, until)
            bindText(stmt, 3, Security.scrubSecrets(reason))
            _ = sqlite3_step(stmt)
            tightenSidecarPermissions()
        }
    }

    public func isTierCoolingDown(_ tier: String, now: Double = Date().timeIntervalSince1970) -> Bool {
        (try? withDB { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT until_epoch FROM tier_cooldowns WHERE tier = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tier.lowercased())
            guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
            return sqlite3_column_double(stmt, 0) > now
        }) ?? false
    }

    public func activeCooldowns(now: Double = Date().timeIntervalSince1970) -> [String: String] {
        (try? withDB { handle in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT tier, reason FROM tier_cooldowns WHERE until_epoch > ?;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, now)
            var out: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let t = colText(stmt, 0), let r = colText(stmt, 1) { out[t] = r }
            }
            return out
        }) ?? [:]
    }

    // MARK: - Private SQLite Helpers

    private func querySingleRunUnlocked(_ handle: OpaquePointer, whereClause: String, bindValue: String) -> RunRecord? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT payload_json FROM runs WHERE \(whereClause);", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, bindValue)
        return decodeRunRows(stmt).first
    }

    private func decodeRunRows(_ stmt: OpaquePointer) -> [RunRecord] {
        var out: [RunRecord] = []
        let dec = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 0), let data = String(cString: ptr).data(using: .utf8),
               let rec = try? dec.decode(RunRecord.self, from: data) {
                out.append(rec)
            }
        }
        return out
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        value.withCString { _ = sqlite3_bind_text(stmt, idx, $0, -1, sqliteTransient) }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value { bindText(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        sqlite3_column_text(stmt, idx).map { String(cString: $0) }
    }
}
