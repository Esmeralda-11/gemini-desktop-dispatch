import Darwin
import Foundation
import SQLite3

extension LedgerStore {
    public static func sanitizedForPersistence(_ record: RunRecord) -> RunRecord {
        var safe = record
        if safe.status != .done && safe.deliveryState != .running { safe.deliveryState = .running }
        if !safe.status.isTerminal {
            safe.sidebarCleanedAt = nil
            safe.sidebarCleanupState = nil
        }
        safe.title = safe.title.map(Security.scrubSecrets)
        safe.roleLabel = safe.roleLabel.map(Security.scrubSecrets)
        safe.note = safe.note.map(Security.scrubSecrets)
        let trimmedErr = safe.errorReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        safe.errorReason =
            (safe.status == .failed || (trimmedErr?.isEmpty == false))
            ? Security.scrubSecrets(
                FailureReasonSanitizer.sanitize(
                    safe.status == .failed ? safe.errorReason : trimmedErr, stage: safe.stage, runId: safe.runId,
                    slotId: safe.slotId, conversationId: safe.conversationId)) : nil
        safe.approvalPrompt = safe.approvalPrompt.map(Security.scrubSecrets)
        safe.approvalButtons = safe.approvalButtons.map(Security.scrubSecrets)
        safe.markdown = safe.markdown.map(Security.scrubSecrets)
        safe.steps = safe.steps.map(Security.scrubSecrets)
        safe.verifyJSON = safe.verifyJSON.map(Security.scrubSecrets)
        safe.reviewJSON = safe.reviewJSON.map(Security.scrubSecrets)
        safe.harvestJSON = safe.harvestJSON.map(Security.scrubSecrets)
        safe.queuedSpecJSON = safe.queuedSpecJSON.map(Security.scrubSecrets)
        return safe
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
                "SELECT run_id, payload_json FROM runs "
                    + "WHERE status IN ('done','failed','cancelled') AND updated_at < ?",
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
                    "SELECT run_id FROM runs "
                        + "WHERE status IN ('queued','running','needs_approval') OR updated_at >= ?",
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
}
