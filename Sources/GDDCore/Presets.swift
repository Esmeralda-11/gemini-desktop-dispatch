import Foundation

/// High-level routing presets mapped from `@g` / `@g2` intent words.
public enum IntentPreset: String, Codable, Sendable, CaseIterable, Equatable {
    case `default`
    case think
    case code
    case review
    case compare

    public var model: String {
        switch self {
        case .default: return "hydrogen"
        case .think: return "neon"
        case .code: return "carbon"
        case .review: return "carbon"
        case .compare: return "neon"
        }
    }

    public var level: String {
        switch self {
        case .default: return "low"
        case .think: return "high"
        case .code: return "medium"
        case .review: return "high"
        case .compare: return "medium"
        }
    }

    public var mode: GeminiMode {
        .ask
    }

    public var attachDiff: Bool {
        self == .review
    }

    public var parallel: Bool {
        self == .compare
    }
}

/// Resolution result for a requested thinking level against available levels.
public struct LevelResolution: Sendable, Equatable {
    public let chosen: String?
    public let note: String?

    public init(chosen: String?, note: String?) {
        self.chosen = chosen
        self.note = note
    }
}

/// Errors thrown by preset/model/level resolution.
public enum PresetError: Error, LocalizedError, Sendable, Equatable {
    case unknownModel(String)
    case unknownLevel(String)
    case unavailableLevel(requested: String, available: [String])
    case unavailableModel(requested: String, available: [String])

    public var errorDescription: String? {
        switch self {
        case .unknownModel(let raw):
            return "Unknown model '\(raw)'. Available aliases: auto, hydrogen (fast), neon (deep), carbon (code)."
        case .unknownLevel(let raw):
            return "Unknown thinking level '\(raw)'. Available levels: low (lo), medium (mid, standard), high (hi)."
        case .unavailableLevel(let requested, let available):
            let opts = available.isEmpty ? "none" : available.joined(separator: ", ")
            return "Thinking level '\(requested)' is unavailable for this model. Available options: \(opts)."
        case .unavailableModel(let requested, let available):
            let opts = available.isEmpty ? "none" : available.joined(separator: ", ")
            return "Model '\(requested)' is unavailable. Available options: \(opts)."
        }
    }
}

public enum Presets {
    private static let levelOrder: [String] = ["low", "medium", "high"]

    /// Normalizes model names and aliases (`fast`/`hydrogen`, `deep`/`neon`, `code`/`carbon`, `auto`).
    public static func normalizeModel(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "auto", "自动":
            return "auto"
        case "hydrogen", "fast", "4 hydrogen", "gemini-4-hydrogen", "日常帮助":
            return "hydrogen"
        case "neon", "deep", "4 neon", "gemini-4-neon", "更深入的分析":
            return "neon"
        case "carbon", "code", "4 carbon", "gemini-4-carbon", "代码和复杂工作":
            return "carbon"
        default:
            return nil
        }
    }

    /// Normalizes thinking level names and aliases (`low`/`lo`, `medium`/`mid`/`standard`, `high`/`hi`).
    public static func normalizeLevel(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "low", "lo":
            return "low"
        case "medium", "mid", "standard":
            return "medium"
        case "high", "hi":
            return "high"
        default:
            return nil
        }
    }

    /// Resolves a requested thinking level against `available` levels.
    ///
    /// - Parameters:
    ///   - requested: Requested level name or alias.
    ///   - available: Available level names reported by the driver for the target model.
    ///   - strict: When `true` (explicit user override), throws an English error listing available options.
    ///             When `false` (preset), degrades to the nearest/highest available level with a note.
    public static func resolveLevel(
        requested: String,
        available: [String],
        strict: Bool
    ) throws -> LevelResolution {
        let canonicalReq = normalizeLevel(requested) ?? requested.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizeLevel(canonicalReq) == nil {
            if strict {
                throw PresetError.unknownLevel(requested)
            }
        }

        // Normalize available options while preserving non-standard labels if present.
        let normalizedAvailable: [(canonical: String, original: String)] = available.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let canon = normalizeLevel(trimmed) ?? trimmed.lowercased()
            return (canon, canon)
        }

        if let exact = normalizedAvailable.first(where: { $0.canonical == canonicalReq }) {
            return LevelResolution(chosen: exact.original, note: nil)
        }

        if strict {
            let displayAvail = normalizedAvailable.map(\.original)
            throw PresetError.unavailableLevel(requested: canonicalReq, available: displayAvail)
        }

        guard !normalizedAvailable.isEmpty else {
            return LevelResolution(chosen: nil, note: "\(canonicalReq) unavailable → none")
        }

        let reqRank = levelOrder.firstIndex(of: canonicalReq)
        let chosen: String
        if let reqRank {
            // Pick nearest by rank; on tie, prefer highest rank.
            let ranked = normalizedAvailable.map { item -> (name: String, dist: Int, rank: Int) in
                let r = levelOrder.firstIndex(of: item.canonical) ?? -1
                let dist = r >= 0 ? abs(r - reqRank) : Int.max
                return (item.original, dist, r)
            }
            let best = ranked.min { a, b in
                if a.dist != b.dist { return a.dist < b.dist }
                return a.rank > b.rank
            }
            chosen = best?.name ?? normalizedAvailable[0].original
        } else {
            // Fallback to highest known level if requested isn't in standard order.
            let best = normalizedAvailable.max { a, b in
                (levelOrder.firstIndex(of: a.canonical) ?? -1) < (levelOrder.firstIndex(of: b.canonical) ?? -1)
            }
            chosen = best?.original ?? normalizedAvailable[0].original
        }

        return LevelResolution(chosen: chosen, note: "\(canonicalReq) unavailable → \(chosen)")
    }

    /// Resolves a requested model against `available` models when the driver reports them.
    public static func resolveModel(
        requested: String,
        available: [String],
        strict: Bool
    ) throws -> (chosen: String, note: String?) {
        let canonical = normalizeModel(requested)
        if canonical == nil {
            throw PresetError.unknownModel(requested)
        }
        let target = canonical!
        guard !available.isEmpty else {
            return (target, nil)
        }
        let normalizedAvail = available.map { normalizeModel($0) ?? $0.lowercased() }
        if normalizedAvail.contains(target) {
            return (target, nil)
        }
        if strict {
            throw PresetError.unavailableModel(requested: target, available: normalizedAvail)
        }
        let fallback = normalizedAvail.contains("auto") ? "auto" : normalizedAvail[0]
        return (fallback, "\(target) unavailable → \(fallback)")
    }

    /// Formats a display name for footers and UI summaries.
    public static func displayName(for modelOrLevel: String) -> String {
        let trimmed = modelOrLevel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst().lowercased()
    }
}
