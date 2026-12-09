import Foundation

/// Universal zero-code routing profiles controlling quality/speed/parallelism defaults.
public enum RoutingProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case balanced, power, fast

    public static func parse(_ raw: String) -> RoutingProfile? {
        RoutingProfile(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public var defaultConcurrency: Int { self == .power ? 6 : 2 }
    public var defaultDesktopModel: String { self == .fast ? "hydrogen" : "carbon" }
}

/// Quota preference controlling whether `engine: "auto"` prioritizes desktop execution first.
public enum QuotaPolicy: String, Codable, Sendable, CaseIterable, Equatable {
    case desktopFirst = "desktop_first"
}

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

    public static func load(
        stateDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RoutingProfile {
        if let envRaw = environment[environmentKey], let envProfile = RoutingProfile.parse(envRaw) {
            return envProfile
        }
        let fileURL = profileFileURL(stateDir: stateDir)
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return .balanced }
        if let stored = try? JSONDecoder().decode(StoredProfile.self, from: data) { return stored.profile }
        if let raw = try? JSONDecoder().decode(String.self, from: data), let p = RoutingProfile.parse(raw) { return p }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = dict["profile"] as? String, let p = RoutingProfile.parse(raw) { return p }
        return .balanced
    }

    public static func save(_ profile: RoutingProfile, stateDir: URL? = nil) throws {
        let payload = StoredProfile(profile: profile, updatedAt: ISO8601DateFormatter().string(from: Date()))
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try GDDPaths.atomicWritePrivate(try enc.encode(payload), to: profileFileURL(stateDir: stateDir))
    }
}

public enum DispatchIntent: String, Codable, Sendable, CaseIterable, Equatable {
    case auto, quick, deep, brainstorm, review, build

    public static func parse(_ raw: String) -> DispatchIntent? {
        DispatchIntent(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

public enum PresetError: Error, LocalizedError, Sendable, Equatable {
    case unknownModel(String)
    case unknownLevel(String)
    case unavailableLevel(requested: String, available: [String])
    case unavailableModel(requested: String, available: [String])

    public var errorDescription: String? {
        switch self {
        case .unknownModel(let r): return "Unknown model '\(r)'. Available: auto, hydrogen/fast, neon/deep, carbon/code."
        case .unknownLevel(let r): return "Unknown level '\(r)'. Available: low/lo, medium/mid/standard, high/hi."
        case .unavailableLevel(let r, let a): return "Level '\(r)' unavailable. Options: \(a.isEmpty ? "none" : a.joined(separator: ", "))."
        case .unavailableModel(let r, let a): return "Model '\(r)' unavailable. Options: \(a.isEmpty ? "none" : a.joined(separator: ", "))."
        }
    }
}

public enum Presets {
    public static func normalizeModel(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "自动": return "auto"
        case "hydrogen", "fast", "4 hydrogen", "gemini-4-hydrogen", "日常帮助": return "hydrogen"
        case "neon", "deep", "4 neon", "gemini-4-neon", "更深入的分析": return "neon"
        case "carbon", "code", "4 carbon", "gemini-4-carbon", "代码和复杂工作": return "carbon"
        default: return nil
        }
    }

    public static func normalizeLevel(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "low", "lo", "低": return "low"
        case "medium", "mid", "standard", "中": return "medium"
        case "high", "hi", "高": return "high"
        default: return nil
        }
    }

    public static func displayName(for value: String) -> String {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return t }
        return t.prefix(1).uppercased() + t.dropFirst().lowercased()
    }

    public static func formatFooter(
        model: String,
        level: String?,
        elapsedSeconds: Double,
        isTemporary: Bool,
        mode: GeminiMode = .ask
    ) -> String {
        let m = displayName(for: model)
        let l = (level?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? displayName(for: level!)
            : (mode == .task ? "Task" : "Auto")
        let t = String(format: "%.1f", max(0, elapsedSeconds))
        let tail = mode == .task ? "task" : (isTemporary ? "temporary chat" : "kept")
        return "— Gemini · \(m) · \(l) · \(t)s · \(tail)"
    }
}

public enum CommandParseError: Error, LocalizedError, Sendable, Equatable {
    case emptyPrompt
    case invalidOverride(String)
    case tooManyCompareTasks(Int)
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPrompt: return "Prompt cannot be empty."
        case .invalidOverride(let d): return "Invalid @g[...]/@g2[...] override: \(d)"
        case .tooManyCompareTasks(let n): return "Compare supports at most 12 items (got \(n))."
        case .invalidInput(let d): return d
        }
    }
}

public struct ParsedPrompt: Sendable, Equatable {
    public var isStatusCommand: Bool = false
    public var includeModels: Bool = false
    public var cleanedPrompt: String
    public var explicitIntent: DispatchIntent?
    public var bracketModel: String?
    public var bracketLevel: String?
    public var fromBracketOverride: Bool
    public var compareTasks: [String]?
    public var diffSpec: String?
}

/// Parses optional `@g` / `@g2` prefixes, `[model level]` explicit human overrides, and shortcut keywords.
public enum CommandParser {
    public static func parse(_ raw: String) throws -> ParsedPrompt {
        if raw.contains("\0") { throw CommandParseError.invalidInput("Input contains illegal NUL byte.") }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CommandParseError.emptyPrompt }
        let lower = trimmed.lowercased()

        for prefix in ["@g2", "@g"] {
            if lower == prefix { throw CommandParseError.emptyPrompt }
            if lower.hasPrefix(prefix + "[") {
                return try parseBracket(trimmed, prefixLen: prefix.count)
            }
            if lower.hasPrefix(prefix) {
                let after = trimmed.dropFirst(prefix.count)
                if let first = after.first, first.isWhitespace {
                    let body = String(after).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { throw CommandParseError.emptyPrompt }
                    return try parseBody(body)
                }
            }
        }
        return ParsedPrompt(cleanedPrompt: trimmed, explicitIntent: nil, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: nil, diffSpec: nil)
    }

    /// Lightweight bracket detector used by `PreInvocation` hook on raw `lastUserInput`.
    public static func extractHumanBracketOverride(from userText: String) -> (allowDowngrade: Bool, model: String?, level: String?) {
        let pattern = #"(?i)@g2?\[([^\]]{1,40})\]"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let match = re.firstMatch(in: userText, range: NSRange(userText.startIndex..<userText.endIndex, in: userText)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: userText) else {
            return (false, nil, nil)
        }
        let tokens = String(userText[range])
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        var mdl: String? = nil, lvl: String? = nil
        for tok in tokens {
            if mdl == nil, let m = Presets.normalizeModel(tok) { mdl = m; continue }
            if lvl == nil, let l = Presets.normalizeLevel(tok) { lvl = l }
        }
        let allowDown = (mdl == "hydrogen" || mdl == "auto" || lvl == "low")
        return (allowDown, mdl, lvl)
    }

    private static func parseBracket(_ input: String, prefixLen: Int) throws -> ParsedPrompt {
        let afterOpen = input.dropFirst(prefixLen + 1)
        guard let closeIdx = afterOpen.firstIndex(of: "]") else {
            throw CommandParseError.invalidOverride("Missing closing ']' in bracket override.")
        }
        let spec = String(afterOpen[..<closeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = String(afterOpen[afterOpen.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else { throw CommandParseError.invalidOverride("Empty bracket override.") }
        guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }

        let tokens = spec.replacingOccurrences(of: ",", with: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...2).contains(tokens.count) else {
            throw CommandParseError.invalidOverride("Expected [model] or [model level].")
        }
        var mdl: String? = nil, lvl: String? = nil
        if tokens.count == 1 {
            if let l = Presets.normalizeLevel(tokens[0]) { lvl = l }
            else if let m = Presets.normalizeModel(tokens[0]) { mdl = m }
            else { throw CommandParseError.invalidOverride("Unknown model or level '\(tokens[0])'.") }
        } else {
            guard let m = Presets.normalizeModel(tokens[0]) else { throw CommandParseError.invalidOverride("Unknown model '\(tokens[0])'.") }
            guard let l = Presets.normalizeLevel(tokens[1]) else { throw CommandParseError.invalidOverride("Unknown level '\(tokens[1])'.") }
            mdl = m; lvl = l
        }
        var bodyParsed = try parseBody(rest)
        bodyParsed.bracketModel = mdl
        bodyParsed.bracketLevel = lvl
        bodyParsed.fromBracketOverride = true
        return bodyParsed
    }

    private static func parseBody(_ body: String) throws -> ParsedPrompt {
        let parts = body.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        let first = (parts.first ?? "").lowercased()
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""

        switch first {
        case "status", "状态", "看板":
            let inc = rest.lowercased().contains("model")
            return ParsedPrompt(isStatusCommand: true, includeModels: inc, cleanedPrompt: body, explicitIntent: nil, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: nil, diffSpec: nil)
        case "think":
            guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }
            return ParsedPrompt(cleanedPrompt: rest, explicitIntent: .deep, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: nil, diffSpec: nil)
        case "code", "build":
            guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }
            return ParsedPrompt(cleanedPrompt: rest, explicitIntent: .build, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: nil, diffSpec: nil)
        case "review":
            let (diff, rp) = parseReviewArgs(rest)
            return ParsedPrompt(cleanedPrompt: rp, explicitIntent: .review, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: nil, diffSpec: diff)
        case "compare":
            guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }
            let items = try splitCompare(rest)
            return ParsedPrompt(cleanedPrompt: rest, explicitIntent: .brainstorm, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: items.count > 1 ? items : nil, diffSpec: nil)
        default:
            return ParsedPrompt(cleanedPrompt: body, explicitIntent: nil, bracketModel: nil, bracketLevel: nil, fromBracketOverride: false, compareTasks: nil, diffSpec: nil)
        }
    }

    private static func parseReviewArgs(_ rest: String) -> (String, String) {
        let def = "Review the changes for bugs, edge cases, security issues, and regressions."
        guard !rest.isEmpty else { return ("working", def) }
        let parts = rest.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        let f = parts[0].lowercased()
        let tail = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        if f == "staged" || f == "cached" { return ("staged", tail.isEmpty ? def : tail) }
        if f == "working" || f == "worktree" { return ("working", tail.isEmpty ? def : tail) }
        if (parts[0].contains("..") || parts[0].uppercased().hasPrefix("HEAD")) && Security.isValidGitRef(parts[0]) {
            return (parts[0], tail.isEmpty ? def : tail)
        }
        return ("working", rest)
    }

    private static func splitCompare(_ body: String) throws -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"(?i)\s+(?:vs\.?|versus)\s+"#) else { return [body] }
        let matches = re.matches(in: body, range: NSRange(body.startIndex..<body.endIndex, in: body))
        guard !matches.isEmpty else { return [body] }
        var out: [String] = [], cur = body.startIndex
        for m in matches {
            if let r = Range(m.range, in: body) {
                let seg = String(body[cur..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !seg.isEmpty { out.append(seg) }
                cur = r.upperBound
            }
        }
        let tail = String(body[cur...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { out.append(tail) }
        if out.count > 12 { throw CommandParseError.tooManyCompareTasks(out.count) }
        return out.isEmpty ? [body] : out
    }
}

/// Compiled single execution track produced by `RouteCompiler`.
public struct CompiledTrack: Sendable, Equatable {
    public var roleLabel: String?
    public var prompt: String
    public var strategy: RunStrategyKind
    public var mode: GeminiMode
    public var model: String
    public var level: String?
    public var keepHistory: Bool
    public var attachDiff: Bool
    public var sourceRepo: String?
    public var folder: String?
    public var downgradeBlocked: Bool
    public var note: String?
}

public struct CompiledPlan: Sendable, Equatable {
    public var resolvedIntent: DispatchIntent
    public var profile: RoutingProfile
    public var quotaPolicy: QuotaPolicy
    public var tracks: [CompiledTrack]
    public var escalatedToSlot: Bool
    public var escalationReason: String?
}

/// Pure deterministic route compiler & Single Source of Truth for heavy-task cues:
/// - Single unified classifier shared by HookEngine and RouteCompiler
/// - Compile-time typed `RunStrategyKind`
/// - Zero-trust anti-downgrade guard (blocks unauthorized `hydrogen`/`low` unless human explicitly wrote `[...]`)
/// - Auto-slot escalation + multi-slot parallel fan-out for build/review/brainstorm workloads
/// - Desktop-first quota policy prioritizing local Gemini.app execution for text/code tasks
public enum RouteCompiler {
    /// Context payload threshold above which repo/file tasks auto-escalate to File Bus slots (zero 110KB truncation!).
    public static let autoSlotEscalationBytes = 16_384

    /// Standalone `@g` / `@g2` boundary detector (excludes email addresses like `@gmail.com` / `@google.com`!).
    private static let standaloneAtGRegex = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[\s,，。：:;；(（【])@g2?(?:\[|[\s,，。：:;；)）】]|$)"#
    )

    public static func containsStandaloneAtG(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return standaloneAtGRegex.firstMatch(in: text, range: range) != nil
    }

    /// Single Source of Truth: high-precision engineering/design heavy cues shared with HookEngine.
    public static let directHeavyCues: [String] = [
        "原型", "单页", "微场景", "插件", "重构", "全仓", "盲审", "头脑风暴", "多方案", "比稿", "长文",
        "页面改造", "并行做", "槽位", "可视化页", "交互稿",
        "refactor", "prototype", "brainstorm", "blind review", "scaffold",
    ]

    /// Single Source of Truth: action verbs used in composite heavy matching alongside a deliverable noun.
    public static let compositeActionCues: [String] = [
        "优化", "设计", "改造", "整理", "分析", "诊断", "梳理", "制定", "规划", "开发", "实现",
        "审计", "重写", "制作", "生成", "对比", "评估", "审查", "评审",
        "optimize", "design", "analyze", "audit", "implement", "rewrite", "compare", "evaluate",
    ]

    /// Single Source of Truth: deliverable nouns paired with `compositeActionCues`.
    public static let compositeDeliverableCues: [String] = [
        "方案", "报告", "架构", "规则", "文档", "手册", "页面", "网页", "系统", "脚本", "工作流",
        "清单", "代码库", "模块", "看板", "流程",
        "plan", "report", "architecture", "spec", "prd", "dashboard", "workflow", "module",
    ]

    public static func hasCompositeHeavyMatch(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let minLen = containsCJK(trimmed) ? 20 : 40
        guard trimmed.count >= minLen else { return false }
        return compositeActionCues.contains { lower.contains($0) }
            && compositeDeliverableCues.contains { lower.contains($0) }
    }

    private static let buildCues: [(String, Int, Bool)] = [
        ("改代码", 3, false), ("写代码", 3, false), ("修改代码", 3, false), ("重构", 3, false),
        ("实现一个", 3, false), ("实现功能", 3, false), ("做一个", 3, false), ("做个", 3, false),
        ("写一个", 2, false), ("补全代码", 3, false), ("搭建", 2, false), ("修bug", 3, false),
        ("修复bug", 3, false), ("修复", 2, false), ("开发", 2, false), ("网页", 2, false),
        ("原型", 3, false), ("单页", 3, false), ("微场景", 3, false), ("交互稿", 3, false),
        ("插件", 3, false), ("组件", 2, false), ("工作包", 3, false), ("页面改造", 3, false),
        ("看板", 2, false), ("网页原型", 3, false),
        ("edit code", 3, true), ("fix bug", 3, true), ("implement", 3, true), ("build", 3, true),
        ("refactor", 3, true), ("scaffold", 3, true), ("prototype", 3, true), ("webpage", 2, true),
    ]

    private static let reviewCues: [(String, Int, Bool)] = [
        ("挑刺", 3, false), ("审查", 3, false), ("评审", 3, false), ("盲审", 3, false),
        ("排雷", 3, false), ("找茬", 3, false), ("查错", 3, false), ("漏洞", 2, false),
        ("code review", 4, true), ("security audit", 4, true), ("review", 3, true), ("audit", 3, true), ("critique", 3, true),
    ]

    private static let brainstormCues: [(String, Int, Bool)] = [
        ("头脑风暴", 3, false), ("多方案", 3, false), ("几个方向", 3, false), ("几个方案", 3, false),
        ("选型", 3, false), ("对比", 3, false), ("出主意", 3, false), ("优缺点", 2, false), ("比稿", 3, false),
        ("brainstorm", 3, true), ("compare", 3, true), ("trade-off", 3, true), ("tradeoff", 3, true), ("vs", 2, true),
    ]

    private static let deepCues: [(String, Int, Bool)] = [
        ("深度分析", 3, false), ("深入分析", 3, false), ("调研", 3, false), ("报告", 3, false),
        ("长文", 3, false), ("系统梳理", 3, false), ("详细分析", 2, false), ("深度", 2, false),
        ("deep dive", 3, true), ("research", 3, true), ("report", 3, true), ("comprehensive", 2, true),
    ]

    public static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains {
            switch $0.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: return true
            default: return false
            }
        }
    }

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
        let bScore = score(lower, cues: buildCues)
        let rScore = score(lower, cues: reviewCues)
        let brScore = score(lower, cues: brainstormCues)
        var dScore = score(lower, cues: deepCues)
        // Only boost long or composite-heavy prompt to `.deep` if it didn't already clearly score as `.build`.
        if bScore == 0 && (trimmed.count > 600 || (hasFiles && trimmed.count > 300) || (rScore == 0 && brScore == 0 && dScore == 0 && hasCompositeHeavyMatch(trimmed))) {
            dScore += 3
        }
        let ranked: [(DispatchIntent, Int)] = [(.build, bScore), (.review, rScore), (.brainstorm, brScore), (.deep, dScore)]
        var best: DispatchIntent = .quick, bestScore = 0
        for (intent, sc) in ranked where sc > bestScore { best = intent; bestScore = sc }
        return best
    }

    public static func compile(
        prompt: String,
        requestedIntent: DispatchIntent = .auto,
        profile: RoutingProfile = .power,
        quotaPolicy: QuotaPolicy = .desktopFirst,
        engine: String = "auto",
        explicitMode: GeminiMode? = nil,
        explicitModel: String? = nil,
        explicitLevel: String? = nil,
        fromBracketOverride: Bool = false,
        humanTurnIntent: TurnIntentRecord? = nil,
        parallel: Bool? = nil,
        explicitFolder: String? = nil,
        sourceRepo: String? = nil,
        repoDir: String? = nil,
        slotMode: String? = nil,
        hasDiff: Bool = false,
        hasFiles: Bool = false,
        estimatedContextBytes: Int = 0,
        hasIdleSlot: Bool = true,
        idleSlotCount: Int? = nil,
        isGitRepoDir: Bool = false,
        apiCommand: String? = nil,
        explicitTasks: [String]? = nil,
        keepHistory: Bool? = nil,
        hasActiveRuns: Bool = false,
        reviewGate: Bool = false,
        availableModels: [String] = [],
        availableLevelsByModel: [String: [String]] = [:]
    ) throws -> CompiledPlan {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTasks = explicitTasks?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let hasTasks = (cleanedTasks?.isEmpty == false)
        let classifySample = trimmedPrompt.isEmpty ? (cleanedTasks?.joined(separator: "\n") ?? "") : trimmedPrompt

        let resolvedIntent = (requestedIntent == .auto)
            ? classifyIntent(prompt: classifySample, hasFolder: explicitFolder != nil, hasSourceRepo: sourceRepo != nil, hasDiff: hasDiff, hasFiles: hasFiles)
            : requestedIntent

        // Determine execution strategy (zero silent usesSlot drops!).
        var strategy: RunStrategyKind
        var resolvedSourceRepo = sourceRepo
        var escalated = false
        var escalationReason: String? = nil

        let effectiveIdleSlots = idleSlotCount ?? (hasIdleSlot ? WorkspaceEngine.defaultSlotCount : 0)
        let anyIdleSlot = effectiveIdleSlots > 0

        let mediaCommands: Set<String> = ["image", "analyze", "deep_research", "agent"]
        if engine == "api" || (apiCommand.map { mediaCommands.contains($0.lowercased()) } ?? false) {
            strategy = .apiMedia
        } else if let sm = slotMode?.lowercased(), sm == "none" {
            // Honor explicit `slot_mode: "none"` by skipping automatic slot escalation.
            strategy = .ephemeralAsk
        } else if let sm = slotMode?.lowercased(), sm == "git" || sm == "pack" {
            strategy = (sm == "git") ? .slotGit : .slotPack
            if strategy == .slotGit && resolvedSourceRepo == nil { resolvedSourceRepo = repoDir }
        } else if resolvedSourceRepo != nil {
            strategy = .slotGit
        } else if explicitFolder != nil {
            strategy = .ephemeralAsk // explicit user folder -> direct Task mode without acquiring slot
        } else if resolvedIntent == .build && explicitMode != .ask {
            if let repoDir, isGitRepoDir {
                strategy = .slotGit; resolvedSourceRepo = repoDir
                escalated = true; escalationReason = "build intent auto-routed to isolated git slot"
            } else {
                strategy = .slotPack
                escalated = true; escalationReason = "build intent auto-routed to File Bus workpack slot"
            }
        } else if explicitMode == .task {
            strategy = (repoDir != nil && isGitRepoDir) ? .slotGit : .slotPack
            if strategy == .slotGit { resolvedSourceRepo = repoDir }
            escalated = true; escalationReason = "task mode auto-routed to isolated slot"
        } else if explicitMode != .ask && anyIdleSlot && (estimatedContextBytes > autoSlotEscalationBytes) && (repoDir != nil || hasFiles) {
            // Auto-escalate >16KB repo/file workloads into File Bus Read-Only Slot (zero 110KB truncation!)
            strategy = (repoDir != nil && isGitRepoDir) ? .slotReadOnly : .slotPack
            if strategy == .slotReadOnly { resolvedSourceRepo = repoDir }
            escalated = true
            escalationReason = "context \(estimatedContextBytes / 1024)KB > \(autoSlotEscalationBytes / 1024)KB auto-escalated to zero-truncation File Bus slot"
        } else {
            strategy = .ephemeralAsk
        }

        let mode: GeminiMode = (strategy.usesSlot || explicitFolder != nil || explicitMode == .task) ? .task : .ask

        // Build raw track seeds (supports 1..12 fan-out across isolated 6-slot Task & Ask modes!).
        let seeds = buildSeeds(
            prompt: trimmedPrompt,
            explicitTasks: hasTasks ? cleanedTasks : nil,
            intent: resolvedIntent,
            profile: profile,
            mode: mode,
            strategy: strategy,
            parallel: parallel,
            hasFolder: explicitFolder != nil,
            idleSlotCount: effectiveIdleSlots
        )

        // When an active host `humanTurnIntent` exists, trust only that ledger receipt
        // so an agent cannot bypass anti-downgrade by self-prefixing `@g[hydrogen low]` into `prompt`.
        let allowDowngrade: Bool
        if let humanTurnIntent {
            allowDowngrade = humanTurnIntent.allowDowngrade
        } else {
            allowDowngrade = fromBracketOverride
        }
        let reqModelClean = explicitModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reqLevelClean = explicitLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKeepHistory = (keepHistory ?? false) || mode == .task || seeds.count > 1 || reviewGate || hasActiveRuns
        let attachDiff = hasDiff || resolvedIntent == .review

        var tracks: [CompiledTrack] = []
        tracks.reserveCapacity(seeds.count)

        for seed in seeds {
            var notes: [String] = []
            var downgradeBlocked = false

            var chosenModel = (reqModelClean?.isEmpty == false) ? (Presets.normalizeModel(reqModelClean!) ?? reqModelClean!.lowercased()) : seed.model
            var chosenLevel = (reqLevelClean?.isEmpty == false) ? (Presets.normalizeLevel(reqLevelClean!) ?? reqLevelClean!.lowercased()) : seed.level

            // Enforce profile floor across BOTH `.power` and `.balanced` (when seed targets a higher tier!).
            if profile != .fast && !allowDowngrade {
                let seedIsHigherTier = (seed.model == "carbon" || seed.model == "neon")
                if seedIsHigherTier && (chosenModel == "hydrogen" || chosenModel == "auto") {
                    notes.append("Anti-downgrade guard: blocked unauthorized '\(chosenModel)' → '\(seed.model)' (\(profile.rawValue) profile)")
                    chosenModel = seed.model
                    downgradeBlocked = true
                }
                if mode == .ask && chosenLevel == "low" && (seed.level == "medium" || seed.level == "high") {
                    let floor = seed.level ?? "medium"
                    notes.append("Anti-downgrade guard: blocked unauthorized 'low' → '\(floor)' (\(profile.rawValue) profile)")
                    chosenLevel = floor
                    downgradeBlocked = true
                }
            }

            if !availableModels.isEmpty {
                let normAvail = availableModels.map { Presets.normalizeModel($0) ?? $0.lowercased() }
                if !normAvail.contains(chosenModel) {
                    if fromBracketOverride {
                        throw PresetError.unavailableModel(requested: chosenModel, available: normAvail)
                    }
                    let fb = fallbackModel(for: chosenModel, available: normAvail)
                    notes.append("\(chosenModel) unavailable → \(fb)")
                    chosenModel = fb
                }
            }

            let finalLevel: String?
            if mode == .task {
                // CRITICAL ASK vs TASK BOUNDARY: Task mode ALWAYS omits thinking level!
                finalLevel = nil
                if let rl = reqLevelClean, !rl.isEmpty {
                    notes.append("Task mode selects model only; thinking level '\(rl)' skipped")
                }
            } else if chosenModel == "auto" {
                finalLevel = nil
            } else {
                var lvl = chosenLevel
                if let reqL = lvl, !availableLevelsByModel.isEmpty {
                    let avail = (availableLevelsByModel[chosenModel] ?? []).compactMap { Presets.normalizeLevel($0) }
                    if !avail.isEmpty && !avail.contains(reqL) {
                        if fromBracketOverride {
                            throw PresetError.unavailableLevel(requested: reqL, available: avail)
                        }
                        let fb = avail.contains("high") ? "high" : (avail.contains("medium") ? "medium" : avail[0])
                        notes.append("\(reqL) unavailable → \(fb)")
                        lvl = fb
                    }
                }
                finalLevel = lvl
            }

            tracks.append(CompiledTrack(
                roleLabel: seed.role,
                prompt: seed.prompt,
                strategy: strategy,
                mode: mode,
                model: chosenModel,
                level: finalLevel,
                keepHistory: effectiveKeepHistory,
                attachDiff: attachDiff,
                sourceRepo: resolvedSourceRepo,
                folder: explicitFolder,
                downgradeBlocked: downgradeBlocked,
                note: notes.isEmpty ? nil : notes.joined(separator: "; ")
            ))
        }

        return CompiledPlan(
            resolvedIntent: resolvedIntent,
            profile: profile,
            quotaPolicy: quotaPolicy,
            tracks: tracks,
            escalatedToSlot: escalated,
            escalationReason: escalationReason
        )
    }

    private struct Seed { var role: String?; var prompt: String; var model: String; var level: String? }

    private static func buildSeeds(
        prompt: String, explicitTasks: [String]?, intent: DispatchIntent,
        profile: RoutingProfile, mode: GeminiMode, strategy: RunStrategyKind,
        parallel: Bool?, hasFolder: Bool, idleSlotCount: Int
    ) -> [Seed] {
        let def = defaultPair(profile: profile, intent: intent)
        if let explicitTasks, !explicitTasks.isEmpty {
            return explicitTasks.enumerated().map { idx, text in
                Seed(role: strategy.usesSlot ? "Slot Track \(idx + 1)" : nil, prompt: text, model: def.model, level: def.level)
            }
        }
        // v4.1 fix: unlock parallel multi-track fan-out for BOTH Ask and isolated Slot Task modes!
        // Explicit shared `folder` remains single-track so concurrent tasks never write the same directory.
        let canExpand = !hasFolder && (parallel != false) && (mode == .ask || (strategy.usesSlot && idleSlotCount >= 2))
        let zh = containsCJK(prompt)

        if canExpand && intent == .brainstorm {
            let lenses = zh ? [
                ("① 最小成本稳妥落地派", "【视角：最小成本稳妥落地派】请以最低改动成本、最快交付与高可靠性为目标，给出直接可落地的方案。"),
                ("② 体验与架构天花板派", "【视角：体验与架构天花板派】请跳出局部约束，从体验上限与长期架构扩展性出发，给出最优解方案。"),
                ("③ 反方挑刺与避坑派", "【视角：反方挑刺与避坑派】请挑战隐含前提，集中指出潜在失败模式、隐性成本、边界陷阱与替代路线。"),
            ] : [
                ("Pragmatic MVP", "[Perspective: Pragmatic MVP] Propose the lowest-cost, fastest-to-ship, low-risk concrete solution."),
                ("Ambitious Craft", "[Perspective: Ambitious Craft] Aim for the highest-craft experience and cleanest long-term architecture."),
                ("Devil's Advocate", "[Perspective: Devil's Advocate] Challenge hidden assumptions, failure modes, and edge cases."),
            ]
            let rawSeeds: [Seed]
            switch profile {
            case .balanced: rawSeeds = lenses.map { Seed(role: $0.0, prompt: "\($0.1)\n\n\(prompt)", model: "neon", level: "high") }
            case .power: rawSeeds = zip(lenses, ["carbon", "neon", "carbon"]).map { Seed(role: $0.0.0, prompt: "\($0.0.1)\n\n\(prompt)", model: $0.1, level: "high") }
            case .fast: rawSeeds = lenses.prefix(2).map { Seed(role: $0.0, prompt: "\($0.1)\n\n\(prompt)", model: "hydrogen", level: "medium") }
            }
            return strategy.usesSlot ? Array(rawSeeds.prefix(max(1, idleSlotCount))) : rawSeeds
        }
        if canExpand && intent == .review && (profile != .fast || parallel == true) {
            let lenses = zh ? [
                ("① 逻辑、体验与业务边界盲审", "【盲审视角 1：逻辑、体验与业务边界】请独立审查核心逻辑、状态流转、交互体验与业务边界，按严重度列出具体问题与修改建议。"),
                ("② 安全、性能与隐性风险盲审", "【盲审视角 2：安全、性能与隐性风险】请独立审查安全漏洞、并发竞态、性能瓶颈、资源泄漏与回归风险，按严重度列出具体问题与修复方案。"),
            ] : [
                ("Logic, UX & Edge Cases", "[Blind Review 1: Logic, UX & Edge Cases] Audit core logic, state transitions, UX ergonomics, and boundary conditions."),
                ("Security, Performance & Hidden Risks", "[Blind Review 2: Security, Performance & Hidden Risks] Audit security flaws, concurrency races, and regressions."),
            ]
            let lvl = (profile == .fast) ? "medium" : "high"
            let rawSeeds = zip(lenses, ["carbon", "neon"]).map { Seed(role: $0.0.0, prompt: "\($0.0.1)\n\n\(prompt)", model: $0.1, level: lvl) }
            return strategy.usesSlot ? Array(rawSeeds.prefix(max(1, idleSlotCount))) : rawSeeds
        }
        return [Seed(role: nil, prompt: prompt, model: def.model, level: def.level)]
    }

    private static func defaultPair(profile: RoutingProfile, intent: DispatchIntent) -> (model: String, level: String?) {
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

    private static func fallbackModel(for target: String, available: [String]) -> String {
        let chain: [String] = (target == "carbon") ? ["neon", "auto"] : (target == "neon" ? ["carbon", "auto"] : ["auto"])
        for c in chain where available.contains(c) { return c }
        return available.first ?? target
    }

    private static func score(_ lower: String, cues: [(String, Int, Bool)]) -> Int {
        var total = 0
        for (tok, w, wb) in cues {
            if wb ? wholeWord(lower, tok) : lower.contains(tok) { total += w }
        }
        return total
    }

    private static func wholeWord(_ haystack: String, _ needle: String) -> Bool {
        var cur = haystack.startIndex
        let isWord: (Character) -> Bool = { ch in
            guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
            let v = s.value
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 95
        }
        while let r = haystack.range(of: needle, range: cur..<haystack.endIndex) {
            let lOK = (r.lowerBound == haystack.startIndex) || !isWord(haystack[haystack.index(before: r.lowerBound)])
            let rOK = (r.upperBound == haystack.endIndex) || !isWord(haystack[r.upperBound])
            if lOK && rOK { return true }
            cur = r.upperBound
        }
        return false
    }
}
