import Foundation

/// Parsed representation of an `@g ...` / `@g2 ...` invocation or plain prompt.
public enum ParsedCommand: Sendable, Equatable {
    case status(includeModels: Bool)
    case ask(ParsedAsk)
}

public struct ParsedAsk: Sendable, Equatable {
    public let preset: IntentPreset
    public let model: String
    public let level: String?
    public let strictModel: Bool
    public let strictLevel: Bool
    public let hasExplicitIntent: Bool
    public let prompt: String
    public let tasks: [String]
    public let diff: String?

    public init(
        preset: IntentPreset,
        model: String,
        level: String?,
        strictModel: Bool,
        strictLevel: Bool,
        hasExplicitIntent: Bool = false,
        prompt: String,
        tasks: [String],
        diff: String? = nil
    ) {
        self.preset = preset
        self.model = model
        self.level = level
        self.strictModel = strictModel
        self.strictLevel = strictLevel
        self.hasExplicitIntent = hasExplicitIntent
        self.prompt = prompt
        self.tasks = tasks
        self.diff = diff
    }
}

public enum CommandParseError: Error, LocalizedError, Sendable, Equatable {
    case emptyPrompt
    case invalidOverride(String)
    case tooManyCompareTasks(Int)
    case invalidInput(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPrompt:
            return "Prompt cannot be empty. Example: @g what is a mutex? or @g2 what is a mutex?"
        case .invalidOverride(let detail):
            return "Invalid @g[...]/@g2[...] override: \(detail)"
        case .tooManyCompareTasks(let count):
            return "Compare supports at most 4 items (got \(count))."
        case .invalidInput(let detail):
            return detail
        }
    }
}

public enum CommandParser {
    public static let maxCompareTasks = 4
    private static let defaultReviewPrompt = "Review the changes for bugs, edge cases, security issues, and regressions."

    /// Parses `@g ...` or `@g2 ...` commands (or plain prompts) into `ParsedCommand`.
    ///
    /// Rules:
    /// - Accepts both `@g` and `@g2` prefixes (case-insensitive), when followed by `[` or whitespace.
    /// - `@g[model level] <prompt>` / `@g2[model level] <prompt>` (or `[model]` / `[level]`): explicit strict override.
    /// - `@g <firstWord> ...` / `@g2 <firstWord> ...`: recognizes only the 1st word (`think`, `code`, `review`, `compare`, `status`).
    ///   Anything else (e.g. `@g fast food near me`) stays `.default` with `hasExplicitIntent = false` and full prompt intact.
    /// - `@g compare A vs B ...`: splits on `vs` / `versus` up to 4 tasks.
    /// - Words like `@github` or `@google` are NOT matched as triggers and pass through as plain text.
    public static func parse(_ rawInput: String) throws -> ParsedCommand {
        if rawInput.contains("\0") {
            throw CommandParseError.invalidInput("Input contains illegal NUL byte.")
        }

        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CommandParseError.emptyPrompt
        }

        let lower = trimmed.lowercased()

        // Match `@g2` before `@g` so `@g2` isn't partially matched as `@g` + `2`.
        for prefix in ["@g2", "@g"] {
            if lower == prefix {
                throw CommandParseError.emptyPrompt
            }
            if lower.hasPrefix(prefix + "[") {
                return try parseBracketOverride(trimmed, prefixLength: prefix.count)
            }
            if lower.hasPrefix(prefix) {
                let afterPrefix = trimmed.dropFirst(prefix.count)
                if let firstChar = afterPrefix.first, firstChar.isWhitespace {
                    let body = String(afterPrefix).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else {
                        throw CommandParseError.emptyPrompt
                    }
                    return try parseIntentBody(body)
                }
            }
        }

        // Plain text without `@g` / `@g2` prefix -> default preset with `hasExplicitIntent = false`.
        return .ask(
            ParsedAsk(
                preset: .default,
                model: IntentPreset.default.model,
                level: IntentPreset.default.level,
                strictModel: false,
                strictLevel: false,
                hasExplicitIntent: false,
                prompt: trimmed,
                tasks: [trimmed],
                diff: nil
            )
        )
    }

    private static func parseBracketOverride(_ input: String, prefixLength: Int) throws -> ParsedCommand {
        // Starts with `@g[` (prefixLength == 2) or `@g2[` (prefixLength == 3)
        let afterOpen = input.dropFirst(prefixLength + 1)
        guard let closeIdx = afterOpen.firstIndex(of: "]") else {
            throw CommandParseError.invalidOverride("Missing closing ']' in bracket override.")
        }

        let spec = String(afterOpen[..<closeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = String(afterOpen[afterOpen.index(after: closeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else {
            throw CommandParseError.invalidOverride("Empty bracket override. Example: @g[neon high] <prompt>")
        }
        guard !rest.isEmpty else {
            throw CommandParseError.emptyPrompt
        }

        let tokens = spec
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        guard (1...2).contains(tokens.count) else {
            throw CommandParseError.invalidOverride("Expected [model] or [model level], got '[\(spec)]'.")
        }

        var chosenModel = IntentPreset.default.model
        var chosenLevel: String? = nil
        var strictModel = false
        var strictLevel = false

        if tokens.count == 1 {
            if let lvl = Presets.normalizeLevel(tokens[0]) {
                chosenLevel = lvl
                strictLevel = true
            } else if let mdl = Presets.normalizeModel(tokens[0]) {
                chosenModel = mdl
                strictModel = true
            } else {
                throw CommandParseError.invalidOverride(
                    "Unknown model or level '\(tokens[0])'. Valid models: auto, hydrogen/fast, neon/deep, carbon/code. Valid levels: low/lo, medium/mid/standard, high/hi."
                )
            }
        } else {
            guard let mdl = Presets.normalizeModel(tokens[0]) else {
                throw CommandParseError.invalidOverride(
                    "Unknown model '\(tokens[0])'. Valid models: auto, hydrogen/fast, neon/deep, carbon/code."
                )
            }
            guard let lvl = Presets.normalizeLevel(tokens[1]) else {
                throw CommandParseError.invalidOverride(
                    "Unknown thinking level '\(tokens[1])'. Valid levels: low/lo, medium/mid/standard, high/hi."
                )
            }
            chosenModel = mdl
            chosenLevel = lvl
            strictModel = true
            strictLevel = true
        }

        return .ask(
            ParsedAsk(
                preset: .default,
                model: chosenModel,
                level: chosenLevel,
                strictModel: strictModel,
                strictLevel: strictLevel,
                hasExplicitIntent: false,
                prompt: rest,
                tasks: [rest],
                diff: nil
            )
        )
    }

    private static func parseIntentBody(_ body: String) throws -> ParsedCommand {
        let (firstWordRaw, remainder) = splitFirstWord(body)
        let firstWord = firstWordRaw.lowercased()

        switch firstWord {
        case "status":
            let remLower = remainder.lowercased()
            let includeModels = remLower.contains("--models") || remLower.contains("models")
            return .status(includeModels: includeModels)

        case "think":
            guard !remainder.isEmpty else { throw CommandParseError.emptyPrompt }
            return .ask(
                ParsedAsk(
                    preset: .think,
                    model: IntentPreset.think.model,
                    level: IntentPreset.think.level,
                    strictModel: false,
                    strictLevel: false,
                    hasExplicitIntent: true,
                    prompt: remainder,
                    tasks: [remainder],
                    diff: nil
                )
            )

        case "code":
            guard !remainder.isEmpty else { throw CommandParseError.emptyPrompt }
            return .ask(
                ParsedAsk(
                    preset: .code,
                    model: IntentPreset.code.model,
                    level: IntentPreset.code.level,
                    strictModel: false,
                    strictLevel: false,
                    hasExplicitIntent: true,
                    prompt: remainder,
                    tasks: [remainder],
                    diff: nil
                )
            )

        case "review":
            let (diffSpec, reviewPrompt) = parseReviewArgs(remainder)
            return .ask(
                ParsedAsk(
                    preset: .review,
                    model: IntentPreset.review.model,
                    level: IntentPreset.review.level,
                    strictModel: false,
                    strictLevel: false,
                    hasExplicitIntent: true,
                    prompt: reviewPrompt,
                    tasks: [reviewPrompt],
                    diff: diffSpec
                )
            )

        case "compare":
            guard !remainder.isEmpty else { throw CommandParseError.emptyPrompt }
            let tasks = try splitCompareTasks(remainder)
            let combined = tasks.joined(separator: " vs ")
            return .ask(
                ParsedAsk(
                    preset: .compare,
                    model: IntentPreset.compare.model,
                    level: IntentPreset.compare.level,
                    strictModel: false,
                    strictLevel: false,
                    hasExplicitIntent: true,
                    prompt: combined,
                    tasks: tasks,
                    diff: nil
                )
            )

        default:
            // Anything else (e.g., "@g fast food near me") stays default with full prompt.
            return .ask(
                ParsedAsk(
                    preset: .default,
                    model: IntentPreset.default.model,
                    level: IntentPreset.default.level,
                    strictModel: false,
                    strictLevel: false,
                    hasExplicitIntent: false,
                    prompt: body,
                    tasks: [body],
                    diff: nil
                )
            )
        }
    }

    private static func splitFirstWord(_ text: String) -> (String, String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let wsIdx = trimmed.firstIndex(where: \.isWhitespace) else {
            return (trimmed, "")
        }
        let first = String(trimmed[..<wsIdx])
        let rest = String(trimmed[wsIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (first, rest)
    }

    private static func parseReviewArgs(_ remainder: String) -> (diff: String, prompt: String) {
        if remainder.isEmpty {
            return ("working", defaultReviewPrompt)
        }
        let (first, rest) = splitFirstWord(remainder)
        let firstLower = first.lowercased()
        if firstLower == "staged" || firstLower == "cached" {
            return ("staged", rest.isEmpty ? defaultReviewPrompt : rest)
        }
        if firstLower == "working" || firstLower == "worktree" {
            return ("working", rest.isEmpty ? defaultReviewPrompt : rest)
        }
        if looksLikeGitRefOrRange(first) {
            return (first, rest.isEmpty ? defaultReviewPrompt : rest)
        }
        return ("working", remainder)
    }

    private static func looksLikeGitRefOrRange(_ token: String) -> Bool {
        if token.contains("..") {
            return Security.isValidGitRef(token)
        }
        if token.uppercased().hasPrefix("HEAD") {
            return Security.isValidGitRef(token)
        }
        return false
    }

    private static func splitCompareTasks(_ body: String) throws -> [String] {
        // Split case-insensitively on standalone `vs`, `vs.`, or `versus`
        let pattern = #"(?i)\s+(?:vs\.?|versus)\s+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return [body]
        }
        let nsRange = NSRange(body.startIndex..<body.endIndex, in: body)
        let matches = regex.matches(in: body, range: nsRange)
        if matches.isEmpty {
            return [body]
        }

        var parts: [String] = []
        var cursor = body.startIndex
        for m in matches {
            guard let r = Range(m.range, in: body) else { continue }
            let segment = String(body[cursor..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty {
                parts.append(segment)
            }
            cursor = r.upperBound
        }
        let tail = String(body[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            parts.append(tail)
        }

        if parts.isEmpty {
            throw CommandParseError.emptyPrompt
        }
        if parts.count > maxCompareTasks {
            throw CommandParseError.tooManyCompareTasks(parts.count)
        }
        return parts
    }
}
