import Foundation

/// Universal zero-code routing profiles controlling quality/speed/parallelism defaults.
public enum RoutingProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case balanced
    case power
    case fast

    public static func parse(_ raw: String) -> RoutingProfile? {
        RoutingProfile(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public var defaultConcurrency: Int { ProfileStore.defaultConcurrency(for: self) }
    public var defaultDesktopModel: String { ProfileStore.defaultDesktopModel(for: self) }
}

/// Atomic `0600` persistence and environment resolution for the active `RoutingProfile`.
public enum ProfileStore {
    private struct StoredProfile: Codable, Sendable {
        var profile: RoutingProfile
        var updatedAt: String
        enum CodingKeys: String, CodingKey {
            case profile
            case updatedAt = "updated_at"
        }
    }

    public static let environmentKey = "GDD_PROFILE"

    public static func profileFileURL(stateDir: URL? = nil) -> URL {
        (stateDir ?? GDDPaths.stateDirectoryURL).appendingPathComponent("profile.json")
    }

    /// Loads active profile: valid `GDD_PROFILE` env override -> `<stateDir>/profile.json` -> `.balanced`.
    public static func load(
        stateDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RoutingProfile {
        if let envRaw = environment[environmentKey], let envProfile = RoutingProfile.parse(envRaw) {
            return envProfile
        }
        let fileURL = profileFileURL(stateDir: stateDir)
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return .balanced }

        let decoder = JSONDecoder()
        if let stored = try? decoder.decode(StoredProfile.self, from: data) {
            return stored.profile
        }
        if let raw = try? decoder.decode(String.self, from: data), let parsed = RoutingProfile.parse(raw) {
            return parsed
        }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = dict["profile"] as? String, let parsed = RoutingProfile.parse(raw) {
            return parsed
        }
        return .balanced
    }

    /// Atomically persists `profile` to `<stateDir>/profile.json` with `0600` POSIX permissions.
    public static func save(_ profile: RoutingProfile, stateDir: URL? = nil) throws {
        let payload = StoredProfile(profile: profile, updatedAt: ISO8601DateFormatter().string(from: Date()))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try GDDPaths.atomicWritePrivate(data, to: profileFileURL(stateDir: stateDir))
    }

    public static func defaultConcurrency(for profile: RoutingProfile) -> Int {
        switch profile {
        case .balanced: return 2
        case .power: return 3
        case .fast: return 2
        }
    }

    public static func defaultDesktopModel(for profile: RoutingProfile) -> String {
        switch profile {
        case .balanced, .power: return "carbon"
        case .fast: return "hydrogen"
        }
    }
}

/// Six universal semantic intents used by `SmartRouter`.
public enum DispatchIntent: String, Codable, Sendable, CaseIterable, Equatable {
    case auto, quick, deep, brainstorm, review, build

    public static func parse(_ raw: String) -> DispatchIntent? {
        DispatchIntent(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// Single resolved dispatch track produced by `SmartRouter.resolvePlan(...)`.
public struct PlannedTrack: Codable, Sendable, Equatable {
    public var roleLabel: String?
    public var prompt: String
    public var model: String
    public var level: String?
    public var keepHistory: Bool
    public var attachDiff: Bool
    public var usesSlot: Bool
    public var note: String?

    public init(
        roleLabel: String? = nil,
        prompt: String,
        model: String,
        level: String? = nil,
        keepHistory: Bool = false,
        attachDiff: Bool = false,
        usesSlot: Bool = false,
        note: String? = nil
    ) {
        self.roleLabel = roleLabel
        self.prompt = prompt
        self.model = model
        self.level = level
        self.keepHistory = keepHistory
        self.attachDiff = attachDiff
        self.usesSlot = usesSlot
        self.note = note
    }
}

/// Full execution plan returned by `SmartRouter.resolvePlan(...)`.
public struct RoutingPlan: Codable, Sendable, Equatable {
    public var resolvedIntent: DispatchIntent
    public var profile: RoutingProfile
    public var mode: GeminiMode
    public var tracks: [PlannedTrack]
    public var recommendedConcurrency: Int

    public var isParallel: Bool { tracks.count > 1 }
    public var usesSlot: Bool { tracks.contains(where: \.usesSlot) }

    public init(
        resolvedIntent: DispatchIntent,
        profile: RoutingProfile,
        mode: GeminiMode,
        tracks: [PlannedTrack],
        recommendedConcurrency: Int? = nil
    ) {
        self.resolvedIntent = resolvedIntent
        self.profile = profile
        self.mode = mode
        self.tracks = tracks
        self.recommendedConcurrency = recommendedConcurrency ?? ProfileStore.defaultConcurrency(for: profile)
    }
}

/// Universal zero-dependency semantic router with strict Ask/Task capability boundaries,
/// dynamic local-model adaptation, and bilingual heterogeneous multi-perspective expansion.
public enum SmartRouter {
    private struct TrackSeed {
        var roleLabel: String?
        var prompt: String
        var defaultModel: String
        var defaultLevel: String?
    }

    private struct Cue {
        let token: String
        let weight: Int
        let wordBoundary: Bool
    }

    private static let knownModels: Set<String> = ["auto", "hydrogen", "neon", "carbon"]

    private static let buildCues: [Cue] = [
        ("改代码", 3, false), ("写代码", 3, false), ("修改代码", 3, false), ("代码修改", 3, false),
        ("实现一个", 3, false), ("实现功能", 3, false), ("做一个", 3, false), ("做个", 3, false),
        ("写一个", 2, false), ("补全代码", 3, false), ("重构", 3, false), ("搭建", 2, false),
        ("修bug", 3, false), ("修复bug", 3, false), ("修 bug", 3, false), ("修复 bug", 3, false),
        ("修复", 2, false), ("开发", 2, false), ("网页", 2, false),
        ("code-edit", 3, true), ("code edit", 3, true), ("edit code", 3, true),
        ("edit the code", 3, true), ("fix bug", 3, true), ("fix the bug", 3, true),
        ("implement", 3, true), ("build", 3, true), ("refactor", 3, true), ("scaffold", 3, true),
        ("develop", 2, true), ("webpage", 2, true), ("website", 2, true), ("landing page", 2, true),
    ].map { Cue(token: $0.0, weight: $0.1, wordBoundary: $0.2) }

    private static let reviewCues: [Cue] = [
        ("挑刺", 3, false), ("审查", 3, false), ("评审", 3, false), ("盲审", 3, false),
        ("排雷", 3, false), ("找茬", 3, false), ("查错", 3, false), ("漏洞", 2, false),
        ("code review", 4, true), ("security audit", 4, true), ("review", 3, true),
        ("audit", 3, true), ("critique", 3, true), ("vulnerability", 2, true),
        ("vulnerabilities", 2, true), ("regression", 2, true),
    ].map { Cue(token: $0.0, weight: $0.1, wordBoundary: $0.2) }

    private static let brainstormCues: [Cue] = [
        ("头脑风暴", 3, false), ("多方案", 3, false), ("几个方向", 3, false), ("几个方案", 3, false),
        ("选型", 3, false), ("对比", 3, false), ("出主意", 3, false), ("思路", 2, false), ("优缺点", 2, false),
        ("brainstorm", 3, true), ("compare", 3, true), ("comparison", 3, true),
        ("trade-off", 3, true), ("tradeoff", 3, true), ("pros and cons", 3, true),
        ("alternatives", 2, true), ("versus", 2, true), ("vs", 2, true),
    ].map { Cue(token: $0.0, weight: $0.1, wordBoundary: $0.2) }

    private static let deepCues: [Cue] = [
        ("深度分析", 3, false), ("深入分析", 3, false), ("调研", 3, false), ("报告", 3, false),
        ("长文", 3, false), ("系统梳理", 3, false), ("详细分析", 2, false), ("深度", 2, false),
        ("deep dive", 3, true), ("research", 3, true), ("essay", 3, true), ("report", 3, true),
        ("whitepaper", 3, true), ("in-depth", 3, true), ("comprehensive", 2, true), ("deep", 2, true),
    ].map { Cue(token: $0.0, weight: $0.1, wordBoundary: $0.2) }

    /// Bilingual (Chinese + English) zero-dependency fallback classifier used when `requestedIntent == .auto`.
    public static func classifyIntent(
        prompt: String,
        hasFolder: Bool = false,
        hasSourceRepo: Bool = false,
        hasDiff: Bool = false,
        hasFiles: Bool = false
    ) -> DispatchIntent {
        if hasFolder || hasSourceRepo { return .build }
        if hasDiff { return .review }

        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let buildScore = cueScore(in: lower, cues: buildCues)
        let reviewScore = cueScore(in: lower, cues: reviewCues)
        let brainstormScore = cueScore(in: lower, cues: brainstormCues)
        var deepScore = cueScore(in: lower, cues: deepCues)
        if trimmed.count > 600 || (hasFiles && trimmed.count > 300) {
            deepScore += 3
        }

        // Tie-break strictly follows precedence: build > review > brainstorm > deep > quick.
        let candidates: [(DispatchIntent, Int)] = [
            (.build, buildScore), (.review, reviewScore), (.brainstorm, brainstormScore), (.deep, deepScore),
        ]
        var best: DispatchIntent = .quick
        var bestScore = 0
        for (intent, score) in candidates where score > bestScore {
            bestScore = score
            best = intent
        }
        return best
    }

    /// Detects whether `text` contains CJK Unified Ideographs (Chinese).
    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2A6DF: return true
            default: return false
            }
        }
    }

    /// Resolves a complete `RoutingPlan` applying profile×intent defaults, strict Ask vs Task boundaries,
    /// dynamic local-model/level adaptation, and bilingual heterogeneous multi-perspective expansion.
    public static func resolvePlan(
        prompt: String,
        requestedIntent: DispatchIntent = .auto,
        profile: RoutingProfile = .balanced,
        explicitMode: GeminiMode? = nil,
        explicitModel: String? = nil,
        explicitLevel: String? = nil,
        strictModel: Bool = false,
        strictLevel: Bool = false,
        parallel: Bool? = nil,
        hasFolder: Bool = false,
        hasSourceRepo: Bool = false,
        hasDiff: Bool = false,
        hasFiles: Bool = false,
        availableModels: [String] = [],
        availableLevelsByModel: [String: [String]] = [:],
        tasks: [String]? = nil,
        keepHistory: Bool? = nil
    ) throws -> RoutingPlan {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTasks = tasks?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let hasExplicitTasks = (cleanedTasks?.isEmpty == false)
        let classifyText = trimmedPrompt.isEmpty ? (cleanedTasks?.joined(separator: "\n") ?? "") : trimmedPrompt

        let resolvedIntent: DispatchIntent = (requestedIntent == .auto)
            ? classifyIntent(
                prompt: classifyText,
                hasFolder: hasFolder,
                hasSourceRepo: hasSourceRepo,
                hasDiff: hasDiff,
                hasFiles: hasFiles
            )
            : requestedIntent

        // Manual explicit mode wins unless folder mounting mandates Task mode.
        let mode: GeminiMode
        let usesSlot: Bool
        if hasFolder {
            mode = .task
            usesSlot = false
        } else if let explicitMode {
            mode = explicitMode
            usesSlot = (explicitMode == .task) && (hasSourceRepo || resolvedIntent == .build)
        } else if resolvedIntent == .build {
            mode = .task
            usesSlot = true
        } else {
            mode = .ask
            usesSlot = false
        }

        let seeds = buildTrackSeeds(
            prompt: trimmedPrompt,
            explicitTasks: hasExplicitTasks ? cleanedTasks : nil,
            intent: resolvedIntent,
            profile: profile,
            mode: mode,
            parallel: parallel,
            hasFolder: hasFolder
        )

        let attachDiff = hasDiff || resolvedIntent == .review
        let effectiveKeepHistory = (keepHistory ?? false) || mode == .task || seeds.count > 1
        let cleanExplicitModel = explicitModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExplicitLevel = explicitLevel?.trimmingCharacters(in: .whitespacesAndNewlines)

        var resolvedTracks: [PlannedTrack] = []
        resolvedTracks.reserveCapacity(seeds.count)

        for seed in seeds {
            let requestedModel = (cleanExplicitModel?.isEmpty == false) ? cleanExplicitModel! : seed.defaultModel
            let modelRes = try resolveModelDynamic(
                requested: requestedModel,
                availableModels: availableModels,
                strict: strictModel
            )

            var notes: [String] = modelRes.note.map { [$0] } ?? []
            let resolvedLevel: String?
            if mode == .task {
                // CRITICAL ASK vs TASK BOUNDARY: Task mode never accepts a thinking level.
                resolvedLevel = nil
                if let rawLvl = cleanExplicitLevel, !rawLvl.isEmpty {
                    let displayLvl = Presets.normalizeLevel(rawLvl) ?? rawLvl
                    notes.append("Task mode selects model only; thinking level '\(displayLvl)' skipped")
                }
            } else {
                let targetLevel = (cleanExplicitLevel?.isEmpty == false) ? cleanExplicitLevel : seed.defaultLevel
                let levelRes = try resolveLevelDynamic(
                    requested: targetLevel,
                    chosenModel: modelRes.chosen,
                    availableModels: availableModels,
                    availableLevelsByModel: availableLevelsByModel,
                    strict: strictLevel
                )
                resolvedLevel = levelRes.chosen
                if let lNote = levelRes.note { notes.append(lNote) }
            }

            resolvedTracks.append(
                PlannedTrack(
                    roleLabel: seed.roleLabel,
                    prompt: seed.prompt,
                    model: modelRes.chosen,
                    level: resolvedLevel,
                    keepHistory: effectiveKeepHistory,
                    attachDiff: attachDiff,
                    usesSlot: usesSlot,
                    note: notes.isEmpty ? nil : notes.joined(separator: "; ")
                )
            )
        }

        return RoutingPlan(
            resolvedIntent: resolvedIntent,
            profile: profile,
            mode: mode,
            tracks: resolvedTracks,
            recommendedConcurrency: ProfileStore.defaultConcurrency(for: profile)
        )
    }

    // MARK: - Track Planning & Bilingual Multi-Perspective Expansion

    private static func buildTrackSeeds(
        prompt: String,
        explicitTasks: [String]?,
        intent: DispatchIntent,
        profile: RoutingProfile,
        mode: GeminiMode,
        parallel: Bool?,
        hasFolder: Bool
    ) -> [TrackSeed] {
        let single = defaultModelAndLevel(profile: profile, intent: intent)
        if let explicitTasks, !explicitTasks.isEmpty {
            return explicitTasks.map { TrackSeed(roleLabel: nil, prompt: $0, defaultModel: single.model, defaultLevel: single.level) }
        }

        let canExpand = (mode == .ask) && !hasFolder && (parallel != false)
        let isZH = containsCJK(prompt)

        if canExpand && intent == .brainstorm {
            let lenses = brainstormLenses(isChinese: isZH)
            switch profile {
            case .balanced:
                return lenses.map { TrackSeed(roleLabel: $0.label, prompt: "\($0.prefix)\n\n\(prompt)", defaultModel: "neon", defaultLevel: "high") }
            case .power:
                return zip(lenses, ["carbon", "neon", "carbon"]).map {
                    TrackSeed(roleLabel: $0.0.label, prompt: "\($0.0.prefix)\n\n\(prompt)", defaultModel: $0.1, defaultLevel: "high")
                }
            case .fast:
                return lenses.prefix(2).map { TrackSeed(roleLabel: $0.label, prompt: "\($0.prefix)\n\n\(prompt)", defaultModel: "hydrogen", defaultLevel: "medium") }
            }
        }

        if canExpand && intent == .review && (profile != .fast || parallel == true) {
            let lenses = reviewLenses(isChinese: isZH)
            let level = (profile == .fast) ? "medium" : "high"
            return zip(lenses, ["carbon", "neon"]).map {
                TrackSeed(roleLabel: $0.0.label, prompt: "\($0.0.prefix)\n\n\(prompt)", defaultModel: $0.1, defaultLevel: level)
            }
        }

        return [TrackSeed(roleLabel: nil, prompt: prompt, defaultModel: single.model, defaultLevel: single.level)]
    }

    private static func defaultModelAndLevel(profile: RoutingProfile, intent: DispatchIntent) -> (model: String, level: String?) {
        switch (profile, intent) {
        case (.balanced, .quick), (.balanced, .auto): return ("hydrogen", "medium")
        case (.balanced, .deep), (.balanced, .brainstorm): return ("neon", "high")
        case (.balanced, .review): return ("carbon", "high")
        case (.balanced, .build): return ("carbon", nil)

        case (.power, .quick), (.power, .auto): return ("carbon", "medium")
        case (.power, .deep): return ("neon", "high")
        case (.power, .brainstorm), (.power, .review): return ("carbon", "high")
        case (.power, .build): return ("carbon", nil)

        case (.fast, .quick), (.fast, .auto): return ("hydrogen", "low")
        case (.fast, .deep), (.fast, .brainstorm): return ("hydrogen", "medium")
        case (.fast, .review): return ("carbon", "medium")
        case (.fast, .build): return ("hydrogen", nil)
        }
    }

    private static func brainstormLenses(isChinese: Bool) -> [(label: String, prefix: String)] {
        if isChinese {
            return [
                ("① 最小成本稳妥落地派", "【视角：最小成本稳妥落地派】请以最低改动成本、最快交付与高可靠性为目标，给出直接可落地的方案。"),
                ("② 体验与架构天花板派", "【视角：体验与架构天花板派】请跳出局部约束，从体验上限与长期架构扩展性出发，给出最优解方案。"),
                ("③ 反方挑刺与避坑派", "【视角：反方挑刺与避坑派】请挑战隐含前提，集中指出潜在失败模式、隐性成本、边界陷阱与替代路线。"),
            ]
        }
        return [
            ("Pragmatic MVP", "[Perspective: Pragmatic MVP] Propose the lowest-cost, fastest-to-ship, low-risk concrete solution."),
            ("Ambitious Craft", "[Perspective: Ambitious Craft] Aim for the highest-craft experience and cleanest long-term architecture."),
            ("Devil's Advocate", "[Perspective: Devil's Advocate] Challenge hidden assumptions, call out failure modes and edge cases, and suggest sharper alternatives."),
        ]
    }

    private static func reviewLenses(isChinese: Bool) -> [(label: String, prefix: String)] {
        if isChinese {
            return [
                ("① 逻辑、体验与业务边界盲审", "【盲审视角 1：逻辑、体验与业务边界】请独立审查核心逻辑、状态流转、交互体验与业务边界，按严重度列出具体问题与修改建议。"),
                ("② 安全、性能与隐性风险盲审", "【盲审视角 2：安全、性能与隐性风险】请独立审查安全漏洞、并发竞态、性能瓶颈、资源泄漏与回归风险，按严重度列出具体问题与修复方案。"),
            ]
        }
        return [
            ("Logic, UX & Edge Cases", "[Blind Review 1: Logic, UX & Edge Cases] Audit core logic, state transitions, UX ergonomics, and boundary conditions. Rank findings by severity with fixes."),
            ("Security, Performance & Hidden Risks", "[Blind Review 2: Security, Performance & Hidden Risks] Audit security flaws, concurrency races, performance bottlenecks, resource leaks, and regressions. Rank findings by severity with fixes."),
        ]
    }

    // MARK: - Dynamic Model & Level Adaptation

    private static func resolveModelDynamic(
        requested: String,
        availableModels: [String],
        strict: Bool
    ) throws -> (chosen: String, note: String?) {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = Presets.normalizeModel(trimmed)
        let normalizedAvail: [(canonical: String, original: String)] = availableModels.compactMap { raw in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            let norm = Presets.normalizeModel(clean)
            return (norm ?? clean.lowercased(), norm ?? clean)
        }

        let target: String
        if let canonical {
            target = canonical
        } else if let direct = normalizedAvail.first(where: { $0.canonical == trimmed.lowercased() }) {
            return (direct.original, nil)
        } else {
            if strict { throw PresetError.unknownModel(requested) }
            if let fb = selectFallbackModel(for: trimmed.lowercased(), available: normalizedAvail) {
                return (fb, "\(trimmed) unavailable → \(fb)")
            }
            return (trimmed.lowercased(), nil)
        }

        guard !normalizedAvail.isEmpty else { return (target, nil) }
        if let exact = normalizedAvail.first(where: { $0.canonical == target }) {
            return (exact.original, nil)
        }
        if strict {
            throw PresetError.unavailableModel(requested: target, available: normalizedAvail.map(\.original))
        }
        let fb = selectFallbackModel(for: target, available: normalizedAvail) ?? normalizedAvail[0].original
        return (fb, "\(target) unavailable → \(fb)")
    }

    private static func selectFallbackModel(
        for target: String,
        available: [(canonical: String, original: String)]
    ) -> String? {
        guard !available.isEmpty else { return nil }
        let chain: [String]
        switch target {
        case "carbon": chain = ["neon", "auto"]
        case "neon": chain = ["carbon", "auto"]
        case "hydrogen": chain = ["auto"]
        case "auto": chain = []
        default: chain = ["auto"]
        }
        for candidate in chain {
            if let hit = available.first(where: { $0.canonical == candidate }) {
                return hit.original
            }
        }
        return available[0].original
    }

    private static func resolveLevelDynamic(
        requested: String?,
        chosenModel: String,
        availableModels: [String],
        availableLevelsByModel: [String: [String]],
        strict: Bool
    ) throws -> LevelResolution {
        guard let rawReq = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !rawReq.isEmpty else {
            return LevelResolution(chosen: nil, note: nil)
        }
        let modelKey = Presets.normalizeModel(chosenModel) ?? chosenModel.lowercased()
        let canonicalReq = Presets.normalizeLevel(rawReq)
        if canonicalReq == nil && strict { throw PresetError.unknownLevel(rawReq) }
        let target = canonicalReq ?? rawReq.lowercased()

        if modelKey == "auto" {
            if strict { throw PresetError.unavailableLevel(requested: target, available: []) }
            return LevelResolution(chosen: nil, note: nil)
        }

        if availableLevelsByModel.isEmpty {
            if availableModels.isEmpty || knownModels.contains(modelKey) {
                return LevelResolution(chosen: target, note: nil)
            }
            if strict { throw PresetError.unavailableLevel(requested: target, available: []) }
            return LevelResolution(chosen: nil, note: "\(target) unavailable → none")
        }

        let normalizedAvail: [String] = lookupLevels(for: modelKey, in: availableLevelsByModel).compactMap { raw in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return Presets.normalizeLevel(clean) ?? clean.lowercased()
        }
        if normalizedAvail.contains(target) {
            return LevelResolution(chosen: target, note: nil)
        }
        if strict {
            throw PresetError.unavailableLevel(requested: target, available: normalizedAvail)
        }
        guard !normalizedAvail.isEmpty else {
            return LevelResolution(chosen: nil, note: "\(target) unavailable → none")
        }

        let fallbackChain: [String]
        switch target {
        case "high": fallbackChain = ["medium", "low"]
        case "medium": fallbackChain = ["high", "low"]
        case "low": fallbackChain = ["medium", "high"]
        default: fallbackChain = ["medium", "high", "low"]
        }
        for candidate in fallbackChain where normalizedAvail.contains(candidate) {
            return LevelResolution(chosen: candidate, note: "\(target) unavailable → \(candidate)")
        }
        return LevelResolution(chosen: normalizedAvail[0], note: "\(target) unavailable → \(normalizedAvail[0])")
    }

    private static func lookupLevels(for canonicalModel: String, in table: [String: [String]]) -> [String] {
        if let exact = table[canonicalModel] { return exact }
        for (key, levels) in table {
            let norm = Presets.normalizeModel(key) ?? key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm == canonicalModel { return levels }
        }
        return []
    }

    // MARK: - Zero-Dependency Keyword Scoring

    private static func cueScore(in lowerText: String, cues: [Cue]) -> Int {
        var score = 0
        for cue in cues {
            if cue.wordBoundary ? containsWholePhrase(lowerText, phrase: cue.token) : lowerText.contains(cue.token) {
                score += cue.weight
            }
        }
        return score
    }

    private static func containsWholePhrase(_ haystack: String, phrase: String) -> Bool {
        var cursor = haystack.startIndex
        while let range = haystack.range(of: phrase, range: cursor..<haystack.endIndex) {
            let leftOK = (range.lowerBound == haystack.startIndex) || !isASCIIWordChar(haystack[haystack.index(before: range.lowerBound)])
            let rightOK = (range.upperBound == haystack.endIndex) || !isASCIIWordChar(haystack[range.upperBound])
            if leftOK && rightOK { return true }
            cursor = range.upperBound
        }
        return false
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95
    }
}
