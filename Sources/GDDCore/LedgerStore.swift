import Darwin
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum RunStatus: String, Codable, Sendable, Equatable {
    case queued, running
    case needsApproval = "needs_approval"
    case done, failed, cancelled

    public var isTerminal: Bool { self == .done || self == .failed || self == .cancelled }
    public var isInFlight: Bool { self == .running || self == .needsApproval }
}

public enum RunStrategyKind: String, Codable, Sendable, Equatable {
    case ephemeralAsk = "ask"
    case slotGit = "slot_git"
    case slotPack = "slot_pack"
    case slotReadOnly = "slot_readonly"
    case apiMedia = "api"

    public var usesSlot: Bool {
        self == .slotGit || self == .slotPack || self == .slotReadOnly
    }
}

public struct RunRecord: Codable, Sendable, Equatable {
    public var runId: String
    public var conversationId: String
    public var sessionId: String?
    public var batchId: String?
    public var batchOutputFile: String?
    public var title: String?
    public var roleLabel: String?
    public var mode: GeminiMode
    public var strategy: RunStrategyKind
    public var model: String
    public var level: String?
    public var status: RunStatus
    public var stage: String
    public var reworkCount: Int
    public var maxRework: Int
    public var reviewGate: Bool
    public var detach: Bool
    public var keepHistory: Bool
    public var isTemporary: Bool
    public var slotId: String?
    public var leaseId: String?
    public var branch: String?
    public var folder: String?
    public var sourceRepo: String?
    public var workDir: String?
    public var outputFile: String?
    public var savedTo: String?
    public var runNonce: String
    public var approvalPrompt: String?
    public var approvalButtons: [String]
    public var markdown: String?
    public var steps: [String]
    public var errorReason: String?
    public var note: String?
    public var requestedVerifyProfile: String?
    public var verifyJSON: String?
    public var reviewJSON: String?
    public var harvestJSON: String?
    public var harvested: Bool
    public var notifiedStop: Bool
    public var createdAt: Double
    public var updatedAt: Double
    public var elapsedSeconds: Double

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
        harvested: Bool = false,
        notifiedStop: Bool = false,
        createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970,
        elapsedSeconds: Double = 0
    ) {
        self.runId = runId; self.conversationId = conversationId; self.sessionId = sessionId
        self.batchId = batchId; self.batchOutputFile = batchOutputFile
        self.title = title; self.roleLabel = roleLabel; self.mode = mode; self.strategy = strategy
        self.model = model; self.level = level; self.status = status; self.stage = stage
        self.reworkCount = reworkCount; self.maxRework = maxRework; self.reviewGate = reviewGate
        self.detach = detach; self.keepHistory = keepHistory; self.isTemporary = isTemporary
        self.slotId = slotId; self.leaseId = leaseId; self.branch = branch; self.folder = folder
        self.sourceRepo = sourceRepo; self.workDir = workDir; self.outputFile = outputFile
        self.savedTo = savedTo; self.runNonce = runNonce; self.approvalPrompt = approvalPrompt
        self.approvalButtons = approvalButtons; self.markdown = markdown; self.steps = steps
        self.errorReason = errorReason; self.note = note; self.requestedVerifyProfile = requestedVerifyProfile; self.verifyJSON = verifyJSON
        self.reviewJSON = reviewJSON; self.harvestJSON = harvestJSON; self.harvested = harvested
        self.notifiedStop = notifiedStop; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.elapsedSeconds = elapsedSeconds
    }
}

public struct SlotLeaseRecord: Codable, Sendable, Equatable {
    public var slotId: String
    public var path: String
    public var inode: UInt64?
    public var status: String // idle | acquiring | leased | harvested
    public var leaseId: String?
    public var mode: String? // git | pack | readonly
    public var owner: String?
    public var runId: String?
    public var convId: String?
    public var sourceRepo: String?
    public var baseRef: String?
    public var baseCommit: String?
    public var branch: String?
    public var workDir: String?
    public var acquiredAt: Double?
    public var expiresAt: Double?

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
    public var explicitModel: String?
    public var explicitLevel: String?
    public var updatedAt: Double
    public var expiresAt: Double
}

public struct SessionStickyRecord: Codable, Sendable, Equatable {
    public var conversationId: String
    public var stickyActive: Bool
    public var lastRunId: String?
    public var lastSlotId: String?
    public var lastDigest: String?
    public var lastStopDigest: String?
    public var phase: String? // explore | build | finalize
    public var midTurnKey: String?
    public var updatedAt: Double

    public init(
        conversationId: String,
        stickyActive: Bool,
        lastRunId: String?,
        lastSlotId: String?,
        lastDigest: String?,
        lastStopDigest: String?,
        phase: String? = nil,
        midTurnKey: String? = nil,
        updatedAt: Double
    ) {
        self.conversationId = conversationId
        self.stickyActive = stickyActive
        self.lastRunId = lastRunId
        self.lastSlotId = lastSlotId
        self.lastDigest = lastDigest
        self.lastStopDigest = lastStopDigest
        self.phase = phase
        self.midTurnKey = midTurnKey
        self.updatedAt = updatedAt
    }
}

public struct LedgerSummary: Sendable, Equatable {
    public var totalRuns: Int
    public var runningRuns: Int
    public var needsApprovalRuns: Int
    public var unharvestedDoneRuns: Int
    public var recentRuns: [RunRecord]
    public var approvalRuns: [RunRecord]
}

/// Lightweight SQL aggregate snapshot for fast hook checks (avoids deserializing run payloads).
public struct QuickAttentionSummary: Sendable, Equatable {
    public var approvalRuns: [RunRecord]
    public var unharvestedDoneRuns: Int
}

/// Zero-dependency macOS SQLite3 WAL single source of truth (`0600`) shared atomically
/// across MCP server processes, CLI commands, and lifecycle hooks.
public final class LedgerStore: @unchecked Sendable {
    private static let currentSchemaVersion: Int32 = 2
    public let databaseURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var didPruneExpired = false

    public init(databaseURL: URL = GDDPaths.defaultLedgerDatabaseURL, busyTimeoutMs: Int32 = 5_000) throws {
        self.databaseURL = databaseURL
        let fm = FileManager.default
        let existed = fm.fileExists(atPath: databaseURL.path)
        if !existed {
            try GDDPaths.ensurePrivateDirectory(databaseURL.deletingLastPathComponent())
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        if !existed { _ = Darwin.chmod(databaseURL.path, 0o600) }
        self.db = handle
        // Set busy_timeout before PRAGMA/DDL so short-lived hooks never stall on lock contention.
        sqlite3_busy_timeout(handle, busyTimeoutMs)
        try configureAndMigrate(handle)
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        lock.unlock()
    }

    public static func persistent(stateDir: URL? = nil, busyTimeoutMs: Int32 = 5_000) throws -> LedgerStore {
        let url = stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL
        return try LedgerStore(databaseURL: url, busyTimeoutMs: busyTimeoutMs)
    }

    private func queryInt32Unlocked(_ handle: OpaquePointer, sql: String) -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(stmt, 0)
    }

    private func configureAndMigrate(_ handle: OpaquePointer) throws {
        // Apply per-connection PRAGMAs on EVERY open (WAL is database-wide, but synchronous & foreign_keys are per-connection).
        try execUnlocked(handle, sql: "PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
        // Fast-path: already at current schema version -> skip all DDL statements.
        let existingVer = queryInt32Unlocked(handle, sql: "PRAGMA user_version;")
        if existingVer >= Self.currentSchemaVersion {
            return
        }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS runs (
            run_id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL,
            session_id TEXT,
            batch_id TEXT,
            status TEXT NOT NULL,
            strategy TEXT NOT NULL,
            model TEXT NOT NULL,
            harvested INTEGER NOT NULL DEFAULT 0,
            notified_stop INTEGER NOT NULL DEFAULT 0,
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
        // Idempotent upgrades for pre-v4.1 databases (runs ONCE until user_version == 2).
        try? execUnlocked(handle, sql: "ALTER TABLE runs ADD COLUMN batch_id TEXT;")
        try? execUnlocked(handle, sql: "CREATE INDEX IF NOT EXISTS idx_runs_batch ON runs(batch_id, updated_at DESC);")
        try? execUnlocked(handle, sql: "ALTER TABLE session_sticky ADD COLUMN phase TEXT;")
        try? execUnlocked(handle, sql: "ALTER TABLE session_sticky ADD COLUMN mid_turn_key TEXT;")
        try execUnlocked(handle, sql: "PRAGMA user_version = \(Self.currentSchemaVersion);")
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

    public func upsertRun(_ record: RunRecord) throws {
        var safe = record
        safe.note = safe.note.map(Security.scrubSecrets)
        safe.errorReason = safe.errorReason.map(Security.scrubSecrets)
        safe.approvalPrompt = safe.approvalPrompt.map(Security.scrubSecrets)
        let data = try JSONEncoder().encode(safe)
        let json = String(decoding: data, as: UTF8.self)

        try withDB { handle in
            let sql = """
            INSERT INTO runs(run_id, conversation_id, session_id, batch_id, status, strategy, model, harvested, notified_stop, created_at, updated_at, payload_json)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(run_id) DO UPDATE SET
              conversation_id=excluded.conversation_id,
              session_id=excluded.session_id,
              batch_id=excluded.batch_id,
              status=excluded.status,
              strategy=excluded.strategy,
              model=excluded.model,
              harvested=excluded.harvested,
              notified_stop=excluded.notified_stop,
              updated_at=excluded.updated_at,
              payload_json=excluded.payload_json;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, safe.runId)
            bindText(stmt, 2, safe.conversationId)
            bindOptionalText(stmt, 3, safe.sessionId)
            bindOptionalText(stmt, 4, safe.batchId)
            bindText(stmt, 5, safe.status.rawValue)
            bindText(stmt, 6, safe.strategy.rawValue)
            bindText(stmt, 7, safe.model)
            sqlite3_bind_int(stmt, 8, safe.harvested ? 1 : 0)
            sqlite3_bind_int(stmt, 9, safe.notifiedStop ? 1 : 0)
            sqlite3_bind_double(stmt, 10, safe.createdAt)
            sqlite3_bind_double(stmt, 11, safe.updatedAt)
            bindText(stmt, 12, json)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
            if !didPruneExpired {
                didPruneExpired = true
                pruneExpiredUnlocked(handle, now: safe.updatedAt)
            }
        }
    }

    private func pruneExpiredUnlocked(_ handle: OpaquePointer, now: Double) {
        let sevenDaysAgo = now - (7 * 86_400)
        let statements: [(String, Double)] = [
            ("DELETE FROM runs WHERE status IN ('done','failed','cancelled') AND updated_at < ?;", sevenDaysAgo),
            ("DELETE FROM turn_intents WHERE expires_at < ?;", now - 3600),
            ("DELETE FROM tier_cooldowns WHERE expires_at < ?;", now),
            ("DELETE FROM session_sticky WHERE updated_at < ?;", sevenDaysAgo),
        ]
        for (sql, cutoff) in statements {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, cutoff)
                _ = sqlite3_step(stmt)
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
                rec.note = rec.note.map(Security.scrubSecrets)
                rec.errorReason = rec.errorReason.map(Security.scrubSecrets)
                rec.approvalPrompt = rec.approvalPrompt.map(Security.scrubSecrets)
                let json = String(decoding: try JSONEncoder().encode(rec), as: UTF8.self)
                let sql = """
                UPDATE runs SET conversation_id=?, session_id=?, batch_id=?, status=?, strategy=?, model=?,
                  harvested=?, notified_stop=?, updated_at=?, payload_json=? WHERE run_id=?;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
                }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, rec.conversationId)
                bindOptionalText(stmt, 2, rec.sessionId)
                bindOptionalText(stmt, 3, rec.batchId)
                bindText(stmt, 4, rec.status.rawValue)
                bindText(stmt, 5, rec.strategy.rawValue)
                bindText(stmt, 6, rec.model)
                sqlite3_bind_int(stmt, 7, rec.harvested ? 1 : 0)
                sqlite3_bind_int(stmt, 8, rec.notifiedStop ? 1 : 0)
                sqlite3_bind_double(stmt, 9, rec.updatedAt)
                bindText(stmt, 10, json)
                bindText(stmt, 11, rec.runId)
                let rc = sqlite3_step(stmt)
                guard rc == SQLITE_DONE else {
                    throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
                }
                try execUnlocked(handle, sql: "COMMIT;")
                return rec
            } catch {
                try? execUnlocked(handle, sql: "ROLLBACK;")
                throw error
            }
        }
    }

    public func getRun(_ runId: String) -> RunRecord? {
        (try? withDB { handle in
            querySingleRunUnlocked(handle, whereClause: "run_id = ?", bindValue: runId)
        }) ?? nil
    }

    public func findRun(byConversationId convId: String) -> RunRecord? {
        (try? withDB { handle in
            querySingleRunUnlocked(handle, whereClause: "conversation_id = ? ORDER BY updated_at DESC LIMIT 1", bindValue: convId)
        }) ?? nil
    }

    public func findRuns(byBatchId batchId: String) -> [RunRecord] {
        (try? withDB { handle in
            let sql = "SELECT payload_json FROM runs WHERE batch_id = ? ORDER BY created_at ASC LIMIT 16;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, batchId)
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

    public func latestActiveHumanConversationId(withinSeconds: Double = 1800, now: Double = Date().timeIntervalSince1970) -> String? {
        let cutoff = now - max(60, withinSeconds)
        return (try? withDB { handle in
            let sql = """
            SELECT conversation_id FROM turn_intents
            WHERE updated_at >= ? AND conversation_id != 'default' AND length(conversation_id) > 0
            ORDER BY updated_at DESC LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, cutoff)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return colText(stmt, 0)
        }) ?? nil
    }

    public func listRuns(limit: Int = 50, activeOnly: Bool = false) -> [RunRecord] {
        (try? withDB { handle in
            let sql = activeOnly
                ? "SELECT payload_json FROM runs WHERE status IN ('queued','running','needs_approval') ORDER BY updated_at DESC LIMIT ?;"
                : "SELECT payload_json FROM runs ORDER BY updated_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
            return decodeRunRows(stmt)
        }) ?? []
    }

    public func summary(limit: Int = 20) -> LedgerSummary {
        let recent = listRuns(limit: limit, activeOnly: false)
        let stats: (total: Int, running: Int, unharvested: Int, approvals: [RunRecord]) = (try? withDB { handle in
            let total = Int(queryInt32Unlocked(handle, sql: "SELECT COUNT(*) FROM runs;"))
            let running = Int(queryInt32Unlocked(handle, sql: "SELECT COUNT(*) FROM runs WHERE status IN ('queued','running');"))
            let unharvested = Int(queryInt32Unlocked(handle, sql: "SELECT COUNT(*) FROM runs WHERE status = 'done' AND strategy IN ('slot_git','slot_pack','slot_readonly') AND harvested = 0;"))
            var approvals: [RunRecord] = []
            let sql = "SELECT payload_json FROM runs WHERE status = 'needs_approval' ORDER BY updated_at DESC LIMIT 20;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                approvals = decodeRunRows(stmt)
            }
            return (total, running, unharvested, approvals)
        }) ?? (recent.count, 0, 0, [])
        return LedgerSummary(
            totalRuns: stats.total,
            runningRuns: stats.running,
            needsApprovalRuns: stats.approvals.count,
            unharvestedDoneRuns: stats.unharvested,
            recentRuns: recent,
            approvalRuns: stats.approvals
        )
    }

    /// Ultra-fast session-scoped attention check for PreInvocation hooks (zero 200-row JSON parsing!).
    public func quickAttentionSummary(sessionId: String?) -> QuickAttentionSummary {
        (try? withDB { handle in
            let scopeClause = (sessionId?.isEmpty == false && sessionId != "default")
                ? " AND (session_id = ? OR session_id IS NULL)"
                : ""
            let apprSQL = "SELECT payload_json FROM runs WHERE status = 'needs_approval'\(scopeClause) ORDER BY updated_at DESC LIMIT 5;"
            var approvals: [RunRecord] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, apprSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                if !scopeClause.isEmpty, let sid = sessionId { bindText(stmt, 1, sid) }
                approvals = decodeRunRows(stmt)
            }

            let unhSQL = "SELECT COUNT(*) FROM runs WHERE status = 'done' AND strategy IN ('slot_git','slot_pack','slot_readonly') AND harvested = 0\(scopeClause);"
            var unharvested = 0
            var cStmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, unhSQL, -1, &cStmt, nil) == SQLITE_OK, let cStmt {
                defer { sqlite3_finalize(cStmt) }
                if !scopeClause.isEmpty, let sid = sessionId { bindText(cStmt, 1, sid) }
                if sqlite3_step(cStmt) == SQLITE_ROW { unharvested = Int(sqlite3_column_int(cStmt, 0)) }
            }
            return QuickAttentionSummary(approvalRuns: approvals, unharvestedDoneRuns: unharvested)
        }) ?? QuickAttentionSummary(approvalRuns: [], unharvestedDoneRuns: 0)
    }

    /// Returns active running slot runs scoped to `sessionId` (used by Stop hook to peek `STATUS.json` beacons in <0.2ms).
    public func runningSlotRuns(sessionId: String?) -> [RunRecord] {
        guard let sessionId, !sessionId.isEmpty, sessionId != "default" else { return [] }
        return (try? withDB { handle in
            let sql = """
            SELECT payload_json FROM runs
            WHERE session_id = ?
              AND status = 'running'
              AND strategy IN ('slot_git','slot_pack','slot_readonly')
            ORDER BY updated_at DESC LIMIT 8;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, sessionId)
            return decodeRunRows(stmt)
        }) ?? []
    }
    public func unnotifiedAttentionRuns(
        sessionId: String? = nil,
        sinceEpoch: Double = Date().timeIntervalSince1970 - 3600
    ) -> [RunRecord] {
        (try? withDB { handle in
            let hasScope = (sessionId?.isEmpty == false && sessionId != "default")
            let scopeClause = hasScope ? " AND (session_id = ? OR session_id IS NULL)" : ""
            let sql = """
            SELECT payload_json FROM runs
            WHERE updated_at >= ?
              AND notified_stop = 0
              AND (status = 'needs_approval' OR (status = 'done' AND strategy IN ('slot_git','slot_pack','slot_readonly') AND harvested = 0))\(scopeClause)
            ORDER BY updated_at DESC LIMIT 10;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, sinceEpoch)
            if hasScope, let sid = sessionId { bindText(stmt, 2, sid) }
            return decodeRunRows(stmt)
        }) ?? []
    }

    // MARK: - Slots (ACID Transactions)

    public func loadAllSlots() -> [SlotLeaseRecord] {
        (try? withDB { handle in
            let sql = "SELECT payload_json FROM slot_leases ORDER BY slot_id ASC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [SlotLeaseRecord] = []
            let dec = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0),
                   let data = String(cString: ptr).data(using: .utf8),
                   let rec = try? dec.decode(SlotLeaseRecord.self, from: data) {
                    out.append(rec)
                }
            }
            return out
        }) ?? []
    }

    public func saveSlot(_ rec: SlotLeaseRecord) throws {
        let json = String(decoding: try JSONEncoder().encode(rec), as: UTF8.self)
        let now = Date().timeIntervalSince1970
        try withDB { handle in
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
    }

    public func withSlotTransaction<T>(_ body: (inout [String: SlotLeaseRecord]) throws -> T) throws -> T {
        try withDB { handle in
            try execUnlocked(handle, sql: "BEGIN IMMEDIATE;")
            do {
                var map: [String: SlotLeaseRecord] = [:]
                let sql = "SELECT payload_json FROM slot_leases;"
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                    defer { sqlite3_finalize(stmt) }
                    let dec = JSONDecoder()
                    while sqlite3_step(stmt) == SQLITE_ROW {
                        if let ptr = sqlite3_column_text(stmt, 0),
                           let data = String(cString: ptr).data(using: .utf8),
                           let rec = try? dec.decode(SlotLeaseRecord.self, from: data) {
                            map[rec.slotId] = rec
                        }
                    }
                }
                let result = try body(&map)
                let now = Date().timeIntervalSince1970
                let enc = JSONEncoder()
                for (_, rec) in map {
                    let json = String(decoding: try enc.encode(rec), as: UTF8.self)
                    let up = """
                    INSERT INTO slot_leases(slot_id, status, lease_id, run_id, updated_at, payload_json)
                    VALUES(?, ?, ?, ?, ?, ?)
                    ON CONFLICT(slot_id) DO UPDATE SET
                      status=excluded.status, lease_id=excluded.lease_id, run_id=excluded.run_id,
                      updated_at=excluded.updated_at, payload_json=excluded.payload_json;
                    """
                    var ustmt: OpaquePointer?
                    guard sqlite3_prepare_v2(handle, up, -1, &ustmt, nil) == SQLITE_OK, let ustmt else {
                        throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
                    }
                    defer { sqlite3_finalize(ustmt) }
                    bindText(ustmt, 1, rec.slotId)
                    bindText(ustmt, 2, rec.status)
                    bindOptionalText(ustmt, 3, rec.leaseId)
                    bindOptionalText(ustmt, 4, rec.runId)
                    sqlite3_bind_double(ustmt, 5, now)
                    bindText(ustmt, 6, json)
                    guard sqlite3_step(ustmt) == SQLITE_DONE else {
                        throw NSError(domain: "GDDLedger", code: Int(sqlite3_errcode(handle)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
                    }
                }
                try execUnlocked(handle, sql: "COMMIT;")
                return result
            } catch {
                try? execUnlocked(handle, sql: "ROLLBACK;")
                throw error
            }
        }
    }

    // MARK: - Turn Intents (Anti-Downgrade Human Receipts), Sticky Sessions & Cooldowns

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
        }
    }

    public func latestActiveTurnIntent(conversationId: String? = nil, now: Double = Date().timeIntervalSince1970) -> TurnIntentRecord? {
        (try? withDB { handle in
            let sql: String
            if conversationId != nil {
                sql = "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE conversation_id = ? AND expires_at >= ? LIMIT 1;"
            } else {
                sql = "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at FROM turn_intents WHERE expires_at >= ? ORDER BY updated_at DESC LIMIT 1;"
            }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            if let cid = conversationId {
                bindText(stmt, 1, cid)
                sqlite3_bind_double(stmt, 2, now)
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
    }

    public func getStickySession(_ conversationId: String) -> SessionStickyRecord? {
        (try? withDB { handle in
            let sql = "SELECT conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, last_stop_digest, phase, mid_turn_key, updated_at FROM session_sticky WHERE conversation_id = ? LIMIT 1;"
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
                lastStopDigest: colText(stmt, 5),
                phase: colText(stmt, 6),
                midTurnKey: colText(stmt, 7),
                updatedAt: sqlite3_column_double(stmt, 8)
            )
        }) ?? nil
    }

    public func upsertStickySession(_ rec: SessionStickyRecord) throws {
        try withDB { handle in
            let sql = """
            INSERT INTO session_sticky(conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, last_stop_digest, phase, mid_turn_key, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id) DO UPDATE SET
              sticky_active=excluded.sticky_active, last_run_id=excluded.last_run_id,
              last_slot_id=excluded.last_slot_id, last_digest=excluded.last_digest,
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
            bindOptionalText(stmt, 6, rec.lastStopDigest)
            bindOptionalText(stmt, 7, rec.phase)
            bindOptionalText(stmt, 8, rec.midTurnKey)
            sqlite3_bind_double(stmt, 9, rec.updatedAt)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw NSError(domain: "GDDLedger", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
            }
        }
    }

    public func setTierCooldown(tier: String, durationSeconds: Double, reason: String) {
        let until = Date().timeIntervalSince1970 + max(1, durationSeconds)
        try? withDB { handle in
            let sql = """
            INSERT INTO tier_cooldowns(tier, until_epoch, reason) VALUES(?, ?, ?)
            ON CONFLICT(tier) DO UPDATE SET until_epoch=excluded.until_epoch, reason=excluded.reason;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tier.lowercased())
            sqlite3_bind_double(stmt, 2, until)
            bindText(stmt, 3, Security.scrubSecrets(reason))
            _ = sqlite3_step(stmt)
        }
    }

    public func isTierCoolingDown(_ tier: String, now: Double = Date().timeIntervalSince1970) -> Bool {
        (try? withDB { handle in
            let sql = "SELECT until_epoch FROM tier_cooldowns WHERE tier = ? LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, tier.lowercased())
            guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
            return sqlite3_column_double(stmt, 0) > now
        }) ?? false
    }

    public func activeCooldowns(now: Double = Date().timeIntervalSince1970) -> [String: String] {
        (try? withDB { handle in
            let sql = "SELECT tier, reason FROM tier_cooldowns WHERE until_epoch > ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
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
        let sql = "SELECT payload_json FROM runs WHERE \(whereClause);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, bindValue)
        return decodeRunRows(stmt).first
    }

    private func decodeRunRows(_ stmt: OpaquePointer) -> [RunRecord] {
        var out: [RunRecord] = []
        let dec = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 0),
               let data = String(cString: ptr).data(using: .utf8),
               let rec = try? dec.decode(RunRecord.self, from: data) {
                out.append(rec)
            }
        }
        return out
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        value.withCString { cStr in
            _ = sqlite3_bind_text(stmt, idx, cStr, -1, sqliteTransient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value { bindText(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }
}
