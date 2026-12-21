import Darwin
import Foundation
import SQLite3
import os

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum RunStatus: String, Codable, Sendable, Equatable {
    case queued, running
    case needsApproval = "needs_approval"
    case done, failed, cancelled
    public var isTerminal: Bool { self == .done || self == .failed || self == .cancelled }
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
    public var usesSlot: Bool { self == .slotGit || self == .slotPack || self == .slotReadOnly }
}

public struct QueuedTaskSpec: Codable, Sendable, Equatable {
    public var prompt, slotMode, verifyProfile, model: String
    public var files: [ContextFileSpec]
    public var reviewGate, attachDiff: Bool
    public var repoDir, sourceRepo, diff, roleLabel, outputFile, note, restoreSnapshotPath: String?
    public var level, folder, aspectRatio, batchOutputDir, batchId, batchOutputFile, connectedApp: String?
    public var inputFiles: [String]?
    public var trackIndex: Int?
    public var mode: GeminiMode
    public var strategy: RunStrategyKind

    public init(
        prompt: String, files: [ContextFileSpec] = [], repoDir: String? = nil, sourceRepo: String? = nil,
        diff: String? = nil, slotMode: String = "pack", verifyProfile: String = "none", reviewGate: Bool = false,
        roleLabel: String? = nil, attachDiff: Bool = false, model: String = "carbon", mode: GeminiMode = .task,
        strategy: RunStrategyKind = .slotPack, outputFile: String? = nil, note: String? = nil,
        restoreSnapshotPath: String? = nil, level: String? = nil, folder: String? = nil,
        aspectRatio: String? = nil, inputFiles: [String]? = nil, batchOutputDir: String? = nil,
        trackIndex: Int? = nil, batchId: String? = nil, batchOutputFile: String? = nil,
        connectedApp: String? = nil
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
        self.level = level
        self.folder = folder
        self.aspectRatio = aspectRatio
        self.inputFiles = inputFiles
        self.batchOutputDir = batchOutputDir
        self.trackIndex = trackIndex
        self.batchId = batchId
        self.batchOutputFile = batchOutputFile
        self.connectedApp = connectedApp
    }
}

public struct RunRecord: Codable, Sendable, Equatable {
    public var runId, conversationId, model, stage, runNonce: String, mode: GeminiMode, strategy: RunStrategyKind,
        status: RunStatus, deliveryState: DeliveryState
    public var sessionId, batchId, batchOutputFile, title, roleLabel, level, slotId, leaseId, branch, baseCommit,
        folder, sourceRepo, workDir, outputFile, savedTo, approvalPrompt, markdown, errorReason, note,
        requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON, queuedSpecJSON, partialSnapshotPath,
        ownerClientKind: String?
    public var reworkCount, maxRework, autoResumeCount, maxAutoResume, ignoredDomDoneCount: Int
    public var consecutiveTransientCount: Int
    public var reviewGate, detach: Bool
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
    public var connectedApp: String?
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
        reviewGate: Bool = false, detach: Bool = false,
        slotId: String? = nil, leaseId: String? = nil, branch: String? = nil, baseCommit: String? = nil,
        folder: String? = nil, sourceRepo: String? = nil, workDir: String? = nil, outputFile: String? = nil,
        savedTo: String? = nil, runNonce: String = UUID().uuidString.lowercased(), approvalPrompt: String? = nil,
        approvalButtons: [String] = [], markdown: String? = nil, steps: [String] = [], errorReason: String? = nil,
        note: String? = nil, requestedVerifyProfile: String? = nil, verifyJSON: String? = nil,
        reviewJSON: String? = nil, harvestJSON: String? = nil, createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970, elapsedSeconds: Double = 0, queuedSpecJSON: String? = nil,
        autoResumeCount: Int = 0, maxAutoResume: Int = 2, partialSnapshotPath: String? = nil,
        lastProgressAt: Double? = nil, ownerClientKind: String? = nil, ownerClientPID: Int32? = nil,
        ignoredDomDoneCount: Int = 0, consecutiveTransientCount: Int = 0, imageGenerated: Bool? = nil,
        imageWidth: Int? = nil, imageHeight: Int? = nil, imageByteCount: Int? = nil, imageSha256Prefix: String? = nil,
        aspectRatio: String? = nil, beforeImageCardCount: Int? = nil,
        connectedApp: String? = nil,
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
        self.consecutiveTransientCount = consecutiveTransientCount
        self.imageGenerated = imageGenerated
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.imageByteCount = imageByteCount
        self.imageSha256Prefix = imageSha256Prefix
        self.aspectRatio = aspectRatio
        self.beforeImageCardCount = beforeImageCardCount
        self.connectedApp = connectedApp
        self.sidebarCleanedAt = sidebarCleanedAt
        self.sidebarCleanupState = sidebarCleanupState
    }

    enum CodingKeys: String, CodingKey {
        case runId, conversationId, sessionId, batchId, batchOutputFile, batchOutputDir, trackIndex, title,
            roleLabel, mode, strategy, model, level, status, deliveryState, stage, reworkCount, maxRework,
            reviewGate, detach, slotId, leaseId, branch, baseCommit, folder, sourceRepo, workDir
        case outputFile, savedTo, runNonce, approvalPrompt, approvalButtons, markdown, steps, errorReason, note,
            requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON, createdAt, updatedAt, elapsedSeconds,
            queuedSpecJSON, autoResumeCount, maxAutoResume, partialSnapshotPath, lastProgressAt, ownerClientKind,
            ownerClientPID, ignoredDomDoneCount, consecutiveTransientCount
        case imageGenerated, imageWidth, imageHeight, imageByteCount, imageSha256Prefix, aspectRatio,
            beforeImageCardCount, connectedApp, sidebarCleanedAt, sidebarCleanupState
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
        self.strategy = (try? c.decodeIfPresent(RunStrategyKind.self, forKey: .strategy)) ?? .ask
        self.model = try val(.model, "carbon")
        self.level = try opt(.level)
        self.status = st
        self.stage = try val(.stage, "primary")
        self.reworkCount = try val(.reworkCount, 0)
        self.maxRework = try val(.maxRework, 1)
        self.reviewGate = try val(.reviewGate, false)
        self.detach = try val(.detach, false)
        // Historical pre-v5.4 SQLite rows may still carry legacy `keepHistory` / `isTemporary` keys;
        // KeyedDecodingContainer safely ignores unknown keys so all runs decode as unified persistent records.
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
        self.consecutiveTransientCount = try val(.consecutiveTransientCount, 0)
        self.batchOutputDir = try opt(.batchOutputDir)
        self.trackIndex = try opt(.trackIndex)
        self.imageGenerated = try opt(.imageGenerated)
        self.imageWidth = try opt(.imageWidth)
        self.imageHeight = try opt(.imageHeight)
        self.imageByteCount = try opt(.imageByteCount)
        self.imageSha256Prefix = try opt(.imageSha256Prefix)
        self.aspectRatio = try opt(.aspectRatio)
        self.beforeImageCardCount = try opt(.beforeImageCardCount)
        self.connectedApp = try opt(.connectedApp)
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
    public var quarantinedAt: Double?
    public var accumulatedActiveSeconds: Double?
    public init(
        slotId: String, path: String, inode: UInt64? = nil, status: String, leaseId: String? = nil, mode: String? = nil,
        owner: String? = nil, runId: String? = nil, convId: String? = nil, sourceRepo: String? = nil,
        baseRef: String? = nil, baseCommit: String? = nil, branch: String? = nil, workDir: String? = nil,
        acquiredAt: Double? = nil, expiresAt: Double? = nil, quarantinedAt: Double? = nil,
        accumulatedActiveSeconds: Double? = nil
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
        self.quarantinedAt = quarantinedAt
        self.accumulatedActiveSeconds = accumulatedActiveSeconds
    }

    public func isExpired(at now: Double = Date().timeIntervalSince1970) -> Bool {
        status != "idle" && expiresAt.map { $0 <= now } ?? false
    }

    public func isClaimable(at now: Double = Date().timeIntervalSince1970) -> Bool {
        if status == "idle" { return true }
        if status == "quarantined" {
            let qStart = quarantinedAt ?? acquiredAt ?? now
            return (now - qStart) >= WorkspaceEngine.maxQuarantineDurationSeconds
        }
        return isExpired(at: now)
    }

    public func effectiveState(at now: Double = Date().timeIntervalSince1970) -> String {
        if status == "idle" { return "idle" }
        if status == "quarantined" {
            return isClaimable(at: now) ? "expired" : "quarantined"
        }
        return isExpired(at: now) ? "expired" : "busy"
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

/// Single-writer, multi-reader SQLite WAL ledger (`runs`, `slots`, `turn_intents`, `session_sticky`, `cooldowns`)
/// with generic statement binding/decoding, atomic schema v5 initialization, secret scrubbing on write,
/// and strictly read-only open mode for fast lifecycle hook probes.
public final class LedgerStore: @unchecked Sendable {
    private static let currentSchemaVersion: Int32 = 5
    public let databaseURL: URL, isReadOnly: Bool
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var siblingStateDir: URL { databaseURL.deletingLastPathComponent() }

    public init(
        databaseURL: URL = GDDPaths.defaultLedgerDatabaseURL, readOnly: Bool = false, busyTimeoutMs: Int32 = 5_000
    ) throws {
        self.databaseURL = databaseURL
        self.isReadOnly = readOnly
        let parentDir = databaseURL.deletingLastPathComponent()
        for protectedPath in [
            parentDir.path, databaseURL.path, databaseURL.path + "-wal", databaseURL.path + "-shm",
        ] where Security.isSymlink(protectedPath) {
            throw SecurityError.symlinkRejected(protectedPath)
        }
        if !readOnly {
            var dirSt = Darwin.stat()
            if Darwin.lstat(parentDir.path, &dirSt) != 0
                || (dirSt.st_mode & S_IFMT) != S_IFDIR || (dirSt.st_mode & 0o777) != 0o700
            {
                try GDDPaths.ensurePrivateDirectory(parentDir)
            }
            var dbSt = Darwin.stat()
            if Darwin.lstat(databaseURL.path, &dbSt) != 0 {
                let preFD = Darwin.open(databaseURL.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
                if preFD >= 0 {
                    _ = Darwin.fchmod(preFD, 0o600)
                    _ = Darwin.close(preFD)
                } else if errno == ELOOP {
                    throw SecurityError.symlinkRejected(databaseURL.path)
                }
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
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = map(SQLRow(stmt: stmt)) { out.append(item) }
        }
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
        guard !isReadOnly else { return }
        _ = Self.tightenFileModeIfNeeded(path: databaseURL.path + "-wal", targetMode: 0o600)
        _ = Self.tightenFileModeIfNeeded(path: databaseURL.path + "-shm", targetMode: 0o600)
    }

    public static func persistent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 5_000) throws -> LedgerStore {
        try LedgerStore(
            databaseURL: stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL,
            readOnly: false, busyTimeoutMs: busyTimeoutMs)
    }

    /// Opens the single SQLite WAL ledger for short-lived lifecycle hook writes with a strict
    /// 50ms busy timeout, returning `nil` on symlink tampering or write-lock contention so hosts never block.
    public static func openForHookWrite(stateDir: URL? = nil, busyTimeoutMs: Int32 = 50) -> LedgerStore? {
        try? persistent(stateDir: stateDir, busyTimeoutMs: busyTimeoutMs)
    }

    /// Strictly read-only SQLite WAL probe for fast lifecycle hooks. Never upgrades to `SQLITE_OPEN_READWRITE`.
    public static func openReadOnlyIfPresent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 50) -> LedgerStore? {
        let url = stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL
        guard FileManager.default.fileExists(atPath: url.path), !Security.isSymlink(url.path) else { return nil }
        return try? LedgerStore(databaseURL: url, readOnly: true, busyTimeoutMs: busyTimeoutMs)
    }

    private func configureAndMigrate(_ handle: OpaquePointer) throws {
        for p in ["PRAGMA synchronous=NORMAL", "PRAGMA foreign_keys=ON"] {
            try execUnlocked(handle, p)
        }
        let curJournal = queryUnlocked(handle, "PRAGMA journal_mode") { $0.text(0)?.lowercased() }.first
        if curJournal != "wal" {
            try execUnlocked(handle, "PRAGMA journal_mode=WAL")
        }
        if Int32(queryIntUnlocked(handle, "PRAGMA user_version")) >= Self.currentSchemaVersion {
            let hasIdx = queryIntUnlocked(
                handle,
                "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = 'idx_runs_status_strategy' LIMIT 1"
            ) > 0
            if !hasIdx {
                try? execUnlocked(
                    handle,
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_strategy "
                        + "ON runs(status, strategy, updated_at DESC)")
            }
            return
        }
        try execUnlocked(handle, "BEGIN IMMEDIATE")
        do {
            let currentVer = Int32(queryIntUnlocked(handle, "PRAGMA user_version"))
            if currentVer < Self.currentSchemaVersion {
                if currentVer > 0 {
                    try? execUnlocked(handle, "ALTER TABLE runs ADD COLUMN batch_id TEXT")
                    try? execUnlocked(handle, "ALTER TABLE runs ADD COLUMN delivery_state TEXT NOT NULL DEFAULT 'running'")
                }
                for ddl in [
                    "CREATE TABLE IF NOT EXISTS runs (run_id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL, session_id TEXT, batch_id TEXT, status TEXT NOT NULL, delivery_state TEXT NOT NULL DEFAULT 'running', strategy TEXT NOT NULL, model TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status ON runs(status, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_conv ON runs(conversation_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_session ON runs(session_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_batch ON runs(batch_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_delivery ON runs(delivery_state, status, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_strategy ON runs(status, strategy, updated_at DESC)",
                    "CREATE TABLE IF NOT EXISTS slot_leases (slot_id TEXT PRIMARY KEY, status TEXT NOT NULL, lease_id TEXT, run_id TEXT, updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS turn_intents (conversation_id TEXT PRIMARY KEY, allow_downgrade INTEGER NOT NULL DEFAULT 0, explicit_model TEXT, explicit_level TEXT, updated_at REAL NOT NULL, expires_at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS session_sticky (conversation_id TEXT PRIMARY KEY, sticky_active INTEGER NOT NULL DEFAULT 0, last_run_id TEXT, last_slot_id TEXT, last_digest TEXT, last_global_digest TEXT, last_stop_digest TEXT, phase TEXT, mid_turn_key TEXT, updated_at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS tier_cooldowns (tier TEXT PRIMARY KEY, until_epoch REAL NOT NULL, reason TEXT NOT NULL)",
                ] { try execUnlocked(handle, ddl) }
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
        if !safe.status.isTerminal {
            safe.sidebarCleanedAt = nil
            safe.sidebarCleanupState = nil
        }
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
    /// Managed `c_*` rows older than 7 days with `sidebarCleanedAt == nil` strip heavy payload fields in place
    /// instead of expiring after 30 days so uncleaned sidebar threads never become uncollectable orphans;
    /// `liveRunIds` protects only active or `< 7d` rows so expired `runs/<id>/` disk directories still reclaim.
    /// Returns `nil` when the database cannot be queried or mutated so callers fail closed.
    @discardableResult
    public func pruneExpiredDatabaseRecords(now: Double = Date().timeIntervalSince1970) -> (
        prunedRunIds: [String], liveRunIds: Set<String>
    )? {
        let sevenDaysAgo = now - (7 * 86_400)
        let outcome: (prunedRunIds: [String], liveRunIds: Set<String>)? = try? withTransaction { handle in
            let dec = JSONDecoder()
            let expiredCandidates: [(runId: String, record: RunRecord?)] = queryUnlocked(
                handle,
                "SELECT run_id, payload_json FROM runs WHERE status IN ('done','failed','cancelled') AND updated_at < ?",
                [sevenDaysAgo]
            ) { row in
                guard let rid = row.text(0) else { return nil }
                return (rid, row.json(RunRecord.self, 1, decoder: dec))
            }
            var prunedIds: [String] = []
            for item in expiredCandidates {
                if var rec = item.record,
                    SidebarGCPlanner.isManagedSidebarConversationId(rec.conversationId),
                    rec.sidebarCleanedAt == nil
                {
                    let needsStrip =
                        rec.markdown != nil || !rec.steps.isEmpty || rec.queuedSpecJSON != nil
                        || rec.harvestJSON != nil || rec.verifyJSON != nil || rec.reviewJSON != nil
                        || rec.deliveryState == .pendingDelivery
                    if needsStrip {
                        rec.markdown = nil
                        rec.steps = []
                        rec.queuedSpecJSON = nil
                        rec.harvestJSON = nil
                        rec.verifyJSON = nil
                        rec.reviewJSON = nil
                        if rec.deliveryState == .pendingDelivery {
                            rec.deliveryState = .delivered
                        }
                        try writeRunUnlocked(handle, Self.sanitizedForPersistence(rec))
                    }
                    continue
                }
                try stepDoneUnlocked(handle, "DELETE FROM runs WHERE run_id = ?", [item.runId])
                prunedIds.append(item.runId)
            }
            for (sql, cutoff) in [
                ("DELETE FROM turn_intents WHERE expires_at < ?", now - 3600),
                ("DELETE FROM tier_cooldowns WHERE until_epoch < ?", now),
                ("DELETE FROM session_sticky WHERE updated_at < ?", sevenDaysAgo),
            ] { try stepDoneUnlocked(handle, sql, [cutoff]) }
            let liveIds = Set(
                queryUnlocked(
                    handle,
                    "SELECT run_id FROM runs WHERE status IN ('queued','running','needs_approval') OR updated_at >= ?",
                    [sevenDaysAgo]
                ) { $0.text(0) })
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

    public func isManagedConversationSafeForGC(
        _ convId: String, inFlightHarvestRunIds: Set<String> = []
    ) -> Bool {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SidebarGCPlanner.isManagedSidebarConversationId(clean) else { return false }
        let snapshot: ([RunRecord], [SlotLeaseRecord])? =
            (try? withDB { handle -> ([RunRecord], [SlotLeaseRecord])? in
                guard
                    queryIntUnlocked(
                        handle,
                        "SELECT COUNT(*) FROM runs WHERE conversation_id = ? "
                            + "AND status IN ('queued','running','needs_approval')",
                        [clean]) == 0
                else { return nil }
                let found: [RunRecord] = queryJSONUnlocked(
                    handle,
                    "SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC, rowid DESC",
                    [clean])
                guard !found.isEmpty else { return nil }
                let activeSlots: [SlotLeaseRecord] = queryJSONUnlocked(
                    handle, "SELECT payload_json FROM slot_leases WHERE status != 'idle'")
                return (found, activeSlots)
            }) ?? nil
        guard let (rows, activeSlots) = snapshot else { return false }
        let runIds = Set(rows.map(\.runId))
        guard runIds.isDisjoint(with: inFlightHarvestRunIds) else { return false }
        let holdsActiveSlot = activeSlots.contains { slot in
            slot.status != "idle" && (slot.convId == clean || slot.runId.map(runIds.contains) == true)
        }
        guard !holdsActiveSlot else { return false }
        return rows.allSatisfy { row in
            row.status.isTerminal
                && !(row.strategy == .askImage && row.status == .done && row.imageGenerated == true
                    && (row.savedTo?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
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
        let exclude = (excludingRunId?.isEmpty == false) ? excludingRunId : nil
        let sql =
            "SELECT DISTINCT conversation_id FROM runs WHERE conversation_id GLOB 'c_*'\(exclude != nil ? " AND run_id != ?" : "")"
        let rows: [String] = (try? withDB { queryUnlocked($0, sql, exclude.map { [$0] } ?? []) { $0.text(0) } }) ?? []
        return Set(rows)
    }

    public func listActiveRuns(strategy: RunStrategyKind) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE status = 'running' AND strategy = ? "
                + "ORDER BY updated_at DESC, rowid DESC",
            [strategy.rawValue])
    }

    private func activeAndClaimingCountUnlocked(_ handle: OpaquePointer, strategy: RunStrategyKind) -> Int {
        let rows: [RunRecord] = queryJSONUnlocked(
            handle,
            "SELECT payload_json FROM runs WHERE strategy = ? AND status IN ('running', 'needs_approval', 'queued')",
            [strategy.rawValue])
        return rows.reduce(into: 0) { count, r in
            if r.status == .running || r.status == .needsApproval
                || (r.status == .queued && r.slotId == "claiming")
            {
                count += 1
            }
        }
    }

    /// Counts active (`running` / `needs_approval`) runs plus in-flight `claiming` queued runs for a non-slot pool.
    public func activeAndClaimingCount(strategy: RunStrategyKind) -> Int {
        (try? withDB { activeAndClaimingCountUnlocked($0, strategy: strategy) }) ?? 0
    }

    /// Atomically verifies pool concurrency (`running + claiming < maxConcurrent`) and claims a queued non-slot run
    /// inside a single `BEGIN IMMEDIATE` transaction so concurrent callers can never exceed the concurrency cap.
    public func tryClaimQueuedNonSlotRun(
        runId: String, strategy: RunStrategyKind, maxConcurrent: Int
    ) -> QueuedTaskSpec? {
        (try? withTransaction { handle -> QueuedTaskSpec? in
            guard activeAndClaimingCountUnlocked(handle, strategy: strategy) < maxConcurrent else { return nil }
            guard var rec: RunRecord = queryJSONUnlocked(
                handle, "SELECT payload_json FROM runs WHERE run_id = ? LIMIT 1", [runId]
            ).first,
                rec.status == .queued, rec.slotId == nil, rec.strategy == strategy,
                let data = rec.queuedSpecJSON?.data(using: .utf8),
                let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data)
            else { return nil }
            rec.slotId = "claiming"
            rec.updatedAt = Date().timeIntervalSince1970
            try writeRunUnlocked(handle, Self.sanitizedForPersistence(rec))
            return decoded
        }) ?? nil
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


    public func findRuns(byBatchId batchId: String) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE batch_id = ? ORDER BY created_at ASC, rowid ASC LIMIT 32", [batchId])
    }

    public func queuedRunCount() -> Int { queryInt("SELECT COUNT(*) FROM runs WHERE status = 'queued'") }

    public func hasPendingApprovalRuns() -> Bool {
        queryInt("SELECT 1 FROM runs WHERE status = 'needs_approval' LIMIT 1") > 0
    }

    public func listPendingApprovalRuns(limit: Int = 16) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE status = 'needs_approval' ORDER BY updated_at ASC LIMIT ?",
            [max(1, limit)])
    }

    public func listQueuedRuns(limit: Int = 50, sessionId: String? = nil) -> [RunRecord] {
        let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = (sid?.isEmpty == false) ? sid : nil
        return queryRuns(
            "SELECT payload_json FROM runs WHERE status = 'queued'\(scoped != nil ? " AND session_id = ?" : "") ORDER BY created_at ASC, rowid ASC LIMIT ?",
            scoped.map { [$0 as any SQLBindable, max(1, limit)] } ?? [max(1, limit)])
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

    public func listRuns(
        limit: Int = 50, activeOnly: Bool = false, sessionId: String? = nil
    ) -> [RunRecord] {
        let trimmedSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptySid = (trimmedSid?.isEmpty == false) ? trimmedSid : nil
        let clauses = [
            nonEmptySid != nil ? "session_id = ?" : "",
            activeOnly ? "status IN ('queued','running','needs_approval')" : "",
        ].filter { !$0.isEmpty }
        let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        let params: [any SQLBindable] =
            if let sid = nonEmptySid { [sid, max(1, limit)] } else { [max(1, limit)] }
        return queryRuns(
            "SELECT payload_json FROM runs\(whereClause) ORDER BY updated_at DESC LIMIT ?",
            params)
    }

    private func queryScopedStatusRuns(
        status: String, extra: String = "", sessionId: String?, includeNull: Bool, since: Double, limit: Int
    ) -> [RunRecord] {
        let trimmed = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = (trimmed?.isEmpty == false && trimmed != "default") ? trimmed : nil
        let sidClause =
            scoped != nil ? " AND \(includeNull ? "(session_id = ? OR session_id IS NULL)" : "session_id = ?")" : ""
        let params: [any SQLBindable] =
            scoped.map { [status, since, $0, max(1, limit)] } ?? [status, since, max(1, limit)]
        return queryRuns(
            "SELECT payload_json FROM runs WHERE status = ?\(extra) AND updated_at >= ?\(sidClause) ORDER BY updated_at DESC LIMIT ?",
            params)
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
            let scopedSid: String? =
                if let sid = sessionId, !sid.isEmpty, sid != "default" { sid } else { nil }
            let nullCutoff = now - 86_400
            let clause =
                scopedSid != nil
                ? " AND (session_id = ? OR (session_id IS NULL AND updated_at >= ?))"
                : " AND (session_id IS NOT NULL OR updated_at >= ?)"
            let params: [any SQLBindable] =
                if let sid = scopedSid { [sid, nullCutoff] } else { [nullCutoff] }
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

    /// Fail-closed upgrade idle gate: inside a single `withDB` read-only critical section, checks for any
    /// running/queued/needs-approval runs or non-claimable slot leases, propagating `SQLITE_BUSY` or any
    /// SQLite/decode failure instead of silently falling back to idle defaults.
    public func assertIdleForUpgrade(now: Double = Date().timeIntervalSince1970) throws {
        try withDB { handle in
            let verStmt = try prepareUnlocked(handle, "PRAGMA user_version")
            defer { sqlite3_finalize(verStmt) }
            let verRC = sqlite3_step(verStmt)
            guard verRC == SQLITE_ROW else { throw sqliteErr(handle, verRC) }
            let userVersion = SQLRow(stmt: verStmt).int(0)
            let verEnd = sqlite3_step(verStmt)
            guard verEnd == SQLITE_DONE else { throw sqliteErr(handle, verEnd) }

            let tblStmt = try prepareUnlocked(
                handle,
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('runs', 'slot_leases')"
            )
            defer { sqlite3_finalize(tblStmt) }
            var tables: Set<String> = []
            while true {
                let rc = sqlite3_step(tblStmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw sqliteErr(handle, rc) }
                if let name = SQLRow(stmt: tblStmt).text(0) { tables.insert(name) }
            }
            if userVersion > 0 && (!tables.contains("runs") || !tables.contains("slot_leases")) {
                throw CommandParseError.invalidInput("拒绝升级：状态账本核心数据表缺失或损坏。")
            }
            if tables.contains("runs") {
                let runStmt = try prepareUnlocked(
                    handle,
                    "SELECT COUNT(*) FROM runs WHERE status IN ('running', 'queued', 'needs_approval')"
                )
                defer { sqlite3_finalize(runStmt) }
                let rc = sqlite3_step(runStmt)
                guard rc == SQLITE_ROW else { throw sqliteErr(handle, rc) }
                let busyRuns = SQLRow(stmt: runStmt).int(0)
                let endRC = sqlite3_step(runStmt)
                guard endRC == SQLITE_DONE else { throw sqliteErr(handle, endRC) }
                if busyRuns > 0 {
                    throw CommandParseError.invalidInput("检测到忙碌任务或槽位，请等待完成后再升级。")
                }
            }
            if tables.contains("slot_leases") {
                let slotStmt = try prepareUnlocked(handle, "SELECT status, payload_json FROM slot_leases")
                defer { sqlite3_finalize(slotStmt) }
                let dec = JSONDecoder()
                while true {
                    let rc = sqlite3_step(slotStmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw sqliteErr(handle, rc) }
                    let row = SQLRow(stmt: slotStmt)
                    let rawStatus = row.text(0) ?? ""
                    guard let rec = row.json(SlotLeaseRecord.self, 1, decoder: dec) else {
                        if rawStatus != "idle" {
                            throw CommandParseError.invalidInput("检测到忙碌任务或槽位，请等待完成后再升级。")
                        }
                        throw CommandParseError.invalidInput("拒绝升级：状态账本槽位租约记录损坏。")
                    }
                    if !rec.isClaimable(at: now) {
                        throw CommandParseError.invalidInput("检测到忙碌任务或槽位，请等待完成后再升级。")
                    }
                }
            }
        }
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
        let sql =
            conversationId != nil
            ? "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE conversation_id = ? AND expires_at >= ? LIMIT 1"
            : "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE expires_at >= ? ORDER BY updated_at DESC LIMIT 1"
        return (try? withDB {
            queryUnlocked($0, sql, conversationId.map { [$0, now] } ?? [now]) {
                TurnIntentRecord(
                    conversationId: $0.text(0) ?? "", allowDowngrade: $0.bool(1), explicitModel: $0.text(2),
                    explicitLevel: $0.text(3), updatedAt: $0.double(4), expiresAt: $0.double(5))
            }.first
        }) ?? nil
    }

    public func latestActiveHumanConversationId(
        withinSeconds: Double = 1800, now: Double = Date().timeIntervalSince1970
    ) -> String? {
        let cutoff = now - max(60, withinSeconds)
        return (try? withDB {
            queryUnlocked(
                $0,
                "SELECT conversation_id FROM turn_intents WHERE updated_at >= ? AND conversation_id != 'default' AND length(conversation_id) > 0 ORDER BY updated_at DESC LIMIT 1",
                [cutoff]
            ) { $0.text(0) }.first
        }) ?? nil
    }

    public func getStickySession(_ conversationId: String) -> SessionStickyRecord? {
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
                ) { r in
                    guard let tier = r.text(0), let reason = r.text(1) else { return nil }
                    return (tier, reason)
                })
        }) ?? [:]
    }

}
