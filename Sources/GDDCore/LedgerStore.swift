import Darwin
import Foundation
import SQLite3
import os

internal let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

internal enum SQLValue {
    case text(String)
    case int64(Int64)
    case double(Double)
    case data(Data)
    case null
}

internal protocol SQLBindable { var sqlValue: SQLValue { get } }

extension SQLValue: SQLBindable { internal var sqlValue: SQLValue { self } }

extension String: SQLBindable { internal var sqlValue: SQLValue { .text(self) } }

extension Int: SQLBindable { internal var sqlValue: SQLValue { .int64(Int64(self)) } }

extension Int32: SQLBindable { internal var sqlValue: SQLValue { .int64(Int64(self)) } }

extension Int64: SQLBindable { internal var sqlValue: SQLValue { .int64(self) } }

extension Double: SQLBindable { internal var sqlValue: SQLValue { .double(self) } }

extension Bool: SQLBindable { internal var sqlValue: SQLValue { .int64(self ? 1 : 0) } }

extension Data: SQLBindable { internal var sqlValue: SQLValue { .data(self) } }

extension Optional: SQLBindable where Wrapped: SQLBindable {
    internal var sqlValue: SQLValue { self?.sqlValue ?? .null }
}

internal struct SQLRow {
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
    public let databaseURL: URL
    public let isReadOnly: Bool
    internal let inFlightClaimingRunIds = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private let lock = NSLock()
    private var db: OpaquePointer?
    internal var siblingStateDir: URL { databaseURL.deletingLastPathComponent() }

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

    internal func sqliteErr(_ handle: OpaquePointer, _ code: Int32? = nil) -> NSError {
        NSError(
            domain: "GDDLedger", code: Int(code ?? sqlite3_errcode(handle)),
            userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
    }

    internal func prepareUnlocked(
        _ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []
    ) throws -> OpaquePointer {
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

    internal func stepDoneUnlocked(_ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []) throws {
        let stmt = try prepareUnlocked(handle, sql, params)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else { throw sqliteErr(handle, rc) }
    }

    internal func queryUnlocked<T>(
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

    internal func queryIntUnlocked(_ handle: OpaquePointer, _ sql: String, _ params: [any SQLBindable] = []) -> Int {
        queryUnlocked(handle, sql, params) { $0.int(0) }.first ?? 0
    }

    internal func queryJSONUnlocked<T: Decodable>(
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

    internal func withDB<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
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

    internal func withTransaction<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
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
            let existing = Set(
                queryUnlocked(
                    handle,
                    "SELECT name FROM sqlite_master WHERE type = 'index' "
                        + "AND name IN ('idx_runs_status_strategy','idx_runs_updated','idx_runs_status_created')"
                ) { $0.text(0) })
            let requiredIndexes: [(String, String)] = [
                (
                    "idx_runs_status_strategy",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_strategy "
                        + "ON runs(status, strategy, updated_at DESC)"
                ),
                (
                    "idx_runs_updated",
                    "CREATE INDEX IF NOT EXISTS idx_runs_updated ON runs(updated_at DESC)"
                ),
                (
                    "idx_runs_status_created",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_created ON runs(status, created_at)"
                ),
            ]
            for (name, ddl) in requiredIndexes where !existing.contains(name) {
                try? execUnlocked(handle, ddl)
            }
            return
        }
        try execUnlocked(handle, "BEGIN IMMEDIATE")
        do {
            let currentVer = Int32(queryIntUnlocked(handle, "PRAGMA user_version"))
            if currentVer < Self.currentSchemaVersion {
                if currentVer > 0 {
                    try? execUnlocked(handle, "ALTER TABLE runs ADD COLUMN batch_id TEXT")
                    try? execUnlocked(
                        handle, "ALTER TABLE runs ADD COLUMN delivery_state TEXT NOT NULL DEFAULT 'running'")
                }
                let ddlStatements = [
                    "CREATE TABLE IF NOT EXISTS runs ("
                        + "run_id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL, session_id TEXT, batch_id TEXT, "
                        + "status TEXT NOT NULL, delivery_state TEXT NOT NULL DEFAULT 'running', "
                        + "strategy TEXT NOT NULL, model TEXT NOT NULL, created_at REAL NOT NULL, "
                        + "updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status ON runs(status, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_conv ON runs(conversation_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_session ON runs(session_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_batch ON runs(batch_id, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_delivery ON runs(delivery_state, status, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_strategy ON runs(status, strategy, updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_updated ON runs(updated_at DESC)",
                    "CREATE INDEX IF NOT EXISTS idx_runs_status_created ON runs(status, created_at)",
                    "CREATE TABLE IF NOT EXISTS slot_leases ("
                        + "slot_id TEXT PRIMARY KEY, status TEXT NOT NULL, lease_id TEXT, run_id TEXT, "
                        + "updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS turn_intents ("
                        + "conversation_id TEXT PRIMARY KEY, allow_downgrade INTEGER NOT NULL DEFAULT 0, "
                        + "explicit_model TEXT, explicit_level TEXT, updated_at REAL NOT NULL, "
                        + "expires_at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS session_sticky ("
                        + "conversation_id TEXT PRIMARY KEY, sticky_active INTEGER NOT NULL DEFAULT 0, "
                        + "last_run_id TEXT, last_slot_id TEXT, last_digest TEXT, last_global_digest TEXT, "
                        + "last_stop_digest TEXT, phase TEXT, mid_turn_key TEXT, updated_at REAL NOT NULL)",
                    "CREATE TABLE IF NOT EXISTS tier_cooldowns ("
                        + "tier TEXT PRIMARY KEY, until_epoch REAL NOT NULL, reason TEXT NOT NULL)",
                ]
                for ddl in ddlStatements { try execUnlocked(handle, ddl) }
                try execUnlocked(handle, "PRAGMA user_version = \(Self.currentSchemaVersion)")
            }
            try execUnlocked(handle, "COMMIT")
        } catch {
            try? execUnlocked(handle, "ROLLBACK")
            throw error
        }
    }

    internal func writeRunUnlocked(_ handle: OpaquePointer, _ r: RunRecord) throws {
        let sql =
            "INSERT INTO runs(run_id, conversation_id, session_id, batch_id, status, delivery_state, "
            + "strategy, model, created_at, updated_at, payload_json) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
            + "ON CONFLICT(run_id) DO UPDATE SET conversation_id=excluded.conversation_id, "
            + "session_id=excluded.session_id, batch_id=excluded.batch_id, status=excluded.status, "
            + "delivery_state=excluded.delivery_state, strategy=excluded.strategy, model=excluded.model, "
            + "updated_at=excluded.updated_at, payload_json=excluded.payload_json"
        try stepDoneUnlocked(
            handle,
            sql,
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

    private func mutateRunUnlocked(
        _ handle: OpaquePointer, _ runId: String, _ transform: (inout RunRecord) -> Void
    ) throws -> RunRecord? {
        guard
            var rec: RunRecord = queryJSONUnlocked(
                handle, "SELECT payload_json FROM runs WHERE run_id = ?", [runId]
            ).first
        else { return nil }
        transform(&rec)
        rec.updatedAt = Date.nowUnix
        rec = Self.sanitizedForPersistence(rec)
        try writeRunUnlocked(handle, rec)
        return rec
    }

    @discardableResult
    public func mutateRun(_ runId: String, _ transform: (inout RunRecord) -> Void) throws -> RunRecord? {
        try withTransaction { try mutateRunUnlocked($0, runId, transform) }
    }

    public func getRun(_ runId: String) -> RunRecord? {
        queryRuns("SELECT payload_json FROM runs WHERE run_id = ?", [runId]).first
    }

    public func findRun(byConversationId convId: String) -> RunRecord? {
        queryRuns("SELECT payload_json FROM runs WHERE conversation_id = ? ORDER BY updated_at DESC LIMIT 1", [convId])
            .first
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
        let clause = exclude != nil ? " AND run_id != ?" : ""
        let sql = "SELECT DISTINCT conversation_id FROM runs WHERE conversation_id GLOB 'c_*'\(clause)"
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
            rec.updatedAt = Date.nowUnix
            try writeRunUnlocked(handle, Self.sanitizedForPersistence(rec))
            return decoded
        }) ?? nil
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

    private static func nonDefaultSessionId(_ raw: String?) -> String? {
        guard let clean = raw?.nonEmptyTrimmed, clean != "default" else { return nil }
        return clean
    }

    public func listQueuedRuns(limit: Int = 50, sessionId: String? = nil) -> [RunRecord] {
        let scoped = sessionId?.nonEmptyTrimmed
        let sidClause = scoped != nil ? " AND session_id = ?" : ""
        return queryRuns(
            "SELECT payload_json FROM runs WHERE status = 'queued'\(sidClause) "
                + "ORDER BY created_at ASC, rowid ASC LIMIT ?",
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
            "SELECT COUNT(*) FROM runs WHERE session_id = ? "
                + "AND (status IN ('queued','running','needs_approval') OR updated_at >= ?) LIMIT 1",
            [sessionId, sinceEpoch]) > 0
    }

    public func listRuns(
        limit: Int = 50, activeOnly: Bool = false, sessionId: String? = nil
    ) -> [RunRecord] {
        let nonEmptySid = sessionId?.nonEmptyTrimmed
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
        let scoped = Self.nonDefaultSessionId(sessionId)
        let sidClause =
            scoped != nil ? " AND \(includeNull ? "(session_id = ? OR session_id IS NULL)" : "session_id = ?")" : ""
        let params: [any SQLBindable] =
            scoped.map { [status, since, $0, max(1, limit)] } ?? [status, since, max(1, limit)]
        return queryRuns(
            "SELECT payload_json FROM runs WHERE status = ?\(extra) AND updated_at >= ?\(sidClause) "
                + "ORDER BY updated_at DESC LIMIT ?",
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
        sinceEpoch: Double = Date.nowUnix - 86_400, limit: Int = 12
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
        let effSid = sessionId?.nonEmptyTrimmed
        let recent = listRuns(limit: limit, activeOnly: false, sessionId: effSid)
        let whereScope = effSid != nil ? " WHERE session_id = ?" : ""
        let sidParams: [any SQLBindable] = effSid.map { [$0 as any SQLBindable] } ?? []
        let stats: (Int, Int, Int, Int, Int, [RunRecord]) =
            (try? withDB { handle in
                let countSQL =
                    "SELECT COUNT(*), "
                    + "COALESCE(SUM(CASE WHEN status='queued' THEN 1 ELSE 0 END),0), "
                    + "COALESCE(SUM(CASE WHEN status='running' THEN 1 ELSE 0 END),0), "
                    + "COALESCE(SUM(CASE WHEN status='done' "
                    + "AND delivery_state='pending_delivery' THEN 1 ELSE 0 END),0), "
                    + "COALESCE(SUM(CASE WHEN status='needs_approval' THEN 1 ELSE 0 END),0) "
                    + "FROM runs\(whereScope)"
                let c =
                    queryUnlocked(handle, countSQL, sidParams) {
                        ($0.int(0), $0.int(1), $0.int(2), $0.int(3), $0.int(4))
                    }.first ?? (0, 0, 0, 0, 0)
                let approvalSQL =
                    effSid != nil
                    ? "SELECT payload_json FROM runs WHERE session_id = ? AND status = 'needs_approval' "
                        + "ORDER BY updated_at DESC LIMIT 20"
                    : "SELECT payload_json FROM runs WHERE status = 'needs_approval' "
                        + "ORDER BY updated_at DESC LIMIT 20"
                return (c.0, c.1, c.2, c.3, c.4, queryJSONUnlocked(handle, approvalSQL, sidParams))
            }) ?? (recent.count, 0, 0, 0, 0, [])
        return LedgerSummary(
            totalRuns: stats.0, queuedRuns: stats.1, runningRuns: stats.2, needsApprovalRuns: stats.4,
            pendingDeliveryRuns: stats.3, recentRuns: recent, approvalRuns: stats.5)
    }

    public func quickAttentionSummary(
        sessionId: String?, now: Double = Date.nowUnix
    ) -> QuickAttentionSummary {
        (try? withDB { handle in
            let scopedSid = Self.nonDefaultSessionId(sessionId)
            let nullCutoff = now - 86_400
            let clause =
                scopedSid != nil
                ? " AND (session_id = ? OR (session_id IS NULL AND updated_at >= ?))"
                : " AND (session_id IS NOT NULL OR updated_at >= ?)"
            let params: [any SQLBindable] =
                if let sid = scopedSid { [sid, nullCutoff] } else { [nullCutoff] }
            let approvalSQL =
                "SELECT payload_json FROM runs WHERE status = 'needs_approval'\(clause) "
                + "ORDER BY updated_at DESC LIMIT 5"
            let pendingCountSQL =
                "SELECT COUNT(*) FROM runs WHERE status = 'done' AND delivery_state = 'pending_delivery'\(clause)"
            let pendingIdsSQL =
                "SELECT run_id FROM runs WHERE status = 'done' AND delivery_state = 'pending_delivery'\(clause) "
                + "ORDER BY updated_at DESC LIMIT 5"
            return QuickAttentionSummary(
                approvalRuns: queryJSONUnlocked(handle, approvalSQL, params),
                pendingDeliveryRuns: queryIntUnlocked(handle, pendingCountSQL, params),
                pendingDeliveryRunIds: queryUnlocked(handle, pendingIdsSQL, params) { $0.text(0) })
        }) ?? QuickAttentionSummary(approvalRuns: [], pendingDeliveryRuns: 0)
    }

    public func runningSlotRuns(sessionId: String?) -> [RunRecord] {
        guard let sessionId, !sessionId.isEmpty, sessionId != "default" else { return [] }
        return queryRuns(
            "SELECT payload_json FROM runs WHERE session_id = ? AND status = 'running' "
                + "AND strategy IN ('slot_git','slot_pack','slot_readonly') ORDER BY updated_at DESC LIMIT 12",
            [sessionId])
    }

    public func recentSessionRuns(
        sessionId: String, sinceEpoch: Double = Date.nowUnix - 2700, limit: Int = 24
    ) -> [RunRecord] {
        guard !sessionId.isEmpty, sessionId != "default" else { return [] }
        return queryRuns(
            "SELECT payload_json FROM runs WHERE session_id = ? AND (updated_at >= ? OR created_at >= ?) "
                + "ORDER BY updated_at DESC LIMIT ?",
            [sessionId, sinceEpoch, sinceEpoch, max(1, limit)])
    }

    public struct RunStatusCounts: Sendable, Equatable {
        public var total: Int = 0
        public var queued: Int = 0
        public var running: Int = 0
        public var needsApproval: Int = 0
        public var pendingDelivery: Int = 0
    }

    public func statusCounts(sessionId: String? = nil) -> RunStatusCounts {
        let effSid = sessionId?.nonEmptyTrimmed
        let whereScope = effSid != nil ? " WHERE session_id = ?" : ""
        let params: [any SQLBindable] = effSid.map { [$0 as any SQLBindable] } ?? []
        let sql =
            "SELECT status, delivery_state, COUNT(*) FROM runs\(whereScope) GROUP BY status, delivery_state"
        return (try? withDB { handle in
            var out = RunStatusCounts()
            let rows = queryUnlocked(handle, sql, params) {
                ($0.text(0) ?? "", $0.text(1) ?? "", $0.int(2))
            }
            for (st, deliv, cnt) in rows {
                out.total += cnt
                switch st {
                case "queued": out.queued += cnt
                case "running": out.running += cnt
                case "needs_approval": out.needsApproval += cnt
                case "done": if deliv == "pending_delivery" { out.pendingDelivery += cnt }
                default: break
                }
            }
            return out
        }) ?? RunStatusCounts()
    }

    public func activeRunningAndQueuedCounts() -> (running: Int, queued: Int) {
        (try? withDB {
            queryUnlocked(
                $0,
                "SELECT COALESCE(SUM(CASE WHEN status='running' THEN 1 ELSE 0 END),0), "
                    + "COALESCE(SUM(CASE WHEN status='queued' THEN 1 ELSE 0 END),0) "
                    + "FROM runs WHERE status IN ('running','queued')"
            ) { ($0.int(0), $0.int(1)) }.first ?? (0, 0)
        }) ?? (0, 0)
    }

    public func listActiveSlotRuns(limit: Int = 24) -> [RunRecord] {
        queryRuns(
            "SELECT payload_json FROM runs WHERE status='running' "
                + "AND strategy IN ('slot_git','slot_pack','slot_readonly') ORDER BY updated_at ASC LIMIT ?",
            [max(1, limit)])
    }

    public func loadAllSlots() -> [SlotLeaseRecord] {
        (try? withDB { queryJSONUnlocked($0, "SELECT payload_json FROM slot_leases ORDER BY slot_id ASC") }) ?? []
    }

    private static let slotUpsertSQL =
        "INSERT INTO slot_leases(slot_id, status, lease_id, run_id, updated_at, payload_json) "
        + "VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(slot_id) DO UPDATE SET status=excluded.status, "
        + "lease_id=excluded.lease_id, run_id=excluded.run_id, updated_at=excluded.updated_at, "
        + "payload_json=excluded.payload_json"

    public func withSlotTransaction<T>(_ body: (inout [String: SlotLeaseRecord]) throws -> T) throws -> T {
        try withSlotAndRunTransaction { map, _, _ in try body(&map) }
    }

    public func withSlotAndRunTransaction<T>(
        _ body: (
            inout [String: SlotLeaseRecord],
            (String) -> RunRecord?,
            (String, (inout RunRecord) -> Void) throws -> RunRecord?
        ) throws -> T
    ) throws -> T {
        try withTransaction { handle in
            let rows: [SlotLeaseRecord] = queryJSONUnlocked(handle, "SELECT payload_json FROM slot_leases")
            var map = Dictionary(uniqueKeysWithValues: rows.map { ($0.slotId, $0) })
            let initialKeys = Set(map.keys)
            let readRun: (String) -> RunRecord? = {
                self.queryJSONUnlocked(handle, "SELECT payload_json FROM runs WHERE run_id = ?", [$0]).first
            }
            let editRun: (String, (inout RunRecord) -> Void) throws -> RunRecord? = {
                try self.mutateRunUnlocked(handle, $0, $1)
            }
            let result = try body(&map, readRun, editRun)
            let now = Date.nowUnix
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
        let sql =
            "INSERT INTO turn_intents(conversation_id, allow_downgrade, explicit_model, explicit_level, "
            + "updated_at, expires_at) VALUES(?, ?, ?, ?, ?, ?) ON CONFLICT(conversation_id) DO UPDATE SET "
            + "allow_downgrade=excluded.allow_downgrade, explicit_model=excluded.explicit_model, "
            + "explicit_level=excluded.explicit_level, updated_at=excluded.updated_at, "
            + "expires_at=excluded.expires_at"
        try writeStep(
            sql,
            [i.conversationId, i.allowDowngrade, i.explicitModel, i.explicitLevel, i.updatedAt, i.expiresAt])
    }

    public func latestActiveTurnIntent(
        conversationId: String? = nil, now: Double = Date.nowUnix
    ) -> TurnIntentRecord? {
        let sql =
            conversationId != nil
            ? "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at "
                + "FROM turn_intents WHERE conversation_id = ? AND expires_at >= ? LIMIT 1"
            : "SELECT conversation_id, allow_downgrade, explicit_model, explicit_level, updated_at, expires_at "
                + "FROM turn_intents WHERE expires_at >= ? ORDER BY updated_at DESC LIMIT 1"
        return (try? withDB {
            queryUnlocked($0, sql, conversationId.map { [$0, now] } ?? [now]) {
                TurnIntentRecord(
                    conversationId: $0.text(0) ?? "", allowDowngrade: $0.bool(1), explicitModel: $0.text(2),
                    explicitLevel: $0.text(3), updatedAt: $0.double(4), expiresAt: $0.double(5))
            }.first
        }) ?? nil
    }

    public func latestActiveHumanConversationId(
        withinSeconds: Double = 1800, now: Double = Date.nowUnix
    ) -> String? {
        let cutoff = now - max(60, withinSeconds)
        return (try? withDB {
            queryUnlocked(
                $0,
                "SELECT conversation_id FROM turn_intents WHERE updated_at >= ? "
                    + "AND conversation_id != 'default' AND length(conversation_id) > 0 "
                    + "ORDER BY updated_at DESC LIMIT 1",
                [cutoff]
            ) { $0.text(0) }.first
        }) ?? nil
    }

    public func getStickySession(_ conversationId: String) -> SessionStickyRecord? {
        (try? withDB {
            queryUnlocked(
                $0,
                "SELECT conversation_id, sticky_active, last_run_id, last_slot_id, last_digest, "
                    + "last_global_digest, last_stop_digest, phase, mid_turn_key, updated_at "
                    + "FROM session_sticky WHERE conversation_id = ? LIMIT 1",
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
        let sql =
            "INSERT INTO session_sticky(conversation_id, sticky_active, last_run_id, last_slot_id, "
            + "last_digest, last_global_digest, last_stop_digest, phase, mid_turn_key, updated_at) "
            + "VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(conversation_id) DO UPDATE SET "
            + "sticky_active=excluded.sticky_active, last_run_id=excluded.last_run_id, "
            + "last_slot_id=excluded.last_slot_id, last_digest=excluded.last_digest, "
            + "last_global_digest=excluded.last_global_digest, last_stop_digest=excluded.last_stop_digest, "
            + "phase=excluded.phase, mid_turn_key=excluded.mid_turn_key, updated_at=excluded.updated_at"
        try writeStep(
            sql,
            [
                r.conversationId, r.stickyActive, r.lastRunId, r.lastSlotId, r.lastDigest, r.lastGlobalDigest,
                r.lastStopDigest, r.phase, r.midTurnKey, r.updatedAt,
            ])
    }

    public func setTierCooldown(tier: String, durationSeconds: Double, reason: String) {
        let sql =
            "INSERT INTO tier_cooldowns(tier, until_epoch, reason) VALUES(?, ?, ?) "
            + "ON CONFLICT(tier) DO UPDATE SET until_epoch=excluded.until_epoch, reason=excluded.reason"
        try? writeStep(
            sql,
            [tier.lowercased(), Date.nowUnix + max(1, durationSeconds), Security.scrubSecrets(reason)])
    }

    public func isTierCoolingDown(_ tier: String, now: Double = Date.nowUnix) -> Bool {
        ((try? withDB {
            queryUnlocked($0, "SELECT until_epoch FROM tier_cooldowns WHERE tier = ? LIMIT 1", [tier.lowercased()]) {
                $0.double(0)
            }.first
        }) ?? nil).map { $0 > now } ?? false
    }

    public func activeCooldowns(now: Double = Date.nowUnix) -> [String: String] {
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
