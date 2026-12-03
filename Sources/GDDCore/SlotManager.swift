import Darwin
import Foundation

/// Pure-Swift manager for the persistent isolated workspace slot pool (`~/gemini-slots/slot-1..N`).
/// Never removes or renames a slot directory itself—only its children—so directory inodes and
/// macOS Gemini.app security-scoped bookmarks remain permanently valid across leases.
public struct SlotManager: NativeToolModule, Sendable {
    public static let defaultSlotCount = 4
    public static let minSlotCount = 1
    public static let maxSlotCount = 8
    public static let defaultTTLSeconds = 3600

    public let defaultSlotsRoot: URL?
    public let defaultStateDir: URL?

    public init(defaultSlotsRoot: URL? = nil, defaultStateDir: URL? = nil) {
        self.defaultSlotsRoot = defaultSlotsRoot
        self.defaultStateDir = defaultStateDir
    }

    // MARK: - NativeToolModule

    public func execute(args: [String: JSONValue]) async -> ToolCallOutcome {
        if JSONValue.object(args).containsNulDeep {
            return .error("Security error: slot arguments contain an illegal NUL byte.")
        }
        guard let rawAction = args["action"]?.stringValue?.trimmedNonEmpty else {
            return .error("Missing required parameter 'action' (expected: init, status, acquire, bind, harvest, release).")
        }
        do {
            let slotsRoot = try resolveSlotsRoot(args: args)
            let stateDir = try resolveStateDir(args: args)
            switch rawAction.lowercased() {
            case "init": return try await handleInit(args: args, slotsRoot: slotsRoot, stateDir: stateDir)
            case "status": return try await handleStatus(args: args, slotsRoot: slotsRoot, stateDir: stateDir)
            case "acquire": return try await handleAcquire(args: args, slotsRoot: slotsRoot, stateDir: stateDir)
            case "bind": return try await handleBind(args: args, slotsRoot: slotsRoot, stateDir: stateDir)
            case "harvest": return try await handleHarvest(args: args, slotsRoot: slotsRoot, stateDir: stateDir)
            case "release": return try await handleRelease(args: args, slotsRoot: slotsRoot, stateDir: stateDir)
            default:
                return .error("Unsupported slot action '\(rawAction)'. Expected: init, status, acquire, bind, harvest, release.")
            }
        } catch {
            return ToolCallOutcome.fromError(error)
        }
    }

    // MARK: - Models

    private enum SlotError: Error, LocalizedError, Sendable {
        case invalidInput(String), securityBlocked(String), stateError(String), gitFailed(String)
        var errorDescription: String? {
            switch self {
            case .invalidInput(let m), .securityBlocked(let m), .stateError(let m), .gitFailed(let m): return m
            }
        }
    }

    private enum SlotLifecycle: String, Codable, Sendable { case idle, acquiring, leased, harvested }

    private struct SlotRecord: Codable, Sendable {
        var slot: String, path: String, inode: UInt64?, status: SlotLifecycle
        var leaseId: String?, mode: String?, gitStrategy: String?, owner: String?, taskId: String?
        var sourceRepo: String?, baseRef: String?, baseCommit: String?, branch: String?, workDir: String?
        var acquiredAt: String?, acquiredEpoch: Double?, ttlSec: Int?, expiresAt: String?, expiresEpoch: Double?
        var jobId: String?, convId: String?, harvestedAt: String?

        static func empty(slot: String, path: String, inode: UInt64?) -> SlotRecord {
            SlotRecord(
                slot: slot, path: path, inode: inode, status: .idle,
                leaseId: nil, mode: nil, gitStrategy: nil, owner: nil, taskId: nil,
                sourceRepo: nil, baseRef: nil, baseCommit: nil, branch: nil, workDir: nil,
                acquiredAt: nil, acquiredEpoch: nil, ttlSec: nil, expiresAt: nil, expiresEpoch: nil,
                jobId: nil, convId: nil, harvestedAt: nil
            )
        }

        func isExpired(at now: Double) -> Bool {
            status != .idle && expiresEpoch.map { $0 <= now } ?? false
        }

        func effectiveState(at now: Double) -> String {
            status == .idle ? "idle" : (isExpired(at: now) ? "expired" : "busy")
        }

        func publicJSON(nowEpoch: Double) -> JSONValue {
            let curIno = SlotManager.directoryInode(atPath: path)
            let exists = curIno != nil
            return .object([
                "slot": .string(slot),
                "slot_id": .string(slot),
                "path": .string(path),
                "inode": (curIno ?? inode).map { .int(Int(clamping: $0)) } ?? .null,
                "exists": .bool(exists),
                "inode_preserved": .bool(exists && (inode == nil || curIno == inode)),
                "state": .string(effectiveState(at: nowEpoch)),
                "status": .string(status.rawValue),
                "lease_id": leaseId.map(JSONValue.string) ?? .null,
                "mode": mode.map(JSONValue.string) ?? .null,
                "git_strategy": gitStrategy.map(JSONValue.string) ?? .null,
                "owner": owner.map(JSONValue.string) ?? .null,
                "task_id": taskId.map(JSONValue.string) ?? .null,
                "source_repo": sourceRepo.map(JSONValue.string) ?? .null,
                "branch": branch.map(JSONValue.string) ?? .null,
                "work_dir": workDir.map(JSONValue.string) ?? .null,
                "job_id": jobId.map(JSONValue.string) ?? .null,
                "conv_id": convId.map(JSONValue.string) ?? .null,
                "expires_at": expiresAt.map(JSONValue.string) ?? .null,
            ])
        }
    }

    private struct SlotRegistry: Codable, Sendable {
        var schema: String, version: String, slotsRoot: String, updatedAt: String
        var slots: [String: SlotRecord]
    }

    // MARK: - Actions

    private func handleInit(args: [String: JSONValue], slotsRoot: URL, stateDir: URL) async throws -> ToolCallOutcome {
        let count = try parseStrictInt(args["count"], defaultValue: Self.defaultSlotCount, min: Self.minSlotCount, max: Self.maxSlotCount, label: "count")
        try FileManager.default.createDirectory(at: slotsRoot, withIntermediateDirectories: true)

        let payload: JSONValue = try await withStateLock(stateDir: stateDir) {
            var (reg, recovered) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: count, recoverCorrupt: true)
            reg.slotsRoot = slotsRoot.path
            var created: [String] = [], existing: [String] = []
            for idx in 1...count {
                let sid = "slot-\(idx)"
                let dir = try Self.safeSlotDir(slotsRoot: slotsRoot, slotId: sid)
                let hadDir = Self.directoryInode(atPath: dir.path) != nil
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                guard let ino = Self.directoryInode(atPath: dir.path) else {
                    throw SlotError.stateError("Failed to stat slot directory '\(dir.path)'.")
                }
                if hadDir { existing.append(sid) } else { created.append(sid) }
                if var rec = reg.slots[sid] {
                    if rec.status == .idle { rec.path = dir.path }
                    rec.inode = ino
                    reg.slots[sid] = rec
                } else {
                    reg.slots[sid] = SlotRecord.empty(slot: sid, path: dir.path, inode: ino)
                }
            }
            try Self.saveRegistry(reg, stateDir: stateDir)
            let now = Date().timeIntervalSince1970
            let views = Self.sortedSlotKeys(reg.slots).compactMap { reg.slots[$0]?.publicJSON(nowEpoch: now) }
            var out: [String: JSONValue] = [
                "ok": .bool(true), "version": .string(Tools.version), "action": .string("init"),
                "slots_root": .string(slotsRoot.path), "state_root": .string(stateDir.path),
                "created": .array(created.map(JSONValue.string)),
                "existing": .array(existing.map(JSONValue.string)),
                "slot_count": .int(views.count), "slots": .array(views),
            ]
            if let recovered { out["recovered_from_corrupt"] = .string(recovered) }
            return .object(out)
        }
        return ToolCallOutcome(payload: payload)
    }

    private func handleStatus(args: [String: JSONValue], slotsRoot: URL, stateDir: URL) async throws -> ToolCallOutcome {
        let queryKey = firstNonEmptyString(args, keys: ["slot", "lease_id"])
        let payload: JSONValue = try await withStateLock(stateDir: stateDir) {
            let (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
            let now = Date().timeIntervalSince1970
            if let queryKey {
                let rec = try Self.findSlotRecord(in: reg, slotOrLease: queryKey)
                return .object([
                    "ok": .bool(true), "version": .string(Tools.version), "action": .string("status"),
                    "slots_root": .string(reg.slotsRoot), "slot": rec.publicJSON(nowEpoch: now),
                ])
            }
            var views: [JSONValue] = []
            var idle = 0, busy = 0, expired = 0
            for k in Self.sortedSlotKeys(reg.slots) {
                guard let rec = reg.slots[k] else { continue }
                switch rec.effectiveState(at: now) {
                case "idle": idle += 1
                case "expired": expired += 1
                default: busy += 1
                }
                views.append(rec.publicJSON(nowEpoch: now))
            }
            let summary: JSONValue = .object([
                "total": .int(views.count), "idle": .int(idle), "busy": .int(busy), "expired": .int(expired),
            ])
            return .object([
                "ok": .bool(true), "version": .string(Tools.version), "action": .string("status"),
                "slots_root": .string(reg.slotsRoot),
                "total": .int(views.count), "idle": .int(idle), "busy": .int(busy), "expired": .int(expired),
                "summary": summary, "slots": .array(views),
            ])
        }
        return ToolCallOutcome(payload: payload)
    }

    private func handleAcquire(args: [String: JSONValue], slotsRoot: URL, stateDir: URL) async throws -> ToolCallOutcome {
        let mode = (args["mode"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard mode == "git" || mode == "pack" else {
            throw SlotError.invalidInput("Invalid or missing 'mode' (expected 'git' or 'pack').")
        }
        let gitStrategy = args["git_strategy"]?.stringValue?.trimmedNonEmpty?.lowercased() ?? "clone"
        if mode == "git" && gitStrategy != "clone" && gitStrategy != "worktree" {
            throw SlotError.invalidInput("Invalid 'git_strategy' '\(gitStrategy)' (expected 'clone' or 'worktree').")
        }
        let ttlSec = try parseStrictInt(args["ttl_sec"], defaultValue: Self.defaultTTLSeconds, min: 1, max: 31_536_000, label: "ttl_sec")
        let reclaimExpired = args["reclaim_expired"]?.boolValue ?? false
        let owner = args["owner"]?.stringValue?.trimmedNonEmpty ?? "antigravity"
        let taskId = args["task_id"]?.stringValue?.trimmedNonEmpty
        let requestedSlot = args["slot"]?.stringValue?.trimmedNonEmpty
        let inputFiles = try parseStringArray(args["input_files"], label: "input_files")
        let expectedOutputs = try parseStringArray(args["expected_outputs"], label: "expected_outputs")
        let briefInline = args["brief"]?.stringValue
        let briefFile = args["brief_file"]?.stringValue?.trimmedNonEmpty

        let sourceRepoRaw: String?
        let baseRef: String
        let explicitBranch: String?
        if mode == "git" {
            guard let repoStr = args["source_repo"]?.stringValue?.trimmedNonEmpty else {
                throw SlotError.invalidInput("Parameter 'source_repo' is required for git mode.")
            }
            _ = try Security.validateMountFolderPath(repoStr)
            sourceRepoRaw = repoStr
            baseRef = try Self.validateBaseRef(args["base_ref"]?.stringValue ?? "HEAD")
            explicitBranch = try args["branch"]?.stringValue?.trimmedNonEmpty.map { try Self.validateBranchName($0) }
        } else {
            for raw in inputFiles { _ = try Security.validateInputFile(raw) }
            if let briefFile { _ = try Security.validateInputFile(briefFile) }
            sourceRepoRaw = nil
            baseRef = "HEAD"
            explicitBranch = nil
        }

        try FileManager.default.createDirectory(at: slotsRoot, withIntermediateDirectories: true)

        // Phase 1: Reserve an idle slot under lock as `.acquiring`.
        let resv: (slotId: String, slotDir: URL, slotInode: UInt64, leaseId: String, branch: String?, acquiredISO: String, nowEpoch: Double, reclaimed: [String])
        resv = try await withStateLock(stateDir: stateDir) {
            var (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
            let now = Date().timeIntervalSince1970
            var reclaimed: [String] = []
            if reclaimExpired {
                for sid in Self.sortedSlotKeys(reg.slots) {
                    if let rec = reg.slots[sid], rec.isExpired(at: now) {
                        reg.slots[sid] = try await Self.resetSlotToIdle(rec, slotsRoot: slotsRoot, deleteBranch: false, force: true).0
                        reclaimed.append(sid)
                    }
                }
                if !reclaimed.isEmpty { try Self.saveRegistry(reg, stateDir: stateDir) }
            }

            let targetSid: String
            if let requestedSlot {
                let sid = try Self.validateSlotId(requestedSlot)
                guard let rec = reg.slots[sid] else { throw SlotError.invalidInput("Slot '\(sid)' is not initialized; run 'init' first.") }
                guard rec.status == .idle else { throw SlotError.stateError("Slot '\(sid)' is currently \(rec.status.rawValue) (lease '\(rec.leaseId ?? "")').") }
                targetSid = sid
            } else {
                guard let sid = Self.sortedSlotKeys(reg.slots).first(where: { reg.slots[$0]?.status == .idle }) else {
                    throw SlotError.stateError("All \(reg.slots.count) slots are busy; release a slot or pass reclaim_expired=true.")
                }
                targetSid = sid
            }

            let slotDir = try Self.safeSlotDir(slotsRoot: slotsRoot, slotId: targetSid, storedPath: reg.slots[targetSid]?.path)
            try FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true)
            guard let slotIno = Self.directoryInode(atPath: slotDir.path) else {
                throw SlotError.stateError("Failed to stat slot directory '\(slotDir.path)'.")
            }

            let leaseId = Self.generateLeaseId()
            let acquiredISO = Self.isoString(from: now)
            let acqExp = now + max(300.0, Double(ttlSec))
            let branch = mode == "git" ? try (explicitBranch ?? Self.defaultBranchName(slotId: targetSid, taskId: taskId, leaseId: leaseId)) : nil

            var rec = SlotRecord.empty(slot: targetSid, path: slotDir.path, inode: slotIno)
            rec.status = .acquiring; rec.leaseId = leaseId; rec.mode = mode
            rec.gitStrategy = mode == "git" ? gitStrategy : nil
            rec.owner = owner; rec.taskId = taskId; rec.baseRef = mode == "git" ? baseRef : nil; rec.branch = branch
            rec.acquiredAt = acquiredISO; rec.acquiredEpoch = now; rec.ttlSec = ttlSec
            rec.expiresAt = Self.isoString(from: acqExp); rec.expiresEpoch = acqExp
            reg.slots[targetSid] = rec
            try Self.saveRegistry(reg, stateDir: stateDir)
            return (targetSid, slotDir, slotIno, leaseId, branch, acquiredISO, now, reclaimed)
        }

        @Sendable func rollback(resolvedRepo: String?) async {
            if mode == "git", let repo = resolvedRepo, let br = resv.branch {
                var tmp = SlotRecord.empty(slot: resv.slotId, path: resv.slotDir.path, inode: resv.slotInode)
                tmp.sourceRepo = repo; tmp.branch = br; tmp.gitStrategy = gitStrategy
                _ = await Self.teardownGitWorkspace(tmp, slotDir: resv.slotDir, deleteBranch: true, force: true)
            }
            _ = try? Self.cleanSlotChildren(resv.slotDir)
            _ = try? await self.withStateLock(stateDir: stateDir) {
                var (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
                if let cur = reg.slots[resv.slotId], cur.leaseId == resv.leaseId, cur.status == .acquiring {
                    let ino = Self.directoryInode(atPath: resv.slotDir.path) ?? resv.slotInode
                    reg.slots[resv.slotId] = SlotRecord.empty(slot: resv.slotId, path: resv.slotDir.path, inode: ino)
                    try Self.saveRegistry(reg, stateDir: stateDir)
                }
            }
        }

        // Phase 2: Perform heavy git/pack setup outside `slots.lock`.
        var resolvedRepo: String? = nil, baseCommit: String? = nil
        var workDir: URL = resv.slotDir, stagedInputs: [String] = []
        let commitNow: Double, expiresEpoch: Double, expiresISO: String
        do {
            if mode == "git" {
                guard let repoRaw = sourceRepoRaw, let br = resv.branch else { throw SlotError.invalidInput("Missing git setup metadata.") }
                let setup = try await Self.setupGitWorkspace(slotDir: resv.slotDir, slotsRoot: slotsRoot, sourceRepoRaw: repoRaw, baseRef: baseRef, branch: br, gitStrategy: gitStrategy)
                resolvedRepo = setup.repoRoot; baseCommit = setup.baseCommit; workDir = setup.workspace
            } else {
                let pack = try Self.setupPackWorkspace(
                    slotDir: resv.slotDir, slotId: resv.slotId, leaseId: resv.leaseId, owner: owner,
                    taskId: taskId, acquiredISO: resv.acquiredISO, briefInline: briefInline, briefFile: briefFile,
                    inputFiles: inputFiles, expectedOutputs: expectedOutputs
                )
                workDir = pack.packDir; stagedInputs = pack.stagedInputs
            }
            commitNow = Date().timeIntervalSince1970
            expiresEpoch = commitNow + Double(ttlSec)
            expiresISO = Self.isoString(from: expiresEpoch)
            try Self.writeJSONFile(.object([
                "lease_id": .string(resv.leaseId), "slot_id": .string(resv.slotId), "mode": .string(mode),
                "git_strategy": mode == "git" ? .string(gitStrategy) : .null,
                "owner": .string(owner), "task_id": taskId.map(JSONValue.string) ?? .null,
                "acquired_at": .string(resv.acquiredISO), "expires_at": .string(expiresISO),
            ]), to: resv.slotDir.appendingPathComponent(".slot_lease.json"))
        } catch {
            await rollback(resolvedRepo: resolvedRepo)
            throw error
        }

        // Phase 3: Commit `.leased` under lock.
        let finalRepo = resolvedRepo, finalBase = baseCommit, finalWork = workDir, finalInputs = stagedInputs
        let slotView: JSONValue
        do {
            slotView = try await withStateLock(stateDir: stateDir) {
                var (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
                guard let cur = reg.slots[resv.slotId], cur.leaseId == resv.leaseId, cur.status == .acquiring else {
                    throw SlotError.stateError("Slot '\(resv.slotId)' reservation '\(resv.leaseId)' was modified concurrently.")
                }
                let ino = Self.directoryInode(atPath: resv.slotDir.path) ?? resv.slotInode
                let rec = SlotRecord(
                    slot: resv.slotId, path: resv.slotDir.path, inode: ino, status: .leased,
                    leaseId: resv.leaseId, mode: mode, gitStrategy: mode == "git" ? gitStrategy : nil,
                    owner: owner, taskId: taskId, sourceRepo: finalRepo,
                    baseRef: mode == "git" ? baseRef : nil, baseCommit: finalBase, branch: resv.branch,
                    workDir: finalWork.path, acquiredAt: resv.acquiredISO, acquiredEpoch: resv.nowEpoch,
                    ttlSec: ttlSec, expiresAt: expiresISO, expiresEpoch: expiresEpoch,
                    jobId: nil, convId: nil, harvestedAt: nil
                )
                reg.slots[resv.slotId] = rec
                try Self.saveRegistry(reg, stateDir: stateDir)
                return rec.publicJSON(nowEpoch: commitNow)
            }
        } catch {
            let stolen = (error as? SlotError).map { if case .stateError = $0 { return true }; return false } ?? false
            if !stolen { await rollback(resolvedRepo: finalRepo) }
            throw error
        }

        var out: [String: JSONValue] = [
            "ok": .bool(true), "version": .string(Tools.version), "action": .string("acquire"),
            "slot_id": .string(resv.slotId), "lease_id": .string(resv.leaseId),
            "slot_path": .string(resv.slotDir.path), "work_dir": .string(finalWork.path),
            "mode": .string(mode), "slot": slotView,
        ]
        if mode == "git" {
            out["git_strategy"] = .string(gitStrategy)
            out["branch"] = resv.branch.map(JSONValue.string) ?? .null
            out["base_commit"] = finalBase.map(JSONValue.string) ?? .null
            out["source_repo"] = finalRepo.map(JSONValue.string) ?? .null
        } else {
            out["pack_dir"] = .string(finalWork.path)
            out["staged_inputs"] = .array(finalInputs.map(JSONValue.string))
        }
        if !resv.reclaimed.isEmpty { out["reclaimed_slots"] = .array(resv.reclaimed.map(JSONValue.string)) }
        return ToolCallOutcome(payload: .object(out))
    }

    private func handleBind(args: [String: JSONValue], slotsRoot: URL, stateDir: URL) async throws -> ToolCallOutcome {
        guard let target = firstNonEmptyString(args, keys: ["slot", "lease_id"]) else {
            throw SlotError.invalidInput("Parameter 'slot' (slot ID or lease_id) is required for bind.")
        }
        let validatedJobId = try args["job_id"]?.stringValue?.trimmedNonEmpty.map { try Security.validateJobId($0) }
        let convId = firstNonEmptyString(args, keys: ["conv_id", "conversation_id"])
        let taskId = args["task_id"]?.stringValue?.trimmedNonEmpty
        let extendTTL: Int? = (args["extend_ttl_sec"] == nil || args["extend_ttl_sec"] == .null)
            ? nil : try parseStrictInt(args["extend_ttl_sec"], defaultValue: 0, min: 1, max: 31_536_000, label: "extend_ttl_sec")

        let payload: JSONValue = try await withStateLock(stateDir: stateDir) {
            var (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
            var rec = try Self.findSlotRecord(in: reg, slotOrLease: target)
            guard rec.status == .leased || rec.status == .harvested else {
                throw SlotError.stateError("Slot '\(rec.slot)' is \(rec.status.rawValue) and cannot be bound.")
            }
            if let validatedJobId { rec.jobId = validatedJobId }
            if let convId { rec.convId = convId }
            if let taskId { rec.taskId = taskId }
            let now = Date().timeIntervalSince1970
            if let extendTTL {
                rec.ttlSec = extendTTL; rec.expiresEpoch = now + Double(extendTTL)
                rec.expiresAt = Self.isoString(from: now + Double(extendTTL))
            }
            reg.slots[rec.slot] = rec
            try Self.saveRegistry(reg, stateDir: stateDir)
            return .object([
                "ok": .bool(true), "version": .string(Tools.version), "action": .string("bind"),
                "slot_id": .string(rec.slot), "lease_id": rec.leaseId.map(JSONValue.string) ?? .null,
                "slot": rec.publicJSON(nowEpoch: now),
            ])
        }
        return ToolCallOutcome(payload: payload)
    }

    private func handleHarvest(args: [String: JSONValue], slotsRoot: URL, stateDir: URL) async throws -> ToolCallOutcome {
        guard let target = firstNonEmptyString(args, keys: ["slot", "lease_id"]) else {
            throw SlotError.invalidInput("Parameter 'slot' (slot ID or lease_id) is required for harvest.")
        }
        let exportDirRaw = args["export_dir"]?.stringValue?.trimmedNonEmpty
        let commitMessage = args["commit_message"]?.stringValue?.trimmedNonEmpty
        let autoCommit = args["auto_commit"]?.boolValue ?? true
        let createPatch = args["create_patch"]?.boolValue ?? true

        let payload: JSONValue = try await withStateLock(stateDir: stateDir) {
            var (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
            var rec = try Self.findSlotRecord(in: reg, slotOrLease: target)
            guard rec.status == .leased || rec.status == .harvested else {
                throw SlotError.stateError("Slot '\(rec.slot)' is \(rec.status.rawValue) and has no active lease to harvest.")
            }
            let slotDir = try Self.safeSlotDir(slotsRoot: slotsRoot, slotId: rec.slot, storedPath: rec.path)
            let exportDir = try exportDirRaw.map { try Self.validateExportDir($0, slotDir: slotDir, slotsRoot: slotsRoot) }
            let harvestedAt = Self.isoString(from: Date().timeIntervalSince1970)
            let (manifest, warnings): (JSONValue, [String])
            if rec.mode == "git" {
                (manifest, warnings) = try await Self.harvestGitSlot(
                    rec: rec, slotDir: slotDir, stateDir: stateDir, exportDir: exportDir,
                    commitMessage: commitMessage, autoCommit: autoCommit, createPatch: createPatch, harvestedAt: harvestedAt
                )
            } else if rec.mode == "pack" {
                manifest = try Self.harvestPackSlot(rec: rec, slotDir: slotDir, stateDir: stateDir, exportDir: exportDir, harvestedAt: harvestedAt)
                warnings = []
            } else {
                throw SlotError.stateError("Slot '\(rec.slot)' has invalid mode '\(rec.mode ?? "")'.")
            }

            rec.status = .harvested; rec.harvestedAt = harvestedAt
            reg.slots[rec.slot] = rec
            try Self.saveRegistry(reg, stateDir: stateDir)
            var out: [String: JSONValue] = [
                "ok": .bool(true), "version": .string(Tools.version), "action": .string("harvest"),
                "slot_id": .string(rec.slot), "lease_id": rec.leaseId.map(JSONValue.string) ?? .null,
                "mode": rec.mode.map(JSONValue.string) ?? .null,
                "harvest": manifest, "slot": rec.publicJSON(nowEpoch: Date().timeIntervalSince1970),
            ]
            if !warnings.isEmpty { out["warnings"] = .array(warnings.map(JSONValue.string)) }
            return .object(out)
        }
        return ToolCallOutcome(payload: payload)
    }

    private func handleRelease(args: [String: JSONValue], slotsRoot: URL, stateDir: URL) async throws -> ToolCallOutcome {
        guard let target = firstNonEmptyString(args, keys: ["slot", "lease_id"]) else {
            throw SlotError.invalidInput("Parameter 'slot' (slot ID or lease_id) is required for release.")
        }
        let force = args["force"]?.boolValue ?? false
        let deleteBranch = args["delete_branch"]?.boolValue ?? false

        let payload: JSONValue = try await withStateLock(stateDir: stateDir) {
            var (reg, _) = try Self.loadRegistry(stateDir: stateDir, slotsRoot: slotsRoot, defaultCount: Self.defaultSlotCount, recoverCorrupt: false)
            var rec = try Self.findSlotRecord(in: reg, slotOrLease: target)
            let sid = try Self.validateSlotId(rec.slot)
            if rec.status == .idle {
                let slotDir = try Self.safeSlotDir(slotsRoot: slotsRoot, slotId: sid, storedPath: rec.path)
                rec.inode = try Self.cleanSlotChildren(slotDir)
                reg.slots[sid] = rec
                try Self.saveRegistry(reg, stateDir: stateDir)
                return .object([
                    "ok": .bool(true), "version": .string(Tools.version), "action": .string("release"),
                    "slot_id": .string(sid), "already_idle": .bool(true),
                    "slot": rec.publicJSON(nowEpoch: Date().timeIntervalSince1970),
                ])
            }
            if (rec.status == .leased || rec.status == .acquiring) && !force {
                throw SlotError.stateError("Slot '\(sid)' (lease '\(rec.leaseId ?? "")') has not been harvested; run harvest first or pass force=true.")
            }
            let prevLease = rec.leaseId, prevBranch = rec.branch
            let (fresh, warnings) = try await Self.resetSlotToIdle(rec, slotsRoot: slotsRoot, deleteBranch: deleteBranch, force: force)
            reg.slots[sid] = fresh
            try Self.saveRegistry(reg, stateDir: stateDir)
            var out: [String: JSONValue] = [
                "ok": .bool(true), "version": .string(Tools.version), "action": .string("release"),
                "slot_id": .string(sid), "released_lease_id": prevLease.map(JSONValue.string) ?? .null,
                "branch_preserved": .bool(prevBranch != nil && !deleteBranch),
                "branch": prevBranch.map(JSONValue.string) ?? .null,
                "slot": fresh.publicJSON(nowEpoch: Date().timeIntervalSince1970),
            ]
            if !warnings.isEmpty { out["warnings"] = .array(warnings.map(JSONValue.string)) }
            return .object(out)
        }
        return ToolCallOutcome(payload: payload)
    }

    // MARK: - Git Workspace Lifecycle

    private static func setupGitWorkspace(
        slotDir: URL, slotsRoot: URL, sourceRepoRaw: String, baseRef: String, branch: String, gitStrategy: String
    ) async throws -> (repoRoot: String, baseCommit: String, workspace: URL) {
        let validatedRepo = try Security.validateMountFolderPath(sourceRepoRaw)
        guard directoryInode(atPath: validatedRepo) != nil else {
            throw SlotError.invalidInput("Source repository directory does not exist: \(validatedRepo)")
        }
        let topRes = try await runGit(cwd: URL(fileURLWithPath: validatedRepo), args: ["rev-parse", "--show-toplevel"])
        let topStr = topRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard topRes.exitCode == 0, !topStr.isEmpty else {
            throw SlotError.invalidInput("Directory '\(validatedRepo)' is not a valid Git repository: \(trimmedErr(topRes))")
        }
        let repoRoot = try Security.validateMountFolderPath(topStr)
        if Security.pathsOverlap(repoRoot, slotDir.path) || Security.pathsOverlap(repoRoot, slotsRoot.path) {
            throw SlotError.securityBlocked("Source repository '\(repoRoot)' cannot overlap slot directory '\(slotDir.path)'.")
        }
        let repoURL = URL(fileURLWithPath: repoRoot, isDirectory: true)
        let revRes = try await runGit(cwd: repoURL, args: ["rev-parse", "--verify", "\(baseRef)^{commit}"])
        let baseCommit = revRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard revRes.exitCode == 0, !baseCommit.isEmpty else {
            throw SlotError.gitFailed("Cannot resolve base_ref '\(baseRef)': \(trimmedErr(revRes))")
        }
        if (try await runGit(cwd: repoURL, args: ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"])).exitCode == 0 {
            throw SlotError.invalidInput("Target branch '\(branch)' already exists in source repository.")
        }

        _ = try cleanSlotChildren(slotDir)
        let workspace = slotDir.appendingPathComponent("workspace", isDirectory: true)
        do {
            if gitStrategy == "worktree" {
                _ = try await runGit(cwd: repoURL, args: ["worktree", "prune"])
                let wtRes = try await runGit(cwd: repoURL, args: ["worktree", "add", "-b", branch, workspace.path, baseCommit])
                guard wtRes.exitCode == 0 else { throw SlotError.gitFailed("git worktree add failed: \(trimmedErr(wtRes))") }
            } else {
                let clRes = try await runGit(cwd: slotDir, args: ["clone", "--no-hardlinks", "--no-checkout", repoRoot, workspace.path], timeoutSeconds: 120.0, allowLocalTransport: true)
                guard clRes.exitCode == 0 else { throw SlotError.gitFailed("git clone failed: \(trimmedErr(clRes))") }
                if (try await runGit(cwd: workspace, args: ["cat-file", "-e", "\(baseCommit)^{commit}"])).exitCode != 0 {
                    let ftRes = try await runGit(cwd: workspace, args: ["fetch", repoRoot, baseCommit], allowLocalTransport: true)
                    guard ftRes.exitCode == 0 else { throw SlotError.gitFailed("git fetch base commit failed: \(trimmedErr(ftRes))") }
                }
                let coRes = try await runGit(cwd: workspace, args: ["checkout", "-b", branch, baseCommit])
                guard coRes.exitCode == 0 else { throw SlotError.gitFailed("git checkout -b '\(branch)' failed: \(trimmedErr(coRes))") }
            }
        } catch {
            if gitStrategy == "worktree" {
                var tmp = SlotRecord.empty(slot: "slot-1", path: slotDir.path, inode: nil)
                tmp.sourceRepo = repoRoot; tmp.branch = branch; tmp.gitStrategy = "worktree"
                _ = await teardownGitWorkspace(tmp, slotDir: slotDir, deleteBranch: true, force: true)
            }
            _ = try? cleanSlotChildren(slotDir)
            throw error
        }
        return (repoRoot, baseCommit, workspace)
    }

    private static func harvestGitSlot(
        rec: SlotRecord, slotDir: URL, stateDir: URL, exportDir: URL?,
        commitMessage: String?, autoCommit: Bool, createPatch: Bool, harvestedAt: String
    ) async throws -> (manifest: JSONValue, warnings: [String]) {
        let slotId = try validateSlotId(rec.slot), leaseId = try validateLeaseId(rec.leaseId ?? "")
        let expectedWork = Security.canonicalizePath(slotDir.appendingPathComponent("workspace", isDirectory: true).path)
        guard let rawWork = rec.workDir, Security.canonicalizePath(rawWork) == expectedWork,
              directoryInode(atPath: expectedWork) != nil else {
            throw SlotError.stateError("Slot workspace directory is missing or mismatched for '\(slotId)'.")
        }
        let workspace = URL(fileURLWithPath: expectedWork, isDirectory: true)
        let sourceRepoPath = try Security.validateMountFolderPath(rec.sourceRepo ?? "")
        let sourceRepoURL = URL(fileURLWithPath: sourceRepoPath, isDirectory: true)
        let baseCommit = try validateBaseRef(rec.baseCommit ?? "")
        let safeBranch = try validateBranchName(rec.branch ?? "")
        let strategy = rec.gitStrategy ?? "clone"

        let statusRes = try await runGit(cwd: workspace, args: ["status", "--porcelain=v1", "-z", "-uall"])
        guard statusRes.exitCode == 0 else { throw SlotError.gitFailed("git status failed: \(trimmedErr(statusRes))") }

        var safeStagePaths: [String] = [], safeAllowedPaths: Set<String> = []
        var skippedSensitive: Set<String> = [], skippedUnsafe: Set<String> = [], stagedSensitive: Set<String> = []

        let tokens = splitNullSeparated(statusRes.stdout)
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if tok.count < 4 { idx += 1; continue }
            let xy = Array(tok.prefix(2)), path1 = String(tok.dropFirst(3))
            var candidates = [path1]
            if xy.contains("R") || xy.contains("C") {
                if idx + 1 < tokens.count, !tokens[idx + 1].isEmpty { candidates.append(tokens[idx + 1]) }
                idx += 2
            } else { idx += 1 }

            var allOk = true, anySensitive = false, normByRaw: [String: String] = [:]
            for rawP in candidates {
                let (normP, kind) = Security.classifyRepoRelativePath(repoRootResolved: workspace.path, rawRelative: rawP)
                switch kind {
                case .sensitive: skippedSensitive.insert(normP ?? rawP); anySensitive = true; allOk = false
                case .unsafe: skippedUnsafe.insert(rawP); allOk = false
                case .ok:
                    if let normP { normByRaw[rawP] = normP } else { skippedUnsafe.insert(rawP); allOk = false }
                }
            }
            if !allOk {
                if anySensitive {
                    for rawP in candidates {
                        let cleaned = normalizeRelativeDisplay(rawP)
                        if !cleaned.isEmpty { skippedSensitive.insert(cleaned) }
                    }
                }
                if xy[0] != " " && xy[0] != "?" { candidates.forEach { stagedSensitive.insert($0) } }
                continue
            }
            candidates.compactMap { normByRaw[$0] }.forEach { safeAllowedPaths.insert($0) }
            if xy[1] != " ", let normP1 = normByRaw[path1], !safeStagePaths.contains(normP1) { safeStagePaths.append(normP1) }
        }

        if !stagedSensitive.isEmpty {
            let rst = try await runGit(cwd: workspace, args: ["reset", "-q", "HEAD", "--"] + stagedSensitive.sorted())
            guard rst.exitCode == 0 else { throw SlotError.gitFailed("Failed to unstage sensitive files: \(trimmedErr(rst))") }
        }

        var committedNew = false
        if autoCommit && !safeAllowedPaths.isEmpty {
            for batch in chunked(safeStagePaths, size: 80) {
                let addRes = try await runGit(cwd: workspace, args: ["add", "-A", "--"] + batch)
                guard addRes.exitCode == 0 else { throw SlotError.gitFailed("git add failed: \(trimmedErr(addRes))") }
            }
            if (try await runGit(cwd: workspace, args: ["diff", "--cached", "--quiet"])).exitCode == 1 {
                let idxChk = try await runGit(cwd: workspace, args: ["diff", "--cached", "--no-color", "--no-ext-diff", "--name-status", "-z"])
                guard idxChk.exitCode == 0 else { throw SlotError.gitFailed("Failed to verify staged index.") }
                for entry in parseNameStatus(idxChk.stdout) {
                    for p in entry.paths {
                        let (norm, kind) = Security.classifyRepoRelativePath(repoRootResolved: workspace.path, rawRelative: p)
                        guard kind == .ok, let norm, safeAllowedPaths.contains(norm) else {
                            throw SlotError.securityBlocked("Security redline: refusing to commit unapproved/sensitive staged path '\(p)'.")
                        }
                    }
                }
                let msg = commitMessage ?? "gdd(\(slotId)): harvest lease \(leaseId)"
                let cmRes = try await runGit(cwd: workspace, args: try await gitIdentityArgs(workspace: workspace) + ["commit", "-m", msg])
                guard cmRes.exitCode == 0 else { throw SlotError.gitFailed("git commit failed: \(trimmedErr(cmRes))") }
                committedNew = true
            }
        }

        let headRes = try await runGit(cwd: workspace, args: ["rev-parse", "HEAD"])
        let headSha = headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard headRes.exitCode == 0, !headSha.isEmpty else { throw SlotError.gitFailed("Failed to read workspace HEAD.") }
        let aheadCommits = Int((try await runGit(cwd: workspace, args: ["rev-list", "--count", "\(baseCommit)..\(headSha)"])).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        var changedFiles: [String] = [], diffPathspecs: [String] = [], committedSensitive: Set<String> = [], warnings: [String] = []
        if aheadCommits > 0 {
            let nsRes = try await runGit(cwd: workspace, args: ["diff", "--no-color", "--no-ext-diff", "--name-status", "-z", "\(baseCommit)..\(headSha)"])
            guard nsRes.exitCode == 0 else { throw SlotError.gitFailed("Failed to read committed diff list.") }
            for entry in parseNameStatus(nsRes.stdout) {
                let classified = entry.paths.map { ($0, Security.classifyRepoRelativePath(repoRootResolved: workspace.path, rawRelative: $0)) }
                var tainted = false
                for (raw, (norm, kind)) in classified where kind == .sensitive {
                    committedSensitive.insert(norm ?? raw); skippedSensitive.insert(norm ?? raw); tainted = true
                }
                if tainted || classified.contains(where: { $0.1.kind != .ok }) { continue }
                if entry.code == "R", let oldNorm = classified.first?.1.relativePath, !diffPathspecs.contains(oldNorm) { diffPathspecs.append(oldNorm) }
                if let finalNorm = classified.last?.1.relativePath {
                    if !diffPathspecs.contains(finalNorm) { diffPathspecs.append(finalNorm) }
                    if !changedFiles.contains(finalNorm) { changedFiles.append(finalNorm) }
                }
            }
            let logRes = try await runGit(cwd: workspace, args: ["log", "--format=tformat:", "--name-only", "-z", "\(baseCommit)..\(headSha)"])
            if logRes.exitCode == 0 {
                for raw in splitNullSeparated(logRes.stdout) {
                    let cleaned = raw.trimmingCharacters(in: .newlines)
                    guard !cleaned.isEmpty else { continue }
                    let (norm, kind) = Security.classifyRepoRelativePath(repoRootResolved: workspace.path, rawRelative: cleaned)
                    if kind == .sensitive { committedSensitive.insert(norm ?? cleaned); skippedSensitive.insert(norm ?? cleaned) }
                }
            }
        }
        if !committedSensitive.isEmpty {
            throw SlotError.securityBlocked("Security redline: branch '\(safeBranch)' contains committed sensitive files (\(committedSensitive.sorted().joined(separator: ", "))); refusing to fetch to source_repo.")
        }

        let expectedRef = "refs/heads/\(safeBranch)"
        let symRes = try await runGit(cwd: workspace, args: ["symbolic-ref", "-q", "HEAD"])
        let curRef = symRes.exitCode == 0 ? symRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if curRef != expectedRef {
            let upd = try await runGit(cwd: workspace, args: ["update-ref", expectedRef, headSha])
            guard upd.exitCode == 0 else { throw SlotError.gitFailed("Failed to align '\(expectedRef)' to HEAD: \(trimmedErr(upd))") }
            warnings.append("Aligned isolated branch '\(expectedRef)' to HEAD \(String(headSha.prefix(12))).")
        }

        var fetchedToSource = strategy == "worktree"
        if strategy == "clone", directoryInode(atPath: sourceRepoPath) != nil {
            let ft = try await runGit(cwd: sourceRepoURL, args: ["fetch", workspace.path, "\(expectedRef):\(expectedRef)"], allowLocalTransport: true)
            guard ft.exitCode == 0 else { throw SlotError.gitFailed("Failed to fetch branch '\(safeBranch)' into source_repo: \(trimmedErr(ft))") }
            fetchedToSource = true
        }

        let harvestDir = try safeHarvestDir(stateDir: stateDir, leaseId: leaseId)
        try GDDPaths.ensurePrivateDirectory(harvestDir)
        var diffStat = "", patchPath: String? = nil, exportedPatchPath: String? = nil
        if aheadCommits > 0 && !diffPathspecs.isEmpty {
            let st = try await runGit(cwd: workspace, args: ["diff", "--no-color", "--stat", "\(baseCommit)..\(headSha)", "--"] + diffPathspecs)
            if st.exitCode == 0 { diffStat = st.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) }
            if createPatch {
                var chunks: [String] = []
                for batch in chunked(diffPathspecs, size: 80) {
                    let df = try await runGit(cwd: workspace, args: ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--binary", "\(baseCommit)..\(headSha)", "--"] + batch)
                    guard df.exitCode == 0 else { throw SlotError.gitFailed("Failed to generate patch: \(trimmedErr(df))") }
                    if !df.stdoutString.isEmpty { chunks.append(df.stdoutString.hasSuffix("\n") ? df.stdoutString : df.stdoutString + "\n") }
                }
                let patchData = Data(chunks.joined().utf8)
                let pFile = harvestDir.appendingPathComponent("changes.patch")
                try GDDPaths.atomicWritePrivate(patchData, to: pFile)
                patchPath = pFile.path
                if let exportDir { exportedPatchPath = try safeWriteExportFile(exportDir: exportDir, relPosix: "changes.patch", data: patchData).path }
            }
        }

        let manifest: JSONValue = .object([
            "schema": .string("gdd-slot-harvest/v1"), "harvested_at": .string(harvestedAt),
            "slot_id": .string(slotId), "lease_id": .string(leaseId), "mode": .string("git"),
            "git_strategy": .string(strategy), "source_repo": .string(sourceRepoPath),
            "branch": .string(safeBranch), "base_commit": .string(baseCommit), "head_sha": .string(headSha),
            "committed_new": .bool(committedNew), "fetched_to_source": .bool(fetchedToSource),
            "ahead_commits": .int(aheadCommits), "changed_files": .array(changedFiles.map(JSONValue.string)),
            "diff_stat": .string(diffStat), "patch_path": patchPath.map(JSONValue.string) ?? .null,
            "exported_patch_path": exportedPatchPath.map(JSONValue.string) ?? .null,
            "skipped_sensitive": .array(skippedSensitive.sorted().map(JSONValue.string)),
            "skipped_unsafe": .array(skippedUnsafe.sorted().map(JSONValue.string)),
            "warnings": .array(warnings.map(JSONValue.string)), "harvest_dir": .string(harvestDir.path),
        ])
        try writeJSONFile(manifest, to: harvestDir.appendingPathComponent("harvest_manifest.json"))
        return (manifest, warnings)
    }

    private static func teardownGitWorkspace(_ rec: SlotRecord, slotDir: URL, deleteBranch: Bool, force: Bool) async -> [String] {
        var warnings: [String] = []
        let workspace = slotDir.appendingPathComponent("workspace", isDirectory: true)
        if let repoPath = rec.sourceRepo, directoryInode(atPath: repoPath) != nil {
            let repoURL = URL(fileURLWithPath: repoPath, isDirectory: true)
            if (rec.gitStrategy ?? "clone") == "worktree" {
                if FileManager.default.fileExists(atPath: workspace.path) || Security.isSymlink(workspace.path) {
                    if let res = try? await runGit(cwd: repoURL, args: ["worktree", "remove", "--force", workspace.path]), res.exitCode != 0 {
                        warnings.append("git worktree remove failed: \(trimmedErr(res))")
                        try? removeItemReadOnlySafe(at: workspace)
                    }
                }
                if let p = try? await runGit(cwd: repoURL, args: ["worktree", "prune"]), p.exitCode != 0 {
                    warnings.append("git worktree prune failed: \(trimmedErr(p))")
                }
            }
            if deleteBranch, let branch = rec.branch {
                do {
                    let safeBr = try validateBranchName(branch)
                    let del = try await runGit(cwd: repoURL, args: ["branch", "-D", safeBr])
                    if del.exitCode != 0 && !del.stderrString.lowercased().contains("not found") {
                        warnings.append("Failed to delete branch '\(safeBr)': \(trimmedErr(del))")
                    }
                } catch {
                    warnings.append("Refused to delete protected/invalid branch: \(error.localizedDescription)")
                }
            }
        } else if let repoPath = rec.sourceRepo, !force {
            warnings.append("Source repository no longer exists: \(repoPath)")
        }
        return warnings
    }

    // MARK: - Pack Workspace Lifecycle

    private static func setupPackWorkspace(
        slotDir: URL, slotId: String, leaseId: String, owner: String, taskId: String?, acquiredISO: String,
        briefInline: String?, briefFile: String?, inputFiles: [String], expectedOutputs: [String]
    ) throws -> (packDir: URL, stagedInputs: [String]) {
        _ = try cleanSlotChildren(slotDir)
        let packDir = slotDir.appendingPathComponent("pack", isDirectory: true)
        let inputsDir = packDir.appendingPathComponent("inputs", isDirectory: true)
        let outputsDir = packDir.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: inputsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outputsDir, withIntermediateDirectories: true)

        var staged: [String] = [], usedNames: Set<String> = []
        for raw in inputFiles {
            let resolved = try Security.validateInputFile(raw)
            let srcURL = URL(fileURLWithPath: resolved)
            var destName = srcURL.lastPathComponent, seq = 2
            while usedNames.contains(destName.lowercased()) { destName = "\(seq)_\(srcURL.lastPathComponent)"; seq += 1 }
            usedNames.insert(destName.lowercased())
            try FileManager.default.copyItem(at: srcURL, to: inputsDir.appendingPathComponent(destName))
            staged.append(destName)
        }

        let briefText: String
        if let briefInline, let nonEmpty = briefInline.trimmedNonEmpty {
            briefText = nonEmpty
        } else if let briefFile {
            briefText = try String(contentsOfFile: try Security.validateInputFile(briefFile), encoding: .utf8)
        } else {
            briefText = "# Slot Pack Brief (\(slotId))\n\n- Lease ID: `\(leaseId)`\n- Task ID: `\(taskId ?? "unspecified")`\n- Place deliverables inside `outputs/` and update `STATUS.json`."
        }
        try Data((briefText.trimmingCharacters(in: .newlines) + "\n").utf8).write(to: packDir.appendingPathComponent("BRIEF.md"), options: .atomic)
        try writeJSONFile(.object([
            "schema": .string("gdd-slot-pack/v1"), "lease_id": .string(leaseId), "slot_id": .string(slotId),
            "task_id": taskId.map(JSONValue.string) ?? .null, "owner": .string(owner), "state": .string("ready"),
            "created_at": .string(acquiredISO), "updated_at": .string(acquiredISO),
            "inputs": .array(staged.map(JSONValue.string)), "expected_outputs": .array(expectedOutputs.map(JSONValue.string)),
            "artifacts": .array([]),
        ]), to: packDir.appendingPathComponent("STATUS.json"))
        return (packDir, staged)
    }

    private static func harvestPackSlot(
        rec: SlotRecord, slotDir: URL, stateDir: URL, exportDir: URL?, harvestedAt: String
    ) throws -> JSONValue {
        let slotId = try validateSlotId(rec.slot), leaseId = try validateLeaseId(rec.leaseId ?? "")
        let expectedPack = Security.canonicalizePath(slotDir.appendingPathComponent("pack", isDirectory: true).path)
        guard let rawWork = rec.workDir, Security.canonicalizePath(rawWork) == expectedPack,
              directoryInode(atPath: expectedPack) != nil else {
            throw SlotError.stateError("Slot pack directory is missing or mismatched for '\(slotId)'.")
        }
        let packDir = URL(fileURLWithPath: expectedPack, isDirectory: true)
        let outputsDir = packDir.appendingPathComponent("outputs", isDirectory: true)
        let harvestDir = try safeHarvestDir(stateDir: stateDir, leaseId: leaseId)
        let harvestOutputs = harvestDir.appendingPathComponent("outputs", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(harvestOutputs)

        var outputFiles: [String] = [], skippedSensitive: Set<String> = [], skippedUnsafe: Set<String> = []
        if let outputsReal = Security.resolveRealPath(outputsDir.path), directoryInode(atPath: outputsReal) != nil {
            func walk(dirPath: String, relPrefix: String) throws {
                for name in try FileManager.default.contentsOfDirectory(atPath: dirPath).sorted() {
                    let full = (dirPath as NSString).appendingPathComponent(name)
                    let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                    if Security.isSymlink(full) {
                        if let t = Security.resolveRealPath(full), Security.isSensitivePath(t) { skippedSensitive.insert(rel) } else { skippedUnsafe.insert(rel) }
                        continue
                    }
                    var st = Darwin.stat()
                    guard Darwin.lstat(full, &st) == 0 else { skippedUnsafe.insert(rel); continue }
                    let ftype = st.st_mode & S_IFMT
                    if ftype == S_IFDIR {
                        if Security.isSensitivePath(rel) { skippedSensitive.insert(rel); continue }
                        try walk(dirPath: full, relPrefix: rel)
                    } else if ftype == S_IFREG {
                        if Security.isSensitivePath(rel) { skippedSensitive.insert(rel); continue }
                        guard let resFile = Security.resolveRealPath(full), Security.isSubpath(resFile, of: outputsReal) else {
                            skippedUnsafe.insert(rel); continue
                        }
                        if Security.isSensitivePath(resFile) { skippedSensitive.insert(rel); continue }
                        let data = try Data(contentsOf: URL(fileURLWithPath: resFile))
                        let dest = harvestOutputs.appendingPathComponent(rel)
                        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: dest, options: .atomic)
                        if let exportDir { _ = try safeWriteExportFile(exportDir: exportDir, relPosix: rel, data: data) }
                        outputFiles.append(rel)
                    } else { skippedUnsafe.insert(rel) }
                }
            }
            try walk(dirPath: outputsReal, relPrefix: "")
        }

        var statusJSON: JSONValue = .null
        let statusFile = packDir.appendingPathComponent("STATUS.json")
        if !Security.isSymlink(statusFile.path), let data = try? Data(contentsOf: statusFile),
           let parsed = try? JSONDecoder().decode(JSONValue.self, from: data), var obj = parsed.objectValue {
            statusJSON = parsed
            obj["artifacts"] = .array(outputFiles.map(JSONValue.string))
            obj["harvested_at"] = .string(harvestedAt)
            try writeJSONFile(.object(obj), to: harvestDir.appendingPathComponent("STATUS.json"))
        }

        let manifest: JSONValue = .object([
            "schema": .string("gdd-slot-harvest/v1"), "harvested_at": .string(harvestedAt),
            "slot_id": .string(slotId), "lease_id": .string(leaseId), "mode": .string("pack"),
            "pack_dir": .string(packDir.path), "harvest_dir": .string(harvestDir.path),
            "harvest_outputs_dir": .string(harvestOutputs.path),
            "export_dir": exportDir.map { .string($0.path) } ?? .null,
            "output_files": .array(outputFiles.map(JSONValue.string)),
            "skipped_sensitive": .array(skippedSensitive.sorted().map(JSONValue.string)),
            "skipped_unsafe": .array(skippedUnsafe.sorted().map(JSONValue.string)),
            "status_json": statusJSON,
        ])
        try writeJSONFile(manifest, to: harvestDir.appendingPathComponent("harvest_manifest.json"))
        return manifest
    }

    // MARK: - Inode-Safe Cleanup & Persistence

    private static func resetSlotToIdle(_ rec: SlotRecord, slotsRoot: URL, deleteBranch: Bool, force: Bool) async throws -> (SlotRecord, [String]) {
        let sid = try validateSlotId(rec.slot)
        let slotDir = try safeSlotDir(slotsRoot: slotsRoot, slotId: sid, storedPath: rec.path)
        let warnings = rec.mode == "git" ? await teardownGitWorkspace(rec, slotDir: slotDir, deleteBranch: deleteBranch, force: force) : []
        return (SlotRecord.empty(slot: sid, path: slotDir.path, inode: try cleanSlotChildren(slotDir)), warnings)
    }

    private static func cleanSlotChildren(_ slotDir: URL) throws -> UInt64 {
        if Security.isSymlink(slotDir.path) { throw SlotError.securityBlocked("Slot directory '\(slotDir.path)' is a symbolic link.") }
        try FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true)
        guard let inoBefore = directoryInode(atPath: slotDir.path) else {
            throw SlotError.stateError("Slot directory '\(slotDir.path)' is missing or not a directory.")
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: slotDir.path) {
            try removeItemReadOnlySafe(at: slotDir.appendingPathComponent(name))
        }
        guard let inoAfter = directoryInode(atPath: slotDir.path), inoAfter == inoBefore else {
            throw SlotError.stateError("Critical invariant violated: slot inode changed for '\(slotDir.path)'.")
        }
        return inoAfter
    }

    private static func removeItemReadOnlySafe(at url: URL) throws {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return }
            throw SlotError.stateError("lstat failed on '\(url.path)': errno \(errno)")
        }
        let ftype = st.st_mode & S_IFMT
        if ftype == S_IFLNK {
            if Darwin.unlink(url.path) != 0 && errno != ENOENT { throw SlotError.stateError("unlink symlink failed: errno \(errno)") }
            return
        }
        if ftype == S_IFDIR {
            _ = Darwin.chmod(url.path, 0o700)
            for child in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                try removeItemReadOnlySafe(at: url.appendingPathComponent(child))
            }
            if Darwin.rmdir(url.path) != 0 && errno != ENOENT { try FileManager.default.removeItem(at: url) }
            return
        }
        if Darwin.unlink(url.path) != 0 && errno != ENOENT {
            _ = Darwin.chmod(url.path, 0o600)
            if Darwin.unlink(url.path) != 0 && errno != ENOENT { throw SlotError.stateError("unlink failed: errno \(errno)") }
        }
    }

    private static func directoryInode(atPath path: String) -> UInt64? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return UInt64(st.st_ino)
    }

    private func withStateLock<T: Sendable>(stateDir: URL, _ body: @Sendable () async throws -> T) async throws -> T {
        try await GDDPaths.withAdvisoryFileLock(at: stateDir.appendingPathComponent("slots.lock"), timeoutSeconds: 30.0, body)
    }

    private static func loadRegistry(stateDir: URL, slotsRoot: URL, defaultCount: Int, recoverCorrupt: Bool) throws -> (SlotRegistry, String?) {
        let url = stateDir.appendingPathComponent("slots.json")
        var backupPath: String? = nil
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                return (try JSONDecoder().decode(SlotRegistry.self, from: try Data(contentsOf: url)), nil)
            } catch {
                guard recoverCorrupt else {
                    throw SlotError.stateError("Corrupt slot state at '\(url.path)': \(error.localizedDescription). Run action 'init' to recover.")
                }
                let backup = stateDir.appendingPathComponent("slots.json.corrupt.\(compactTimestamp())")
                _ = Darwin.rename(url.path, backup.path)
                backupPath = backup.path
            }
        }
        var slots: [String: SlotRecord] = [:]
        for idx in 1...defaultCount {
            let sid = "slot-\(idx)", path = slotsRoot.appendingPathComponent(sid, isDirectory: true).path
            slots[sid] = SlotRecord.empty(slot: sid, path: path, inode: directoryInode(atPath: path))
        }
        return (SlotRegistry(schema: "gdd-slot-registry/v2", version: Tools.version, slotsRoot: slotsRoot.path, updatedAt: isoString(from: Date().timeIntervalSince1970), slots: slots), backupPath)
    }

    private static func saveRegistry(_ reg: SlotRegistry, stateDir: URL) throws {
        var copy = reg; copy.updatedAt = isoString(from: Date().timeIntervalSince1970)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try enc.encode(copy); data.append(0x0A)
        try GDDPaths.atomicWritePrivate(data, to: stateDir.appendingPathComponent("slots.json"))
    }

    private static func writeJSONFile(_ value: JSONValue, to url: URL) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try enc.encode(value); data.append(0x0A)
        try GDDPaths.atomicWritePrivate(data, to: url)
    }

    // MARK: - Validation & Security Helpers

    private static let slotIdRegex = try! NSRegularExpression(pattern: #"^slot-[1-8]$"#)
    private static let leaseIdRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9._-]{4,64}$"#)
    private static let branchRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$"#)
    private static let protectedBranches: Set<String> = ["main", "master", "head"]

    private func resolveSlotsRoot(args: [String: JSONValue]) throws -> URL {
        let raw = args["slots_root"]?.stringValue?.trimmedNonEmpty ?? defaultSlotsRoot?.path ?? GDDPaths.defaultSlotsRootURL.path
        return URL(fileURLWithPath: try Security.validateMountFolderPath(raw), isDirectory: true)
    }

    private func resolveStateDir(args: [String: JSONValue]) throws -> URL {
        if let raw = args["state_root"]?.stringValue?.trimmedNonEmpty {
            try Security.validateNoNul(raw, label: "state_root")
            if raw.contains("\n") || raw.contains("\r") { throw SecurityError.invalidControlCharacter("state_root") }
            return URL(fileURLWithPath: Security.canonicalizePath(raw), isDirectory: true)
        }
        return URL(fileURLWithPath: Security.canonicalizePath((defaultStateDir ?? GDDPaths.stateDirectoryURL).path), isDirectory: true)
    }

    private static func matches(_ regex: NSRegularExpression, _ value: String) -> Bool {
        regex.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)) != nil
    }

    private static func validateSlotId(_ raw: String) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard matches(slotIdRegex, s) else { throw SlotError.invalidInput("Invalid slot ID '\(raw)' (expected slot-1..slot-8).") }
        return s
    }

    private static func validateLeaseId(_ raw: String) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard matches(leaseIdRegex, s), !s.contains(".."), !s.hasPrefix(".") else {
            throw SlotError.invalidInput("Invalid lease_id '\(raw)' (must match ^[A-Za-z0-9._-]{4,64}$ with no traversal).")
        }
        return s
    }

    private static func validateBranchName(_ raw: String) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines), lower = s.lowercased()
        guard matches(branchRegex, s), !protectedBranches.contains(lower), !lower.hasPrefix("refs/"),
              !s.contains(".."), !s.contains("//"), !s.contains("@{"),
              !s.hasSuffix("/"), !s.hasSuffix("."), !s.hasSuffix(".lock") else {
            throw SlotError.securityBlocked("Invalid or protected Git target branch '\(raw)' (main/master/HEAD are forbidden).")
        }
        for seg in s.split(separator: "/", omittingEmptySubsequences: false)
            where seg.isEmpty || seg == "." || seg.hasPrefix(".") || seg.hasSuffix(".lock") {
            throw SlotError.securityBlocked("Invalid Git branch segment in '\(raw)'.")
        }
        return s
    }

    private static func validateBaseRef(_ raw: String) throws -> String {
        let eff = raw.trimmedNonEmpty ?? "HEAD"
        guard !eff.hasPrefix("-"), !eff.contains(".."), !eff.contains("@{"), Security.isValidGitRef(eff) else {
            throw SlotError.invalidInput("Invalid Git base_ref '\(raw)'.")
        }
        return eff
    }

    private static func safeSlotDir(slotsRoot: URL, slotId: String, storedPath: String? = nil) throws -> URL {
        let sid = try validateSlotId(slotId), rootCanon = Security.canonicalizePath(slotsRoot.path)
        let cand = URL(fileURLWithPath: rootCanon, isDirectory: true).appendingPathComponent(sid, isDirectory: true)
        if Security.isSymlink(cand.path) { throw SlotError.securityBlocked("Slot path '\(cand.path)' is a symbolic link.") }
        let validated = try Security.validateMountFolderPath(cand.path)
        guard URL(fileURLWithPath: validated).deletingLastPathComponent().path == rootCanon,
              Security.isSubpath(validated, of: rootCanon) else {
            throw SlotError.securityBlocked("Slot directory escapes slots_root: '\(validated)'.")
        }
        if let storedPath, !storedPath.isEmpty, Security.canonicalizePath(storedPath) != validated {
            throw SlotError.securityBlocked("Registry slot path mismatch for '\(sid)'.")
        }
        return URL(fileURLWithPath: validated, isDirectory: true)
    }

    private static func safeHarvestDir(stateDir: URL, leaseId: String) throws -> URL {
        let validLease = try validateLeaseId(leaseId)
        let root = Security.canonicalizePath(stateDir.appendingPathComponent("harvests", isDirectory: true).path)
        let cand = Security.canonicalizePath((root as NSString).appendingPathComponent(validLease))
        guard URL(fileURLWithPath: cand).deletingLastPathComponent().path == root, Security.isSubpath(cand, of: root) else {
            throw SlotError.securityBlocked("Harvest directory escapes state root for lease '\(leaseId)'.")
        }
        return URL(fileURLWithPath: cand, isDirectory: true)
    }

    private static func validateExportDir(_ raw: String, slotDir: URL, slotsRoot: URL) throws -> URL {
        guard let trimmed = raw.trimmedNonEmpty else { throw SlotError.invalidInput("export_dir cannot be empty.") }
        try Security.validateNoNul(trimmed, label: "export_dir")
        if trimmed.contains("\n") || trimmed.contains("\r") { throw SecurityError.invalidControlCharacter("export_dir") }
        if Security.isSensitivePath(trimmed) || Security.isForbiddenOutputPath(trimmed) { throw SecurityError.forbiddenOutputPath(trimmed) }
        let std = URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath).standardizedFileURL.path
        if Security.isSymlink(std) { throw SecurityError.symlinkRejected(trimmed) }
        let validated = try Security.validateMountFolderPath(trimmed)
        if Security.isSensitivePath(validated) || Security.isForbiddenOutputPath(validated) { throw SecurityError.forbiddenOutputPath(validated) }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: validated, isDirectory: &isDir), !isDir.boolValue {
            throw SlotError.invalidInput("export_dir points to a non-directory file: \(validated)")
        }
        if Security.pathsOverlap(validated, slotDir.path) || Security.pathsOverlap(validated, slotsRoot.path) {
            throw SlotError.securityBlocked("Security redline: export_dir '\(validated)' cannot overlap slot directory or slots_root.")
        }
        return URL(fileURLWithPath: validated, isDirectory: true)
    }

    private static func safeWriteExportFile(exportDir: URL, relPosix: String, data: Data) throws -> URL {
        let expRoot = Security.canonicalizePath(exportDir.path)
        var rel = relPosix.replacingOccurrences(of: "\\", with: "/")
        while rel.hasPrefix("/") { rel.removeFirst() }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rel.isEmpty, !parts.contains(".."), !parts.contains("."), !parts.contains("") else {
            throw SlotError.securityBlocked("Invalid export relative path '\(relPosix)'.")
        }
        try FileManager.default.createDirectory(atPath: expRoot, withIntermediateDirectories: true)
        if Security.isSymlink(expRoot) { throw SecurityError.symlinkRejected(expRoot) }
        var cur = expRoot
        for part in parts.dropLast() {
            cur = (cur as NSString).appendingPathComponent(part)
            if Security.isSymlink(cur) { throw SecurityError.symlinkRejected(cur) }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: cur, isDirectory: &isDir) {
                guard isDir.boolValue else { throw SlotError.securityBlocked("Export path component is not a directory: '\(cur)'.") }
            } else {
                try FileManager.default.createDirectory(atPath: cur, withIntermediateDirectories: false)
            }
        }
        let dest = (cur as NSString).appendingPathComponent(parts.last!)
        if Security.isSymlink(dest) { throw SecurityError.symlinkRejected(dest) }
        let destCanon = Security.canonicalizePath(dest)
        guard Security.isSubpath(destCanon, of: expRoot) else { throw SlotError.securityBlocked("Export destination escapes export_dir.") }
        _ = try Security.validateOutputPath(destCanon)
        let tmp = URL(fileURLWithPath: cur).appendingPathComponent(".\(parts.last!).tmp.\(UUID().uuidString)")
        try data.write(to: tmp, options: [])
        if Security.isSymlink(dest) { try? FileManager.default.removeItem(at: tmp); throw SecurityError.symlinkRejected(dest) }
        if Darwin.rename(tmp.path, dest) != 0 {
            let code = errno; try? FileManager.default.removeItem(at: tmp)
            throw SlotError.stateError("Atomic export rename failed for '\(dest)': errno \(code)")
        }
        return URL(fileURLWithPath: destCanon)
    }

    private static func findSlotRecord(in reg: SlotRegistry, slotOrLease: String) throws -> SlotRecord {
        let key = slotOrLease.trimmingCharacters(in: .whitespacesAndNewlines), lower = key.lowercased()
        let okSlot = matches(slotIdRegex, lower)
        let okLease = matches(leaseIdRegex, key) && !key.contains("..") && !key.hasPrefix(".")
        guard okSlot || okLease else { throw SlotError.invalidInput("Invalid slot or lease_id '\(slotOrLease)'.") }
        if okSlot, let rec = reg.slots[lower] { return rec }
        if okLease, let rec = reg.slots.values.first(where: { $0.leaseId == key }) { return rec }
        throw SlotError.stateError("No matching slot or lease found for '\(slotOrLease)'.")
    }

    // MARK: - Hardened Git Runner & Utilities

    private static func findGitBinary() throws -> String {
        for cand in ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"] where FileManager.default.isExecutableFile(atPath: cand) { return cand }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let cand = (String(dir) as NSString).appendingPathComponent("git")
                if FileManager.default.isExecutableFile(atPath: cand) { return cand }
            }
        }
        throw SlotError.gitFailed("git executable not found.")
    }

    private static func runGit(cwd: URL, args: [String], timeoutSeconds: TimeInterval = 60.0, allowLocalTransport: Bool = false) async throws -> SubprocessResult {
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        let fullArgs = [
            "--no-optional-locks", "--literal-pathspecs",
            "-c", "core.quotepath=false", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
            "-c", "diff.external=", "-c", "core.pager=cat",
            "-c", "protocol.file.allow=\(allowLocalTransport ? "always" : "never")",
            "-c", "filter.lfs.smudge=", "-c", "filter.lfs.process=",
            "-C", cwd.path,
        ] + args
        let res = try await SubprocessRunner.run(executable: try findGitBinary(), arguments: fullArgs, environment: env, timeoutSeconds: timeoutSeconds)
        if res.timedOut { throw SlotError.gitFailed("git \(args.first ?? "") timed out after \(Int(timeoutSeconds))s.") }
        return res
    }

    private static func gitIdentityArgs(workspace: URL) async throws -> [String] {
        var extra: [String] = []
        let n = try await runGit(cwd: workspace, args: ["config", "--get", "user.name"])
        if n.exitCode != 0 || n.stdoutString.trimmedNonEmpty == nil { extra += ["-c", "user.name=Gemini Slot Manager"] }
        let e = try await runGit(cwd: workspace, args: ["config", "--get", "user.email"])
        if e.exitCode != 0 || e.stdoutString.trimmedNonEmpty == nil { extra += ["-c", "user.email=gdd-slot@local"] }
        return extra
    }

    private static func defaultBranchName(slotId: String, taskId: String?, leaseId: String) throws -> String {
        let shortHex = String(leaseId.split(separator: "-").last ?? Substring(UUID().uuidString.prefix(6))).lowercased()
        var slug = shortHex
        if let taskId {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
            let filtered = String(taskId.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
                .replacingOccurrences(of: "--", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
            if !filtered.isEmpty { slug = "\(String(filtered.prefix(24)).lowercased())-\(shortHex)" }
        }
        return try validateBranchName("gemini/\(slotId)-\(slug)")
    }

    private static func generateLeaseId() -> String {
        "lease-\(compactTimestamp())-\(String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased())"
    }

    private static func sortedSlotKeys(_ slots: [String: SlotRecord]) -> [String] {
        slots.keys.sorted { (Int($0.dropFirst(5)) ?? 999, $0) < (Int($1.dropFirst(5)) ?? 999, $1) }
    }

    private static func splitNullSeparated(_ data: Data) -> [String] {
        data.isEmpty ? [] : data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func parseNameStatus(_ data: Data) -> [(code: Character, paths: [String])] {
        let tokens = splitNullSeparated(data)
        var out: [(Character, [String])] = [], i = 0
        while i < tokens.count {
            let tok = tokens[i]; i += 1
            guard let code = tok.uppercased().first else { continue }
            if code == "R" || code == "C" {
                guard i + 1 < tokens.count else { break }
                out.append((code, [tokens[i], tokens[i + 1]].filter { !$0.isEmpty })); i += 2
            } else {
                guard i < tokens.count else { break }
                if !tokens[i].isEmpty { out.append((code, [tokens[i]])) }; i += 1
            }
        }
        return out
    }

    private static func normalizeRelativeDisplay(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func trimmedErr(_ res: SubprocessResult) -> String {
        res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func chunked<T>(_ items: [T], size: Int) -> [[T]] {
        stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }

    private static func isoString(from epoch: Double) -> String {
        let fmt = ISO8601DateFormatter(); fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: Date(timeIntervalSince1970: epoch))
    }

    private static func compactTimestamp() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt.string(from: Date())
    }

    private func firstNonEmptyString(_ args: [String: JSONValue], keys: [String]) -> String? {
        keys.compactMap { args[$0]?.stringValue?.trimmedNonEmpty }.first
    }

    private func parseStrictInt(_ value: JSONValue?, defaultValue: Int, min: Int, max: Int, label: String) throws -> Int {
        guard let value, value != .null else { return defaultValue }
        guard case .int(let n) = value, n >= min, n <= max else {
            throw SlotError.invalidInput("Parameter '\(label)' must be an integer in \(min)...\(max).")
        }
        return n
    }

    private func parseStringArray(_ value: JSONValue?, label: String) throws -> [String] {
        guard let value, value != .null else { return [] }
        guard let arr = value.arrayValue else { throw SlotError.invalidInput("Parameter '\(label)' must be an array of strings.") }
        return try arr.map { item in
            guard let s = item.stringValue?.trimmedNonEmpty else {
                throw SlotError.invalidInput("Each element of '\(label)' must be a non-empty string.")
            }
            return s
        }
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let s = trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}
