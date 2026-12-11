import Darwin
import Foundation

public struct RunSnapshotGCConfig: Sendable, Equatable {
    public static let defaultCompletedTTLSeconds: TimeInterval = 86_400
    public static let defaultPartialTTLSeconds: TimeInterval = 259_200
    public static let defaultMaxTotalBytes: UInt64 = 4_294_967_296
    public static let defaultMinProtectAgeSeconds: TimeInterval = 3_600
    public static let defaultBackgroundIntervalSeconds: TimeInterval = 600

    public var enabled: Bool
    public var completedTTLSeconds: TimeInterval
    public var partialTTLSeconds: TimeInterval
    public var maxTotalBytes: UInt64
    public var minProtectAgeSeconds: TimeInterval
    public var backgroundIntervalSeconds: TimeInterval

    public init(
        enabled: Bool = true,
        completedTTLSeconds: TimeInterval = RunSnapshotGCConfig.defaultCompletedTTLSeconds,
        partialTTLSeconds: TimeInterval = RunSnapshotGCConfig.defaultPartialTTLSeconds,
        maxTotalBytes: UInt64 = RunSnapshotGCConfig.defaultMaxTotalBytes,
        minProtectAgeSeconds: TimeInterval = RunSnapshotGCConfig.defaultMinProtectAgeSeconds,
        backgroundIntervalSeconds: TimeInterval = RunSnapshotGCConfig.defaultBackgroundIntervalSeconds
    ) {
        self.enabled = enabled
        self.completedTTLSeconds = max(0, completedTTLSeconds)
        self.partialTTLSeconds = max(0, partialTTLSeconds)
        self.maxTotalBytes = maxTotalBytes
        self.minProtectAgeSeconds = max(0, minProtectAgeSeconds)
        self.backgroundIntervalSeconds = max(30, backgroundIntervalSeconds)
    }

    public static func fromEnvironment(_ env: [String: String]) -> RunSnapshotGCConfig {
        let rawEnabled = env["GDD_SNAPSHOT_GC"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let enabled = !["0", "false", "no", "off"].contains(rawEnabled ?? "")
        func parseSeconds(_ key: String, fallback: TimeInterval) -> TimeInterval {
            guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return fallback
            }
            if let num = Double(raw), num.isFinite, num >= 0 { return num }
            return SidebarGCPlanner.parseDuration(raw) ?? fallback
        }
        let maxBytes = env["GDD_SNAPSHOT_MAX_BYTES"].flatMap(parseByteSize) ?? defaultMaxTotalBytes
        return RunSnapshotGCConfig(
            enabled: enabled,
            completedTTLSeconds: parseSeconds(
                "GDD_SNAPSHOT_COMPLETED_TTL_SECONDS", fallback: defaultCompletedTTLSeconds),
            partialTTLSeconds: parseSeconds("GDD_SNAPSHOT_PARTIAL_TTL_SECONDS", fallback: defaultPartialTTLSeconds),
            maxTotalBytes: maxBytes,
            minProtectAgeSeconds: parseSeconds(
                "GDD_SNAPSHOT_MIN_PROTECT_SECONDS", fallback: defaultMinProtectAgeSeconds),
            backgroundIntervalSeconds: parseSeconds(
                "GDD_SNAPSHOT_GC_INTERVAL_SECONDS", fallback: defaultBackgroundIntervalSeconds)
        )
    }

    public static func parseByteSize(_ raw: String) -> UInt64? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        if let direct = UInt64(clean) { return direct }
        let suffixes: [(String, Double)] = [
            ("gb", 1_073_741_824), ("g", 1_073_741_824),
            ("mb", 1_048_576), ("m", 1_048_576),
            ("kb", 1_024), ("k", 1_024),
            ("b", 1),
        ]
        for (suffix, mult) in suffixes where clean.hasSuffix(suffix) {
            let numStr = String(clean.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let val = Double(numStr), val.isFinite, val >= 0 {
                let prod = (val * mult).rounded()
                if prod <= Double(UInt64.max) { return UInt64(prod) }
            }
            return nil
        }
        return nil
    }
}

public enum RunSnapshotBucket: String, Codable, Sendable, Equatable {
    case completedSnapshot = "completed_snapshot"
    case resumablePartial = "resumable_partial"
}

public enum RunSnapshotEvictionReason: String, Codable, Sendable, Equatable {
    case ttlExpired = "ttl_expired"
    case capacityCap = "capacity_cap"
}

public struct RunSnapshotCandidate: Codable, Sendable, Equatable {
    public var runId: String
    public var subdirName: String
    public var path: String
    public var bucket: RunSnapshotBucket
    public var reason: RunSnapshotEvictionReason
    public var sizeBytes: UInt64
    public var ageSeconds: Int
    public var effectiveTimestamp: Double

    public init(
        runId: String, subdirName: String, path: String, bucket: RunSnapshotBucket,
        reason: RunSnapshotEvictionReason, sizeBytes: UInt64, ageSeconds: Int, effectiveTimestamp: Double
    ) {
        self.runId = runId
        self.subdirName = subdirName
        self.path = path
        self.bucket = bucket
        self.reason = reason
        self.sizeBytes = sizeBytes
        self.ageSeconds = ageSeconds
        self.effectiveTimestamp = effectiveTimestamp
    }

    public func toJSON() -> JSONValue {
        .object([
            "run_id": .string(runId),
            "subdir": .string(subdirName),
            "bucket": .string(bucket.rawValue),
            "reason": .string(reason.rawValue),
            "size_bytes": .int(Int(min(sizeBytes, UInt64(Int.max)))),
            "age_seconds": .int(ageSeconds),
        ])
    }
}

public struct RunSnapshotGCPlan: Sendable, Equatable {
    public var candidates: [RunSnapshotCandidate]
    public var scannedCount: Int
    public var protectedActiveCount: Int
    public var totalBytesBefore: UInt64
    public var reclaimableBytes: UInt64
    public var remainingBytesAfter: UInt64

    public init(
        candidates: [RunSnapshotCandidate] = [], scannedCount: Int = 0, protectedActiveCount: Int = 0,
        totalBytesBefore: UInt64 = 0, reclaimableBytes: UInt64 = 0, remainingBytesAfter: UInt64 = 0
    ) {
        self.candidates = candidates
        self.scannedCount = scannedCount
        self.protectedActiveCount = protectedActiveCount
        self.totalBytesBefore = totalBytesBefore
        self.reclaimableBytes = reclaimableBytes
        self.remainingBytesAfter = remainingBytesAfter
    }
}

public struct RunSnapshotGCResult: Codable, Sendable, Equatable {
    public var dryRun: Bool
    public var scannedCount: Int
    public var candidateCount: Int
    public var deletedCount: Int
    public var failedCount: Int
    public var ttlExpiredCount: Int
    public var capacityCapCount: Int
    public var protectedActiveCount: Int
    public var reclaimedBytes: UInt64
    public var remainingBytes: UInt64
    public var deletedRunIds: [String]
    public var candidates: [RunSnapshotCandidate]

    public init(
        dryRun: Bool = false, scannedCount: Int = 0, candidateCount: Int = 0, deletedCount: Int = 0,
        failedCount: Int = 0, ttlExpiredCount: Int = 0, capacityCapCount: Int = 0, protectedActiveCount: Int = 0,
        reclaimedBytes: UInt64 = 0, remainingBytes: UInt64 = 0, deletedRunIds: [String] = [],
        candidates: [RunSnapshotCandidate] = []
    ) {
        self.dryRun = dryRun
        self.scannedCount = scannedCount
        self.candidateCount = candidateCount
        self.deletedCount = deletedCount
        self.failedCount = failedCount
        self.ttlExpiredCount = ttlExpiredCount
        self.capacityCapCount = capacityCapCount
        self.protectedActiveCount = protectedActiveCount
        self.reclaimedBytes = reclaimedBytes
        self.remainingBytes = remainingBytes
        self.deletedRunIds = deletedRunIds
        self.candidates = candidates
    }

    public func toJSON() -> JSONValue {
        .object([
            "dry_run": .bool(dryRun),
            "scanned_count": .int(scannedCount),
            "candidate_count": .int(candidateCount),
            "deleted_count": .int(deletedCount),
            "failed_count": .int(failedCount),
            "ttl_expired_count": .int(ttlExpiredCount),
            "capacity_cap_count": .int(capacityCapCount),
            "protected_active_count": .int(protectedActiveCount),
            "reclaimed_bytes": .int(Int(min(reclaimedBytes, UInt64(Int.max)))),
            "remaining_bytes": .int(Int(min(remainingBytes, UInt64(Int.max)))),
            "outputs_and_patches_preserved": .bool(true),
            "candidates": .array(candidates.prefix(30).map { $0.toJSON() }),
        ])
    }
}

/// Pure-file, zero-UI automatic disk garbage collector for heavy workspace snapshots under `runs/<run_id>/`.
///
/// Strictly preserves lightweight deliverables (`outputs/`, `changes.patch`, root metadata files) and all
/// active/queued/needs_approval/leased/in-flight runs while enforcing 24h completed TTL, 72h resumable
/// partial TTL, and a total disk capacity cap (default 4 GB) with symlink-escape protection.
public enum RunSnapshotGC {
    private static let exactStageSnapshotNames: Set<String> = ["primary", "build", "blind_review", "rework"]
    private static let snapshotNamePrefixes: [String] = ["partial-", "rework-", "review-"]

    public static func isManagedHeavySnapshotSubdirName(_ name: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != "outputs", !clean.hasPrefix(".") else { return false }
        if exactStageSnapshotNames.contains(clean) { return true }
        return snapshotNamePrefixes.contains(where: { clean.hasPrefix($0) })
    }

    public static func classifyBucket(subdirName: String, run: RunRecord?) -> RunSnapshotBucket {
        if subdirName.hasPrefix("partial-") {
            guard let run else { return .resumablePartial }
            if run.status == .failed || run.status == .cancelled { return .resumablePartial }
        }
        return .completedSnapshot
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var st = Darwin.stat()
        return Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isStrictlyInsideCanonicalRoot(_ candidatePath: String, canonicalRoot: String) -> Bool {
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : (canonicalRoot + "/")
        let canon = Security.canonicalizePath(candidatePath)
        return canon.hasPrefix(prefix) && canon != canonicalRoot
    }

    private static func directoryAllocatedBytes(_ dirURL: URL) -> UInt64 {
        let keys: Set<URLResourceKey> = [
            .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey,
        ]
        guard
            let enumerator = FileManager.default.enumerator(
                at: dirURL, includingPropertiesForKeys: Array(keys), options: [])
        else { return 0 }
        var total: UInt64 = 0
        for case let itemURL as URL in enumerator {
            guard let vals = try? itemURL.resourceValues(forKeys: keys) else { continue }
            if vals.isSymbolicLink == true {
                if vals.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if vals.isRegularFile == true {
                let sz = vals.totalFileAllocatedSize ?? vals.fileSize ?? 0
                if sz > 0 { total &+= UInt64(sz) }
            }
        }
        return total
    }

    private struct ScannedEntry {
        let runId: String
        let subdirName: String
        let url: URL
        let bucket: RunSnapshotBucket
        let sizeBytes: UInt64
        let effectiveTimestamp: Double
        let ageSeconds: Double
        let isProtectedActive: Bool
    }

    public static func plan(
        runsRoot: URL,
        runsById: [String: RunRecord],
        activeLeasedRunIds: Set<String> = [],
        inFlightHarvestRunIds: Set<String> = [],
        now: Double = Date().timeIntervalSince1970,
        config: RunSnapshotGCConfig = RunSnapshotGCConfig(),
        isCancelled: @Sendable () -> Bool = { false }
    ) -> RunSnapshotGCPlan {
        guard !isCancelled(), isRealDirectory(runsRoot.path) else { return RunSnapshotGCPlan() }
        let canonRoot = Security.canonicalizePath(runsRoot.path)
        guard
            let runEntries = try? FileManager.default.contentsOfDirectory(
                at: runsRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        else { return RunSnapshotGCPlan() }

        var scanned: [ScannedEntry] = []
        var protectedActiveCount = 0
        var totalBytesBefore: UInt64 = 0

        for runDir in runEntries {
            if isCancelled() { return RunSnapshotGCPlan() }
            guard isRealDirectory(runDir.path), isStrictlyInsideCanonicalRoot(runDir.path, canonicalRoot: canonRoot)
            else { continue }
            let runId = runDir.lastPathComponent
            let run = runsById[runId]
            let isProtectedActive =
                activeLeasedRunIds.contains(runId)
                || inFlightHarvestRunIds.contains(runId)
                || (run.map { !$0.status.isTerminal } ?? false)

            guard
                let children = try? FileManager.default.contentsOfDirectory(
                    at: runDir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    options: [])
            else { continue }

            for child in children {
                let subdirName = child.lastPathComponent
                guard isManagedHeavySnapshotSubdirName(subdirName),
                    isRealDirectory(child.path),
                    isStrictlyInsideCanonicalRoot(child.path, canonicalRoot: canonRoot)
                else { continue }
                let size = directoryAllocatedBytes(child)
                totalBytesBefore &+= size
                if isProtectedActive {
                    protectedActiveCount += 1
                    continue
                }
                let vals = try? child.resourceValues(forKeys: [.contentModificationDateKey])
                let dirMtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? now
                let effectiveTs = max(dirMtime, run?.updatedAt ?? dirMtime)
                let age = max(0, now - effectiveTs)
                scanned.append(
                    ScannedEntry(
                        runId: runId, subdirName: subdirName, url: child,
                        bucket: classifyBucket(subdirName: subdirName, run: run),
                        sizeBytes: size, effectiveTimestamp: effectiveTs, ageSeconds: age,
                        isProtectedActive: false))
            }
        }

        var selected: [RunSnapshotCandidate] = []
        var survivors: [ScannedEntry] = []
        var reclaimable: UInt64 = 0

        for entry in scanned {
            let ttl = entry.bucket == .resumablePartial ? config.partialTTLSeconds : config.completedTTLSeconds
            if entry.ageSeconds >= ttl {
                selected.append(
                    RunSnapshotCandidate(
                        runId: entry.runId, subdirName: entry.subdirName, path: entry.url.path,
                        bucket: entry.bucket, reason: .ttlExpired, sizeBytes: entry.sizeBytes,
                        ageSeconds: Int(entry.ageSeconds.rounded()), effectiveTimestamp: entry.effectiveTimestamp))
                reclaimable &+= entry.sizeBytes
            } else {
                survivors.append(entry)
            }
        }

        var remaining = totalBytesBefore >= reclaimable ? (totalBytesBefore - reclaimable) : 0
        if remaining > config.maxTotalBytes {
            let evictable = survivors
                .filter { $0.ageSeconds >= config.minProtectAgeSeconds }
                .sorted { lhs, rhs in
                    let lp = lhs.bucket == .resumablePartial ? 1 : 0
                    let rp = rhs.bucket == .resumablePartial ? 1 : 0
                    if lp != rp { return lp < rp }
                    if lhs.effectiveTimestamp != rhs.effectiveTimestamp {
                        return lhs.effectiveTimestamp < rhs.effectiveTimestamp
                    }
                    if lhs.runId != rhs.runId { return lhs.runId < rhs.runId }
                    return lhs.subdirName < rhs.subdirName
                }
            for entry in evictable {
                if remaining <= config.maxTotalBytes { break }
                selected.append(
                    RunSnapshotCandidate(
                        runId: entry.runId, subdirName: entry.subdirName, path: entry.url.path,
                        bucket: entry.bucket, reason: .capacityCap, sizeBytes: entry.sizeBytes,
                        ageSeconds: Int(entry.ageSeconds.rounded()), effectiveTimestamp: entry.effectiveTimestamp))
                reclaimable &+= entry.sizeBytes
                remaining = remaining >= entry.sizeBytes ? (remaining - entry.sizeBytes) : 0
            }
        }

        selected.sort { lhs, rhs in
            if lhs.reason != rhs.reason { return lhs.reason == .ttlExpired }
            if lhs.effectiveTimestamp != rhs.effectiveTimestamp {
                return lhs.effectiveTimestamp < rhs.effectiveTimestamp
            }
            if lhs.runId != rhs.runId { return lhs.runId < rhs.runId }
            return lhs.subdirName < rhs.subdirName
        }

        return RunSnapshotGCPlan(
            candidates: selected,
            scannedCount: scanned.count + protectedActiveCount,
            protectedActiveCount: protectedActiveCount,
            totalBytesBefore: totalBytesBefore,
            reclaimableBytes: reclaimable,
            remainingBytesAfter: remaining
        )
    }

    public static func execute(
        runsRoot: URL,
        runsById: [String: RunRecord],
        activeLeasedRunIds: Set<String> = [],
        inFlightHarvestRunIds: Set<String> = [],
        now: Double = Date().timeIntervalSince1970,
        config: RunSnapshotGCConfig = RunSnapshotGCConfig(),
        dryRun: Bool = false,
        shouldPreserveRunNow: (@Sendable (String) -> Bool)? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> RunSnapshotGCResult {
        guard !isCancelled() else { return RunSnapshotGCResult(dryRun: dryRun) }
        let planned = plan(
            runsRoot: runsRoot, runsById: runsById, activeLeasedRunIds: activeLeasedRunIds,
            inFlightHarvestRunIds: inFlightHarvestRunIds, now: now, config: config, isCancelled: isCancelled)
        let ttlCount = planned.candidates.filter { $0.reason == .ttlExpired }.count
        let capCount = planned.candidates.filter { $0.reason == .capacityCap }.count
        if dryRun {
            return RunSnapshotGCResult(
                dryRun: true, scannedCount: planned.scannedCount, candidateCount: planned.candidates.count,
                deletedCount: 0, failedCount: 0, ttlExpiredCount: ttlCount, capacityCapCount: capCount,
                protectedActiveCount: planned.protectedActiveCount, reclaimedBytes: planned.reclaimableBytes,
                remainingBytes: planned.remainingBytesAfter, deletedRunIds: [], candidates: planned.candidates)
        }
        let canonRoot = Security.canonicalizePath(runsRoot.path)
        var deletedCount = 0
        var failedCount = 0
        var protectedNowCount = planned.protectedActiveCount
        var reclaimed: UInt64 = 0
        var deletedRunIds: [String] = []
        var seenRuns: Set<String> = []
        for cand in planned.candidates {
            if isCancelled() { break }
            if let shouldPreserveRunNow, shouldPreserveRunNow(cand.runId) {
                protectedNowCount += 1
                continue
            }
            guard isManagedHeavySnapshotSubdirName(cand.subdirName),
                isRealDirectory(cand.path),
                isStrictlyInsideCanonicalRoot(cand.path, canonicalRoot: canonRoot)
            else {
                failedCount += 1
                continue
            }
            do {
                try FileManager.default.removeItem(atPath: cand.path)
                deletedCount += 1
                reclaimed &+= cand.sizeBytes
                if seenRuns.insert(cand.runId).inserted { deletedRunIds.append(cand.runId) }
            } catch {
                failedCount += 1
            }
        }
        let remaining = planned.totalBytesBefore >= reclaimed ? (planned.totalBytesBefore - reclaimed) : 0
        return RunSnapshotGCResult(
            dryRun: false, scannedCount: planned.scannedCount, candidateCount: planned.candidates.count,
            deletedCount: deletedCount, failedCount: failedCount, ttlExpiredCount: ttlCount,
            capacityCapCount: capCount, protectedActiveCount: protectedNowCount,
            reclaimedBytes: reclaimed, remainingBytes: remaining, deletedRunIds: deletedRunIds,
            candidates: planned.candidates)
    }

    public static func formatByteCount(_ bytes: UInt64) -> String {
        if bytes >= 1_073_741_824 {
            return String(format: "%.2f GB", Double(bytes) / 1_073_741_824.0)
        }
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        if bytes >= 1_024 {
            return String(format: "%.1f KB", Double(bytes) / 1_024.0)
        }
        return "\(bytes) B"
    }
}
