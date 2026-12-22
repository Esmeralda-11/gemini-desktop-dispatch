import Foundation

extension StringProtocol {
    public var trimmed: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var nonEmptyTrimmed: String? {
        let clean = trimmed
        return clean.isEmpty ? nil : clean
    }

    public var lowerTrimmed: String {
        trimmed.lowercased()
    }

    public var trimmedLower: String { lowerTrimmed }
    public var trimmedNonEmpty: String? { nonEmptyTrimmed }

    public var expandedTildePath: String {
        NSString(string: String(self)).expandingTildeInPath
    }

    public var fileURL: URL { URL(fileURLWithPath: String(self)) }
    public var dirURL: URL { URL(fileURLWithPath: String(self), isDirectory: true) }

    public var fnv1a64Hex: String {
        let hash = utf8.reduce(14_695_981_039_346_656_037 as UInt64) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return String(format: "%016llx", hash)
    }
}

extension String {
    public static func lowerUUID(prefix: Int? = nil) -> String {
        let id = UUID().uuidString.lowercased()
        return prefix.map { String(id.prefix($0)) } ?? id
    }
}

extension Date {
    public static var nowUnix: Double { Date().timeIntervalSince1970 }
}

extension DispatchTime {
    public static var nowNs: UInt64 { DispatchTime.now().uptimeNanoseconds }
    public static var nowSeconds: TimeInterval { Double(nowNs) / 1_000_000_000.0 }
}

/// Lightweight, single-source CLI option parser shared across `main.swift`, `DaemonCLIParser`,
/// `StageCLIParser`, `SidebarGCCLIParser`, and `UpdateChecker.runCLI`.
///
/// Supports `--option value`, `--option=value`, boolean flags, positional arguments, and optional
/// help-token short-circuiting without pulling in any external argument-parsing dependency.
public struct ParsedCLIArgs: Sendable, Equatable {
    public var flags: Set<String> = []
    public var values: [String: [String]] = [:]
    public var positional: [String] = []
    public var helpRequested: Bool = false

    public func has(_ flag: String) -> Bool { flags.contains(flag) }

    public func last(_ key: String) -> String? { values[key]?.last }

    public func expandedPath(_ key: String) -> String? {
        guard let raw = last(key) else { return nil }
        return raw.trimmed.isEmpty ? raw : raw.expandedTildePath
    }
}

public enum CLIParser {
    public static func parse(
        _ args: [String],
        valued: Set<String> = [],
        allowedFlags: Set<String>? = nil,
        helpTokens: Set<String> = [],
        commandLabel: String? = nil
    ) throws -> ParsedCLIArgs {
        var out = ParsedCLIArgs()
        let suffix = commandLabel.map { " for \($0)" } ?? ""
        let knownTokens = valued.union(allowedFlags ?? []).union(helpTokens)
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                if i + 1 < args.count { out.positional.append(contentsOf: args[(i + 1)...]) }
                break
            }
            if helpTokens.contains(arg) {
                out.helpRequested = true
                return out
            }
            if let eq = arg.firstIndex(of: "="), arg.hasPrefix("--") {
                let key = String(arg[..<eq])
                guard valued.contains(key) else {
                    throw CommandParseError.invalidInput("Unknown option '\(arg)'\(suffix).")
                }
                out.values[key, default: []].append(String(arg[arg.index(after: eq)...]))
            } else if valued.contains(arg) {
                guard i + 1 < args.count else {
                    throw CommandParseError.invalidInput("Missing value for \(arg).")
                }
                let nextVal = args[i + 1]
                if nextVal == "--" || (nextVal.hasPrefix("-") && knownTokens.contains(nextVal)) {
                    throw CommandParseError.invalidInput("Missing value for \(arg) (got option '\(nextVal)').")
                }
                out.values[arg, default: []].append(nextVal)
                i += 1
            } else if arg.hasPrefix("-") {
                if let allowedFlags, !allowedFlags.contains(arg) {
                    throw CommandParseError.invalidInput("Unknown option '\(arg)'\(suffix).")
                }
                out.flags.insert(arg)
            } else {
                out.positional.append(arg)
            }
            i += 1
        }
        return out
    }
}

extension GDDPaths {
    /// Resolves the effective state directory URL from explicit CLI `--state-dir`, `--lock`, or `--socket`
    /// arguments, skipping short `/tmp` fallback sockets so tests and custom sockets never misderive stateDir.
    public static func resolveStateDirURL(
        stateDirPath: String?,
        socketPath: String? = nil,
        lockPath: String? = nil
    ) -> URL? {
        if let raw = stateDirPath?.nonEmptyTrimmed {
            return URL(fileURLWithPath: raw.expandedTildePath, isDirectory: true).standardizedFileURL
        }
        for (rawOpt, defaultPath, skipShort) in [
            (lockPath, defaultDaemonLockFilePath, false),
            (socketPath, defaultDaemonSocketFilePath, true),
        ] {
            guard let raw = rawOpt?.nonEmptyTrimmed else { continue }
            let expanded = raw.expandedTildePath
            if expanded == defaultPath || (skipShort && isShortSocketFallbackPath(expanded)) { continue }
            return URL(fileURLWithPath: expanded).deletingLastPathComponent().standardizedFileURL
        }
        return nil
    }
}
