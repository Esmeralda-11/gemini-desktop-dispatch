import Foundation

public struct SidebarGCConfig: Sendable, Equatable {
    public static let defaultTaskTTLSeconds: TimeInterval = 1800
    public static let defaultAskTTLSeconds: TimeInterval = 1800
    public static let defaultImageTTLSeconds: TimeInterval = 86_400
    public static let defaultImageMinKeepCount = 15
    public static let defaultBackgroundMaxDeletesPerTick = 1
    public static let defaultBackgroundIdleSeconds: TimeInterval = 300
    public static let defaultBackgroundCooldownSeconds: TimeInterval = 60
    public static let defaultUnreadClearIdleSeconds: TimeInterval = 10

    public var enabled: Bool
    public var taskTTLSeconds: TimeInterval
    public var askTTLSeconds: TimeInterval
    public var imageTTLSeconds: TimeInterval
    public var imageMinKeepCount: Int
    public var backgroundMaxDeletesPerTick: Int
    public var backgroundIdleSeconds: TimeInterval
    public var backgroundCooldownSeconds: TimeInterval
    public var unreadClearIdleSeconds: TimeInterval

    public init(
        enabled: Bool = true,
        taskTTLSeconds: TimeInterval = SidebarGCConfig.defaultTaskTTLSeconds,
        askTTLSeconds: TimeInterval = SidebarGCConfig.defaultAskTTLSeconds,
        imageTTLSeconds: TimeInterval = SidebarGCConfig.defaultImageTTLSeconds,
        imageMinKeepCount: Int = SidebarGCConfig.defaultImageMinKeepCount,
        backgroundMaxDeletesPerTick: Int = SidebarGCConfig.defaultBackgroundMaxDeletesPerTick,
        backgroundIdleSeconds: TimeInterval = SidebarGCConfig.defaultBackgroundIdleSeconds,
        backgroundCooldownSeconds: TimeInterval = SidebarGCConfig.defaultBackgroundCooldownSeconds,
        unreadClearIdleSeconds: TimeInterval = SidebarGCConfig.defaultUnreadClearIdleSeconds
    ) {
        self.enabled = enabled
        self.taskTTLSeconds = max(0, taskTTLSeconds)
        self.askTTLSeconds = max(0, askTTLSeconds)
        self.imageTTLSeconds = max(0, imageTTLSeconds)
        self.imageMinKeepCount = max(0, imageMinKeepCount)
        self.backgroundMaxDeletesPerTick = min(max(1, backgroundMaxDeletesPerTick), 10)
        self.backgroundIdleSeconds = max(0, backgroundIdleSeconds)
        self.backgroundCooldownSeconds = max(0, backgroundCooldownSeconds)
        self.unreadClearIdleSeconds = max(0, unreadClearIdleSeconds)
    }

    public static func fromEnvironment(_ env: [String: String]) -> SidebarGCConfig {
        let rawEnabled = env["GDD_AUTO_GC"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let enabled = !["0", "false", "no", "off"].contains(rawEnabled ?? "")
        func parseTTL(_ key: String, fallback: TimeInterval) -> TimeInterval {
            guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return fallback
            }
            if let sec = Double(raw), sec.isFinite, sec >= 0 { return sec }
            if let dur = SidebarGCPlanner.parseDuration(raw) { return dur }
            return fallback
        }
        let legacyZeroAsk = env["GDD_AUTO_DELETE_MANAGED_ASK"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        let askFallback: TimeInterval = legacyZeroAsk ? 0 : defaultAskTTLSeconds
        let minKeep = env["GDD_GC_IMAGE_MIN_KEEP"].flatMap {
            Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
        } ?? defaultImageMinKeepCount
        let maxPerTick = env["GDD_GC_MAX_PER_TICK"].flatMap {
            Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
        } ?? defaultBackgroundMaxDeletesPerTick
        return SidebarGCConfig(
            enabled: enabled,
            taskTTLSeconds: parseTTL("GDD_GC_TASK_TTL_SECONDS", fallback: defaultTaskTTLSeconds),
            askTTLSeconds: parseTTL("GDD_GC_ASK_TTL_SECONDS", fallback: askFallback),
            imageTTLSeconds: parseTTL("GDD_GC_IMAGE_TTL_SECONDS", fallback: defaultImageTTLSeconds),
            imageMinKeepCount: max(0, minKeep),
            backgroundMaxDeletesPerTick: min(max(1, maxPerTick), 10),
            backgroundIdleSeconds: parseTTL("GDD_AUTO_GC_IDLE_SECONDS", fallback: defaultBackgroundIdleSeconds),
            backgroundCooldownSeconds: parseTTL(
                "GDD_AUTO_GC_COOLDOWN_SECONDS", fallback: defaultBackgroundCooldownSeconds),
            unreadClearIdleSeconds: parseTTL(
                "GDD_UNREAD_CLEAR_IDLE_SECONDS", fallback: defaultUnreadClearIdleSeconds)
        )
    }
}

public struct SidebarGCRequest: Codable, Sendable, Equatable {
    public var dryRun: Bool
    public var olderThanSeconds: TimeInterval?
    public var includeImages: Bool
    public var limit: Int?

    public init(
        dryRun: Bool = false,
        olderThanSeconds: TimeInterval? = nil,
        includeImages: Bool = false,
        limit: Int? = nil
    ) {
        self.dryRun = dryRun
        self.olderThanSeconds = olderThanSeconds
        self.includeImages = includeImages
        self.limit = limit
    }

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "dry_run": .bool(dryRun),
            "include_images": .bool(includeImages),
        ]
        if let olderThanSeconds { obj["older_than_seconds"] = .double(olderThanSeconds) }
        if let limit { obj["limit"] = .int(limit) }
        return .object(obj)
    }

    public static func fromJSON(_ value: JSONValue?) -> SidebarGCRequest {
        let obj = value?.objectValue ?? [:]
        let older: TimeInterval? = {
            if case .double(let d) = obj["older_than_seconds"], d.isFinite, d >= 0 { return d }
            if let i = obj["older_than_seconds"]?.intValue, i >= 0 { return Double(i) }
            return nil
        }()
        let lim = obj["limit"]?.intValue.map { max(1, min($0, 200)) }
        return SidebarGCRequest(
            dryRun: obj["dry_run"]?.boolValue ?? false,
            olderThanSeconds: older,
            includeImages: obj["include_images"]?.boolValue ?? false,
            limit: lim
        )
    }
}

public struct SidebarGCCandidate: Codable, Sendable, Equatable {
    public var conversationId: String
    public var runIds: [String]
    public var category: String
    public var lastActivityAt: Double
    public var ageSeconds: Double
    public var title: String?

    public init(
        conversationId: String,
        runIds: [String],
        category: String,
        lastActivityAt: Double,
        ageSeconds: Double,
        title: String? = nil
    ) {
        self.conversationId = conversationId
        self.runIds = runIds
        self.category = category
        self.lastActivityAt = lastActivityAt
        self.ageSeconds = ageSeconds
        self.title = title
    }

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "conversation_id": .string(conversationId),
            "run_ids": .array(runIds.map(JSONValue.string)),
            "category": .string(category),
            "last_activity_at": .double((lastActivityAt * 10).rounded() / 10),
            "age_seconds": .int(Int(max(0, ageSeconds.rounded()))),
        ]
        if let title, !title.isEmpty { obj["title"] = .string(title) }
        return .object(obj)
    }
}

public struct SidebarGCPlan: Sendable, Equatable {
    public var candidates: [SidebarGCCandidate]
    public var totalEligibleBeforeLimit: Int
    public var skippedActiveCount: Int
    public var skippedPendingDeliveryCount: Int
    public var skippedProtectedImageCount: Int
    public var skippedWithinTTLCount: Int
    public var alreadyCleanedCount: Int

    public init(
        candidates: [SidebarGCCandidate] = [],
        totalEligibleBeforeLimit: Int = 0,
        skippedActiveCount: Int = 0,
        skippedPendingDeliveryCount: Int = 0,
        skippedProtectedImageCount: Int = 0,
        skippedWithinTTLCount: Int = 0,
        alreadyCleanedCount: Int = 0
    ) {
        self.candidates = candidates
        self.totalEligibleBeforeLimit = totalEligibleBeforeLimit
        self.skippedActiveCount = skippedActiveCount
        self.skippedPendingDeliveryCount = skippedPendingDeliveryCount
        self.skippedProtectedImageCount = skippedProtectedImageCount
        self.skippedWithinTTLCount = skippedWithinTTLCount
        self.alreadyCleanedCount = alreadyCleanedCount
    }
}

public struct SidebarGCResult: Codable, Sendable, Equatable {
    public var dryRun: Bool
    public var candidates: [SidebarGCCandidate]
    public var totalEligibleBeforeLimit: Int
    public var deletedIds: [String]
    public var alreadyMissingIds: [String]
    public var notVisibleInSidebarIds: [String]
    public var failedOrYieldedIds: [String]
    public var skippedActiveCount: Int
    public var skippedPendingDeliveryCount: Int
    public var skippedProtectedImageCount: Int
    public var skippedWithinTTLCount: Int
    public var alreadyCleanedCount: Int
    public var personalChatsUntouched: Bool
    public var diskSnapshots: RunSnapshotGCResult?

    public init(
        dryRun: Bool,
        candidates: [SidebarGCCandidate] = [],
        totalEligibleBeforeLimit: Int = 0,
        deletedIds: [String] = [],
        alreadyMissingIds: [String] = [],
        notVisibleInSidebarIds: [String] = [],
        failedOrYieldedIds: [String] = [],
        skippedActiveCount: Int = 0,
        skippedPendingDeliveryCount: Int = 0,
        skippedProtectedImageCount: Int = 0,
        skippedWithinTTLCount: Int = 0,
        alreadyCleanedCount: Int = 0,
        personalChatsUntouched: Bool = true,
        diskSnapshots: RunSnapshotGCResult? = nil
    ) {
        self.dryRun = dryRun
        self.candidates = candidates
        self.totalEligibleBeforeLimit = totalEligibleBeforeLimit
        self.deletedIds = deletedIds
        self.alreadyMissingIds = alreadyMissingIds
        self.notVisibleInSidebarIds = notVisibleInSidebarIds
        self.failedOrYieldedIds = failedOrYieldedIds
        self.skippedActiveCount = skippedActiveCount
        self.skippedPendingDeliveryCount = skippedPendingDeliveryCount
        self.skippedProtectedImageCount = skippedProtectedImageCount
        self.skippedWithinTTLCount = skippedWithinTTLCount
        self.alreadyCleanedCount = alreadyCleanedCount
        self.personalChatsUntouched = personalChatsUntouched
        self.diskSnapshots = diskSnapshots
    }

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "ok": .bool(true),
            "version": .string(Tools.version),
            "dry_run": .bool(dryRun),
            "candidate_count": .int(candidates.count),
            "total_eligible": .int(totalEligibleBeforeLimit),
            "candidates": .array(candidates.map { $0.toJSON() }),
            "deleted_count": .int(deletedIds.count),
            "deleted": .array(deletedIds.map(JSONValue.string)),
            "already_missing_count": .int(alreadyMissingIds.count),
            "already_missing": .array(alreadyMissingIds.map(JSONValue.string)),
            "not_visible_in_sidebar_count": .int(notVisibleInSidebarIds.count),
            "not_visible_in_sidebar": .array(notVisibleInSidebarIds.map(JSONValue.string)),
            "failed_or_yielded_count": .int(failedOrYieldedIds.count),
            "failed_or_yielded": .array(failedOrYieldedIds.map(JSONValue.string)),
            "skipped_protected": .object([
                "active": .int(skippedActiveCount),
                "pending_delivery": .int(skippedPendingDeliveryCount),
                "protected_images": .int(skippedProtectedImageCount),
                "within_ttl": .int(skippedWithinTTLCount),
                "already_cleaned": .int(alreadyCleanedCount),
            ]),
            "personal_chats_untouched": .bool(personalChatsUntouched),
        ]
        if let diskSnapshots { obj["disk_snapshots"] = diskSnapshots.toJSON() }
        return .object(obj)
    }
}

public enum SidebarGCPlanner {
    public static func isManagedSidebarConversationId(_ raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.hasPrefix("c_") && clean.count > 2
            && !clean.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    public static func parseDuration(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if let plain = Double(trimmed), plain.isFinite, plain >= 0 {
            return min(plain, 365 * 86_400)
        }
        guard let unit = trimmed.last, ["s", "m", "h", "d"].contains(unit) else { return nil }
        let numStr = String(trimmed.dropLast())
        guard !numStr.isEmpty, let value = Double(numStr), value.isFinite, value >= 0 else { return nil }
        let multiplier: Double =
            switch unit {
            case "s": 1
            case "m": 60
            case "h": 3600
            case "d": 86_400
            default: 1
            }
        let seconds = value * multiplier
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return min(seconds, 365 * 86_400)
    }

    public static func selectCandidates(
        runs: [RunRecord],
        now: Double,
        config: SidebarGCConfig,
        request: SidebarGCRequest,
        isBackgroundAuto: Bool = false,
        excludedConversationIds: Set<String> = []
    ) -> SidebarGCPlan {
        if isBackgroundAuto && !config.enabled {
            return SidebarGCPlan()
        }
        var grouped: [String: [RunRecord]] = [:]
        for run in runs where !run.isTemporary {
            let cid = run.conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isManagedSidebarConversationId(cid) else { continue }
            grouped[cid, default: []].append(run)
        }
        struct ConvMeta {
            let convId: String
            let runIds: [String]
            let isImage: Bool
            let isTask: Bool
            let lastActivityAt: Double
            let ageSeconds: Double
            let title: String?
        }
        var plan = SidebarGCPlan()
        var readyConvs: [ConvMeta] = []
        for (cid, group) in grouped {
            if group.contains(where: { !$0.status.isTerminal }) {
                plan.skippedActiveCount += 1
                continue
            }
            if group.contains(where: { $0.status == .done && $0.deliveryState == .pendingDelivery }) {
                plan.skippedPendingDeliveryCount += 1
                continue
            }
            let lastAct = group.map { max($0.updatedAt, $0.createdAt) }.max() ?? 0
            let allCleaned = group.allSatisfy { run in
                guard let cleanedAt = run.sidebarCleanedAt else { return false }
                return cleanedAt >= max(run.updatedAt, run.createdAt)
            }
            if allCleaned {
                plan.alreadyCleanedCount += 1
                continue
            }
            let isImage = group.contains { $0.strategy == .askImage }
            let isTask = !isImage && group.contains { $0.strategy.usesSlot || $0.mode == .task }
            let latestTitle = group.sorted { $0.updatedAt > $1.updatedAt }.compactMap(\.title).first {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let sortedRunIds = group.sorted { $0.createdAt < $1.createdAt }.map(\.runId)
            readyConvs.append(
                ConvMeta(
                    convId: cid,
                    runIds: sortedRunIds,
                    isImage: isImage,
                    isTask: isTask,
                    lastActivityAt: lastAct,
                    ageSeconds: max(0, now - lastAct),
                    title: latestTitle
                ))
        }

        let imageConvsDesc = readyConvs.filter(\.isImage).sorted {
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.convId > $1.convId
        }
        let protectedImageIds = Set(imageConvsDesc.prefix(config.imageMinKeepCount).map(\.convId))

        var eligible: [SidebarGCCandidate] = []
        for item in readyConvs {
            if excludedConversationIds.contains(item.convId) { continue }
            if item.isImage {
                let liftImageShield = !isBackgroundAuto && request.includeImages
                let ttl =
                    liftImageShield
                    ? (request.olderThanSeconds ?? config.imageTTLSeconds)
                    : config.imageTTLSeconds
                let protectedByKeepWindow = !liftImageShield && protectedImageIds.contains(item.convId)
                if protectedByKeepWindow || item.ageSeconds < ttl {
                    plan.skippedProtectedImageCount += 1
                    continue
                }
                eligible.append(
                    SidebarGCCandidate(
                        conversationId: item.convId,
                        runIds: item.runIds,
                        category: "ask_image",
                        lastActivityAt: item.lastActivityAt,
                        ageSeconds: item.ageSeconds,
                        title: item.title
                    ))
            } else {
                let defaultTTL = item.isTask ? config.taskTTLSeconds : config.askTTLSeconds
                let ttl = isBackgroundAuto ? defaultTTL : (request.olderThanSeconds ?? defaultTTL)
                if item.ageSeconds < ttl {
                    plan.skippedWithinTTLCount += 1
                    continue
                }
                eligible.append(
                    SidebarGCCandidate(
                        conversationId: item.convId,
                        runIds: item.runIds,
                        category: item.isTask ? "task" : "ask",
                        lastActivityAt: item.lastActivityAt,
                        ageSeconds: item.ageSeconds,
                        title: item.title
                    ))
            }
        }
        // Sort eligible candidates newest-eligible-first (DESC) to match Gemini.app's top-down sidebar order,
        // so both auto-GC and `gdd gc --limit N` immediately hit visible rows and pull deeper old rows up into view.
        eligible.sort {
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.conversationId > $1.conversationId
        }
        plan.totalEligibleBeforeLimit = eligible.count
        let effectiveLimit: Int? =
            isBackgroundAuto
            ? min(request.limit ?? config.backgroundMaxDeletesPerTick, config.backgroundMaxDeletesPerTick)
            : request.limit
        if let cap = effectiveLimit {
            plan.candidates = Array(eligible.prefix(max(0, cap)))
        } else {
            plan.candidates = eligible
        }
        return plan
    }
}

public enum SidebarGCCLIParser {
    public struct ParsedOptions: Sendable, Equatable {
        public var request: SidebarGCRequest
        public var json: Bool
        public var help: Bool
        public var stateDirPath: String?
        public var socketPath: String?

        public var resolvedStateDirURL: URL? {
            if let sd = stateDirPath {
                return URL(fileURLWithPath: NSString(string: sd).expandingTildeInPath, isDirectory: true)
            }
            if let sock = socketPath {
                let expanded = NSString(string: sock).expandingTildeInPath
                if !expanded.hasPrefix("/tmp/") && !expanded.hasPrefix("/private/tmp/") {
                    return URL(fileURLWithPath: expanded).deletingLastPathComponent()
                }
            }
            return nil
        }

        public init(
            request: SidebarGCRequest,
            json: Bool = false,
            help: Bool = false,
            stateDirPath: String? = nil,
            socketPath: String? = nil
        ) {
            self.request = request
            self.json = json
            self.help = help
            self.stateDirPath = stateDirPath
            self.socketPath = socketPath
        }
    }

    public static func parse(args: [String]) throws -> ParsedOptions {
        var req = SidebarGCRequest()
        var json = false
        var help = false
        var stateDirPath: String?
        var socketPath: String?
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "-h", "--help":
                help = true
            case "--dry-run":
                req.dryRun = true
            case "--include-images":
                req.includeImages = true
            case "--json":
                json = true
            case "--older-than":
                guard idx + 1 < args.count else {
                    throw CommandParseError.invalidInput(
                        "Option '--older-than' requires a duration (e.g. 30m, 2h, 24h, 0s).")
                }
                idx += 1
                guard let sec = SidebarGCPlanner.parseDuration(args[idx]) else {
                    throw CommandParseError.invalidInput(
                        "Invalid duration '\(args[idx])' for '--older-than'. Use e.g. 0s, 30m, 2h, 24h, 7d.")
                }
                req.olderThanSeconds = sec
            case "--limit":
                guard idx + 1 < args.count else {
                    throw CommandParseError.invalidInput(
                        "Option '--limit' requires a positive integer (1..200).")
                }
                idx += 1
                guard let n = Int(args[idx].trimmingCharacters(in: .whitespacesAndNewlines)),
                    (1...200).contains(n)
                else {
                    throw CommandParseError.invalidInput(
                        "Invalid '--limit' value '\(args[idx])'. Expected integer in 1..200.")
                }
                req.limit = n
            case "--state-dir":
                guard idx + 1 < args.count else {
                    throw CommandParseError.invalidInput("Option '--state-dir' requires a directory path.")
                }
                idx += 1
                let clean = args[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else {
                    throw CommandParseError.invalidInput("Option '--state-dir' requires a non-empty directory path.")
                }
                stateDirPath = clean
            case "--socket":
                guard idx + 1 < args.count else {
                    throw CommandParseError.invalidInput("Option '--socket' requires a socket path.")
                }
                idx += 1
                let clean = args[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else {
                    throw CommandParseError.invalidInput("Option '--socket' requires a non-empty socket path.")
                }
                socketPath = clean
            default:
                if arg.hasPrefix("--older-than=") {
                    let raw = String(arg.dropFirst("--older-than=".count))
                    guard let sec = SidebarGCPlanner.parseDuration(raw) else {
                        throw CommandParseError.invalidInput(
                            "Invalid duration '\(raw)' for '--older-than'. Use e.g. 0s, 30m, 2h, 24h, 7d.")
                    }
                    req.olderThanSeconds = sec
                } else if arg.hasPrefix("--limit=") {
                    let raw = String(arg.dropFirst("--limit=".count))
                    guard let n = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                        (1...200).contains(n)
                    else {
                        throw CommandParseError.invalidInput(
                            "Invalid '--limit' value '\(raw)'. Expected integer in 1..200.")
                    }
                    req.limit = n
                } else if arg.hasPrefix("--state-dir=") {
                    let raw = String(arg.dropFirst("--state-dir=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !raw.isEmpty else {
                        throw CommandParseError.invalidInput(
                            "Option '--state-dir' requires a non-empty directory path.")
                    }
                    stateDirPath = raw
                } else if arg.hasPrefix("--socket=") {
                    let raw = String(arg.dropFirst("--socket=".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !raw.isEmpty else {
                        throw CommandParseError.invalidInput(
                            "Option '--socket' requires a non-empty socket path.")
                    }
                    socketPath = raw
                } else {
                    throw CommandParseError.invalidInput("Unknown option or argument '\(arg)' for `gdd gc`.")
                }
            }
            idx += 1
        }
        return ParsedOptions(
            request: req, json: json, help: help, stateDirPath: stateDirPath, socketPath: socketPath)
    }
}
