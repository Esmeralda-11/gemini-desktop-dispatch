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

public struct UpdateApplyResult: Sendable, Equatable {
    public var ok, applied: Bool
    public var status, message: String
    public var commands: [String]
    public var sourceRepoPath: String?

    public init(
        ok: Bool, applied: Bool, status: String, message: String,
        commands: [String] = [], sourceRepoPath: String? = nil
    ) {
        self.ok = ok
        self.applied = applied
        self.status = status
        self.message = message
        self.commands = commands
        self.sourceRepoPath = sourceRepoPath
    }

    public func toJSON(currentVersion: String) -> JSONValue {
        .object([
            "ok": .bool(ok), "action": .string("apply"), "version": .string(currentVersion),
            "applied": .bool(applied), "status": .string(status), "message": .string(message),
            "source_repo_path": sourceRepoPath.map(JSONValue.string) ?? .null,
            "upgrade_commands": .array(commands.map(JSONValue.string)),
        ])
    }
}

extension UpdateChecker {
    public static func validateSourceRepoDirectory(_ rawPath: String) -> String? {
        guard !rawPath.contains("\0"), !rawPath.contains("\n"), !rawPath.contains("\r") else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !Security.isSensitivePath(trimmed) else { return nil }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        guard !Security.isSymlink(expanded) else { return nil }
        let validDir = Security.canonicalizePath(expanded)
        let home = Security.canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)
        let blockedTrees = Security.forbiddenMountTrees.filter { !$0.hasSuffix("var") }
        guard validDir != "/", validDir.lowercased() != home.lowercased(),
            !Security.isSensitivePath(validDir),
            !blockedTrees.contains(where: { Security.isSubpath(validDir, of: $0) })
        else { return nil }
        var dirSt = Darwin.stat()
        guard Darwin.lstat(validDir, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let gitPath = (validDir as NSString).appendingPathComponent(".git")
        guard !Security.isSymlink(gitPath), FileManager.default.fileExists(atPath: gitPath) else { return nil }
        return validDir
    }

    public static func applyUpdate(
        stateDir: URL? = nil, config: GDDConfig, currentVersion: String = Tools.version,
        subprocessRunner: UpdateSubprocessRunner? = nil
    ) async -> UpdateApplyResult {
        _ = currentVersion
        if let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 500) {
            let counts = ro.activeRunningAndQueuedCounts()
            let hasApproval = ro.hasPendingApprovalRuns()
            if counts.running > 0 || hasApproval {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "active_runs_blocked",
                    message:
                        "检测到在途任务（running=\(counts.running), needs_approval=\(hasApproval)），"
                        + "拒绝执行升级。请先等待完成或取消任务。"
                )
            }
        }
        let uc = config.effectiveUpdateCheck
        let manualCmds = manualUpgradeCommands(repo: uc.repo)
        guard let rawSource = uc.sourceRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawSource.isEmpty
        else {
            return UpdateApplyResult(
                ok: true, applied: false, status: "manual_upgrade_required",
                message: "未配置本地 Git 源码目录，请按以下命令克隆并安装最新版本：",
                commands: manualCmds, sourceRepoPath: nil)
        }
        let installPath = ((validateSourceRepoDirectory(rawSource) ?? "") as NSString)
            .appendingPathComponent("install.sh")
        var instSt = Darwin.stat()
        guard let validDir = validateSourceRepoDirectory(rawSource),
            !Security.isSymlink(installPath),
            Darwin.lstat(installPath, &instSt) == 0, (instSt.st_mode & S_IFMT) == S_IFREG
        else {
            return UpdateApplyResult(
                ok: true, applied: false, status: "manual_upgrade_required",
                message: "本地源码路径 '\(rawSource)' 不可用或缺少 install.sh，请按以下命令升级：",
                commands: manualCmds, sourceRepoPath: rawSource)
        }
        let runner: UpdateSubprocessRunner = subprocessRunner ?? { exec, args, cwd in
            try await SubprocessRunner.run(
                executable: exec, arguments: args, currentDirectory: cwd,
                environment: VerifyGate.sanitizedHostEnvironment(), timeoutSeconds: 300.0)
        }
        let repoURL = URL(fileURLWithPath: validDir, isDirectory: true)
        do {
            let stRes = try await runner("/usr/bin/git", ["--no-optional-locks", "status", "--porcelain=v1"], repoURL)
            guard !stRes.timedOut, stRes.exitCode == 0 else {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "git_status_failed",
                    message: "检查本地源码仓库 Git 状态失败，已中止自动升级。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            if !stRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "dirty_worktree",
                    message:
                        "本地源码仓库 '\(validDir)' 存在未提交改动，拒绝覆盖脏工作区。"
                        + "请先提交或清理改动，或在独立目录克隆升级：",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            let pullRes = try await runner("/usr/bin/git", ["pull", "--ff-only"], repoURL)
            guard !pullRes.timedOut, pullRes.exitCode == 0 else {
                let tail = Security.scrubSecrets(
                    String((pullRes.stderrString + " " + pullRes.stdoutString).suffix(200))
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                return UpdateApplyResult(
                    ok: false, applied: false, status: "git_pull_failed",
                    message: "git pull --ff-only 失败（\(tail.isEmpty ? "exit \(pullRes.exitCode)" : tail)），已中止安装。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            let instRes = try await runner("/bin/bash", ["./install.sh"], repoURL)
            guard !instRes.timedOut, instRes.exitCode == 0 else {
                let tail = Security.scrubSecrets(
                    String((instRes.stderrString + " " + instRes.stdoutString).suffix(200))
                        .trimmingCharacters(in: .whitespacesAndNewlines))
                return UpdateApplyResult(
                    ok: false, applied: false, status: "install_failed",
                    message: "执行 install.sh 失败（\(tail.isEmpty ? "exit \(instRes.exitCode)" : tail)）。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            return UpdateApplyResult(
                ok: true, applied: true, status: "upgraded",
                message: "已在 '\(validDir)' 完成 git pull --ff-only 与 install.sh 升级部署。",
                commands: [], sourceRepoPath: validDir)
        } catch {
            return UpdateApplyResult(
                ok: false, applied: false, status: "subprocess_error",
                message: "升级子进程执行异常：\(Security.scrubSecrets(error.localizedDescription))",
                commands: manualCmds, sourceRepoPath: validDir)
        }
    }
}

public enum UpdateCLIAction: Sendable, Equatable {
    case check
    case apply
    case skip(String)
    case clearSkip
    case setEnabled(Bool)
    case setRepo(String)
    case setSource(path: String, ifUnset: Bool)
}

public struct UpdateCLIOptions: Sendable, Equatable {
    public var action: UpdateCLIAction
    public var stateDirPath: String?
    public var outputJSON: Bool
    public var helpRequested: Bool

    public init(
        action: UpdateCLIAction = .check,
        stateDirPath: String? = nil,
        outputJSON: Bool = false,
        helpRequested: Bool = false
    ) {
        self.action = action
        self.stateDirPath = stateDirPath
        self.outputJSON = outputJSON
        self.helpRequested = helpRequested
    }

    public var resolvedStateDirURL: URL? {
        GDDPaths.resolveStateDirURL(stateDirPath: stateDirPath)
    }
}

public enum UpdateCLIParser {
    public static let usageText =
        "Usage: gdd update [--check | --apply | --skip <ver> | --clear-skip | --on | --off | --repo <owner/repo>]"
        + " [--state-dir <path>] [--json]"

    public static func parse(args: [String]) throws -> UpdateCLIOptions {
        let p = try CLIParser.parse(
            args,
            valued: ["--skip", "--repo", "--set-source", "--state-dir"],
            allowedFlags: ["--check", "--apply", "--clear-skip", "--on", "--off", "--if-unset", "--json"],
            helpTokens: ["-h", "--help"],
            commandLabel: "`gdd update`"
        )
        if p.helpRequested {
            return UpdateCLIOptions(helpRequested: true)
        }
        var actions: [UpdateCLIAction] = []
        if p.has("--check") { actions.append(.check) }
        if p.has("--apply") { actions.append(.apply) }
        if let rawSkip = p.last("--skip") {
            guard let sem = SemVer.parse(rawSkip) else {
                throw CommandParseError.invalidInput("Invalid SemVer version '\(rawSkip)' for --skip.")
            }
            actions.append(.skip(sem.normalizedString))
        }
        if p.has("--clear-skip") { actions.append(.clearSkip) }
        if p.has("--on") { actions.append(.setEnabled(true)) }
        if p.has("--off") { actions.append(.setEnabled(false)) }
        if let rawRepo = p.last("--repo") {
            guard let validRepo = UpdateChecker.validateRepo(rawRepo) else {
                throw CommandParseError.invalidInput(
                    "Invalid repository '\(rawRepo)' for --repo. Expected safe 'owner/repo' format.")
            }
            actions.append(.setRepo(validRepo))
        }
        if let rawSrc = p.expandedPath("--set-source") {
            guard let validSrc = UpdateChecker.validateSourceRepoDirectory(rawSrc) else {
                throw CommandParseError.invalidInput(
                    "Invalid --set-source directory '\(rawSrc)': expected an existing Git repository directory.")
            }
            actions.append(.setSource(path: validSrc, ifUnset: p.has("--if-unset")))
        }
        for token in p.positional {
            switch token.lowercased() {
            case "check", "status": actions.append(.check)
            case "apply": actions.append(.apply)
            case "on": actions.append(.setEnabled(true))
            case "off": actions.append(.setEnabled(false))
            default:
                throw CommandParseError.invalidInput("Unexpected argument '\(token)' for `gdd update`.")
            }
        }
        if actions.count > 1 {
            throw CommandParseError.invalidInput("Conflicting update actions specified. \(usageText)")
        }
        if p.has("--if-unset") && p.last("--set-source") == nil {
            throw CommandParseError.invalidInput("Flag '--if-unset' is only valid with '--set-source'.")
        }
        return UpdateCLIOptions(
            action: actions.first ?? .check,
            stateDirPath: p.expandedPath("--state-dir"),
            outputJSON: p.has("--json"),
            helpRequested: false
        )
    }
}

public struct UpdateCommandOutput: Sendable, Equatable {
    public var exitCode: Int32
    public var stdoutText: String
    public var jsonPayload: JSONValue?

    public init(exitCode: Int32, stdoutText: String, jsonPayload: JSONValue? = nil) {
        self.exitCode = exitCode
        self.stdoutText = stdoutText
        self.jsonPayload = jsonPayload
    }
}

public enum UpdateCommandRunner {
    public static func execute(
        options: UpdateCLIOptions,
        currentVersion: String = Tools.version,
        now: Double = Date().timeIntervalSince1970,
        fetcher: UpdateHTTPFetcher? = nil,
        subprocessRunner: UpdateSubprocessRunner? = nil
    ) async throws -> UpdateCommandOutput {
        if options.helpRequested {
            return UpdateCommandOutput(exitCode: 0, stdoutText: UpdateCLIParser.usageText)
        }
        let stateDir = options.resolvedStateDirURL
        switch options.action {
        case .check:
            let cfg = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck
            let ledger = try LedgerStore.persistent(stateDir: stateDir)
            let snap = await UpdateChecker.checkIfDue(
                ledger: ledger, config: cfg, currentVersion: currentVersion,
                force: true, includeReleaseNotes: true, now: now, fetcher: fetcher)
            let ok = (snap.latestVersion != nil) || (snap.lastError == nil)
            let payload = snap.toCLIJSON(ok: ok, action: "check")
            if options.outputJSON {
                return UpdateCommandOutput(
                    exitCode: ok ? 0 : 1, stdoutText: payload.prettyPrintedJSONString(), jsonPayload: payload)
            }
            return UpdateCommandOutput(
                exitCode: ok ? 0 : 1, stdoutText: renderCheckText(snap), jsonPayload: payload)
        case .apply:
            let cfg = GDDConfigStore.load(stateDir: stateDir)
            let res = await UpdateChecker.applyUpdate(
                stateDir: stateDir, config: cfg, currentVersion: currentVersion,
                subprocessRunner: subprocessRunner)
            let payload = res.toJSON(currentVersion: currentVersion)
            if options.outputJSON {
                return UpdateCommandOutput(
                    exitCode: res.ok ? 0 : 1, stdoutText: payload.prettyPrintedJSONString(), jsonPayload: payload)
            }
            var lines = ["[gdd] \(res.message)"]
            for cmd in res.commands { lines.append("  \(cmd)") }
            return UpdateCommandOutput(
                exitCode: res.ok ? 0 : 1, stdoutText: lines.joined(separator: "\n"), jsonPayload: payload)
        case .skip(let ver):
            let updated = try GDDConfigStore.update(stateDir: stateDir) { cfg in
                var uc = cfg.effectiveUpdateCheck
                uc.skippedVersion = ver
                cfg.updateCheck = uc
            }
            return formatConfigMutation(
                action: "skip", config: updated.effectiveUpdateCheck, outputJSON: options.outputJSON,
                text: "[gdd] 已跳过版本 v\(ver) 的更新提醒（运行 gdd update --clear-skip 可恢复）。")
        case .clearSkip:
            let updated = try GDDConfigStore.update(stateDir: stateDir) { cfg in
                var uc = cfg.effectiveUpdateCheck
                uc.skippedVersion = nil
                cfg.updateCheck = uc
            }
            return formatConfigMutation(
                action: "clear_skip", config: updated.effectiveUpdateCheck, outputJSON: options.outputJSON,
                text: "[gdd] 已清除跳过版本设置，恢复新版本检测提醒。")
        case .setEnabled(let flag):
            let updated = try GDDConfigStore.update(stateDir: stateDir) { cfg in
                var uc = cfg.effectiveUpdateCheck
                uc.enabled = flag
                cfg.updateCheck = uc
            }
            return formatConfigMutation(
                action: flag ? "on" : "off", config: updated.effectiveUpdateCheck, outputJSON: options.outputJSON,
                text: flag ? "[gdd] 已开启后台自动更新检测。" : "[gdd] 已关闭后台自动更新检测。")
        case .setRepo(let repo):
            let updated = try GDDConfigStore.update(stateDir: stateDir) { cfg in
                var uc = cfg.effectiveUpdateCheck
                uc.repo = repo
                cfg.updateCheck = uc
            }
            return formatConfigMutation(
                action: "set_repo", config: updated.effectiveUpdateCheck, outputJSON: options.outputJSON,
                text: "[gdd] 已将更新检测仓库设为 \(repo)。")
        case .setSource(let path, let ifUnset):
            let current = GDDConfigStore.load(stateDir: stateDir)
            if ifUnset, let existing = current.updateCheck?.sourceRepoPath, !existing.isEmpty {
                return formatConfigMutation(
                    action: "set_source", config: current.effectiveUpdateCheck, outputJSON: options.outputJSON,
                    text: "[gdd] 已保留现有源码仓库路径：\(existing)", didChange: false)
            }
            let updated = try GDDConfigStore.update(stateDir: stateDir) { cfg in
                var uc = cfg.effectiveUpdateCheck
                uc.sourceRepoPath = path
                cfg.updateCheck = uc
            }
            return formatConfigMutation(
                action: "set_source", config: updated.effectiveUpdateCheck, outputJSON: options.outputJSON,
                text: "[gdd] 已记录本地 Git 源码仓库路径：\(path)")
        }
    }

    private static func renderCheckText(_ snap: UpdateStatusSnapshot) -> String {
        let latestLabel = snap.latestVersion.map { "v\($0)" } ?? "unknown"
        let autoLabel = snap.enabled ? "on" : "off"
        let skipLabel = snap.skippedVersion.map { "v\($0)" } ?? "none"
        var lines = [
            "GDD Update Check (repo=\(snap.repo), auto_check=\(autoLabel), skipped=\(skipLabel))",
            "  current: v\(snap.currentVersion)  latest: \(latestLabel)",
            "  release: \(snap.releaseURL)",
        ]
        if let notes = snap.releaseNotes, !notes.isEmpty {
            lines.append("  notes:   \(notes)")
        }
        if snap.updateAvailable, let latest = snap.latestVersion {
            lines.append("  status:  检测到可用更新 v\(latest)，运行 `\(snap.updateCommand)` 即可升级。")
        } else if snap.isSkipped, let latest = snap.latestVersion {
            lines.append("  status:  新版本 v\(latest) 已被标记跳过（运行 `gdd update --clear-skip` 可恢复提醒）。")
        } else if let err = snap.lastError, snap.latestVersion == nil {
            lines.append("  error:   更新检测失败（\(err)）")
        } else {
            lines.append("  status:  当前已是最新版本（v\(snap.currentVersion)）。")
            if let err = snap.lastError {
                lines.append("  note:    本次联网刷新失败，展示最近缓存结果（\(err)）。")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func formatConfigMutation(
        action: String, config: UpdateCheckConfig, outputJSON: Bool, text: String, didChange: Bool = true
    ) -> UpdateCommandOutput {
        let payload: JSONValue = .object([
            "ok": .bool(true), "action": .string(action), "updated": .bool(didChange),
            "enabled": .bool(config.enabled), "repo": .string(config.repo),
            "skipped_version": config.skippedVersion.map(JSONValue.string) ?? .null,
            "source_repo_path": config.sourceRepoPath.map(JSONValue.string) ?? .null,
        ])
        return UpdateCommandOutput(
            exitCode: 0, stdoutText: outputJSON ? payload.prettyPrintedJSONString() : text, jsonPayload: payload)
    }
}
