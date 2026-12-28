import Darwin
import Foundation
import os

@_silgen_name("clonefile")
private func posixClonefile(
    _ src: UnsafePointer<CChar>, _ dst: UnsafePointer<CChar>, _ flags: UInt32
) -> Int32
private let posixCloneNoFollow: UInt32 = 0x0001

public struct AcquiredWorkspace: Sendable, Equatable {
    public var slotId: String
    public var leaseId: String
    public var slotPath: String
    public var workDir: String
    public var mode: String
    public var sourceRepo: String?
    public var baseCommit: String?
    public var branch: String?
    public var runNonce: String
    public var warnings: [String] = []
}

/// Manages the 6 persistent isolated slot directories (`~/gemini-slots/slot-1..6`), preserving root inodes
/// across cleanup so `Gemini.app` macOS security-scoped bookmarks remain valid, along with APFS CoW snapshots,
/// `kqueue` `STATUS.json` beacon watching, and safe git harvesting.
public struct WorkspaceEngine: Sendable {
    public static let defaultSlotCount = 6
    public static let defaultTTLSeconds: Double = 1800
    public static let smallPackBudgetChars = 90_000
    public static let quarantineRetrySeconds: Double = 180
    public static let maxQuarantineDurationSeconds: Double = 600
    internal static let standardSlotIds: Set<String> = Set((1...defaultSlotCount).map { "slot-\($0)" })
    public static let ignoredDirs: Set<String> = [
        ".git", "node_modules", ".build", ".swiftpm", "dist", "build", "target", ".venv", "venv",
        "__pycache__",
        ".next", "DerivedData", "Pods", ".gradle",
    ]
    internal static let ignoredExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "ico", "pdf", "zip", "tar", "gz", "bin", "dylib", "so",
        "wasm", "mp4",
        "mov", "sqlite", "sqlite3", "db", "psd", "ai", "fig",
    ]

    internal struct ReservedSlot {
        let slotId: String
        let leaseId: String
        let slotDir: URL
        let branch: String?
        let acquiredAt: Double
        let acquiredUptime: Double
    }

    internal static let monotonicLeaseTable =
        OSAllocatedUnfairLock<[String: MonotonicLeaseEntry]>(initialState: [:])

    public let ledger: LedgerStore
    public let slotsRoot: URL
    public let runsRoot: URL
    public let wallNowProvider: @Sendable () -> Double
    public let uptimeProvider: @Sendable () -> Double
    public let monotonicLeaseStore: MonotonicLeaseStore

    public init(
        ledger: LedgerStore, slotsRoot: URL = GDDPaths.defaultSlotsRootURL,
        runsRoot: URL = GDDPaths.defaultRunsDirectoryURL,
        wallNowProvider: @escaping @Sendable () -> Double = { Date.nowUnix },
        uptimeProvider: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        monotonicLeaseStore: MonotonicLeaseStore = .shared
    ) {
        self.ledger = ledger
        self.slotsRoot = slotsRoot
        self.runsRoot = runsRoot
        self.wallNowProvider = wallNowProvider
        self.uptimeProvider = uptimeProvider
        self.monotonicLeaseStore = monotonicLeaseStore
    }

    public static func isFolderAuthorized(
        _ folderPath: String, in authorizedFolders: [AuthorizedFolderEntry]
    ) -> Bool {
        let normTarget = normalizePathForAuthMatch(folderPath)
        return !normTarget.isEmpty
            && authorizedFolders.contains { normalizePathForAuthMatch($0.path) == normTarget }
    }

    internal static func normalizePathForAuthMatch(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmed
        guard !trimmed.isEmpty,
            trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("./")
                || trimmed.hasPrefix("../")
                || trimmed == "."
        else { return "" }
        var canon = Security.canonicalizePath(trimmed)
        while canon.count > 1 && canon.hasSuffix("/") { canon.removeLast() }
        return canon.lowercased()
    }

    public static func filterEligibleSlots(
        _ slots: [SlotLeaseRecord], authorizedFolders: [AuthorizedFolderEntry]?
    ) -> [SlotLeaseRecord] {
        guard let auth = authorizedFolders, !auth.isEmpty else { return slots }
        let matched = slots.filter { isFolderAuthorized($0.path, in: auth) }
        return matched.isEmpty ? slots : matched
    }

    private static func idleSlotRecord(_ slotId: String, dir: URL) -> SlotLeaseRecord {
        SlotLeaseRecord(slotId: slotId, path: dir.path, inode: inode(of: dir.path), status: "idle")
    }

    public func slotId(
        matchingFolderHint hint: String?, authorizedFolders: [AuthorizedFolderEntry]?
    ) -> String? {
        guard let rawHint = hint?.nonEmptyTrimmed,
            !Security.isSymlink(rawHint.expandedTildePath.fileURL.standardizedFileURL.path)
        else { return nil }
        let normHint = Self.normalizePathForAuthMatch(rawHint)
        let loaded = ledger.loadAllSlots().filter { Self.standardSlotIds.contains($0.slotId) }
        guard !normHint.isEmpty else { return nil }
        let candidates: [(slotId: String, path: String)] =
            loaded.isEmpty
            ? (1...Self.defaultSlotCount).map {
                ("slot-\($0)", slotsRoot.appendingPathComponent("slot-\($0)", isDirectory: true).path)
            } : loaded.map { ($0.slotId, $0.path) }
        guard
            let matched = candidates.first(where: { Self.normalizePathForAuthMatch($0.path) == normHint })
        else {
            return nil
        }
        if let authorizedFolders, !Self.isFolderAuthorized(matched.path, in: authorizedFolders) {
            return nil
        }
        return matched.slotId
    }

    public static func isAllSlotsBusyError(_ error: Error) -> Bool {
        guard case SecurityError.invalidPath(let msg) = error else { return false }
        return msg.hasPrefix("All ") && msg.contains("slots are busy")
    }

    public func initSlots(count: Int = defaultSlotCount) throws -> [SlotLeaseRecord] {
        let clamped = min(8, max(1, count))
        try GDDPaths.ensurePrivateDirectory(slotsRoot)
        return try ledger.withSlotTransaction { map in
            for (sid, rec) in map
            where rec.status == "idle"
                && (Int(sid.replacingOccurrences(of: "slot-", with: "")) ?? 0) > clamped
            {
                map.removeValue(forKey: sid)
            }
            return try (1...clamped).map { idx in
                let sid = "slot-\(idx)"
                let dir = slotsRoot.appendingPathComponent(sid, isDirectory: true)
                try GDDPaths.ensurePrivateDirectory(dir)
                var rec =
                    map[sid] ?? SlotLeaseRecord(slotId: sid, path: dir.path, inode: nil, status: "idle")
                if rec.status == "idle" { rec.path = dir.path }
                rec.inode = Self.inode(of: dir.path)
                map[sid] = rec
                return rec
            }
        }
    }

    public func slotStatus(authorizedFolders: [AuthorizedFolderEntry]? = nil) -> [SlotLeaseRecord] {
        let existing = ledger.loadAllSlots()
        return Self.filterEligibleSlots(
            existing.isEmpty ? ((try? initSlots()) ?? []) : existing, authorizedFolders: authorizedFolders
        )
    }

    public func idleSlotCount(authorizedFolders: [AuthorizedFolderEntry]? = nil) -> Int {
        let now = wallNowProvider()
        return slotStatus(authorizedFolders: authorizedFolders).filter { isSlotClaimable($0, at: now) }
            .count
    }

    internal func mutateSlot(
        _ slotId: String, expectedLeaseId: String? = nil, _ body: (inout SlotLeaseRecord) -> Void
    ) {
        try? ledger.withSlotTransaction { map in
            guard var rec = map[slotId], expectedLeaseId == nil || rec.leaseId == expectedLeaseId else {
                return
            }
            body(&rec)
            map[slotId] = rec
        }
    }

    private func reserveEligibleSlot(
        mode: String, runId: String, sourceRepo: String?, baseRef: String, preferredSlot: String?,
        overrideBranch: String? = nil, ttlSec: Double, authorizedFolders: [AuthorizedFolderEntry]?
    ) throws -> ReservedSlot {
        let existing = ledger.loadAllSlots()
        if existing.isEmpty {
            _ = try initSlots()
        } else {
            try GDDPaths.ensurePrivateDirectory(slotsRoot)
            try existing.forEach { try GDDPaths.ensurePrivateDirectory($0.path.dirURL) }
        }
        let now = wallNowProvider()
        let nowUptime = effectiveUptime(at: now)
        let reserveTTL = min(max(120, ttlSec), 300)
        let leaseId = "lease-\(String.lowerUUID(prefix: 10))"
        var otherExpired: [(slotId: String, reclaimLeaseId: String, dir: URL)] = []
        let (slotId, slotDir, branch) = try ledger.withSlotAndRunTransaction {
            map, getRunInTx, mutateRunInTx -> (String, URL, String?) in
            let matchedAuth = authorizedFolders.flatMap { auth in
                auth.isEmpty
                    ? nil
                    : Set(map.values.filter { Self.isFolderAuthorized($0.path, in: auth) }.map(\.slotId))
            }
            let eligible: Set<String> =
                if let matchedAuth, !matchedAuth.isEmpty { matchedAuth } else { Set(map.keys) }
            func isClaimableInTx(_ sid: String) -> Bool {
                guard eligible.contains(sid), let rec = map[sid] else { return false }
                return withoutActuallyEscaping(getRunInTx) {
                    isSlotClaimable(rec, at: now, runLookup: $0)
                }
            }
            guard
                let targetId = (preferredSlot.flatMap { isClaimableInTx($0) ? $0 : nil }) ?? map.keys
                    .sorted().first(
                        where: { eligible.contains($0) && map[$0]?.status == "idle" })
                    ?? map.keys.sorted().first(where: { isClaimableInTx($0) })
            else {
                throw SecurityError.invalidPath(
                    "All \(eligible.count) slots are busy; wait for a slot or release one.")
            }
            var expiredRuns: [(slotId: String, leaseId: String?, runId: String)] = []
            if let prev = map[targetId], prev.status != "idle", isClaimableInTx(targetId),
                let rid = prev.runId
            {
                expiredRuns.append((targetId, prev.leaseId, rid))
            }
            for (k, rec) in map where k != targetId && rec.status != "idle" && isClaimableInTx(k) {
                let rLease = "reclaim-\(String.lowerUUID(prefix: 8))"
                otherExpired.append((k, rLease, rec.path.dirURL))
                if let rid = rec.runId { expiredRuns.append((k, rec.leaseId, rid)) }
                map[k] = SlotLeaseRecord(
                    slotId: k, path: rec.path, inode: Self.inode(of: rec.path), status: "releasing",
                    leaseId: rLease, acquiredAt: now, expiresAt: now + 120)
            }
            for exp in expiredRuns {
                _ = try mutateRunInTx(exp.runId) { rec in
                    guard !rec.status.isTerminal,
                        rec.slotId == nil || rec.slotId == exp.slotId || rec.slotId == "claiming",
                        rec.leaseId == nil || rec.leaseId == exp.leaseId
                    else { return }
                    rec.status = .cancelled
                    rec.elapsedSeconds = max(rec.elapsedSeconds, max(0, now - rec.createdAt))
                    rec.errorReason = "Slot lease expired and reclaimed."
                    rec.clearApproval()
                }
            }
            let targetPath =
                map[targetId]?.path
                ?? slotsRoot.appendingPathComponent(targetId, isDirectory: true).path
            let dir = targetPath.dirURL
            let slug = String(runId.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(24))
            let br =
                overrideBranch
                ?? ((mode == "git" || mode == "readonly") ? "gemini/\(targetId)-\(slug)" : nil)
            map[targetId] = SlotLeaseRecord(
                slotId: targetId, path: dir.path, inode: Self.inode(of: dir.path), status: "acquiring",
                leaseId: leaseId, mode: mode, owner: "gdd-v5", runId: runId, convId: nil,
                sourceRepo: sourceRepo, baseRef: baseRef, baseCommit: nil, branch: br,
                workDir: dir.path, acquiredAt: now, expiresAt: now + reserveTTL,
                accumulatedActiveSeconds: 0)
            return (targetId, dir, br)
        }
        recordMonotonicLease(
            slotId: slotId, leaseId: leaseId, runId: runId,
            wallAcquiredAt: now, wallExpiresAt: now + reserveTTL,
            acquiredUptime: nowUptime, expiresAtUptime: nowUptime + reserveTTL)
        for item in otherExpired {
            _ = try? finishReleasingSlot(
                item.slotId, dir: item.dir, releaseLeaseId: item.reclaimLeaseId)
        }
        return ReservedSlot(
            slotId: slotId, leaseId: leaseId, slotDir: slotDir, branch: branch,
            acquiredAt: now, acquiredUptime: nowUptime)
    }

    private func finishReleasingSlot(
        _ slotId: String, dir: URL, releaseLeaseId: String, clearLeaseId: String? = nil
    ) throws -> SlotLeaseRecord {
        clearMonotonicLease(slotId: slotId, expectedLeaseId: clearLeaseId)
        _ = try Self.cleanChildrenPreservingRoot(dir)
        return try ledger.withSlotTransaction { map in
            let idle = Self.idleSlotRecord(slotId, dir: dir)
            if map[slotId]?.status == "releasing" && map[slotId]?.leaseId == releaseLeaseId {
                map[slotId] = idle
                return idle
            }
            return map[slotId] ?? idle
        }
    }

    private func materializeSlot(
        mode: String, runId: String, runNonce: String, sourceRepo: String?, baseRef: String,
        preferredSlot: String?,
        overrideBranch: String? = nil, ttlSec: Double, authorizedFolders: [AuthorizedFolderEntry]?,
        populate: (ReservedSlot) async throws -> (
            repo: String?, commit: String?, workDir: URL, warnings: [String]
        )
    ) async throws -> AcquiredWorkspace {
        let res = try reserveEligibleSlot(
            mode: mode, runId: runId, sourceRepo: sourceRepo, baseRef: baseRef,
            preferredSlot: preferredSlot,
            overrideBranch: overrideBranch, ttlSec: ttlSec, authorizedFolders: authorizedFolders)
        do {
            _ = try Self.cleanChildrenPreservingRoot(res.slotDir)
            let mat = try await populate(res)
            let leasedWallExp = res.acquiredAt + ttlSec
            try ledger.withSlotTransaction { map in
                guard map[res.slotId]?.status == "acquiring", map[res.slotId]?.leaseId == res.leaseId else {
                    throw SecurityError.invalidPath(
                        "Slot '\(res.slotId)' acquiring lease '\(res.leaseId)' was cancelled or reclaimed.")
                }
                map[res.slotId] = SlotLeaseRecord(
                    slotId: res.slotId, path: res.slotDir.path, inode: Self.inode(of: res.slotDir.path),
                    status: "leased", leaseId: res.leaseId, mode: mode, owner: "gdd-v5", runId: runId,
                    convId: nil, sourceRepo: mat.repo, baseRef: baseRef, baseCommit: mat.commit,
                    branch: res.branch, workDir: mat.workDir.path, acquiredAt: res.acquiredAt,
                    expiresAt: leasedWallExp, accumulatedActiveSeconds: 0)
            }
            recordMonotonicLease(
                slotId: res.slotId, leaseId: res.leaseId, runId: runId,
                wallAcquiredAt: res.acquiredAt, wallExpiresAt: leasedWallExp,
                acquiredUptime: res.acquiredUptime, expiresAtUptime: res.acquiredUptime + ttlSec)
            return AcquiredWorkspace(
                slotId: res.slotId, leaseId: res.leaseId, slotPath: res.slotDir.path,
                workDir: mat.workDir.path,
                mode: mode, sourceRepo: mat.repo, baseCommit: mat.commit, branch: res.branch,
                runNonce: runNonce,
                warnings: mat.warnings)
        } catch {
            let cleanupLease = "cleanup-\(String.lowerUUID(prefix: 8))"
            let now = wallNowProvider()
            let claimedCleanup =
                (try? ledger.withSlotTransaction { map -> Bool in
                    guard map[res.slotId]?.leaseId == res.leaseId else { return false }
                    map[res.slotId] = SlotLeaseRecord(
                        slotId: res.slotId, path: res.slotDir.path, inode: Self.inode(of: res.slotDir.path),
                        status: "releasing", leaseId: cleanupLease, acquiredAt: now, expiresAt: now + 120)
                    return true
                }) ?? false
            clearMonotonicLease(slotId: res.slotId, expectedLeaseId: res.leaseId)
            if claimedCleanup {
                _ = try? Self.cleanChildrenPreservingRoot(res.slotDir)
                try? ledger.withSlotTransaction { map in
                    if map[res.slotId]?.status == "releasing" && map[res.slotId]?.leaseId == cleanupLease {
                        map[res.slotId] = Self.idleSlotRecord(res.slotId, dir: res.slotDir)
                    }
                }
            }
            throw error
        }
    }

    public func acquireSlot(
        mode: String, runId: String, runNonce: String, brief: String, sourceRepo: String? = nil,
        inputFiles: [ContextFileSpec] = [], diff: String? = nil, preferredSlot: String? = nil,
        baseRef: String = "HEAD",
        ttlSec: Double = defaultTTLSeconds, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> AcquiredWorkspace {
        try await materializeSlot(
            mode: mode, runId: runId, runNonce: runNonce, sourceRepo: sourceRepo, baseRef: baseRef,
            preferredSlot: preferredSlot, ttlSec: ttlSec, authorizedFolders: authorizedFolders
        ) { reserved in
            var resolvedRepo: String?
            var baseCommit: String?
            var workDir = reserved.slotDir
            var acqWarnings: [String] = []
            var stagedInputs: [String] = []
            let inputsDir = reserved.slotDir.appendingPathComponent("inputs", isDirectory: true)
            try FileManager.default.createDirectory(at: inputsDir, withIntermediateDirectories: true)
            if mode == "git" || mode == "readonly", let rawRepo = sourceRepo {
                let validRepo = try Security.validateMountFolderPath(rawRepo)
                guard !Security.pathsOverlap(validRepo, reserved.slotDir.path) else {
                    throw SecurityError.forbiddenMountPath("Source repo cannot overlap slot directory.")
                }
                let top = try await Self.runGitAsync(
                    cwd: validRepo.fileURL, args: ["rev-parse", "--show-toplevel"])
                guard top.exitCode == 0 else {
                    throw SecurityError.invalidPath("Not a git repo: \(validRepo)")
                }
                let repoRoot = try Security.validateMountFolderPath(top.stdoutString.trimmed)
                let repoURL = repoRoot.fileURL
                let rev = try await Self.runGitAsync(
                    cwd: repoURL, args: ["rev-parse", "--verify", "\(baseRef)^{commit}"])
                guard rev.exitCode == 0 else {
                    throw SecurityError.invalidPath("Cannot resolve baseRef '\(baseRef)'.")
                }
                let commit = rev.stdoutString.trimmed
                let dirtyLines =
                    (try await Self.runGitAsync(
                        cwd: repoURL, args: ["status", "--porcelain=v1"], timeout: 15))
                    .stdoutString.split(whereSeparator: \.isNewline).map(String.init)
                if !dirtyLines.isEmpty {
                    let untracked = dirtyLines.filter { $0.hasPrefix("??") }.count
                    let modified = dirtyLines.count - untracked
                    acqWarnings.append(
                        "Source repo has uncommitted changes (\(modified) modified, \(untracked) untracked); "
                            + "slot workspace cloned committed \(baseRef) only. "
                            + "Commit first or pass explicit `files` for untracked files."
                    )
                    if diff == nil && modified > 0,
                        let wt =
                            (try? await Self.runGitAsync(
                                cwd: repoURL,
                                args: ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--"],
                                timeout: 20, maxStdoutBytes: 512 * 1024))?.stdoutString, !wt.isEmpty
                    {
                        try GDDPaths.atomicWritePrivate(
                            Data(Security.scrubSecrets(wt).utf8),
                            to: inputsDir.appendingPathComponent("WORKING_TREE.patch"))
                        stagedInputs.append("inputs/WORKING_TREE.patch")
                    }
                }
                let ws = reserved.slotDir.appendingPathComponent("workspace", isDirectory: true)
                let br =
                    reserved.branch ?? "gemini/\(reserved.slotId)-\(String.lowerUUID(prefix: 6))"
                let srcOverrides = try await Self.inspectGitConfigSafety(
                    repoRoot: repoURL, strictIsolatedSlot: false)
                let cl = try await Self.runGitAsync(
                    cwd: reserved.slotDir,
                    args: srcOverrides
                        + ["clone", "--local", "--no-hardlinks", "--no-checkout", repoRoot, ws.path],
                    timeout: 120, allowFileProtocol: true)
                guard cl.exitCode == 0 else {
                    throw SecurityError.invalidPath("git clone failed: \(cl.stderrString.prefix(240))")
                }
                let co = try await Self.runGitAsync(
                    cwd: ws, args: ["checkout", "-b", br, commit], strictIsolatedSlot: true)
                guard co.exitCode == 0 else {
                    throw SecurityError.invalidPath("git checkout failed: \(co.stderrString.prefix(240))")
                }
                resolvedRepo = repoRoot
                baseCommit = commit
                workDir = ws
            }
            var usedNames = Set(stagedInputs.map { $0.fileURL.lastPathComponent })
            for (idx, item) in inputFiles.enumerated() {
                let valid = try Security.validateInputFile(item.path)
                let preferredName = try Self.resolveInputFileName(item, validatedPath: valid)
                let dstName =
                    usedNames.contains(preferredName) ? "\(idx + 1)-\(preferredName)" : preferredName
                usedNames.insert(dstName)
                let dst = inputsDir.appendingPathComponent(dstName)
                try? FileManager.default.removeItem(at: dst)
                if Self.isBinaryFile(atPath: valid) {
                    try Self.copyCoWSync(from: valid, to: dst.path)
                } else if let rawData = try? Data(contentsOf: valid.fileURL),
                    let text = String(data: rawData, encoding: .utf8)
                {
                    try GDDPaths.atomicWritePrivate(
                        Data(
                            Security.scrubSecrets(
                                Self.sliceLines(text, startLine: item.startLine, endLine: item.endLine)
                            ).utf8), to: dst)
                } else {
                    try Self.copyCoWSync(from: valid, to: dst.path)
                }
                stagedInputs.append("inputs/\(dstName)")
            }
            if let (_, scrubbedDiff) = try await Self.fetchValidatedDiff(
                repoPath: resolvedRepo ?? sourceRepo, rawDiff: diff)
            {
                try GDDPaths.atomicWritePrivate(
                    Data(scrubbedDiff.utf8), to: inputsDir.appendingPathComponent("DIFF.patch"))
                stagedInputs.append("inputs/DIFF.patch")
            }
            try GDDPaths.ensurePrivateDirectory(
                reserved.slotDir.appendingPathComponent("outputs", isDirectory: true))
            try GDDPaths.atomicWritePrivate(
                Data(
                    Self.buildFileBusBrief(
                        brief: brief, mode: mode, runNonce: runNonce,
                        workDirName: workDir == reserved.slotDir ? "." : "workspace",
                        stagedInputs: stagedInputs,
                        warnings: acqWarnings
                    ).utf8), to: reserved.slotDir.appendingPathComponent("BRIEF.md"))
            return (resolvedRepo, baseCommit, workDir, acqWarnings)
        }
    }

    public func acquireSlotFromPartialSnapshot(
        snapshotPath: String, mode: String, runId: String, oldNonce: String?, newNonce: String,
        fallbackBrief: String,
        sourceRepo: String? = nil, baseCommit: String? = nil, branch: String? = nil,
        preferredSlot: String? = nil,
        ttlSec: Double = defaultTTLSeconds, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> AcquiredWorkspace {
        guard isDirectoryPath(snapshotPath) else { throw SecurityError.fileNotFound(snapshotPath) }
        return try await materializeSlot(
            mode: mode, runId: runId, runNonce: newNonce, sourceRepo: sourceRepo, baseRef: "HEAD",
            preferredSlot: preferredSlot, overrideBranch: branch, ttlSec: ttlSec,
            authorizedFolders: authorizedFolders
        ) { reserved in
            for item
                in ((try? FileManager.default.contentsOfDirectory(
                    at: snapshotPath.dirURL, includingPropertiesForKeys: nil
                )) ?? [])
            where item.lastPathComponent != "STATUS.json" && !Security.isSymlink(item.path) {
                try Self.copyCoWSync(
                    from: item.path, to: reserved.slotDir.appendingPathComponent(item.lastPathComponent).path)
            }
            for sub in ["inputs", "outputs"] {
                try FileManager.default.createDirectory(
                    at: reserved.slotDir.appendingPathComponent(sub, isDirectory: true),
                    withIntermediateDirectories: true)
            }
            let wsCandidate = reserved.slotDir.appendingPathComponent("workspace", isDirectory: true)
            let workDir =
                ((mode == "git" || mode == "readonly")
                    && FileManager.default.fileExists(atPath: wsCandidate.path))
                ? wsCandidate : reserved.slotDir
            let briefURL = reserved.slotDir.appendingPathComponent("BRIEF.md")
            if FileManager.default.fileExists(atPath: briefURL.path) {
                updateBriefNonce(
                    slotPath: reserved.slotDir.path, oldNonce: oldNonce ?? "", newNonce: newNonce)
            } else {
                try GDDPaths.atomicWritePrivate(
                    Data(
                        Self.buildFileBusBrief(
                            brief: fallbackBrief, mode: mode, runNonce: newNonce,
                            workDirName: workDir == reserved.slotDir ? "." : "workspace"
                        ).utf8), to: briefURL)
            }
            var resolvedCommit = baseCommit
            if resolvedCommit == nil, let src = sourceRepo,
                FileManager.default.fileExists(atPath: (src as NSString).appendingPathComponent(".git")),
                let rev = try? await Self.runGitAsync(
                    cwd: src.fileURL, args: ["rev-parse", "--verify", "HEAD^{commit}"]),
                rev.exitCode == 0
            {
                resolvedCommit = rev.stdoutString.trimmed
            }
            return (sourceRepo, resolvedCommit, workDir, [])
        }
    }

    public func bindConversation(slotId: String, convId: String, expectedLeaseId: String? = nil) {
        mutateSlot(slotId, expectedLeaseId: expectedLeaseId) { $0.convId = convId }
    }

    public func removeStaleBeacon(slotPath: String) {
        let url = slotPath.dirURL.appendingPathComponent("STATUS.json")
        if !Security.isSymlink(url.path) { try? FileManager.default.removeItem(at: url) }
    }

    public func updateBriefNonce(slotPath: String, oldNonce: String, newNonce: String) {
        let briefURL = slotPath.dirURL.appendingPathComponent("BRIEF.md")
        guard !Security.isSymlink(briefURL.path),
            var text = try? String(contentsOf: briefURL, encoding: .utf8)
        else {
            return
        }
        if !oldNonce.isEmpty && text.contains(oldNonce) {
            text = text.replacingOccurrences(of: oldNonce, with: newNonce)
        } else {
            for pat in [#"(-\s*\*\*Run Nonce\*\*:\s*`)([^`]+)(`)"#, #"("run_nonce"\s*:\s*")([^"]+)(")"#] {
                if let re = try? NSRegularExpression(pattern: pat) {
                    text = re.stringByReplacingMatches(
                        in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
                        withTemplate: "$1\(newNonce)$3")
                }
            }
        }
        try? GDDPaths.atomicWritePrivate(Data(text.utf8), to: briefURL)
    }

    private static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "ico", "avif",
        "pdf", "zip", "tar", "gz", "7z", "rar", "bin", "dylib", "so", "wasm", "mp4", "mov",
        "mp3", "wav", "m4a", "sqlite", "sqlite3", "db", "psd", "ai", "fig",
    ]

    public static func isKnownBinaryExtension(_ path: String) -> Bool {
        binaryExtensions.contains(path.fileURL.pathExtension.lowercased())
    }

    /// Inspects only the first 4096 bytes (plus known binary extensions) so large
    /// images or archives are never loaded into heap memory.
    public static func isBinaryFile(atPath path: String) -> Bool {
        if isKnownBinaryExtension(path) { return true }
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 4096) else { return false }
        return head.contains(0)
    }

    public static func validateSafeInputAlias(_ raw: String) throws -> String {
        if raw.contains("\0") {
            throw SecurityError.nulByteDetected("as_name")
        }
        if raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw SecurityError.invalidControlCharacter("as_name")
        }
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty,
            !trimmed.contains("/"),
            !trimmed.contains("\\"),
            trimmed != ".",
            trimmed != "..",
            !trimmed.hasPrefix(".")
        else {
            throw SecurityError.invalidPath(
                "Unsafe file alias '\(raw)': must be a plain non-hidden filename without path separators."
            )
        }
        return trimmed
    }

    internal static func resolveInputFileName(
        _ item: ContextFileSpec, validatedPath: String, validateFallback: Bool = false
    ) throws -> String {
        if let rawAlias = item.asName,
            !validateFallback || !rawAlias.trimmed.isEmpty
        {
            return try validateSafeInputAlias(rawAlias)
        }
        let fallback = validatedPath.fileURL.lastPathComponent
        return validateFallback ? try validateSafeInputAlias(fallback) : fallback
    }

    public static func copyCoWSync(from src: String, to dst: String) throws {
        let cloned = src.withCString { sPtr in
            dst.withCString { dPtr in posixClonefile(sPtr, dPtr, posixCloneNoFollow) }
        }
        if cloned != 0 {
            try FileManager.default.copyItem(atPath: src, toPath: dst)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dst, isDirectory: &isDir), !isDir.boolValue {
            _ = Darwin.chmod(dst, 0o600)
        }
    }

    private func prepareSnapshotDest(runId: String, subdir: String) throws -> URL {
        let dest = runsRoot.appendingPathComponent(runId, isDirectory: true).appendingPathComponent(
            subdir, isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(dest.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: dest)
        return dest
    }

    private static func partialSubdir(_ tag: String) -> String {
        let clean = tag.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return "partial-\(clean.isEmpty ? "latest" : clean)"
    }

    internal func snapshotPartialSync(slotPath: String, runId: String, tag: String) throws -> String {
        try snapshotStageSync(slotPath: slotPath, runId: runId, subdir: Self.partialSubdir(tag))
    }

    private func snapshotStageSync(slotPath: String, runId: String, subdir: String) throws -> String {
        let dest = try prepareSnapshotDest(runId: runId, subdir: subdir)
        try Self.copyCoWSync(from: slotPath, to: dest.path)
        return dest.path
    }

    public func snapshotStage(slotPath: String, runId: String, stage: String) async throws -> String {
        try snapshotStageSync(slotPath: slotPath, runId: runId, subdir: stage)
    }

    public func snapshotPartial(slotPath: String, runId: String, tag: String) async throws -> String {
        try snapshotPartialSync(slotPath: slotPath, runId: runId, tag: tag)
    }

    @discardableResult
    public func quarantineSlot(
        _ slotId: String, expectedLeaseId: String? = nil, runId: String? = nil,
        convId: String? = nil, now: Double? = nil, ttlSec: Double = quarantineRetrySeconds
    ) -> SlotLeaseRecord? {
        let refNow = now ?? wallNowProvider()
        let quarantined =
            (try? ledger.withSlotTransaction { map -> SlotLeaseRecord? in
                guard var rec = map[slotId], rec.status != "idle",
                    expectedLeaseId == nil || rec.leaseId == expectedLeaseId
                else { return nil }
                let qStart = (rec.status == "quarantined" ? rec.quarantinedAt : nil) ?? refNow
                rec.status = "quarantined"
                rec.quarantinedAt = qStart
                if rec.leaseId == nil {
                    rec.leaseId = "lease-q-\(String.lowerUUID(prefix: 8))"
                }
                if let runId, !runId.isEmpty { rec.runId = runId }
                if let convId, !convId.isEmpty { rec.convId = convId }
                let hardCap = qStart + Self.maxQuarantineDurationSeconds
                rec.expiresAt = min(hardCap, refNow + max(1, ttlSec))
                map[slotId] = rec
                return rec
            }) ?? nil
        if quarantined != nil { clearMonotonicLease(slotId: slotId) }
        return quarantined
    }

    /// Verifies via `Darwin.lstat` that `expectedParent`, `wsURL`, and `wsURL/.git` are ALL genuine
    /// directories (`S_IFDIR`, rejecting both symlinks and plain-text `gitdir:` pointer files) and that
    /// `wsURL` canonicalizes strictly inside `expectedParent` — preventing cross-boundary host repo damage.
    public static func isValidIsolatedGitWorktreeRoot(_ wsURL: URL, expectedParent: URL) -> Bool {
        guard inode(of: expectedParent.path) != nil, inode(of: wsURL.path) != nil else { return false }
        let canonParent = Security.canonicalizePath(expectedParent.path)
        let canonWS = Security.canonicalizePath(wsURL.path)
        guard canonWS.hasPrefix(canonParent.hasSuffix("/") ? canonParent : canonParent + "/") else {
            return false
        }
        let dotGitURL = wsURL.appendingPathComponent(".git")
        guard inode(of: dotGitURL.path) != nil else { return false }
        for forbidden in ["commondir", "config.worktree", "gitdir"] {
            var st = Darwin.stat()
            if Darwin.lstat(dotGitURL.appendingPathComponent(forbidden).path, &st) == 0 || errno != ENOENT {
                return false
            }
        }
        return true
    }

    public func sanitizeIsolatedGitWorktree(
        at dir: String, expectedParent: String? = nil
    ) async -> Bool {
        let url = dir.dirURL
        let parent = expectedParent?.dirURL ?? url.deletingLastPathComponent()
        guard Self.isValidIsolatedGitWorktreeRoot(url, expectedParent: parent) else { return false }
        let rs = try? await Self.runGitAsync(
            cwd: url, args: ["reset", "--hard", "HEAD"], timeout: 30, strictIsolatedSlot: true)
        let cl = try? await Self.runGitAsync(
            cwd: url, args: ["clean", "-fdx"], timeout: 30, strictIsolatedSlot: true)
        return rs?.exitCode == 0 && cl?.exitCode == 0
    }

    public func releaseSlot(
        _ slotOrLease: String, force: Bool = true, cancelOwnerReason: String? = nil,
        onOwnerCancelled: ((RunStatus) -> Void)? = nil
    ) throws -> SlotLeaseRecord {
        let isLease = slotOrLease.hasPrefix("lease-")
        let now = wallNowProvider()
        let relLease = "release-\(String.lowerUUID(prefix: 8))"
        let target = try ledger.withSlotAndRunTransaction {
            map, _, mutateRunInTx -> (key: String, dir: URL) in
            guard
                let key = map.keys.first(where: {
                    isLease
                        ? map[$0]?.leaseId == slotOrLease
                        : ($0 == slotOrLease || map[$0]?.leaseId == slotOrLease)
                }), var rec = map[key]
            else { throw SecurityError.invalidPath("Slot or lease '\(slotOrLease)' not found.") }
            if !force && rec.status == "leased" {
                throw SecurityError.invalidPath(
                    "Slot '\(key)' has not been harvested; pass force=true or harvest first.")
            }
            if let reason = cancelOwnerReason, let rid = rec.runId {
                let prevRec = rec
                _ = try mutateRunInTx(rid) { run in
                    guard !run.status.isTerminal, ExecutionPipeline.slotOwnsRun(prevRec, run) else {
                        return
                    }
                    onOwnerCancelled?(run.status)
                    run.status = .cancelled
                    run.elapsedSeconds = max(run.elapsedSeconds, max(0, now - run.createdAt))
                    ExecutionPipeline.clearSlotBindingFields(&run, clearSpec: true)
                    run.clearApproval()
                    run.errorReason = reason
                }
            }
            rec.status = "releasing"
            rec.leaseId = relLease
            rec.runId = nil
            rec.expiresAt = now + 120
            map[key] = rec
            return (key, rec.path.dirURL)
        }
        return try finishReleasingSlot(target.key, dir: target.dir, releaseLeaseId: relLease)
    }

    public static func inode(of path: String) -> UInt64? {
        var st = Darwin.stat()
        return (Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR) ? st.st_ino : nil
    }

    @discardableResult
    public static func cleanChildrenPreservingRoot(_ dir: URL) throws -> UInt64? {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            if !Security.isSymlink(item.path) {
                _ = try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
            }
            if (try? fm.removeItem(at: item)) == nil {
                makeWritableTreeNoSymlinks(at: item)
                try fm.removeItem(at: item)
            }
        }
        return inode(of: dir.path)
    }

    private static func makeWritableTreeNoSymlinks(at url: URL) {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            _ = Darwin.chmod(url.path, 0o700)
            ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))
                ?? []).forEach {
                    makeWritableTreeNoSymlinks(at: $0)
                }
        } else {
            _ = Darwin.chmod(url.path, 0o600)
        }
    }
}
