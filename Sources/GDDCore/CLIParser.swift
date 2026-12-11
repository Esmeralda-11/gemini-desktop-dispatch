import Foundation

/// Lightweight, single-source CLI option parser shared across `main.swift`, `DaemonCLIParser`,
/// `StageCLIParser`, and `SidebarGCCLIParser`.
///
/// Supports `--option value`, `--option=value`, boolean flags, positional arguments, and optional
/// help-token short-circuiting without pulling in any external argument-parsing dependency.
public struct ParsedCLIArgs: Sendable, Equatable {
    public var flags: Set<String>
    public var values: [String: [String]]
    public var positional: [String]
    public var helpRequested: Bool

    public init(
        flags: Set<String> = [],
        values: [String: [String]] = [:],
        positional: [String] = [],
        helpRequested: Bool = false
    ) {
        self.flags = flags
        self.values = values
        self.positional = positional
        self.helpRequested = helpRequested
    }

    public func has(_ flag: String) -> Bool { flags.contains(flag) }

    public func last(_ key: String) -> String? { values[key]?.last }

    public func expandedPath(_ key: String) -> String? {
        guard let raw = last(key) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? raw : NSString(string: raw).expandingTildeInPath
    }
}

public enum CLIParser {
    /// Parses `args` against the declared `valued` options and optional `allowedFlags` whitelist.
    ///
    /// - Parameters:
    ///   - args: Argument slice after the subcommand name.
    ///   - valued: Long options accepting a value (both `--key val` and `--key=val`).
    ///   - allowedFlags: If non-nil, any flag not in this set (nor `helpTokens`) throws `.invalidInput`.
    ///   - helpTokens: Tokens that immediately short-circuit with `helpRequested == true`.
    ///   - commandLabel: Optional command label included in error messages (e.g. ``"`gdd stage`"``).
    public static func parse(
        _ args: [String],
        valued: Set<String> = [],
        allowedFlags: Set<String>? = nil,
        helpTokens: Set<String> = [],
        commandLabel: String? = nil
    ) throws -> ParsedCLIArgs {
        var out = ParsedCLIArgs()
        let suffix = commandLabel.map { " for \($0)" } ?? ""
        var i = 0
        let knownOptionTokens: Set<String> = valued.union(allowedFlags ?? []).union(helpTokens)
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                if i + 1 < args.count {
                    out.positional.append(contentsOf: args[(i + 1)...])
                }
                break
            }
            if helpTokens.contains(arg) {
                out.helpRequested = true
                return out
            }
            if let eq = arg.firstIndex(of: "="), arg.hasPrefix("--") {
                let key = String(arg[..<eq])
                let val = String(arg[arg.index(after: eq)...])
                guard valued.contains(key) else {
                    throw CommandParseError.invalidInput("Unknown option '\(arg)'\(suffix).")
                }
                out.values[key, default: []].append(val)
            } else if valued.contains(arg) {
                guard i + 1 < args.count else {
                    throw CommandParseError.invalidInput("Missing value for \(arg).")
                }
                let nextVal = args[i + 1]
                if nextVal == "--" || (nextVal.hasPrefix("-") && knownOptionTokens.contains(nextVal)) {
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
        if let raw = stateDirPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath, isDirectory: true)
                .standardizedFileURL
        }
        let candidates: [(raw: String?, defaultPath: String, skipShortFallback: Bool)] = [
            (lockPath, defaultDaemonLockFilePath, false),
            (socketPath, defaultDaemonSocketFilePath, true),
        ]
        for entry in candidates {
            guard let raw = entry.raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                continue
            }
            let expanded = NSString(string: raw).expandingTildeInPath
            if expanded == entry.defaultPath { continue }
            if entry.skipShortFallback && isShortSocketFallbackPath(expanded) { continue }
            return URL(fileURLWithPath: expanded).deletingLastPathComponent().standardizedFileURL
        }
        return nil
    }
}
