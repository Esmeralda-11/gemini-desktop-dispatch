import Darwin
import Foundation

public struct SidebarGCConfig: Codable, Sendable, Equatable {
    public static let defaultAskKeepCount = 10
    public static let defaultImageMinKeepCount = 15
    public static let defaultAskGraceSeconds: TimeInterval = 300
    public static let defaultImageGraceSeconds: TimeInterval = 600
    public static let defaultFailedSlotGraceSeconds: TimeInterval = 1800

    public var enabled: Bool
    public var askKeepCount: Int
    public var imageMinKeepCount: Int
    public var askGraceSeconds: TimeInterval
    public var imageGraceSeconds: TimeInterval
    public var failedSlotGraceSeconds: TimeInterval

    public init(
        enabled: Bool = true,
        askKeepCount: Int = SidebarGCConfig.defaultAskKeepCount,
        askGraceSeconds: TimeInterval = SidebarGCConfig.defaultAskGraceSeconds,
        imageMinKeepCount: Int = SidebarGCConfig.defaultImageMinKeepCount,
        imageGraceSeconds: TimeInterval = SidebarGCConfig.defaultImageGraceSeconds,
        failedSlotGraceSeconds: TimeInterval = SidebarGCConfig.defaultFailedSlotGraceSeconds
    ) {
        self.enabled = enabled
        self.askKeepCount = max(0, askKeepCount)
        self.imageMinKeepCount = max(0, imageMinKeepCount)
        self.askGraceSeconds = max(0, askGraceSeconds)
        self.imageGraceSeconds = max(0, imageGraceSeconds)
        self.failedSlotGraceSeconds = max(0, failedSlotGraceSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case askKeepCount = "ask_keep_count"
        case askGraceSeconds = "ask_grace_seconds"
        case imageMinKeepCount = "image_min_keep"
        case imageGraceSeconds = "image_grace_seconds"
        case failedSlotGraceSeconds = "failed_slot_grace_seconds"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func val<T: Decodable>(_ k: CodingKeys, _ d: T) -> T {
            (try? c.decodeIfPresent(T.self, forKey: k)) ?? d
        }
        self.init(
            enabled: val(.enabled, true),
            askKeepCount: val(.askKeepCount, Self.defaultAskKeepCount),
            askGraceSeconds: val(.askGraceSeconds, Self.defaultAskGraceSeconds),
            imageMinKeepCount: val(.imageMinKeepCount, Self.defaultImageMinKeepCount),
            imageGraceSeconds: val(.imageGraceSeconds, Self.defaultImageGraceSeconds),
            failedSlotGraceSeconds: val(.failedSlotGraceSeconds, Self.defaultFailedSlotGraceSeconds)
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
        var obj: [String: JSONValue] = ["dry_run": .bool(dryRun), "include_images": .bool(includeImages)]
        if let olderThanSeconds { obj["older_than_seconds"] = .double(olderThanSeconds) }
        if let limit { obj["limit"] = .int(limit) }
        return .object(obj)
    }

    public static func fromJSON(_ value: JSONValue?) -> SidebarGCRequest {
        let obj = value?.objectValue ?? [:]
        let older: TimeInterval? = {
            if case .double(let d) = obj["older_than_seconds"], d.isFinite, d >= 0 { return d }
            return obj["older_than_seconds"]?.intValue.flatMap { $0 >= 0 ? Double($0) : nil }
        }()
        return SidebarGCRequest(
            dryRun: obj["dry_run"]?.boolValue ?? false,
            olderThanSeconds: older,
            includeImages: obj["include_images"]?.boolValue ?? false,
            limit: obj["limit"]?.intValue.map { max(1, min($0, 200)) }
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

public struct SidebarGCProtectedCounts: Codable, Sendable, Equatable {
    public var active: Int
    public var protectedImages: Int
    public var withinTTL: Int
    public var alreadyCleaned: Int

    public init(
        active: Int = 0,
        protectedImages: Int = 0,
        withinTTL: Int = 0,
        alreadyCleaned: Int = 0
    ) {
        self.active = active
        self.protectedImages = protectedImages
        self.withinTTL = withinTTL
        self.alreadyCleaned = alreadyCleaned
    }

    public func toJSON() -> JSONValue {
        .object([
            "active": .int(active),
            "protected_images": .int(protectedImages),
            "within_ttl": .int(withinTTL),
            "already_cleaned": .int(alreadyCleaned),
        ])
    }
}

public struct SidebarGCPlan: Sendable, Equatable {
    public var candidates: [SidebarGCCandidate]
    public var totalEligibleBeforeLimit: Int
    public var protectedCounts: SidebarGCProtectedCounts

    public init(
        candidates: [SidebarGCCandidate] = [],
        totalEligibleBeforeLimit: Int = 0,
        protectedCounts: SidebarGCProtectedCounts = SidebarGCProtectedCounts()
    ) {
        self.candidates = candidates
        self.totalEligibleBeforeLimit = totalEligibleBeforeLimit
        self.protectedCounts = protectedCounts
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
    public var protectedCounts: SidebarGCProtectedCounts
    public var personalChatsUntouched: Bool
    public var diskSnapshots: RunSnapshotGCResult?

    public init(
        dryRun: Bool,
        plan: SidebarGCPlan = SidebarGCPlan(),
        outcome: SidebarSweepOutcome = SidebarSweepOutcome(),
        personalChatsUntouched: Bool = true,
        diskSnapshots: RunSnapshotGCResult? = nil
    ) {
        self.dryRun = dryRun
        self.candidates = plan.candidates
        self.totalEligibleBeforeLimit = plan.totalEligibleBeforeLimit
        self.deletedIds = outcome.deletedIds
        self.alreadyMissingIds = outcome.alreadyMissingIds
        self.notVisibleInSidebarIds = outcome.notVisibleInSidebarIds
        self.failedOrYieldedIds = outcome.failedOrYieldedIds
        self.protectedCounts = plan.protectedCounts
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
            "skipped_protected": protectedCounts.toJSON(),
            "personal_chats_untouched": .bool(personalChatsUntouched),
        ]
        if let diskSnapshots { obj["disk_snapshots"] = diskSnapshots.toJSON() }
        return .object(obj)
    }
}

public enum SidebarGCPlanner {
    public static func isManagedSidebarConversationId(_ raw: String) -> Bool {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.hasPrefix("c_") && clean.count > 2 && !clean.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    public static func parseDuration(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if let plain = Double(trimmed), plain.isFinite, plain >= 0 { return min(plain, 365 * 86_400) }
        guard let unit = trimmed.last, let mult: Double = ["s": 1, "m": 60, "h": 3600, "d": 86_400][unit],
            let val = Double(trimmed.dropLast()), val.isFinite, val >= 0
        else { return nil }
        let sec = val * mult
        return sec.isFinite && sec >= 0 ? min(sec, 365 * 86_400) : nil
    }

    public static let savedImageFileGraceSeconds: TimeInterval = 7 * 86_400

    public static func defaultIsSavedImageFilePresentAndNonEmpty(_ rawPath: String) -> Bool {
        let expanded = NSString(string: rawPath).expandingTildeInPath
        var st = Darwin.stat()
        guard stat(expanded, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG && st.st_size > 0
    }

    public static func selectCandidates(
        runs: [RunRecord],
        now: Double,
        config: SidebarGCConfig,
        request: SidebarGCRequest,
        inFlightHarvestRunIds: Set<String> = [],
        activeSlotRunIds: Set<String> = [],
        activeSlotConversationIds: Set<String> = [],
        isSavedFilePresentAndNonEmpty: (String) -> Bool = defaultIsSavedImageFilePresentAndNonEmpty
    ) -> SidebarGCPlan {
        var grouped: [String: [RunRecord]] = [:]
        for run in runs {
            let cid = run.conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
            if isManagedSidebarConversationId(cid) {
                grouped[cid, default: []].append(run)
            }
        }
        struct ConvMeta {
            let convId: String
            let runIds: [String]
            let isImage: Bool
            let isTask: Bool
            let hasFailedOrCancelled: Bool
            let hasUnsavedImage: Bool
            let lastActivityAt: Double
            let ageSeconds: Double
            let title: String?
        }
        var plan = SidebarGCPlan()
        var readyConvs: [ConvMeta] = []
        for (cid, group) in grouped {
            if activeSlotConversationIds.contains(cid)
                || group.contains(where: {
                    !$0.status.isTerminal || inFlightHarvestRunIds.contains($0.runId)
                        || activeSlotRunIds.contains($0.runId)
                })
            {
                plan.protectedCounts.active += 1
                continue
            }
            if group.allSatisfy({ $0.sidebarCleanedAt != nil }) {
                plan.protectedCounts.alreadyCleaned += 1
                continue
            }
            let lastAct = group.map { max($0.updatedAt, $0.createdAt) }.max() ?? 0
            let convAgeSeconds = max(0, now - lastAct)
            let isImg = group.contains { $0.strategy == .askImage }
            let isTask = !isImg && group.contains { $0.strategy.usesSlot }
            let latestStatus = group.max(by: { $0.updatedAt < $1.updatedAt })?.status
            let hasFail = (latestStatus == .failed || latestStatus == .cancelled)
            let checkSavedFileOnDisk =
                convAgeSeconds < savedImageFileGraceSeconds && !request.includeImages
            let unsavedImg = group.contains { run in
                guard run.strategy == .askImage, run.status == .done, run.imageGenerated == true
                else {
                    return false
                }
                let cleanSavedTo =
                    run.savedTo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if cleanSavedTo.isEmpty {
                    return true
                }
                if checkSavedFileOnDisk {
                    return !isSavedFilePresentAndNonEmpty(cleanSavedTo)
                }
                return false
            }
            let latestTitle = group.sorted { $0.updatedAt > $1.updatedAt }.compactMap(\.title).first {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            readyConvs.append(
                ConvMeta(
                    convId: cid,
                    runIds: group.sorted { $0.createdAt < $1.createdAt }.map(\.runId),
                    isImage: isImg,
                    isTask: isTask,
                    hasFailedOrCancelled: hasFail,
                    hasUnsavedImage: unsavedImg,
                    lastActivityAt: lastAct,
                    ageSeconds: convAgeSeconds,
                    title: latestTitle
                ))
        }

        let byNewest: (ConvMeta, ConvMeta) -> Bool = {
            $0.lastActivityAt != $1.lastActivityAt ? $0.lastActivityAt > $1.lastActivityAt : $0.convId > $1.convId
        }
        let keptImages = Set(
            readyConvs.filter(\.isImage).sorted(by: byNewest).prefix(config.imageMinKeepCount).map(\.convId))
        let keptAsks = Set(
            readyConvs.filter { !$0.isImage && !$0.isTask }.sorted(by: byNewest).prefix(config.askKeepCount)
                .map(\.convId))
        let manualOlder = request.olderThanSeconds
        var eligible: [SidebarGCCandidate] = []
        for item in readyConvs {
            let category: String
            if item.isImage {
                let lift = request.includeImages
                let grace =
                    lift
                    ? (manualOlder ?? config.imageGraceSeconds)
                    : max(config.imageGraceSeconds, manualOlder ?? 0)
                if item.hasUnsavedImage || (!lift && keptImages.contains(item.convId)) || item.ageSeconds < grace {
                    plan.protectedCounts.protectedImages += 1
                    continue
                }
                category = "ask_image"
            } else if item.isTask {
                if item.ageSeconds < (manualOlder ?? (item.hasFailedOrCancelled ? config.failedSlotGraceSeconds : 0)) {
                    plan.protectedCounts.withinTTL += 1
                    continue
                }
                category = "task"
            } else {
                if manualOlder.map({ item.ageSeconds < $0 })
                    ?? (keptAsks.contains(item.convId) || item.ageSeconds < config.askGraceSeconds)
                {
                    plan.protectedCounts.withinTTL += 1
                    continue
                }
                category = "ask"
            }
            eligible.append(
                SidebarGCCandidate(
                    conversationId: item.convId,
                    runIds: item.runIds,
                    category: category,
                    lastActivityAt: item.lastActivityAt,
                    ageSeconds: item.ageSeconds,
                    title: item.title
                ))
        }
        // Sort eligible candidates newest-eligible-first (DESC) to match Gemini.app's top-down sidebar order,
        // so `gdd gc --limit N` immediately hits visible rows and pulls deeper old rows up into view.
        eligible.sort {
            $0.lastActivityAt != $1.lastActivityAt
                ? $0.lastActivityAt > $1.lastActivityAt : $0.conversationId > $1.conversationId
        }
        plan.totalEligibleBeforeLimit = eligible.count
        plan.candidates = request.limit.map { Array(eligible.prefix(max(0, $0))) } ?? eligible
        return plan
    }

    public static func previewOfflineGC(
        request: SidebarGCRequest,
        stateDir: URL?,
        now: Double = Date().timeIntervalSince1970
    ) -> SidebarGCResult {
        let cfg = GDDConfigStore.load(stateDir: stateDir)
        let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir)
        let activeSlots = (roLedger?.loadAllSlots() ?? []).filter { $0.status != "idle" }
        let slotRunIds = Set(activeSlots.compactMap(\.runId))
        let plan = selectCandidates(
            runs: roLedger?.listAllManagedSidebarRuns() ?? [],
            now: now,
            config: cfg.sidebarGC,
            request: request,
            activeSlotRunIds: slotRunIds,
            activeSlotConversationIds: Set(activeSlots.compactMap(\.convId))
        )
        var diskRes: RunSnapshotGCResult?
        if cfg.snapshotGC.enabled {
            let runsDir =
                stateDir?.appendingPathComponent("runs", isDirectory: true) ?? GDDPaths.defaultRunsDirectoryURL
            var runsById: [String: RunRecord] = [:]
            for r in (roLedger?.listRuns(limit: 10_000) ?? [])
                + (roLedger?.listRuns(limit: 10_000, activeOnly: true) ?? [])
            {
                runsById[r.runId] = r
            }
            diskRes = RunSnapshotGC.execute(
                runsRoot: runsDir,
                runsById: runsById,
                activeLeasedRunIds: slotRunIds,
                now: now,
                config: cfg.snapshotGC,
                dryRun: true
            )
        }
        return SidebarGCResult(dryRun: true, plan: plan, diskSnapshots: diskRes)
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
            GDDPaths.resolveStateDirURL(stateDirPath: stateDirPath, socketPath: socketPath)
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
        let parsed = try CLIParser.parse(
            args,
            valued: ["--older-than", "--limit", "--state-dir", "--socket"],
            allowedFlags: ["--dry-run", "--include-images", "--json"],
            helpTokens: ["-h", "--help"],
            commandLabel: "`gdd gc`"
        )
        if parsed.helpRequested {
            return ParsedOptions(request: SidebarGCRequest(), json: parsed.has("--json"), help: true)
        }
        if let extra = parsed.positional.first {
            throw CommandParseError.invalidInput("Unknown option or argument '\(extra)' for `gdd gc`.")
        }
        var req = SidebarGCRequest(dryRun: parsed.has("--dry-run"), includeImages: parsed.has("--include-images"))
        if let rawOlder = parsed.last("--older-than") {
            guard let sec = SidebarGCPlanner.parseDuration(rawOlder) else {
                throw CommandParseError.invalidInput(
                    "Invalid duration '\(rawOlder)' for '--older-than'. Use e.g. 0s, 30m, 2h, 24h, 7d.")
            }
            req.olderThanSeconds = sec
        }
        if let rawLimit = parsed.last("--limit") {
            guard let n = Int(rawLimit.trimmingCharacters(in: .whitespacesAndNewlines)), (1...200).contains(n) else {
                throw CommandParseError.invalidInput(
                    "Invalid '--limit' value '\(rawLimit)'. Expected integer in 1..200.")
            }
            req.limit = n
        }
        func requirePath(_ flag: String, _ label: String) throws -> String? {
            guard let raw = parsed.last(flag) else { return nil }
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else {
                throw CommandParseError.invalidInput("Option '\(flag)' requires a non-empty \(label) path.")
            }
            return clean
        }
        return ParsedOptions(
            request: req,
            json: parsed.has("--json"),
            help: false,
            stateDirPath: try requirePath("--state-dir", "directory"),
            socketPath: try requirePath("--socket", "socket")
        )
    }
}
