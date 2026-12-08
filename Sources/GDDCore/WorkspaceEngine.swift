import Darwin
import Foundation

public struct ContextFileSpec: Codable, Sendable, Equatable {
    public var path: String
    public var startLine: Int?
    public var endLine: Int?

    public init(path: String, startLine: Int? = nil, endLine: Int? = nil) {
        self.path = path; self.startLine = startLine; self.endLine = endLine
    }
}

public struct PackedContext: Sendable, Equatable {
    public var prompt: String
    public var attachedPaths: [String]
    public var truncated: Bool
    public var omittedFiles: [String]
    public var totalChars: Int
    public var warning: String?
}

public struct AcquiredWorkspace: Sendable, Equatable {
    public var slotId: String
    public var leaseId: String
    public var slotPath: String
    public var workDir: String
    public var mode: String // git | pack | readonly
    public var sourceRepo: String?
    public var baseCommit: String?
    public var branch: String?
    public var runNonce: String
    public var warnings: [String] = []
}

public struct StatusBeacon: Codable, Sendable, Equatable {
    public var schema: String?
    public var runNonce: String?
    public var status: String? // done | failed | needs_approval | blocked | running
    public var summary: String?
    public var outputs: [String]?
    public var blockingIssues: [String]?

    enum CodingKeys: String, CodingKey {
        case schema, status, state, summary, outputs, artifacts
        case runNonce = "run_nonce"
        case blockingIssues = "blocking_issues"
        case openQuestions = "open_questions"
    }

    public init(
        schema: String? = nil,
        runNonce: String? = nil,
        status: String? = nil,
        summary: String? = nil,
        outputs: [String]? = nil,
        blockingIssues: [String]? = nil
    ) {
        self.schema = schema
        self.runNonce = runNonce
        self.status = status
        self.summary = summary
        self.outputs = outputs
        self.blockingIssues = blockingIssues
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decodeIfPresent(String.self, forKey: .schema)
        self.runNonce = try c.decodeIfPresent(String.self, forKey: .runNonce)
        let rawStatus = try c.decodeIfPresent(String.self, forKey: .status)
            ?? c.decodeIfPresent(String.self, forKey: .state)
        if let s = rawStatus?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            self.status = (s == "completed") ? "done" : s
        } else {
            self.status = nil
        }
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.outputs = try c.decodeIfPresent([String].self, forKey: .outputs)
            ?? c.decodeIfPresent([String].self, forKey: .artifacts)
        self.blockingIssues = try c.decodeIfPresent([String].self, forKey: .blockingIssues)
            ?? c.decodeIfPresent([String].self, forKey: .openQuestions)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(schema, forKey: .schema)
        try c.encodeIfPresent(runNonce, forKey: .runNonce)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(outputs, forKey: .outputs)
        try c.encodeIfPresent(blockingIssues, forKey: .blockingIssues)
    }
}

public struct HarvestReport: Codable, Sendable, Equatable {
    public var slotId: String
    public var mode: String
    public var branch: String?
    public var aheadCommits: Int
    public var changedFiles: [String]
    public var patchPath: String?
    public var cleanMergeable: Bool?
    public var outputFiles: [String]
    public var beacon: StatusBeacon?
    public var primaryMarkdown: String?
    public var warnings: [String]

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "slot_id": .string(slotId),
            "mode": .string(mode),
            "ahead_commits": .int(aheadCommits),
            "changed_files": .array(changedFiles.map(JSONValue.string)),
            "output_files": .array(outputFiles.map(JSONValue.string)),
            "warnings": .array(warnings.map(JSONValue.string)),
        ]
        if let branch { obj["branch"] = .string(branch) }
        if let patchPath { obj["patch_path"] = .string(patchPath) }
        if let cleanMergeable { obj["clean_mergeable"] = .bool(cleanMergeable) }
        if let b = beacon, let s = b.summary { obj["beacon_summary"] = .string(s) }
        return .object(obj)
    }
}

/// Unified 6-Slot Pool, Dynamic Authorized-Folder Filtering, Cross-Volume Hybrid Cloner, File Bus Watcher, and APFS Snapshotter.
/// - Preserves `~/gemini-slots/slot-1..6` directory inodes permanently (never deletes slot root).
/// - Dynamically filters to Gemini.app authorized slot directories when at least 1 slot bookmark is present (graceful 4->6 unlock).
/// - Uses `git clone --local --no-hardlinks` for cross-volume Git repos (e.g. external volumes -> `~/gemini-slots`).
/// - Uses same-volume APFS `/bin/cp -cR` for instant (<50ms) stage & partial recovery snapshots.
/// - Watches `STATUS.json` via macOS kernel `DispatchSource` (zero AX polling during slot execution).
public struct WorkspaceEngine: Sendable {
    public static let defaultSlotCount = 6
    public static let defaultTTLSeconds: Double = 1800
    public static let smallPackBudgetChars = 90_000
    private static let allSlotsBusyPrefix = "All "
    private static let ignoredDirs: Set<String> = [
        ".git", "node_modules", ".build", ".swiftpm", "dist", "build", "target", ".venv", "venv", "__pycache__", ".next", "DerivedData", "Pods",
    ]
    private static let ignoredExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "ico", "pdf", "zip", "tar", "gz", "bin", "dylib", "so", "wasm", "mp4", "mov", "sqlite", "sqlite3", "db", "psd", "ai", "fig",
    ]

    public let ledger: LedgerStore
    public let slotsRoot: URL
    public let runsRoot: URL

    public init(
        ledger: LedgerStore,
        slotsRoot: URL = GDDPaths.defaultSlotsRootURL,
        runsRoot: URL = GDDPaths.defaultRunsDirectoryURL
    ) {
        self.ledger = ledger
        self.slotsRoot = slotsRoot
        self.runsRoot = runsRoot
    }

    // MARK: - Authorized Slot Matching & Dynamic Filtering

    /// Exact normalized path match against Gemini.app security-scoped bookmark entries (never matches by basename or parent dir).
    public static func isFolderAuthorized(_ folderPath: String, in authorizedFolders: [AuthorizedFolderEntry]) -> Bool {
        let normTarget = normalizePathForAuthMatch(folderPath)
        guard !normTarget.isEmpty else { return false }
        return authorizedFolders.contains { normalizePathForAuthMatch($0.path) == normTarget }
    }

    private static func normalizePathForAuthMatch(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") || trimmed == "." else {
            return ""
        }
        var canon = Security.canonicalizePath(trimmed)
        while canon.count > 1 && canon.hasSuffix("/") {
            canon.removeLast()
        }
        return canon.lowercased()
    }

    /// Filters candidate slots to authorized folders ONLY when `authorizedFolders` is non-empty and matches >= 1 slot.
    /// If `slot-5`/`slot-6` are not yet authorized in Gemini.app, smoothly schedules across `slot-1..4` without error.
    public static func filterEligibleSlots(
        _ slots: [SlotLeaseRecord],
        authorizedFolders: [AuthorizedFolderEntry]?
    ) -> [SlotLeaseRecord] {
        guard let auth = authorizedFolders, !auth.isEmpty else { return slots }
        let matched = slots.filter { isFolderAuthorized($0.path, in: auth) }
        return matched.isEmpty ? slots : matched
    }

    private static let standardSlotIds: Set<String> = Set((1...defaultSlotCount).map { "slot-\($0)" })

    /// Resolves a read-only attached-folder path hint to a canonical slot root (`slot-1`..`slot-6`),
    /// strictly honoring case/trailing-slash normalization and `authorizedFolders` whitelist filtering.
    public func slotId(
        matchingFolderHint hint: String?,
        authorizedFolders: [AuthorizedFolderEntry]?
    ) -> String? {
        guard let rawHint = hint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHint.isEmpty else {
            return nil
        }
        let expanded = NSString(string: rawHint).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        if Security.isSymlink(standardized) {
            return nil
        }
        let normHint = Self.normalizePathForAuthMatch(rawHint)
        guard !normHint.isEmpty else { return nil }

        let loaded = ledger.loadAllSlots().filter { Self.standardSlotIds.contains($0.slotId) }
        let candidates: [(slotId: String, path: String)]
        if loaded.isEmpty {
            candidates = (1...Self.defaultSlotCount).map { idx in
                let sid = "slot-\(idx)"
                return (sid, slotsRoot.appendingPathComponent(sid, isDirectory: true).path)
            }
        } else {
            candidates = loaded.map { ($0.slotId, $0.path) }
        }

        guard let matched = candidates.first(where: { Self.normalizePathForAuthMatch($0.path) == normHint }) else {
            return nil
        }
        if let auth = authorizedFolders {
            guard Self.isFolderAuthorized(matched.path, in: auth) else {
                return nil
            }
        }
        return matched.slotId
    }

    public static func isAllSlotsBusyError(_ error: Error) -> Bool {
        guard case SecurityError.invalidPath(let msg) = error else { return false }
        return msg.hasPrefix(allSlotsBusyPrefix) && msg.contains("slots are busy")
    }

    // MARK: - Slot Init & Status

    public func initSlots(count: Int = defaultSlotCount) throws -> [SlotLeaseRecord] {
        let clamped = min(8, max(1, count))
        try GDDPaths.ensurePrivateDirectory(slotsRoot)
        return try ledger.withSlotTransaction { map in
            // If explicitly re-initializing to a smaller count (e.g. unit test 2-slot pool), prune excess idle slots.
            for (sid, rec) in map {
                if let idx = Int(sid.replacingOccurrences(of: "slot-", with: "")),
                   idx > clamped,
                   rec.status == "idle" {
                    map.removeValue(forKey: sid)
                }
            }
            var result: [SlotLeaseRecord] = []
            for idx in 1...clamped {
                let sid = "slot-\(idx)"
                let dir = slotsRoot.appendingPathComponent(sid, isDirectory: true)
                try GDDPaths.ensurePrivateDirectory(dir)
                let ino = Self.inode(of: dir.path)
                if var existing = map[sid] {
                    if existing.status == "idle" { existing.path = dir.path }
                    existing.inode = ino
                    map[sid] = existing
                    result.append(existing)
                } else {
                    let rec = SlotLeaseRecord(slotId: sid, path: dir.path, inode: ino, status: "idle")
                    map[sid] = rec
                    result.append(rec)
                }
            }
            return result
        }
    }

    public func slotStatus(authorizedFolders: [AuthorizedFolderEntry]? = nil) -> [SlotLeaseRecord] {
        let existing = ledger.loadAllSlots()
        let all = existing.isEmpty ? ((try? initSlots()) ?? []) : existing
        return Self.filterEligibleSlots(all, authorizedFolders: authorizedFolders)
    }

    public func idleSlotCount(authorizedFolders: [AuthorizedFolderEntry]? = nil) -> Int {
        let now = Date().timeIntervalSince1970
        return slotStatus(authorizedFolders: authorizedFolders)
            .filter { $0.status == "idle" || $0.isExpired(at: now) }
            .count
    }

    private func ensureInitializedSlotDirectories() throws {
        let existing = ledger.loadAllSlots()
        if existing.isEmpty {
            _ = try initSlots()
        } else {
            try GDDPaths.ensurePrivateDirectory(slotsRoot)
            for s in existing {
                try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: s.path, isDirectory: true))
            }
        }
    }

    private func reserveEligibleSlot(
        mode: String,
        runId: String,
        sourceRepo: String?,
        baseRef: String,
        preferredSlot: String?,
        overrideBranch: String? = nil,
        ttlSec: Double,
        authorizedFolders: [AuthorizedFolderEntry]?
    ) throws -> (slotId: String, leaseId: String, slotDir: URL, branch: String?) {
        try ensureInitializedSlotDirectories()
        let now = Date().timeIntervalSince1970
        let leaseId = "lease-\(UUID().uuidString.prefix(10).lowercased())"

        var expiredDirsToClean: [URL] = []
        var expiredRunIds: [String] = []
        let reserved: (slotId: String, slotDir: URL, branch: String?) = try ledger.withSlotTransaction { map in
            for (k, rec) in map where rec.isExpired(at: now) {
                expiredDirsToClean.append(URL(fileURLWithPath: rec.path, isDirectory: true))
                if let rid = rec.runId { expiredRunIds.append(rid) }
                map[k] = SlotLeaseRecord(slotId: k, path: rec.path, inode: Self.inode(of: rec.path), status: "idle")
            }

            let eligibleKeys: Set<String>
            if let auth = authorizedFolders, !auth.isEmpty {
                let matched = Set(map.values.filter { Self.isFolderAuthorized($0.path, in: auth) }.map(\.slotId))
                eligibleKeys = matched.isEmpty ? Set(map.keys) : matched
            } else {
                eligibleKeys = Set(map.keys)
            }

            let targetId: String
            if let pref = preferredSlot, eligibleKeys.contains(pref), let rec = map[pref], rec.status == "idle" {
                targetId = pref
            } else if let idleKey = map.keys.sorted().first(where: { eligibleKeys.contains($0) && map[$0]?.status == "idle" }) {
                targetId = idleKey
            } else {
                throw SecurityError.invalidPath("All \(eligibleKeys.count) slots are busy; wait for a slot or release one.")
            }

            let dir = URL(fileURLWithPath: map[targetId]!.path, isDirectory: true)
            let slug = String(runId.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(24))
            let branch: String? = overrideBranch ?? ((mode == "git" || mode == "readonly") ? "gemini/\(targetId)-\(slug)" : nil)
            map[targetId] = SlotLeaseRecord(
                slotId: targetId, path: dir.path, inode: Self.inode(of: dir.path), status: "acquiring",
                leaseId: leaseId, mode: mode, owner: "gdd-v4", runId: runId, convId: nil,
                sourceRepo: sourceRepo, baseRef: baseRef, baseCommit: nil, branch: branch,
                workDir: dir.path, acquiredAt: now, expiresAt: now + max(300, ttlSec)
            )
            return (targetId, dir, branch)
        }

        for expiredDir in expiredDirsToClean where expiredDir.path != reserved.slotDir.path {
            _ = try? Self.cleanChildrenPreservingRoot(expiredDir)
        }
        for rid in expiredRunIds {
            _ = try? ledger.mutateRun(rid) {
                if !$0.status.isTerminal {
                    $0.status = .cancelled
                    $0.errorReason = "Slot lease expired and reclaimed."
                }
            }
        }
        return (reserved.slotId, leaseId, reserved.slotDir, reserved.branch)
    }

    // MARK: - Acquire (Hybrid Cross-Volume Git Clone + File Bus Pack)

    public func acquireSlot(
        mode: String, // git | pack | readonly
        runId: String,
        runNonce: String,
        brief: String,
        sourceRepo: String? = nil,
        inputFiles: [ContextFileSpec] = [],
        diff: String? = nil,
        preferredSlot: String? = nil,
        baseRef: String = "HEAD",
        ttlSec: Double = defaultTTLSeconds,
        authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> AcquiredWorkspace {
        let now = Date().timeIntervalSince1970
        let reserved = try reserveEligibleSlot(
            mode: mode,
            runId: runId,
            sourceRepo: sourceRepo,
            baseRef: baseRef,
            preferredSlot: preferredSlot,
            ttlSec: ttlSec,
            authorizedFolders: authorizedFolders
        )
        let leaseId = reserved.leaseId

        // Phase 2: Materialize workspace outside DB transaction.
        do {
            _ = try Self.cleanChildrenPreservingRoot(reserved.slotDir)
            var resolvedRepo: String? = nil
            var baseCommit: String? = nil
            var workDir = reserved.slotDir
            var acqWarnings: [String] = []
            var stagedInputNames: [String] = []

            let inputsDir = reserved.slotDir.appendingPathComponent("inputs", isDirectory: true)
            try FileManager.default.createDirectory(at: inputsDir, withIntermediateDirectories: true)

            if (mode == "git" || mode == "readonly"), let rawRepo = sourceRepo {
                let validRepo = try Security.validateMountFolderPath(rawRepo)
                guard !Security.pathsOverlap(validRepo, reserved.slotDir.path) else {
                    throw SecurityError.forbiddenMountPath("Source repo cannot overlap slot directory.")
                }
                let top = try await runGit(cwd: URL(fileURLWithPath: validRepo), args: ["rev-parse", "--show-toplevel"])
                guard top.exitCode == 0 else { throw SecurityError.invalidPath("Not a git repo: \(validRepo)") }
                let repoRoot = try Security.validateMountFolderPath(top.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines))
                let rev = try await runGit(cwd: URL(fileURLWithPath: repoRoot), args: ["rev-parse", "--verify", "\(baseRef)^{commit}"])
                guard rev.exitCode == 0 else { throw SecurityError.invalidPath("Cannot resolve baseRef '\(baseRef)'.") }
                let commit = rev.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)

                // Detect uncommitted/untracked working-tree changes so they are never silently dropped.
                let dirtySt = try await runGit(cwd: URL(fileURLWithPath: repoRoot), args: ["status", "--porcelain=v1"], timeout: 15)
                let dirtyLines = dirtySt.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
                if !dirtyLines.isEmpty {
                    let untrackedCount = dirtyLines.filter { $0.hasPrefix("??") }.count
                    let modifiedCount = dirtyLines.count - untrackedCount
                    acqWarnings.append("Source repo has uncommitted changes (\(modifiedCount) modified, \(untrackedCount) untracked); slot workspace cloned committed \(baseRef) only. Commit first or pass explicit `files` for untracked files.")
                    if diff == nil && modifiedCount > 0 {
                        let wtDiff = try await runGit(cwd: URL(fileURLWithPath: repoRoot), args: ["diff", "--no-color", "--"], timeout: 20, maxStdoutBytes: 512 * 1024)
                        if !wtDiff.stdoutString.isEmpty {
                            let scrubbed = Security.scrubSecrets(wtDiff.stdoutString)
                            try GDDPaths.atomicWritePrivate(Data(scrubbed.utf8), to: inputsDir.appendingPathComponent("WORKING_TREE.patch"))
                            stagedInputNames.append("inputs/WORKING_TREE.patch")
                        }
                    }
                }

                let ws = reserved.slotDir.appendingPathComponent("workspace", isDirectory: true)
                let br = reserved.branch ?? "gemini/\(reserved.slotId)-\(UUID().uuidString.prefix(6).lowercased())"
                let cl = try await runGit(cwd: reserved.slotDir, args: ["clone", "--local", "--no-hardlinks", "--no-checkout", repoRoot, ws.path], timeout: 120)
                guard cl.exitCode == 0 else { throw SecurityError.invalidPath("git clone failed: \(cl.stderrString.prefix(240))") }
                let co = try await runGit(cwd: ws, args: ["checkout", "-b", br, commit])
                guard co.exitCode == 0 else { throw SecurityError.invalidPath("git checkout failed: \(co.stderrString.prefix(240))") }
                resolvedRepo = repoRoot; baseCommit = commit; workDir = ws
            }

            // Stage validated `inputFiles` (honoring optional line slices and scrubbing text secrets) + scrubbed `diff` in `inputs/`.
            var usedNames: Set<String> = Set(stagedInputNames.map { URL(fileURLWithPath: $0).lastPathComponent })
            for (idx, item) in inputFiles.enumerated() {
                let valid = try Security.validateInputFile(item.path)
                let baseName = URL(fileURLWithPath: valid).lastPathComponent
                let dstName = usedNames.contains(baseName) ? "\(idx + 1)-\(baseName)" : baseName
                usedNames.insert(dstName)
                let dst = inputsDir.appendingPathComponent(dstName)
                try? FileManager.default.removeItem(at: dst)
                if let rawData = try? Data(contentsOf: URL(fileURLWithPath: valid)),
                   !rawData.prefix(4096).contains(0),
                   let text = String(data: rawData, encoding: .utf8) {
                    var content = text
                    if item.startLine != nil || item.endLine != nil {
                        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                        let s = max(1, item.startLine ?? 1)
                        let e = min(lines.count, item.endLine ?? lines.count)
                        if s <= e && !lines.isEmpty {
                            content = lines[(s - 1)...(e - 1)].joined(separator: "\n")
                        } else {
                            content = ""
                        }
                    }
                    let scrubbed = Security.scrubSecrets(content)
                    try GDDPaths.atomicWritePrivate(Data(scrubbed.utf8), to: dst)
                } else {
                    try FileManager.default.copyItem(atPath: valid, toPath: dst.path)
                }
                stagedInputNames.append("inputs/\(dstName)")
            }
            if let repoForDiff = resolvedRepo ?? sourceRepo,
               let rawDiff = diff?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawDiff.isEmpty,
               FileManager.default.fileExists(atPath: (repoForDiff as NSString).appendingPathComponent(".git")) {
                let safeSpec = try Security.validateDiffSpec(rawDiff)
                let diffArgs = Self.gitDiffArguments(for: safeSpec)
                let diffRes = try await runGit(cwd: URL(fileURLWithPath: repoForDiff), args: diffArgs, timeout: 20, maxStdoutBytes: 512 * 1024)
                if !diffRes.stdoutString.isEmpty {
                    let scrubbed = Security.scrubSecrets(diffRes.stdoutString)
                    let diffURL = inputsDir.appendingPathComponent("DIFF.patch")
                    try GDDPaths.atomicWritePrivate(Data(scrubbed.utf8), to: diffURL)
                    stagedInputNames.append("inputs/DIFF.patch")
                }
            }

            // Always stage File Bus structure (`outputs/` + `BRIEF.md` with `run_nonce` & 20-min checkpoint contract).
            let outputsDir = reserved.slotDir.appendingPathComponent("outputs", isDirectory: true)
            try GDDPaths.ensurePrivateDirectory(outputsDir)
            let briefContent = Self.buildFileBusBrief(
                brief: brief,
                mode: mode,
                runNonce: runNonce,
                workDirName: workDir == reserved.slotDir ? "." : "workspace",
                stagedInputs: stagedInputNames,
                warnings: acqWarnings
            )
            try GDDPaths.atomicWritePrivate(Data(briefContent.utf8), to: reserved.slotDir.appendingPathComponent("BRIEF.md"))

            // Phase 3: Commit leased status in SQLite WAL.
            let finalRepo = resolvedRepo, finalCommit = baseCommit, finalWork = workDir
            try ledger.withSlotTransaction { map in
                map[reserved.slotId] = SlotLeaseRecord(
                    slotId: reserved.slotId, path: reserved.slotDir.path, inode: Self.inode(of: reserved.slotDir.path),
                    status: "leased", leaseId: leaseId, mode: mode, owner: "gdd-v4", runId: runId, convId: nil,
                    sourceRepo: finalRepo, baseRef: baseRef, baseCommit: finalCommit, branch: reserved.branch,
                    workDir: finalWork.path, acquiredAt: now, expiresAt: now + ttlSec
                )
            }
            return AcquiredWorkspace(
                slotId: reserved.slotId, leaseId: leaseId, slotPath: reserved.slotDir.path,
                workDir: finalWork.path, mode: mode, sourceRepo: finalRepo, baseCommit: finalCommit,
                branch: reserved.branch, runNonce: runNonce, warnings: acqWarnings
            )
        } catch {
            _ = try? Self.cleanChildrenPreservingRoot(reserved.slotDir)
            try? ledger.withSlotTransaction { map in
                if map[reserved.slotId]?.leaseId == leaseId {
                    map[reserved.slotId] = SlotLeaseRecord(slotId: reserved.slotId, path: reserved.slotDir.path, inode: Self.inode(of: reserved.slotDir.path), status: "idle")
                }
            }
            throw error
        }
    }

    /// Restores a previously saved `partialSnapshotPath` into a newly acquired idle authorized slot (preserving slot root inode!).
    public func acquireSlotFromPartialSnapshot(
        snapshotPath: String,
        mode: String,
        runId: String,
        oldNonce: String?,
        newNonce: String,
        fallbackBrief: String,
        sourceRepo: String? = nil,
        baseCommit: String? = nil,
        branch: String? = nil,
        preferredSlot: String? = nil,
        ttlSec: Double = defaultTTLSeconds,
        authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> AcquiredWorkspace {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: snapshotPath, isDirectory: &isDir), isDir.boolValue else {
            throw SecurityError.fileNotFound(snapshotPath)
        }
        let now = Date().timeIntervalSince1970
        let reserved = try reserveEligibleSlot(
            mode: mode,
            runId: runId,
            sourceRepo: sourceRepo,
            baseRef: "HEAD",
            preferredSlot: preferredSlot,
            overrideBranch: branch,
            ttlSec: ttlSec,
            authorizedFolders: authorizedFolders
        )
        let leaseId = reserved.leaseId

        do {
            _ = try Self.cleanChildrenPreservingRoot(reserved.slotDir)
            let snapURL = URL(fileURLWithPath: snapshotPath, isDirectory: true)
            let items = (try? FileManager.default.contentsOfDirectory(at: snapURL, includingPropertiesForKeys: nil)) ?? []
            for item in items {
                // Skip stale STATUS.json so the resumed run only completes when writing the new run_nonce.
                if item.lastPathComponent == "STATUS.json" { continue }
                if Security.isSymlink(item.path) { continue }
                let dst = reserved.slotDir.appendingPathComponent(item.lastPathComponent)
                let cp = try await SubprocessRunner.run(executable: "/bin/cp", arguments: ["-cR", item.path, dst.path], timeoutSeconds: 30)
                if cp.exitCode != 0 {
                    try FileManager.default.copyItem(at: item, to: dst)
                }
            }

            try FileManager.default.createDirectory(at: reserved.slotDir.appendingPathComponent("inputs", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: reserved.slotDir.appendingPathComponent("outputs", isDirectory: true), withIntermediateDirectories: true)

            let wsCandidate = reserved.slotDir.appendingPathComponent("workspace", isDirectory: true)
            let workDir: URL = ((mode == "git" || mode == "readonly") && FileManager.default.fileExists(atPath: wsCandidate.path))
                ? wsCandidate
                : reserved.slotDir

            let briefURL = reserved.slotDir.appendingPathComponent("BRIEF.md")
            if FileManager.default.fileExists(atPath: briefURL.path) {
                updateBriefNonce(slotPath: reserved.slotDir.path, oldNonce: oldNonce ?? "", newNonce: newNonce)
            } else {
                let generated = Self.buildFileBusBrief(
                    brief: fallbackBrief,
                    mode: mode,
                    runNonce: newNonce,
                    workDirName: workDir == reserved.slotDir ? "." : "workspace"
                )
                try GDDPaths.atomicWritePrivate(Data(generated.utf8), to: briefURL)
            }

            var resolvedBaseCommit = baseCommit
            if resolvedBaseCommit == nil, let src = sourceRepo,
               FileManager.default.fileExists(atPath: (src as NSString).appendingPathComponent(".git")) {
                let rev = try? await runGit(cwd: URL(fileURLWithPath: src), args: ["rev-parse", "--verify", "HEAD^{commit}"])
                if rev?.exitCode == 0 {
                    resolvedBaseCommit = rev?.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            let finalCommit = resolvedBaseCommit
            try ledger.withSlotTransaction { map in
                map[reserved.slotId] = SlotLeaseRecord(
                    slotId: reserved.slotId, path: reserved.slotDir.path, inode: Self.inode(of: reserved.slotDir.path),
                    status: "leased", leaseId: leaseId, mode: mode, owner: "gdd-v4", runId: runId, convId: nil,
                    sourceRepo: sourceRepo, baseRef: "HEAD", baseCommit: finalCommit, branch: reserved.branch,
                    workDir: workDir.path, acquiredAt: now, expiresAt: now + ttlSec
                )
            }
            return AcquiredWorkspace(
                slotId: reserved.slotId, leaseId: leaseId, slotPath: reserved.slotDir.path,
                workDir: workDir.path, mode: mode, sourceRepo: sourceRepo, baseCommit: finalCommit,
                branch: reserved.branch, runNonce: newNonce, warnings: []
            )
        } catch {
            _ = try? Self.cleanChildrenPreservingRoot(reserved.slotDir)
            try? ledger.withSlotTransaction { map in
                if map[reserved.slotId]?.leaseId == leaseId {
                    map[reserved.slotId] = SlotLeaseRecord(slotId: reserved.slotId, path: reserved.slotDir.path, inode: Self.inode(of: reserved.slotDir.path), status: "idle")
                }
            }
            throw error
        }
    }

    public func bindConversation(slotId: String, convId: String) {
        try? ledger.withSlotTransaction { map in
            if var rec = map[slotId] { rec.convId = convId; map[slotId] = rec }
        }
    }

    /// Updates `BRIEF.md`'s recorded `run_nonce` in-place when a follow-up reply or auto/manual resume rotates the slot nonce.
    public func updateBriefNonce(slotPath: String, oldNonce: String, newNonce: String) {
        let briefURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("BRIEF.md")
        guard !Security.isSymlink(briefURL.path),
              var text = try? String(contentsOf: briefURL, encoding: .utf8) else { return }
        if !oldNonce.isEmpty && text.contains(oldNonce) {
            text = text.replacingOccurrences(of: oldNonce, with: newNonce)
        } else {
            if let headerRe = try? NSRegularExpression(pattern: #"(-\s*\*\*Run Nonce\*\*:\s*`)([^`]+)(`)"#) {
                let r = NSRange(text.startIndex..<text.endIndex, in: text)
                text = headerRe.stringByReplacingMatches(in: text, range: r, withTemplate: "$1\(newNonce)$3")
            }
            if let jsonRe = try? NSRegularExpression(pattern: #"("run_nonce"\s*:\s*")([^"]+)(")"#) {
                let r = NSRange(text.startIndex..<text.endIndex, in: text)
                text = jsonRe.stringByReplacingMatches(in: text, range: r, withTemplate: "$1\(newNonce)$3")
            }
        }
        try? GDDPaths.atomicWritePrivate(Data(text.utf8), to: briefURL)
    }

    // MARK: - Instant Same-Volume APFS Stage & Partial Snapshots + Slot Release

    private func snapshotSlot(slotPath: String, runId: String, subdir: String) async throws -> String {
        let dest = runsRoot.appendingPathComponent(runId, isDirectory: true).appendingPathComponent(subdir, isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(dest.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: dest)
        let res = try await SubprocessRunner.run(executable: "/bin/cp", arguments: ["-cR", slotPath, dest.path], timeoutSeconds: 30)
        if res.exitCode != 0 {
            try FileManager.default.copyItem(atPath: slotPath, toPath: dest.path)
        }
        return dest.path
    }

    /// Snapshots `slotDir` into `<runsRoot>/<runId>/<stage>/` using same-volume APFS copy-on-write (`/bin/cp -cR`),
    /// taking <50ms and 0 extra SSD bytes so the slot can be released IMMEDIATELY before VerifyGate/BlindReview!
    public func snapshotStage(slotPath: String, runId: String, stage: String) async throws -> String {
        try await snapshotSlot(slotPath: slotPath, runId: runId, subdir: stage)
    }

    /// Snapshots in-progress/interrupted work into `<runsRoot>/<runId>/partial-<tag>/` via APFS CoW (`/bin/cp -cR`, fallback standard copy)
    /// so zero partial progress is ever lost before auto-resume or slot release.
    public func snapshotPartial(slotPath: String, runId: String, tag: String) async throws -> String {
        let cleanTag = tag.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let dirName = "partial-\(cleanTag.isEmpty ? "latest" : cleanTag)"
        return try await snapshotSlot(slotPath: slotPath, runId: runId, subdir: dirName)
    }

    public func renewSlotLease(slotId: String, ttlSec: Double = defaultTTLSeconds) {
        let now = Date().timeIntervalSince1970
        try? ledger.withSlotTransaction { map in
            if var rec = map[slotId], rec.status != "idle" {
                rec.expiresAt = now + max(300, ttlSec)
                map[slotId] = rec
            }
        }
    }

    public func releaseSlot(_ slotOrLease: String, force: Bool = true) throws -> SlotLeaseRecord {
        // Phase 1: Mark slot releasing inside brief DB transaction (NEVER delete disk tree while holding SQLite lock!).
        // If caller passes a `lease-...` token, require an exact `leaseId` match to avoid wiping a newer run's slot.
        let isLeaseToken = slotOrLease.hasPrefix("lease-")
        let targetDir: (key: String, dir: URL, staleRunId: String?) = try ledger.withSlotTransaction { map in
            let key: String?
            if isLeaseToken {
                key = map.keys.first(where: { map[$0]?.leaseId == slotOrLease })
            } else {
                key = map.keys.first(where: { $0 == slotOrLease || map[$0]?.leaseId == slotOrLease })
            }
            guard let key, let rec = map[key] else {
                throw SecurityError.invalidPath("Slot or lease '\(slotOrLease)' not found.")
            }
            if !force && rec.status == "leased" {
                throw SecurityError.invalidPath("Slot '\(key)' has not been harvested; pass force=true or harvest first.")
            }
            var releasing = rec
            releasing.status = "releasing"
            map[key] = releasing
            return (key, URL(fileURLWithPath: rec.path, isDirectory: true), rec.runId)
        }
        // Phase 2: Symlink-safe child cleanup outside DB lock.
        _ = try Self.cleanChildrenPreservingRoot(targetDir.dir)
        // Phase 3: Commit idle state atomically.
        return try ledger.withSlotTransaction { map in
            let idle = SlotLeaseRecord(slotId: targetDir.key, path: targetDir.dir.path, inode: Self.inode(of: targetDir.dir.path), status: "idle")
            map[targetDir.key] = idle
            return idle
        }
    }

    // MARK: - Kernel DispatchSource File Bus Beacon Watcher (Zero AX Polling, Zero TOCTOU, Multi-Slot!)

    public func readValidBeacon(slotPath: String, expectedNonce: String) -> StatusBeacon? {
        let url = URL(fileURLWithPath: slotPath).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
              let beacon = try? JSONDecoder().decode(StatusBeacon.self, from: data) else {
            return nil
        }
        // Strict anti-stale nonce gate: ignore leftover STATUS.json from any prior run!
        guard beacon.runNonce == expectedNonce else { return nil }
        return beacon
    }

    private static func isTerminalOrAttentionBeacon(_ beacon: StatusBeacon) -> Bool {
        guard let st = beacon.status?.lowercased() else { return false }
        return ["done", "failed", "needs_approval", "blocked"].contains(st)
    }

    private final class WatchSettleBox: @unchecked Sendable {
        let lock = NSLock()
        var settled = false
        var sources: [DispatchSourceFileSystemObject] = []
        var onCancel: (@Sendable () -> Void)?
    }

    public func waitForBeaconEvent(slotPath: String, expectedNonce: String, maxWait: TimeInterval) async -> StatusBeacon? {
        if Task.isCancelled { return nil }
        if let existing = readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce),
           Self.isTerminalOrAttentionBeacon(existing) {
            return existing
        }
        let bounded = max(0.05, maxWait)
        let dirFD = Darwin.open(slotPath, O_EVTONLY)
        guard dirFD >= 0 else {
            try? await Task.sleep(nanoseconds: UInt64(bounded * 1_000_000_000))
            return readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce)
        }
        let statusPath = (slotPath as NSString).appendingPathComponent("STATUS.json")
        let fileFD = Darwin.open(statusPath, O_EVTONLY)
        let box = WatchSettleBox()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let queue = DispatchQueue(label: "com.gdd.filebus.watch", qos: .utility)
                let timer = DispatchSource.makeTimerSource(queue: queue)

                @Sendable func finish(_ beacon: StatusBeacon?) {
                    box.lock.lock()
                    guard !box.settled else { box.lock.unlock(); return }
                    box.settled = true
                    let srcs = box.sources
                    box.sources = []
                    box.onCancel = nil
                    box.lock.unlock()
                    timer.cancel()
                    for s in srcs { s.cancel() }
                    cont.resume(returning: beacon)
                }

                let dirSrc = DispatchSource.makeFileSystemObjectSource(fileDescriptor: dirFD, eventMask: [.write, .rename, .extend], queue: queue)
                dirSrc.setCancelHandler { _ = Darwin.close(dirFD) }
                dirSrc.setEventHandler {
                    if let b = readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce),
                       Self.isTerminalOrAttentionBeacon(b) {
                        finish(b)
                    }
                }
                var allSources = [dirSrc]
                if fileFD >= 0 {
                    // Also watch STATUS.json directly so in-place O_TRUNC overwrites wake immediately.
                    let fileSrc = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fileFD, eventMask: [.write, .extend, .attrib, .rename], queue: queue)
                    fileSrc.setCancelHandler { _ = Darwin.close(fileFD) }
                    fileSrc.setEventHandler {
                        if let b = readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce),
                           Self.isTerminalOrAttentionBeacon(b) {
                            finish(b)
                        }
                    }
                    allSources.append(fileSrc)
                }
                box.lock.lock()
                box.sources = allSources
                box.onCancel = { finish(nil) }
                box.lock.unlock()

                timer.schedule(deadline: .now() + bounded)
                timer.setEventHandler {
                    finish(readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce))
                }
                for s in allSources { s.resume() }
                timer.resume()
                if Task.isCancelled {
                    finish(nil)
                    return
                }
                // Re-check the beacon after arming DispatchSource to close the open-to-resume TOCTOU window.
                queue.async {
                    if let b = readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce),
                       Self.isTerminalOrAttentionBeacon(b) {
                        finish(b)
                    }
                }
            }
        } onCancel: {
            box.lock.lock()
            let cb = box.onCancel
            box.lock.unlock()
            cb?()
        }
    }

    /// Watches ALL running slots simultaneously via kernel `DispatchSource`; wakes on the first slot beacon change or cancellation.
    public func waitForAnyBeaconEvent(
        slots: [(slotPath: String, expectedNonce: String)],
        maxWait: TimeInterval
    ) async {
        guard !slots.isEmpty, !Task.isCancelled else { return }
        if slots.count == 1 {
            _ = await waitForBeaconEvent(slotPath: slots[0].slotPath, expectedNonce: slots[0].expectedNonce, maxWait: maxWait)
            return
        }
        for s in slots {
            if let b = readValidBeacon(slotPath: s.slotPath, expectedNonce: s.expectedNonce),
               Self.isTerminalOrAttentionBeacon(b) {
                return
            }
        }
        let bounded = max(0.05, maxWait)
        let snapshotSlots = slots
        let box = WatchSettleBox()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let queue = DispatchQueue(label: "com.gdd.filebus.multiwatch", qos: .utility)
                let timer = DispatchSource.makeTimerSource(queue: queue)

                @Sendable func finish() {
                    box.lock.lock()
                    guard !box.settled else { box.lock.unlock(); return }
                    box.settled = true
                    let srcs = box.sources
                    box.sources = []
                    box.onCancel = nil
                    box.lock.unlock()
                    timer.cancel()
                    for src in srcs { src.cancel() }
                    cont.resume()
                }

                var allSources: [DispatchSourceFileSystemObject] = []
                for s in snapshotSlots {
                    let fd = Darwin.open(s.slotPath, O_EVTONLY)
                    if fd >= 0 {
                        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend], queue: queue)
                        src.setCancelHandler { _ = Darwin.close(fd) }
                        src.setEventHandler {
                            if let b = readValidBeacon(slotPath: s.slotPath, expectedNonce: s.expectedNonce),
                               Self.isTerminalOrAttentionBeacon(b) {
                                finish()
                            }
                        }
                        allSources.append(src)
                    }
                    let statusPath = (s.slotPath as NSString).appendingPathComponent("STATUS.json")
                    let ffd = Darwin.open(statusPath, O_EVTONLY)
                    if ffd >= 0 {
                        let fsrc = DispatchSource.makeFileSystemObjectSource(fileDescriptor: ffd, eventMask: [.write, .extend, .attrib, .rename], queue: queue)
                        fsrc.setCancelHandler { _ = Darwin.close(ffd) }
                        fsrc.setEventHandler {
                            if let b = readValidBeacon(slotPath: s.slotPath, expectedNonce: s.expectedNonce),
                               Self.isTerminalOrAttentionBeacon(b) {
                                finish()
                            }
                        }
                        allSources.append(fsrc)
                    }
                }
                box.lock.lock()
                box.sources = allSources
                box.onCancel = { finish() }
                box.lock.unlock()

                timer.schedule(deadline: .now() + bounded)
                timer.setEventHandler { finish() }
                for src in allSources { src.resume() }
                timer.resume()
                if Task.isCancelled {
                    finish()
                    return
                }
                queue.async {
                    for s in snapshotSlots {
                        if let b = readValidBeacon(slotPath: s.slotPath, expectedNonce: s.expectedNonce),
                           Self.isTerminalOrAttentionBeacon(b) {
                            finish()
                            return
                        }
                    }
                }
            }
        } onCancel: {
            box.lock.lock()
            let cb = box.onCancel
            box.lock.unlock()
            cb?()
        }
    }

    // MARK: - Safe Harvest (Git Branch + Patch + 3-Way Check + Outputs)

    public func harvest(slotPath: String, slotId: String, mode: String, sourceRepo: String?, baseCommit: String?, branch: String?, runId: String, expectedNonce: String) async throws -> HarvestReport {
        var warnings: [String] = []
        var changedFiles: [String] = []
        var aheadCommits = 0
        var patchPath: String? = nil
        var cleanMergeable: Bool? = nil

        let beacon = readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce)
        let outDir = URL(fileURLWithPath: slotPath).appendingPathComponent("outputs", isDirectory: true)
        let runArtifactDir = runsRoot.appendingPathComponent(runId, isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(runArtifactDir)

        var outputFiles: [String] = []
        var primaryMarkdown: String? = nil
        // Clear stale prior-round outputs before harvesting, then traverse recursively without following symlinks.
        if FileManager.default.fileExists(atPath: outDir.path), !Security.isSymlink(outDir.path) {
            let copiedOut = runArtifactDir.appendingPathComponent("outputs", isDirectory: true)
            try? FileManager.default.removeItem(at: copiedOut)
            try GDDPaths.ensurePrivateDirectory(copiedOut)
            Self.harvestDirectorySafely(
                rootOutDir: outDir,
                currentRelDir: "",
                copiedRoot: copiedOut,
                outputFiles: &outputFiles,
                primaryMarkdown: &primaryMarkdown,
                warnings: &warnings
            )
        }

        if mode == "git", let srcRepo = sourceRepo, let base = baseCommit, let br = branch {
            let ws = URL(fileURLWithPath: slotPath).appendingPathComponent("workspace", isDirectory: true)
            let st = try await runGit(cwd: ws, args: ["status", "--porcelain=v1", "-z", "-uall"])
            if st.exitCode == 0 {
                let rawPaths = parsePorcelainPaths(st.stdout)
                var safePaths: [String] = []
                for p in rawPaths {
                    let (norm, kind) = Security.classifyRepoRelativePath(repoRootResolved: ws.path, rawRelative: p)
                    if kind == .ok, let norm { safePaths.append(norm) }
                    else { warnings.append("Blocked unsafe/sensitive path from harvest: '\(p)'.") }
                }
                if !safePaths.isEmpty {
                    _ = try await runGit(cwd: ws, args: ["add", "-A", "--"] + safePaths)
                    if (try await runGit(cwd: ws, args: ["diff", "--cached", "--quiet"])).exitCode == 1 {
                        _ = try await runGit(cwd: ws, args: ["-c", "user.name=gdd", "-c", "user.email=gdd@local", "commit", "-m", "gdd(\(slotId)): \(runId)"])
                    }
                }
            }
            let head = (try await runGit(cwd: ws, args: ["rev-parse", "HEAD"])).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            aheadCommits = Int((try await runGit(cwd: ws, args: ["rev-list", "--count", "\(base)..\(head)"])).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if aheadCommits > 0 {
                let diffNames = try await runGit(cwd: ws, args: ["diff", "--name-only", "\(base)..\(head)"])
                changedFiles = diffNames.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
                let blocked = changedFiles.filter { Security.classifyRepoRelativePath(repoRootResolved: ws.path, rawRelative: $0).kind != .ok }
                if !blocked.isEmpty {
                    throw SecurityError.sensitivePathBlocked("Refusing to fetch branch with sensitive files: \(blocked.joined(separator: ", "))")
                }
                let patchRes = try await runGit(cwd: ws, args: ["diff", "--binary", "\(base)..\(head)"])
                let patchText = String(decoding: patchRes.stdout, as: UTF8.self)
                if Security.scrubSecrets(patchText) != patchText {
                    warnings.append("Outbound patch 'changes.patch' appears to contain secret/credential material; please review manually before applying.")
                }
                let pURL = runArtifactDir.appendingPathComponent("changes.patch")
                try GDDPaths.atomicWritePrivate(patchRes.stdout, to: pURL)
                patchPath = pURL.path

                // Fetch isolated branch back to source repo without touching main/master.
                // Force-update strictly within `gemini/slot-` so amended rework commits fetch cleanly.
                let refSpec = br.hasPrefix("gemini/slot-") ? "+refs/heads/\(br):refs/heads/\(br)" : "refs/heads/\(br):refs/heads/\(br)"
                let fetch = try await runGit(cwd: URL(fileURLWithPath: srcRepo), args: ["fetch", ws.path, refSpec])
                if fetch.exitCode != 0 { warnings.append("git fetch branch warning: \(fetch.stderrString.prefix(160))") }
                let chk = try await runGit(cwd: URL(fileURLWithPath: srcRepo), args: ["apply", "--3way", "--check", pURL.path])
                cleanMergeable = (chk.exitCode == 0)
            }
        }

        try? ledger.withSlotTransaction { map in
            if var rec = map[slotId] { rec.status = "harvested"; map[slotId] = rec }
        }
        return HarvestReport(
            slotId: slotId, mode: mode, branch: branch, aheadCommits: aheadCommits,
            changedFiles: changedFiles, patchPath: patchPath, cleanMergeable: cleanMergeable,
            outputFiles: outputFiles, beacon: beacon, primaryMarkdown: primaryMarkdown, warnings: warnings
        )
    }

    // MARK: - Context Size Estimator & Safe Small Packer (Zero Silent Truncation!)

    public static func estimateContext(files: [ContextFileSpec], repoDir: String?) -> (bytes: Int, isGitRepo: Bool) {
        var total = 0
        let fm = FileManager.default
        for f in files {
            if let valid = try? Security.validateInputFile(f.path),
               let sz = (try? fm.attributesOfItem(atPath: valid))?[.size] as? NSNumber {
                total += sz.intValue
            }
        }
        var isGit = false
        if let repoDir, let valid = try? Security.validateMountFolderPath(repoDir) {
            isGit = fm.fileExists(atPath: (valid as NSString).appendingPathComponent(".git"))
            if let en = fm.enumerator(atPath: valid) {
                var sampled = 0
                while let rel = en.nextObject() as? String {
                    let top = rel.split(separator: "/").first.map(String.init) ?? rel
                    if ignoredDirs.contains(top) { en.skipDescendants(); continue }
                    let ext = (rel as NSString).pathExtension.lowercased()
                    if ignoredExts.contains(ext) { continue }
                    let full = (valid as NSString).appendingPathComponent(rel)
                    if let sz = (try? fm.attributesOfItem(atPath: full))?[.size] as? NSNumber {
                        total += sz.intValue
                        sampled += 1
                        if total > 128_000 || sampled > 40 { break }
                    }
                }
            }
        }
        return (total, isGit)
    }

    public static func packSmallContext(
        basePrompt: String,
        files: [ContextFileSpec] = [],
        repoDir: String? = nil,
        diff: String? = nil,
        budgetChars: Int = smallPackBudgetChars
    ) async throws -> PackedContext {
        try Security.validateNoNul(basePrompt, label: "prompt")
        if files.isEmpty && (repoDir?.isEmpty ?? true) {
            return PackedContext(prompt: Security.scrubSecrets(basePrompt), attachedPaths: [], truncated: false, omittedFiles: [], totalChars: basePrompt.count, warning: nil)
        }
        var sections: [String] = []
        var attached: [String] = []
        var omitted: [String] = []
        var used = 0

        for item in files {
            let valid = try Security.validateInputFile(item.path)
            let data = try Data(contentsOf: URL(fileURLWithPath: valid))
            if data.prefix(4096).contains(0) { throw SecurityError.binaryFileRejected(URL(fileURLWithPath: valid).lastPathComponent) }
            var text = String(decoding: data.prefix(1_048_576), as: UTF8.self)
            if item.startLine != nil || item.endLine != nil {
                let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
                let s = max(1, item.startLine ?? 1)
                let e = min(lines.count, item.endLine ?? lines.count)
                text = s <= e ? lines[(s - 1)..<e].joined(separator: "\n") : ""
            }
            text = Security.scrubSecrets(text)
            let rem = budgetChars - used
            if rem <= 200 { omitted.append(URL(fileURLWithPath: valid).lastPathComponent); continue }
            let slice = text.count > rem ? String(text.prefix(rem)) + "\n...[truncated]..." : text
            if text.count > rem { omitted.append("\(URL(fileURLWithPath: valid).lastPathComponent) (truncated)") }
            let sec = "### File: \(URL(fileURLWithPath: valid).lastPathComponent)\n````text\n\(slice)\n````"
            sections.append(sec); used += sec.count; attached.append(valid)
        }

        if let repoDir, !repoDir.isEmpty {
            let validDir = try Security.validateMountFolderPath(repoDir)
            if let rawDiff = diff?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDiff.isEmpty,
               FileManager.default.fileExists(atPath: (validDir as NSString).appendingPathComponent(".git")) {
                let safeSpec = try Security.validateDiffSpec(rawDiff)
                let diffArgs = gitDiffArguments(for: safeSpec)
                let res = try await runGitAsync(cwd: URL(fileURLWithPath: validDir), args: diffArgs, timeout: 20, maxStdoutBytes: 512 * 1024)
                let dOut = res.stdoutString
                if !dOut.isEmpty {
                    let cleanDiff = Security.scrubSecrets(String(dOut.prefix(min(40_000, max(500, budgetChars - used)))))
                    let sec = "### Git Diff (\(safeSpec))\n````diff\n\(cleanDiff)\n````"
                    sections.append(sec); used += sec.count
                }
            }
        }

        let truncated = !omitted.isEmpty
        let warn = truncated ? "Context budget reached; omitted/truncated: \(omitted.joined(separator: ", ")). Pass slot_mode='git'/'pack' for zero-truncation full read." : nil
        let merged = sections.isEmpty
            ? Security.scrubSecrets(basePrompt)
            : Security.scrubSecrets("\(basePrompt)\n\n---\nLocal context (read-only):\n\n\(sections.joined(separator: "\n\n"))")
        return PackedContext(prompt: merged, attachedPaths: attached, truncated: truncated, omittedFiles: omitted, totalChars: used, warning: warn)
    }

    // MARK: - Helpers

    internal static func gitDiffArguments(for validatedSpec: String) -> [String] {
        switch validatedSpec {
        case "staged", "cached":
            return ["diff", "--cached", "--no-color", "--"]
        case "working", "true":
            return ["diff", "--no-color", "--"]
        default:
            return ["diff", "--no-color", validatedSpec, "--"]
        }
    }

    private static func harvestDirectorySafely(
        rootOutDir: URL,
        currentRelDir: String,
        copiedRoot: URL,
        outputFiles: inout [String],
        primaryMarkdown: inout String?,
        warnings: inout [String]
    ) {
        let dirURL = currentRelDir.isEmpty ? rootOutDir : rootOutDir.appendingPathComponent(currentRelDir, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil) else { return }
        for item in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = item.lastPathComponent
            let rel = currentRelDir.isEmpty ? name : "\(currentRelDir)/\(name)"
            let (_, kind) = Security.classifyRepoRelativePath(repoRootResolved: rootOutDir.path, rawRelative: rel)
            guard kind == .ok else {
                warnings.append("Skipped unsafe/sensitive output '\(rel)'.")
                continue
            }
            var st = Darwin.stat()
            guard Darwin.lstat(item.path, &st) == 0 else { continue }
            let ftype = st.st_mode & S_IFMT
            if ftype == S_IFLNK {
                warnings.append("Skipped symlink output '\(rel)'.")
                continue
            } else if ftype == S_IFDIR {
                harvestDirectorySafely(
                    rootOutDir: rootOutDir,
                    currentRelDir: rel,
                    copiedRoot: copiedRoot,
                    outputFiles: &outputFiles,
                    primaryMarkdown: &primaryMarkdown,
                    warnings: &warnings
                )
            } else if ftype == S_IFREG {
                let dst = copiedRoot.appendingPathComponent(rel)
                try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dst)
                do {
                    try FileManager.default.copyItem(at: item, to: dst)
                    outputFiles.append(dst.path)
                    if primaryMarkdown == nil, ["md", "txt"].contains(item.pathExtension.lowercased()),
                       let txt = try? String(contentsOf: dst, encoding: .utf8), !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        primaryMarkdown = Security.scrubSecrets(txt)
                    }
                } catch {
                    warnings.append("Failed to copy output '\(rel)': \(error.localizedDescription)")
                }
            }
        }
    }

    internal static func buildFileBusBrief(brief: String, mode: String, runNonce: String, workDirName: String, stagedInputs: [String] = [], warnings: [String] = []) -> String {
        let safeBrief = Security.scrubSecrets(brief)
        let safeWarnings = warnings.map(Security.scrubSecrets)
        let inputsSection: String = stagedInputs.isEmpty
            ? ""
            : "\n- **Staged Context Files (`inputs/`)**: \(stagedInputs.map { "`\($0)`" }.joined(separator: ", "))"
        let warnSection: String = safeWarnings.isEmpty
            ? ""
            : "\n\n> **Workspace Notice**: \(safeWarnings.joined(separator: " | "))"
        return """
        # GDD v4.1 Slot Task Brief

        - **Mode**: `\(mode)`
        - **Run Nonce**: `\(runNonce)`
        - **Working Directory**: `\(workDirName)`
        - **Outputs Directory**: `outputs/`\(inputsSection)\(warnSection)

        ## Task Instructions
        \(safeBrief)

        ## Required Completion Contract (File Bus)
        1. Write all final prose reports, HTML prototypes, or review JSON directly into `outputs/` (e.g. `outputs/REPORT.md`, `outputs/index.html`, or `outputs/REVIEW.json`). For `git` mode, apply code edits directly inside `workspace/`.
        2. **Staged Checkpointing (< 20 min / 阶段落盘契约)**: For long-running tasks, save completed milestones incrementally into `outputs/` or `workspace/` as you go, and complete staged disk writes within **20 分钟** (20 minutes) so progress is never lost near the 30-minute (30 分钟) turn timeout.
        3. As your **final step**, write `STATUS.json` in the slot root with this exact `run_nonce`:
        ```json
        {
          "schema": "gdd-slot-pack/v1",
          "run_nonce": "\(runNonce)",
          "status": "done",
          "summary": "Brief 1-2 sentence summary of completed work",
          "outputs": ["outputs/..."]
        }
        ```
        """
    }

    private static func runGitAsync(cwd: URL, args: [String], timeout: TimeInterval = 60, maxStdoutBytes: Int = 16 * 1024 * 1024) async throws -> SubprocessResult {
        try await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: ["--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "protocol.file.allow=always"] + args,
            currentDirectory: cwd,
            environment: ["PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "GIT_TERMINAL_PROMPT": "0"],
            timeoutSeconds: timeout,
            maxStdoutBytes: maxStdoutBytes
        )
    }

    private func runGit(cwd: URL, args: [String], timeout: TimeInterval = 60, maxStdoutBytes: Int = 16 * 1024 * 1024) async throws -> SubprocessResult {
        try await Self.runGitAsync(cwd: cwd, args: args, timeout: timeout, maxStdoutBytes: maxStdoutBytes)
    }

    private func parsePorcelainPaths(_ data: Data) -> [String] {
        var out: [String] = []
        let tokens = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if t.count >= 4 {
                let xy = Array(t.prefix(2))
                out.append(String(t.dropFirst(3)))
                if xy.contains("R") || xy.contains("C"), i + 1 < tokens.count {
                    out.append(tokens[i + 1]); i += 2; continue
                }
            }
            i += 1
        }
        return out
    }

    public static func inode(of path: String) -> UInt64? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return st.st_ino
    }

    /// Deletes ONLY children inside `dir`, preserving `dir`'s own inode & macOS security-scoped bookmark.
    /// Never chmods symlinks; if nested read-only directories block removal, relaxes non-symlink permissions recursively and retries.
    @discardableResult
    public static func cleanChildrenPreservingRoot(_ dir: URL) throws -> UInt64? {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items {
                if !Security.isSymlink(item.path) {
                    _ = try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
                }
                do {
                    try fm.removeItem(at: item)
                } catch {
                    makeWritableTreeNoSymlinks(at: item)
                    try fm.removeItem(at: item)
                }
            }
        }
        return inode(of: dir.path)
    }

    private static func makeWritableTreeNoSymlinks(at url: URL) {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return }
        let ftype = st.st_mode & S_IFMT
        guard ftype != S_IFLNK else { return }
        if ftype == S_IFDIR {
            _ = Darwin.chmod(url.path, 0o700)
            if let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                for child in children { makeWritableTreeNoSymlinks(at: child) }
            }
        } else {
            _ = Darwin.chmod(url.path, 0o600)
        }
    }
}
