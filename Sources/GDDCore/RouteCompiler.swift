import Foundation

public enum RoutingProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case balanced, power, fast
    public static func parse(_ raw: String) -> RoutingProfile? {
        RoutingProfile(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
    public var defaultConcurrency: Int { self == .power ? 6 : 2 }
    public var defaultDesktopModel: String { self == .fast ? "hydrogen" : "carbon" }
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
        case .unknownModel(let r): "Unknown model '\(r)'. Available: auto, hydrogen/fast, neon/deep, carbon/code."
        case .unknownLevel(let r): "Unknown level '\(r)'. Available: low/lo, medium/mid/standard, high/hi."
        case .unavailableLevel(let r, let a):
            "Level '\(r)' unavailable. Options: \(a.isEmpty ? "none" : a.joined(separator: ", "))."
        case .unavailableModel(let r, let a):
            "Model '\(r)' unavailable. Options: \(a.isEmpty ? "none" : a.joined(separator: ", "))."
        }
    }
}

public enum Presets {
    private static let modelAliases: [String: String] = [
        "auto": "auto", "自动": "auto", "hydrogen": "hydrogen", "fast": "hydrogen", "4 hydrogen": "hydrogen",
        "gemini-4-hydrogen": "hydrogen", "日常帮助": "hydrogen", "neon": "neon", "deep": "neon", "4 neon": "neon",
        "gemini-4-neon": "neon", "更深入的分析": "neon", "carbon": "carbon", "code": "carbon", "4 carbon": "carbon",
        "gemini-4-carbon": "carbon", "代码和复杂工作": "carbon",
    ]
    private static let levelAliases: [String: String] = [
        "low": "low", "lo": "low", "低": "low", "medium": "medium", "mid": "medium", "standard": "medium", "中": "medium",
        "high": "high", "hi": "high", "高": "high",
    ]
    public static func normalizeModel(_ raw: String) -> String? {
        modelAliases[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    public static func normalizeLevel(_ raw: String) -> String? {
        levelAliases[raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    public static func displayName(for value: String) -> String {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? t : t.prefix(1).uppercased() + t.dropFirst().lowercased()
    }

    public static func formatFooter(
        model: String, level: String?, elapsedSeconds: Double, mode: GeminiMode = .ask
    ) -> String {
        let l: String
        if let level, !level.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            l = displayName(for: level)
        } else {
            l = (mode == .task ? "Task" : "Auto")
        }
        let sec = String(format: "%.1f", max(0, elapsedSeconds))
        return "— Gemini · \(displayName(for: model)) · \(l) · \(sec)s · \(mode.rawValue)"
    }
}

public enum CommandParseError: Error, LocalizedError, Sendable, Equatable {
    case emptyPrompt
    case invalidOverride(String)
    case tooManyCompareTasks(Int)
    case invalidInput(String)
    public var errorDescription: String? {
        switch self {
        case .emptyPrompt: "Prompt cannot be empty."
        case .invalidOverride(let d): "Invalid @g[...]/@g2[...] override: \(d)"
        case .tooManyCompareTasks(let n): "Compare supports at most 12 items (got \(n))."
        case .invalidInput(let d): d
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
    public var fromBracketOverride: Bool = false
    public var compareTasks: [String]?
    public var diffSpec: String?

    public init(
        isStatusCommand: Bool = false, includeModels: Bool = false, cleanedPrompt: String,
        explicitIntent: DispatchIntent? = nil, bracketModel: String? = nil, bracketLevel: String? = nil,
        fromBracketOverride: Bool = false, compareTasks: [String]? = nil, diffSpec: String? = nil
    ) {
        self.isStatusCommand = isStatusCommand
        self.includeModels = includeModels
        self.cleanedPrompt = cleanedPrompt
        self.explicitIntent = explicitIntent
        self.bracketModel = bracketModel
        self.bracketLevel = bracketLevel
        self.fromBracketOverride = fromBracketOverride
        self.compareTasks = compareTasks
        self.diffSpec = diffSpec
    }
}

public enum CommandParser {
    public static func parse(_ raw: String) throws -> ParsedPrompt {
        if raw.contains("\0") { throw CommandParseError.invalidInput("Input contains illegal NUL byte.") }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard !trimmed.isEmpty else { throw CommandParseError.emptyPrompt }
        for prefix in ["@g2", "@g"] {
            if lower == prefix { throw CommandParseError.emptyPrompt }
            if lower.hasPrefix(prefix + "[") { return try parseBracket(trimmed, prefixLen: prefix.count) }
            if lower.hasPrefix(prefix), let first = trimmed.dropFirst(prefix.count).first, first.isWhitespace {
                let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { throw CommandParseError.emptyPrompt }
                return try parseBody(body)
            }
        }
        return ParsedPrompt(cleanedPrompt: trimmed)
    }

    public static func extractHumanBracketOverride(from userText: String) -> (
        allowDowngrade: Bool, model: String?, level: String?
    ) {
        guard let re = try? NSRegularExpression(pattern: #"(?i)@g2?\[([^\]]{1,40})\]"#),
            let m = re.firstMatch(in: userText, range: NSRange(userText.startIndex..<userText.endIndex, in: userText)),
            m.numberOfRanges > 1, let range = Range(m.range(at: 1), in: userText)
        else { return (false, nil, nil) }
        var mdl: String?
        var lvl: String?
        for tok in String(userText[range]).replacingOccurrences(of: ",", with: " ").split(
            whereSeparator: \.isWhitespace
        ).map(String.init) {
            if mdl == nil, let m = Presets.normalizeModel(tok) {
                mdl = m
            } else if lvl == nil, let l = Presets.normalizeLevel(tok) {
                lvl = l
            }
        }
        return (mdl == "hydrogen" || mdl == "auto" || lvl == "low", mdl, lvl)
    }

    private static func parseBracket(_ input: String, prefixLen: Int) throws -> ParsedPrompt {
        let after = input.dropFirst(prefixLen + 1)
        guard let close = after.firstIndex(of: "]") else {
            throw CommandParseError.invalidOverride("Missing closing ']' in bracket override.")
        }
        let spec = String(after[..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = String(after[after.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else { throw CommandParseError.invalidOverride("Empty bracket override.") }
        guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }
        let toks = spec.replacingOccurrences(of: ",", with: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...2).contains(toks.count) else {
            throw CommandParseError.invalidOverride("Expected [model] or [model level].")
        }
        var mdl: String?
        var lvl: String?
        if toks.count == 1 {
            if let l = Presets.normalizeLevel(toks[0]) {
                lvl = l
            } else if let m = Presets.normalizeModel(toks[0]) {
                mdl = m
            } else {
                throw CommandParseError.invalidOverride("Unknown model or level '\(toks[0])'.")
            }
        } else {
            guard let m = Presets.normalizeModel(toks[0]) else {
                throw CommandParseError.invalidOverride("Unknown model '\(toks[0])'.")
            }
            guard let l = Presets.normalizeLevel(toks[1]) else {
                throw CommandParseError.invalidOverride("Unknown level '\(toks[1])'.")
            }
            mdl = m
            lvl = l
        }
        var p = try parseBody(rest)
        p.bracketModel = mdl
        p.bracketLevel = lvl
        p.fromBracketOverride = true
        return p
    }

    private static func parseBody(_ body: String) throws -> ParsedPrompt {
        let parts = body.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        let first = (parts.first ?? "").lowercased()
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        switch first {
        case "status", "状态", "看板":
            return ParsedPrompt(
                isStatusCommand: true, includeModels: rest.lowercased().contains("model"), cleanedPrompt: body)
        case "think", "code", "build":
            guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }
            return ParsedPrompt(cleanedPrompt: rest, explicitIntent: first == "think" ? .deep : .build)
        case "review":
            let (diff, rp) = parseReviewArgs(rest)
            return ParsedPrompt(cleanedPrompt: rp, explicitIntent: .review, diffSpec: diff)
        case "compare":
            guard !rest.isEmpty else { throw CommandParseError.emptyPrompt }
            let items = try splitCompare(rest)
            return ParsedPrompt(
                cleanedPrompt: rest, explicitIntent: .brainstorm, compareTasks: items.count > 1 ? items : nil)
        default: return ParsedPrompt(cleanedPrompt: body)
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
        var out: [String] = []
        var cur = body.startIndex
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

public struct ExplicitTrackInput: Sendable, Equatable {
    public var prompt: String
    public var roleLabel: String?
    public var outputFile: String?
    public var aspectRatio: String?
    public var inputFiles: [String]?
    public var connectedApp: String?

    public init(
        prompt: String,
        roleLabel: String? = nil,
        outputFile: String? = nil,
        aspectRatio: String? = nil,
        inputFiles: [String]? = nil,
        connectedApp: String? = nil
    ) {
        self.prompt = prompt
        self.roleLabel = roleLabel
        self.outputFile = outputFile
        self.aspectRatio = aspectRatio
        self.inputFiles = inputFiles
        self.connectedApp = connectedApp
    }
}

/// Consolidated value object replacing 30 positional arguments on `RouteCompiler.compile`.
public struct RouteCompileRequest: Sendable, Equatable {
    public var prompt: String
    public var requestedIntent: DispatchIntent = .auto
    public var profile: RoutingProfile = .power
    public var explicitMode: GeminiMode?
    public var explicitModel: String?
    public var explicitLevel: String?
    public var fromBracketOverride: Bool = false
    public var bracketModel: String?
    public var bracketLevel: String?
    public var humanTurnIntent: TurnIntentRecord?
    public var parallel: Bool?
    public var explicitFolder: String?
    public var sourceRepo: String?
    public var repoDir: String?
    public var slotMode: String?
    public var hasDiff: Bool = false
    public var hasFiles: Bool = false
    public var hasBinaryFiles: Bool = false
    public var estimatedContextBytes: Int = 0
    public var hasIdleSlot: Bool = true
    public var idleSlotCount: Int?
    public var isGitRepoDir: Bool = false
    public var command: String?
    public var explicitTasks: [String]?
    public var explicitTrackInputs: [ExplicitTrackInput]?
    public var aspectRatio: String?
    public var imageInputFiles: [String]?
    public var connectedApp: String?
    public var availableModels: [String] = []
    public var availableLevelsByModel: [String: [String]] = [:]

    public init(
        prompt: String, requestedIntent: DispatchIntent = .auto, profile: RoutingProfile = .power,
        explicitMode: GeminiMode? = nil, explicitModel: String? = nil, explicitLevel: String? = nil,
        fromBracketOverride: Bool = false, bracketModel: String? = nil, bracketLevel: String? = nil,
        humanTurnIntent: TurnIntentRecord? = nil, parallel: Bool? = nil, explicitFolder: String? = nil,
        sourceRepo: String? = nil, repoDir: String? = nil, slotMode: String? = nil,
        hasDiff: Bool = false, hasFiles: Bool = false, hasBinaryFiles: Bool = false,
        estimatedContextBytes: Int = 0, hasIdleSlot: Bool = true, idleSlotCount: Int? = nil,
        isGitRepoDir: Bool = false, command: String? = nil, explicitTasks: [String]? = nil,
        explicitTrackInputs: [ExplicitTrackInput]? = nil, aspectRatio: String? = nil,
        imageInputFiles: [String]? = nil, connectedApp: String? = nil,
        availableModels: [String] = [], availableLevelsByModel: [String: [String]] = [:]
    ) {
        self.prompt = prompt
        self.requestedIntent = requestedIntent
        self.profile = profile
        self.explicitMode = explicitMode
        self.explicitModel = explicitModel
        self.explicitLevel = explicitLevel
        self.fromBracketOverride = fromBracketOverride
        self.bracketModel = bracketModel
        self.bracketLevel = bracketLevel
        self.humanTurnIntent = humanTurnIntent
        self.parallel = parallel
        self.explicitFolder = explicitFolder
        self.sourceRepo = sourceRepo
        self.repoDir = repoDir
        self.slotMode = slotMode
        self.hasDiff = hasDiff
        self.hasFiles = hasFiles
        self.hasBinaryFiles = hasBinaryFiles
        self.estimatedContextBytes = estimatedContextBytes
        self.hasIdleSlot = hasIdleSlot
        self.idleSlotCount = idleSlotCount
        self.isGitRepoDir = isGitRepoDir
        self.command = command
        self.explicitTasks = explicitTasks
        self.explicitTrackInputs = explicitTrackInputs
        self.aspectRatio = aspectRatio
        self.imageInputFiles = imageInputFiles
        self.connectedApp = connectedApp
        self.availableModels = availableModels
        self.availableLevelsByModel = availableLevelsByModel
    }
}

public struct CompiledTrack: Sendable, Equatable {
    public var roleLabel: String?
    public var prompt: String
    public var strategy: RunStrategyKind
    public var mode: GeminiMode
    public var model: String
    public var level: String?
    public var attachDiff: Bool
    public var sourceRepo: String?
    public var folder: String?
    public var downgradeBlocked: Bool
    public var note: String?
    public var outputFile: String?
    public var batchOutputDir: String?
    public var trackIndex: Int?
    public var aspectRatio: String?
    public var inputFiles: [String]?
    public var connectedApp: String?

    public init(
        roleLabel: String? = nil, prompt: String, strategy: RunStrategyKind, mode: GeminiMode,
        model: String, level: String? = nil, attachDiff: Bool, sourceRepo: String? = nil,
        folder: String? = nil, downgradeBlocked: Bool, note: String? = nil, outputFile: String? = nil,
        batchOutputDir: String? = nil, trackIndex: Int? = nil, aspectRatio: String? = nil,
        inputFiles: [String]? = nil, connectedApp: String? = nil
    ) {
        self.roleLabel = roleLabel
        self.prompt = prompt
        self.strategy = strategy
        self.mode = mode
        self.model = model
        self.level = level
        self.attachDiff = attachDiff
        self.sourceRepo = sourceRepo
        self.folder = folder
        self.downgradeBlocked = downgradeBlocked
        self.note = note
        self.outputFile = outputFile
        self.batchOutputDir = batchOutputDir
        self.trackIndex = trackIndex
        self.aspectRatio = aspectRatio
        self.inputFiles = inputFiles
        self.connectedApp = connectedApp
    }
}

public struct CompiledPlan: Sendable, Equatable {
    public var resolvedIntent: DispatchIntent
    public var profile: RoutingProfile
    public var tracks: [CompiledTrack]
    public var escalatedToSlot: Bool
    public var escalationReason: String?

    public init(
        resolvedIntent: DispatchIntent, profile: RoutingProfile, tracks: [CompiledTrack],
        escalatedToSlot: Bool, escalationReason: String? = nil
    ) {
        self.resolvedIntent = resolvedIntent
        self.profile = profile
        self.tracks = tracks
        self.escalatedToSlot = escalatedToSlot
        self.escalationReason = escalationReason
    }
}

public enum RouteCompiler {
    public static let autoSlotEscalationBytes = 16_384
    public static let maxDesktopImageTracks = 12
    private static let standaloneAtGRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[\s,，。：:\x3b；(（【])@g2?(?:\[|[\s,，。：:\x3b；)）】]|$)"#)

    public static func containsStandaloneAtG(_ text: String) -> Bool {
        standaloneAtGRegex?.firstMatch(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
    }

    public static let directHeavyCues = [
        "原型", "单页", "微场景", "插件", "重构", "全仓", "盲审", "头脑风暴", "多方案", "比稿", "长文", "页面改造", "并行做", "槽位", "可视化页", "交互稿",
        "refactor", "prototype", "brainstorm", "blind review", "scaffold",
    ]
    public static let compositeActionCues = [
        "优化", "设计", "改造", "整理", "分析", "诊断", "梳理", "制定", "规划", "开发", "实现", "审计", "重写", "制作", "生成", "对比", "评估", "审查",
        "评审", "optimize", "design", "analyze", "audit", "implement", "rewrite", "compare", "evaluate",
    ]
    public static let compositeDeliverableCues = [
        "方案", "报告", "架构", "规则", "文档", "手册", "页面", "网页", "系统", "脚本", "工作流", "清单", "代码库", "模块", "看板", "流程", "plan",
        "report", "architecture", "spec", "prd", "dashboard", "workflow", "module",
    ]
    private static let buildCues: [(String, Int, Bool)] = [
        ("改代码", 3, false), ("写代码", 3, false), ("修改代码", 3, false), ("重构", 3, false), ("实现一个", 3, false),
        ("实现功能", 3, false), ("做一个", 3, false), ("做个", 3, false), ("写一个", 2, false), ("补全代码", 3, false),
        ("搭建", 2, false), ("修bug", 3, false), ("修复bug", 3, false), ("修复", 2, false), ("开发", 2, false), ("网页", 2, false),
        ("原型", 3, false), ("单页", 3, false), ("微场景", 3, false), ("交互稿", 3, false), ("插件", 3, false), ("组件", 2, false),
        ("工作包", 3, false), ("页面改造", 3, false), ("看板", 2, false), ("网页原型", 3, false), ("edit code", 3, true),
        ("fix bug", 3, true), ("implement", 3, true), ("build", 3, true), ("refactor", 3, true), ("scaffold", 3, true),
        ("prototype", 3, true), ("webpage", 2, true),
    ]
    private static let reviewCues: [(String, Int, Bool)] = [
        ("挑刺", 3, false), ("审查", 3, false), ("评审", 3, false), ("盲审", 3, false), ("排雷", 3, false), ("找茬", 3, false),
        ("查错", 3, false), ("漏洞", 2, false), ("code review", 4, true), ("security audit", 4, true), ("review", 3, true),
        ("audit", 3, true), ("critique", 3, true),
    ]
    private static let brainstormCues: [(String, Int, Bool)] = [
        ("头脑风暴", 3, false), ("多方案", 3, false), ("几个方向", 3, false), ("几个方案", 3, false), ("选型", 3, false),
        ("对比", 3, false), ("出主意", 3, false), ("优缺点", 2, false), ("比稿", 3, false), ("brainstorm", 3, true),
        ("compare", 3, true), ("trade-off", 3, true), ("tradeoff", 3, true), ("vs", 2, true),
    ]
    private static let deepCues: [(String, Int, Bool)] = [
        ("深度分析", 3, false), ("深入分析", 3, false), ("调研", 3, false), ("报告", 3, false), ("长文", 3, false),
        ("系统梳理", 3, false), ("详细分析", 2, false), ("深度", 2, false), ("deep dive", 3, true), ("research", 3, true),
        ("report", 3, true), ("comprehensive", 2, true),
    ]

    public static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains {
            (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value)
                || (0xF900...0xFAFF).contains($0.value)
        }
    }

    public static func hasCompositeHeavyMatch(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let l = t.lowercased()
        return t.count >= (containsCJK(t) ? 20 : 40) && compositeActionCues.contains(where: l.contains)
            && compositeDeliverableCues.contains(where: l.contains)
    }

    public static func classifyIntent(
        prompt: String, hasFolder: Bool = false, hasSourceRepo: Bool = false, hasDiff: Bool = false,
        hasFiles: Bool = false
    ) -> DispatchIntent {
        if hasFolder || hasSourceRepo { return .build }
        if hasDiff { return .review }
        let t = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let l = t.lowercased()
        let b = score(l, buildCues)
        let r = score(l, reviewCues)
        let br = score(l, brainstormCues)
        let d0 = score(l, deepCues)
        let d =
            d0
            + ((b == 0
                && (t.count > 600 || (hasFiles && t.count > 300)
                    || (r == 0 && br == 0 && d0 == 0 && hasCompositeHeavyMatch(t))))
                ? 3 : 0)
        return [(.build, b), (.review, r), (.brainstorm, br), (.deep, d)].reduce((DispatchIntent.quick, 0)) {
            $1.1 > $0.1 ? $1 : $0
        }.0
    }

    public static func validateConnectedAppCompatibility(
        hasConnectedApp: Bool,
        command: String? = nil,
        hasAspectRatio: Bool = false,
        mode: GeminiMode? = nil,
        slotMode: String? = nil,
        usesTaskOrSlot: Bool = false
    ) throws {
        guard hasConnectedApp else { return }
        let lowerCmd = command?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerCmd == "image" {
            throw CommandParseError.invalidInput(
                "Parameter 'connected_app' cannot be combined with command='image' "
                    + "(Gemini.app disables Connected Apps while the Generate Image tool is active).")
        }
        if hasAspectRatio {
            throw CommandParseError.invalidInput(
                "Parameter 'connected_app' cannot be combined with 'aspect_ratio' "
                    + "(Gemini.app disables Connected Apps while the Generate Image tool is active).")
        }
        let lowerSlot = slotMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if usesTaskOrSlot || mode == .task || lowerSlot == "git" || lowerSlot == "pack" {
            throw CommandParseError.invalidInput(
                "Parameter 'connected_app' is only supported in desktop Ask mode, not Task/slot runs.")
        }
    }

    public static func compile(
        prompt: String, requestedIntent: DispatchIntent = .auto, profile: RoutingProfile = .power,
        explicitMode: GeminiMode? = nil, explicitModel: String? = nil, explicitLevel: String? = nil,
        fromBracketOverride: Bool = false, bracketModel: String? = nil, bracketLevel: String? = nil,
        humanTurnIntent: TurnIntentRecord? = nil, parallel: Bool? = nil, explicitFolder: String? = nil,
        sourceRepo: String? = nil, repoDir: String? = nil, slotMode: String? = nil, hasDiff: Bool = false,
        hasFiles: Bool = false, hasBinaryFiles: Bool = false, estimatedContextBytes: Int = 0,
        hasIdleSlot: Bool = true, idleSlotCount: Int? = nil, isGitRepoDir: Bool = false,
        command: String? = nil, explicitTasks: [String]? = nil,
        explicitTrackInputs: [ExplicitTrackInput]? = nil, aspectRatio: String? = nil,
        imageInputFiles: [String]? = nil, connectedApp: String? = nil,
        availableModels: [String] = [], availableLevelsByModel: [String: [String]] = [:]
    ) throws -> CompiledPlan {
        try compile(
            RouteCompileRequest(
                prompt: prompt, requestedIntent: requestedIntent, profile: profile,
                explicitMode: explicitMode, explicitModel: explicitModel, explicitLevel: explicitLevel,
                fromBracketOverride: fromBracketOverride, bracketModel: bracketModel,
                bracketLevel: bracketLevel, humanTurnIntent: humanTurnIntent, parallel: parallel,
                explicitFolder: explicitFolder, sourceRepo: sourceRepo, repoDir: repoDir,
                slotMode: slotMode, hasDiff: hasDiff, hasFiles: hasFiles, hasBinaryFiles: hasBinaryFiles,
                estimatedContextBytes: estimatedContextBytes, hasIdleSlot: hasIdleSlot,
                idleSlotCount: idleSlotCount, isGitRepoDir: isGitRepoDir, command: command,
                explicitTasks: explicitTasks, explicitTrackInputs: explicitTrackInputs,
                aspectRatio: aspectRatio, imageInputFiles: imageInputFiles, connectedApp: connectedApp,
                availableModels: availableModels, availableLevelsByModel: availableLevelsByModel))
    }

    public static func compile(_ req: RouteCompileRequest) throws -> CompiledPlan {
        let trimmedPrompt = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTopApp = try req.connectedApp.map(Security.validateConnectedAppName)
        let cleanedTrackInputs = try req.explicitTrackInputs?.compactMap { spec -> ExplicitTrackInput? in
            let p = spec.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { return nil }
            let normTrackApp = try spec.connectedApp.map(Security.validateConnectedAppName)
            return ExplicitTrackInput(
                prompt: p, roleLabel: spec.roleLabel, outputFile: spec.outputFile,
                aspectRatio: spec.aspectRatio, inputFiles: spec.inputFiles, connectedApp: normTrackApp)
        }
        let cleanedTasks: [String]? =
            if let inputs = cleanedTrackInputs, !inputs.isEmpty {
                inputs.map(\.prompt)
            } else {
                req.explicitTasks?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
        let sample = trimmedPrompt.isEmpty ? (cleanedTasks?.joined(separator: "\n") ?? "") : trimmedPrompt
        let lowerCmd = req.command?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedIntent = resolveIntent(for: req, sample: sample, lowerCmd: lowerCmd)
        let effIdle = req.idleSlotCount ?? (req.hasIdleSlot ? WorkspaceEngine.defaultSlotCount : 0)

        let hasReferenceImages =
            !(req.imageInputFiles?.isEmpty ?? true)
            || (cleanedTrackInputs?.contains(where: { !($0.inputFiles?.isEmpty ?? true) }) ?? false)
        let hasConnectedApp =
            normalizedTopApp != nil
            || (cleanedTrackInputs?.contains(where: { $0.connectedApp != nil }) ?? false)
        let hasAspectRatio =
            !(req.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || (cleanedTrackInputs?.contains(where: {
                !($0.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            }) ?? false)

        try validateConnectedAppCompatibility(
            hasConnectedApp: hasConnectedApp, command: lowerCmd, hasAspectRatio: hasAspectRatio,
            mode: req.explicitMode, slotMode: req.slotMode,
            usesTaskOrSlot: req.explicitFolder != nil || req.sourceRepo != nil)

        let routing = try resolveStrategyAndEscalation(
            req: req, resolvedIntent: resolvedIntent, lowerCmd: lowerCmd,
            cleanedTasksCount: cleanedTasks?.count, hasReferenceImages: hasReferenceImages,
            hasConnectedApp: hasConnectedApp)

        try validateConnectedAppCompatibility(
            hasConnectedApp: hasConnectedApp, mode: req.explicitMode,
            usesTaskOrSlot: routing.strategy.usesSlot || req.explicitFolder != nil)

        if hasReferenceImages && routing.strategy != .askImage
            && (routing.strategy.usesSlot || req.explicitFolder != nil || req.explicitMode == .task)
        {
            throw CommandParseError.invalidInput(
                "Reference images ('input_files') cannot be combined with Task/slot execution; "
                    + "use 'files' for zero-copy binary slot staging.")
        }

        let mode: GeminiMode =
            (routing.strategy.usesSlot || req.explicitFolder != nil || req.explicitMode == .task) ? .task : .ask
        let reqModel = req.explicitModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reqLevel = req.explicitLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normAvail = req.availableModels.map { Presets.normalizeModel($0) ?? $0.lowercased() }
        if let rm = reqModel, !rm.isEmpty, Presets.normalizeModel(rm) == nil,
            normAvail.isEmpty || !normAvail.contains(rm.lowercased())
        {
            throw PresetError.unknownModel(rm)
        }
        if let rl = reqLevel, !rl.isEmpty, Presets.normalizeLevel(rl) == nil { throw PresetError.unknownLevel(rl) }

        let seeds = buildSeeds(
            prompt: trimmedPrompt, explicitTasks: (cleanedTasks?.isEmpty == false) ? cleanedTasks : nil,
            intent: resolvedIntent, profile: req.profile, mode: mode, strategy: routing.strategy,
            parallel: hasConnectedApp ? false : req.parallel,
            hasFolder: req.explicitFolder != nil, idleSlotCount: effIdle)
        let overrides = resolveDowngradeOverrides(for: req, reqModel: reqModel, reqLevel: reqLevel)
        let attachDiff = req.hasDiff || resolvedIntent == .review

        let tracks = try seeds.enumerated().map { (idx, seed) -> CompiledTrack in
            let trackSpec = (cleanedTrackInputs != nil && idx < (cleanedTrackInputs?.count ?? 0))
                ? cleanedTrackInputs?[idx] : nil
            return try compileSingleTrack(
                idx: idx, seed: seed, trackSpec: trackSpec, req: req, mode: mode,
                strategy: routing.strategy, resolvedSourceRepo: routing.sourceRepo,
                attachDiff: attachDiff, reqModel: reqModel, reqLevel: reqLevel,
                normAvail: normAvail, normalizedTopApp: normalizedTopApp, overrides: overrides)
        }
        return CompiledPlan(
            resolvedIntent: resolvedIntent, profile: req.profile, tracks: tracks,
            escalatedToSlot: routing.escalated, escalationReason: routing.escalationReason)
    }

    private struct StrategyResolution {
        var strategy: RunStrategyKind
        var sourceRepo: String?
        var escalated: Bool
        var escalationReason: String?
    }

    private struct DowngradeOverrides {
        var effBM: String?
        var effBL: String?
        var allowModelDowngrade: Bool
        var allowLevelDowngrade: Bool
    }

    private static func resolveIntent(
        for req: RouteCompileRequest, sample: String, lowerCmd: String?
    ) -> DispatchIntent {
        if req.requestedIntent != .auto { return req.requestedIntent }
        if lowerCmd == "image" { return .quick }
        if !req.hasDiff && (req.explicitFolder != nil || req.sourceRepo != nil) { return .build }
        return classifyIntent(
            prompt: sample, hasFolder: req.explicitFolder != nil,
            hasSourceRepo: req.sourceRepo != nil, hasDiff: req.hasDiff, hasFiles: req.hasFiles)
    }

    private static func resolveStrategyAndEscalation(
        req: RouteCompileRequest, resolvedIntent: DispatchIntent, lowerCmd: String?,
        cleanedTasksCount: Int?, hasReferenceImages: Bool, hasConnectedApp: Bool
    ) throws -> StrategyResolution {
        let useGit = req.repoDir != nil && req.isGitRepoDir
        var out = StrategyResolution(
            strategy: .ask, sourceRepo: req.sourceRepo, escalated: false, escalationReason: nil)

        if lowerCmd == "image" {
            let requestedCount = max(1, cleanedTasksCount ?? 1)
            if requestedCount > maxDesktopImageTracks {
                throw CommandParseError.invalidInput(
                    "Desktop image generation supports at most \(maxDesktopImageTracks) tracks per batch "
                        + "(got \(requestedCount); up to 6 run concurrently and the rest queue FIFO).")
            }
            out.strategy = .askImage
        } else if let sm = req.slotMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            ["none", "git", "pack"].contains(sm)
        {
            if (sm == "pack" || sm == "none") && req.sourceRepo != nil {
                throw CommandParseError.invalidInput(
                    "Parameter 'source_repo' requires slot_mode='git' (got slot_mode='\(sm)').")
            }
            if sm == "pack" && req.repoDir != nil && !req.hasDiff && !req.hasFiles {
                throw CommandParseError.invalidInput(
                    "slot_mode='pack' with 'repo' requires 'files' or 'diff' "
                        + "(use slot_mode='git' with 'source_repo' for full-repo access).")
            }
            out.strategy = sm == "none" ? .ask : (sm == "git" ? .slotGit : .slotPack)
            if out.strategy == .slotGit && out.sourceRepo == nil { out.sourceRepo = req.repoDir }
        } else if out.sourceRepo != nil {
            out.strategy = .slotGit
        } else if req.explicitFolder == nil {
            if resolvedIntent == .build && req.explicitMode != .ask && !hasReferenceImages && !hasConnectedApp {
                out.strategy = useGit ? .slotGit : .slotPack
                out.sourceRepo = useGit ? req.repoDir : nil
                out.escalated = true
                out.escalationReason =
                    useGit
                    ? "build intent auto-routed to isolated git slot"
                    : "build intent auto-routed to File Bus workpack slot"
            } else if req.explicitMode == .task {
                out.strategy = useGit ? .slotGit : .slotPack
                out.sourceRepo = useGit ? req.repoDir : nil
                out.escalated = true
                out.escalationReason = "task mode auto-routed to isolated slot"
            } else if req.explicitMode != .ask && !hasReferenceImages && !hasConnectedApp
                && req.estimatedContextBytes > autoSlotEscalationBytes && (req.repoDir != nil || req.hasFiles)
            {
                out.strategy = useGit ? .slotReadOnly : .slotPack
                out.sourceRepo = useGit ? req.repoDir : nil
                out.escalated = true
                out.escalationReason =
                    "context \(req.estimatedContextBytes / 1024)KB > \(autoSlotEscalationBytes / 1024)KB "
                    + "auto-escalated to zero-truncation File Bus slot"
            }
        }

        // Full-slot binary fallback fix: never degrade binary files into `.ask` (packSmallContext rejects binaries).
        if req.hasBinaryFiles && out.strategy == .ask {
            out.strategy = .slotPack
            out.escalated = true
            out.escalationReason = "binary input files routed to File Bus slot (zero-copy staging)"
        }
        return out
    }

    private static func resolveDowngradeOverrides(
        for req: RouteCompileRequest, reqModel: String?, reqLevel: String?
    ) -> DowngradeOverrides {
        let bm = req.bracketModel.flatMap(Presets.normalizeModel)
        let bl = req.bracketLevel.flatMap(Presets.normalizeLevel)
        let ex = CommandParser.extractHumanBracketOverride(from: req.prompt)
        let effBM: String?
        let effBL: String?
        if bm != nil || bl != nil {
            effBM = bm
            effBL = bl
        } else if req.fromBracketOverride {
            effBM = (ex.model != nil || ex.level != nil) ? ex.model : reqModel.flatMap(Presets.normalizeModel)
            effBL = (ex.model != nil || ex.level != nil) ? ex.level : reqLevel.flatMap(Presets.normalizeLevel)
        } else {
            effBM = nil
            effBL = nil
        }
        let hm = req.humanTurnIntent?.explicitModel.flatMap(Presets.normalizeModel)
        let hl = req.humanTurnIntent?.explicitLevel.flatMap(Presets.normalizeLevel)
        let allowModel: Bool
        let allowLevel: Bool
        if let hti = req.humanTurnIntent {
            if hti.allowDowngrade {
                allowModel = (hm == nil && hl == nil) ? true : (hm == "hydrogen" || hm == "auto")
                allowLevel = (hm == nil && hl == nil) ? true : (hl == "low")
            } else {
                allowModel = false
                allowLevel = false
            }
        } else if req.fromBracketOverride {
            allowModel = (effBM == "hydrogen" || effBM == "auto")
            allowLevel = (effBL == "low")
        } else {
            allowModel = false
            allowLevel = false
        }
        return DowngradeOverrides(
            effBM: effBM, effBL: effBL,
            allowModelDowngrade: allowModel, allowLevelDowngrade: allowLevel)
    }

    private static func compileSingleTrack(
        idx: Int, seed: Seed, trackSpec: ExplicitTrackInput?, req: RouteCompileRequest,
        mode: GeminiMode, strategy: RunStrategyKind, resolvedSourceRepo: String?, attachDiff: Bool,
        reqModel: String?, reqLevel: String?, normAvail: [String], normalizedTopApp: String?,
        overrides: DowngradeOverrides
    ) throws -> CompiledTrack {
        var notes: [String] = []
        var downgradeBlocked = false
        var chosenModel: String =
            if let rm = reqModel, !rm.isEmpty {
                Presets.normalizeModel(rm) ?? rm.lowercased()
            } else {
                seed.model
            }
        var chosenLevel: String? =
            if let rl = reqLevel, !rl.isEmpty {
                Presets.normalizeLevel(rl) ?? rl.lowercased()
            } else {
                seed.level
            }
        if req.profile != .fast {
            if !overrides.allowModelDowngrade && ["carbon", "neon"].contains(seed.model)
                && ["hydrogen", "auto"].contains(chosenModel)
            {
                notes.append(
                    "Anti-downgrade guard: blocked unauthorized '\(chosenModel)' → '\(seed.model)' "
                        + "(\(req.profile.rawValue) profile)")
                chosenModel = seed.model
                downgradeBlocked = true
            }
            if !overrides.allowLevelDowngrade && mode == .ask && chosenLevel == "low"
                && ["medium", "high"].contains(seed.level)
            {
                let floor = seed.level ?? "medium"
                notes.append(
                    "Anti-downgrade guard: blocked unauthorized 'low' → '\(floor)' "
                        + "(\(req.profile.rawValue) profile)")
                chosenLevel = floor
                downgradeBlocked = true
            }
        }
        if !normAvail.isEmpty && !normAvail.contains(chosenModel) {
            if req.fromBracketOverride && overrides.effBM != nil {
                throw PresetError.unavailableModel(requested: chosenModel, available: normAvail)
            }
            let candidates =
                chosenModel == "carbon"
                ? ["neon", "auto"] : (chosenModel == "neon" ? ["carbon", "auto"] : ["auto"])
            let fb = candidates.first(where: normAvail.contains) ?? normAvail.first ?? chosenModel
            notes.append("\(chosenModel) unavailable → \(fb)")
            chosenModel = fb
        }
        let finalLevel: String?
        if mode == .task {
            finalLevel = nil
            if let rl = reqLevel, !rl.isEmpty {
                notes.append("Task mode selects model only (thinking level '\(rl)' skipped)")
            }
        } else if chosenModel == "auto" {
            finalLevel = nil
        } else if let reqL = chosenLevel, !req.availableLevelsByModel.isEmpty {
            let avail = (req.availableLevelsByModel[chosenModel] ?? []).compactMap(Presets.normalizeLevel)
            if !avail.isEmpty && !avail.contains(reqL) {
                if req.fromBracketOverride && overrides.effBL != nil {
                    throw PresetError.unavailableLevel(requested: reqL, available: avail)
                }
                let fb = avail.contains("high") ? "high" : (avail.contains("medium") ? "medium" : avail[0])
                notes.append("\(reqL) unavailable → \(fb)")
                finalLevel = fb
            } else {
                finalLevel = reqL
            }
        } else {
            finalLevel = chosenLevel
        }
        return CompiledTrack(
            roleLabel: trackSpec?.roleLabel ?? seed.role,
            prompt: seed.prompt,
            strategy: strategy,
            mode: mode,
            model: chosenModel,
            level: finalLevel,
            attachDiff: attachDiff,
            sourceRepo: resolvedSourceRepo,
            folder: req.explicitFolder,
            downgradeBlocked: downgradeBlocked,
            note: notes.isEmpty ? nil : notes.joined(separator: ", "),
            outputFile: trackSpec?.outputFile,
            trackIndex: idx + 1,
            aspectRatio: trackSpec?.aspectRatio ?? req.aspectRatio,
            inputFiles: trackSpec?.inputFiles ?? req.imageInputFiles,
            connectedApp: trackSpec?.connectedApp ?? normalizedTopApp)
    }

    private typealias Seed = (role: String?, prompt: String, model: String, level: String?)
    private static func buildSeeds(
        prompt: String, explicitTasks: [String]?, intent: DispatchIntent, profile: RoutingProfile,
        mode: GeminiMode, strategy: RunStrategyKind, parallel: Bool?, hasFolder: Bool, idleSlotCount: Int
    ) -> [Seed] {
        let def = defaultPair(profile: profile, intent: intent)
        if let explicitTasks, !explicitTasks.isEmpty {
            return explicitTasks.enumerated().map {
                (strategy.usesSlot ? "Slot Track \($0.offset + 1)" : nil, $0.element, def.model, def.level)
            }
        }
        let canExpand =
            strategy != .askImage && !hasFolder && (parallel == true)
            && (mode == .ask || (strategy.usesSlot && idleSlotCount >= 2))
        let zh = containsCJK(prompt)
        if canExpand && intent == .brainstorm {
            let lenses =
                zh
                ? [
                    ("① 最小成本稳妥落地派", "【视角：最小成本稳妥落地派】请以最低改动成本、最快交付与高可靠性为目标，给出直接可落地的方案。"),
                    ("② 体验与架构天花板派", "【视角：体验与架构天花板派】请跳出局部约束，从体验上限与长期架构扩展性出发，给出最优解方案。"),
                    ("③ 反方挑刺与避坑派", "【视角：反方挑刺与避坑派】请挑战隐含前提，集中指出潜在失败模式、隐性成本、边界陷阱与替代路线。"),
                ]
                : [
                    (
                        "Pragmatic MVP",
                        "[Perspective: Pragmatic MVP] Propose the lowest-cost, "
                            + "fastest-to-ship, low-risk concrete solution."
                    ),
                    (
                        "Ambitious Craft",
                        "[Perspective: Ambitious Craft] Aim for the highest-craft experience "
                            + "and cleanest long-term architecture."
                    ),
                    (
                        "Devil's Advocate",
                        "[Perspective: Devil's Advocate] Challenge hidden assumptions, failure modes, and edge cases."
                    ),
                ]
            let models =
                profile == .power
                ? ["carbon", "neon", "carbon"]
                : (profile == .balanced ? ["neon", "neon", "neon"] : ["hydrogen", "hydrogen"])
            let raw: [Seed] = zip(lenses, models).map {
                ($0.0.0, "\($0.0.1)\n\n\(prompt)", $0.1, profile == .fast ? "medium" : "high")
            }
            return strategy.usesSlot ? Array(raw.prefix(max(1, idleSlotCount))) : raw
        }
        if canExpand && intent == .review && (profile != .fast || parallel == true) {
            let lenses =
                zh
                ? [
                    ("① 逻辑、体验与业务边界盲审", "【盲审视角 1：逻辑、体验与业务边界】请独立审查核心逻辑、状态流转、交互体验与业务边界，按严重度列出具体问题与修改建议。"),
                    ("② 安全、性能与隐性风险盲审", "【盲审视角 2：安全、性能与隐性风险】请独立审查安全漏洞、并发竞态、性能瓶颈、资源泄漏与回归风险，按严重度列出具体问题与修复方案。"),
                ]
                : [
                    (
                        "Logic, UX & Edge Cases",
                        "[Blind Review 1: Logic, UX & Edge Cases] Audit core logic, "
                            + "state transitions, UX ergonomics, and boundary conditions."
                    ),
                    (
                        "Security, Performance & Hidden Risks",
                        "[Blind Review 2: Security, Performance & Hidden Risks] "
                            + "Audit security flaws, concurrency races, and regressions."
                    ),
                ]
            let raw: [Seed] = zip(lenses, ["carbon", "neon"]).map {
                ($0.0.0, "\($0.0.1)\n\n\(prompt)", $0.1, profile == .fast ? "medium" : "high")
            }
            return strategy.usesSlot ? Array(raw.prefix(max(1, idleSlotCount))) : raw
        }
        return [(nil, prompt, def.model, def.level)]
    }

    private static func defaultPair(profile: RoutingProfile, intent: DispatchIntent) -> (model: String, level: String?)
    {
        switch (profile, intent) {
        case (.balanced, .quick), (.balanced, .auto): ("hydrogen", "medium")
        case (.balanced, .deep), (.balanced, .brainstorm), (.power, .deep): ("neon", "high")
        case (.balanced, .review), (.power, .brainstorm), (.power, .review): ("carbon", "high")
        case (.balanced, .build), (.power, .build): ("carbon", nil)
        case (.power, .quick), (.power, .auto): ("carbon", "medium")
        case (.fast, .quick), (.fast, .auto): ("hydrogen", "low")
        case (.fast, .deep), (.fast, .brainstorm): ("hydrogen", "medium")
        case (.fast, .review): ("carbon", "medium")
        case (.fast, .build): ("hydrogen", nil)
        }
    }

    private static func score(_ lower: String, _ cues: [(String, Int, Bool)]) -> Int {
        cues.reduce(0) { $0 + (($1.2 ? wholeWord(lower, $1.0) : lower.contains($1.0)) ? $1.1 : 0) }
    }

    private static func wholeWord(_ haystack: String, _ needle: String) -> Bool {
        func isW(_ ch: Character) -> Bool {
            guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else {
                return false
            }
            let v = scalar.value
            return (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) || v == 95
        }
        var cur = haystack.startIndex
        while let r = haystack.range(of: needle, range: cur..<haystack.endIndex) {
            if (r.lowerBound == haystack.startIndex || !isW(haystack[haystack.index(before: r.lowerBound)]))
                && (r.upperBound == haystack.endIndex || !isW(haystack[r.upperBound]))
            {
                return true
            }
            cur = r.upperBound
        }
        return false
    }
}
