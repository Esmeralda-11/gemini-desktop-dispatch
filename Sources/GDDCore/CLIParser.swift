import Darwin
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
    public var installedVersion: String?

    public init(
        ok: Bool, applied: Bool, status: String, message: String,
        commands: [String] = [], sourceRepoPath: String? = nil, installedVersion: String? = nil
    ) {
        (self.ok, self.applied, self.status, self.message) = (ok, applied, status, message)
        (self.commands, self.sourceRepoPath, self.installedVersion) = (commands, sourceRepoPath, installedVersion)
    }

    public func toJSON(currentVersion: String) -> JSONValue {
        .object([
            "ok": .bool(ok), "action": .string("apply"), "version": .string(currentVersion),
            "installed_version": installedVersion.map(JSONValue.string) ?? .null,
            "applied": .bool(applied), "status": .string(status), "message": .string(message),
            "source_repo_path": sourceRepoPath.map(JSONValue.string) ?? .null,
            "upgrade_commands": .array(commands.map(JSONValue.string)),
        ])
    }
}

extension UpdateChecker {
    private static let macOSSystemRootSymlinks: Set<String> = ["/var", "/tmp", "/etc"]
    private static let upgradeEnvPassthroughKeys: [String] = [
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        "SSH_AUTH_SOCK", "GDD_CODESIGN_IDENTITY",
    ]
    public static let applySubprocessTimeoutSeconds: TimeInterval = 600.0
    private static let applyFailureTailMaxChars = 1_200

    public static func resolveDoctorUpdate(
        remoteUpdate: JSONValue?, stateDir: URL?, localConfig: UpdateCheckConfig,
        currentVersion: String = Tools.version
    ) -> (json: JSONValue, notice: String?) {
        if let remoteObj = remoteUpdate?.objectValue {
            let enabled = remoteObj["enabled"]?.boolValue ?? localConfig.enabled
            let available = remoteObj["update_available"]?.boolValue == true
            let curVer = remoteObj["current_version"]?.stringValue ?? currentVersion
            let latest = remoteObj["latest_version"]?.stringValue
            let notice = (enabled && available && latest?.isEmpty == false)
                ? formatUpdateNotice(latestVersion: latest!, currentVersion: curVer) : nil
            return (.object(remoteObj), notice)
        }
        let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50)
        let snap = cachedStatus(ledger: ro, config: localConfig, currentVersion: currentVersion)
        let notice = (localConfig.enabled && snap.updateAvailable)
            ? snap.latestVersion.map { formatUpdateNotice(latestVersion: $0, currentVersion: currentVersion) } : nil
        return (snap.toInspectJSON(), notice)
    }

    private static func verifyDirectoryAncestorsNoSymlinks(
        _ absolutePath: String, allowSystemRootSymlinks: Bool
    ) -> Bool {
        let parts = absolutePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return false }
        var cur = ""
        for part in parts {
            cur += "/\(part)"
            if allowSystemRootSymlinks && macOSSystemRootSymlinks.contains(cur) { continue }
            var st = Darwin.stat()
            guard Darwin.lstat(cur, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        }
        return true
    }

    private static func isRegularNonSymlinkFile(_ path: String) -> Bool {
        var st = Darwin.stat()
        return Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func readValidatedPluginJSON(in repoDir: String) -> JSONValue? {
        let pluginPath = (repoDir as NSString).appendingPathComponent("plugin.json")
        guard isRegularNonSymlinkFile(pluginPath),
            let data = GDDPaths.readPrivateRegularFile(atPath: pluginPath, maxBytes: 256 * 1024),
            let json = try? JSONDecoder().decode(JSONValue.self, from: data),
            json["name"]?.stringValue == "gemini-desktop-dispatch"
        else { return nil }
        return json
    }

    public static func validateSourceRepoDirectory(_ rawPath: String) -> String? {
        guard !rawPath.contains("\0"), !rawPath.contains("\n"), !rawPath.contains("\r") else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !Security.isSensitivePath(trimmed) else { return nil }
        let expandedURL = URL(fileURLWithPath: NSString(string: trimmed).expandingTildeInPath).standardizedFileURL
        guard verifyDirectoryAncestorsNoSymlinks(expandedURL.path, allowSystemRootSymlinks: true) else { return nil }
        let validDir = Security.canonicalizePath(expandedURL.path)
        guard verifyDirectoryAncestorsNoSymlinks(validDir, allowSystemRootSymlinks: false) else { return nil }
        let home = Security.canonicalizePath(FileManager.default.homeDirectoryForCurrentUser.path)
        let blockedTrees = Security.forbiddenMountTrees.filter { !$0.hasSuffix("var") }
        guard validDir != "/", validDir.lowercased() != home.lowercased(),
            !Security.isSensitivePath(validDir),
            !blockedTrees.contains(where: { Security.isSubpath(validDir, of: $0) })
        else { return nil }
        let gitPath = (validDir as NSString).appendingPathComponent(".git")
        var gitSt = Darwin.stat()
        guard Darwin.lstat(gitPath, &gitSt) == 0 else { return nil }
        let gitFmt = gitSt.st_mode & S_IFMT
        guard gitFmt == S_IFDIR || gitFmt == S_IFREG else { return nil }
        let pkgPath = (validDir as NSString).appendingPathComponent("Package.swift")
        guard isRegularNonSymlinkFile(pkgPath), readValidatedPluginJSON(in: validDir) != nil else { return nil }
        return validDir
    }

    public static func normalizeGitHubOriginRepo(_ rawOrigin: String) -> String? {
        var trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        let rawSlug: String
        let scpPrefix = "git@github.com:"
        if trimmed.lowercased().hasPrefix(scpPrefix) {
            var after = String(trimmed.dropFirst(scpPrefix.count))
            if after.hasPrefix("/") { after.removeFirst() }
            rawSlug = after
        } else {
            guard let comps = URLComponents(string: trimmed),
                let scheme = comps.scheme?.lowercased(), ["https", "ssh"].contains(scheme),
                comps.host?.lowercased() == "github.com"
            else { return nil }
            var p = comps.path
            while p.hasPrefix("/") { p.removeFirst() }
            while p.hasSuffix("/") { p.removeLast() }
            rawSlug = p
        }
        var cleaned = rawSlug
        if cleaned.count > 4 && cleaned.lowercased().hasSuffix(".git") { cleaned = String(cleaned.dropLast(4)) }
        return validateRepo(cleaned)
    }

    public static func upgradeSubprocessEnvironment(
        from source: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = VerifyGate.sanitizedHostEnvironment(from: source)
        for key in upgradeEnvPassthroughKeys {
            if let val = source[key], !val.isEmpty, !val.contains("\0") { env[key] = val }
        }
        return env
    }

    private static func formatFailureTail(_ res: SubprocessResult) -> String {
        let merged = (res.stderrString + " " + res.stdoutString).trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = Security.scrubSecrets(String(merged.suffix(applyFailureTailMaxChars)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if res.timedOut { return tail.isEmpty ? "timed out" : "timed out: \(tail)" }
        return tail.isEmpty ? "exit \(res.exitCode)" : tail
    }

    public static func applyUpdate(
        stateDir: URL? = nil, config: GDDConfig, currentVersion: String = Tools.version,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        subprocessRunner: UpdateSubprocessRunner? = nil
    ) async -> UpdateApplyResult {
        _ = currentVersion
        if let stateDir, Security.isSymlink(stateDir.path) {
            return UpdateApplyResult(
                ok: false, applied: false, status: "ledger_unavailable",
                message: "状态目录 '\(stateDir.path)' "
                    + "为符号链接或不可安全访问，已拒绝执行升级。")
        }
        let dbURL = stateDir?.appendingPathComponent("gdd.sqlite3") ?? GDDPaths.defaultLedgerDatabaseURL
        var dbSt = Darwin.stat()
        let dbExists = (Darwin.lstat(dbURL.path, &dbSt) == 0)
        let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 500)
        if dbExists && roLedger == nil {
            return UpdateApplyResult(
                ok: false, applied: false, status: "ledger_unavailable",
                message: "检测到本地状态账本存在但当前无法只读打开，"
                    + "为防止覆盖在途任务已拒绝执行升级。")
        }
        if let ro = roLedger {
            let counts = ro.activeRunningAndQueuedCounts()
            let hasApproval = ro.hasPendingApprovalRuns()
            let hasBusySlot = ro.loadAllSlots().contains(where: { !$0.isClaimable() })
            if counts.running > 0 || counts.queued > 0 || hasApproval || hasBusySlot {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "active_runs_blocked",
                    message:
                        "检测到在途或排队任务（running=\(counts.running), queued=\(counts.queued), "
                        + "needs_approval=\(hasApproval), busy_slot=\(hasBusySlot)），"
                        + "拒绝执行升级。请先等待完成、释放槽位或取消任务。"
                )
            }
        }
        let uc = config.effectiveUpdateCheck
        let targetRepo = validateRepo(uc.repo) ?? UpdateCheckConfig.defaultRepo
        let manualCmds = manualUpgradeCommands(repo: targetRepo)
        guard let rawSource = uc.sourceRepoPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawSource.isEmpty
        else {
            return UpdateApplyResult(
                ok: true, applied: false, status: "manual_upgrade_required",
                message: "未配置本地 Git 源码目录，请按以下命令克隆并安装最新版本：",
                commands: manualCmds, sourceRepoPath: nil)
        }
        guard let validDir = validateSourceRepoDirectory(rawSource),
            isRegularNonSymlinkFile((validDir as NSString).appendingPathComponent("install.sh"))
        else {
            return UpdateApplyResult(
                ok: true, applied: false, status: "manual_upgrade_required",
                message: "本地源码路径 '\(rawSource)' 不可用或缺少合法 "
                    + "Package.swift / plugin.json / install.sh，请按以下命令升级：",
                commands: manualCmds, sourceRepoPath: rawSource)
        }
        let upgradeEnv = upgradeSubprocessEnvironment(from: environment)
        let runner: UpdateSubprocessRunner = subprocessRunner ?? { exec, args, cwd in
            try await SubprocessRunner.run(
                executable: exec, arguments: args, currentDirectory: cwd,
                environment: upgradeEnv, timeoutSeconds: applySubprocessTimeoutSeconds)
        }
        let repoURL = URL(fileURLWithPath: validDir, isDirectory: true)
        let installPath = (validDir as NSString).appendingPathComponent("install.sh")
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
            let brRes = try await runner("/usr/bin/git", ["symbolic-ref", "--short", "-q", "HEAD"], repoURL)
            let curBranch = brRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !brRes.timedOut, brRes.exitCode == 0, curBranch == "main" else {
                let label = curBranch.isEmpty ? "detached HEAD" : Security.scrubSecrets(curBranch)
                return UpdateApplyResult(
                    ok: false, applied: false, status: "non_main_branch",
                    message: "本地源码仓库当前位于 '\(label)' 而非 'main' 分支；"
                        + "请先执行 `git checkout main` 后再运行 `gdd update --apply`。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            let remRes = try await runner("/usr/bin/git", ["remote", "get-url", "origin"], repoURL)
            let normOrigin = normalizeGitHubOriginRepo(remRes.stdoutString)
            guard !remRes.timedOut, remRes.exitCode == 0,
                let normOrigin, normOrigin.caseInsensitiveCompare(targetRepo) == .orderedSame
            else {
                let rawRem = Security.scrubSecrets(
                    String(remRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)))
                let dispRem = rawRem.isEmpty ? "未配置或非 GitHub" : rawRem
                return UpdateApplyResult(
                    ok: false, applied: false, status: "repo_mismatch",
                    message: "本地源码仓库 origin（\(dispRem)）"
                        + "与目标仓库 '\(targetRepo)' 不匹配，已中止升级。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            let pullRes = try await runner("/usr/bin/git", ["pull", "--ff-only", "origin", "main"], repoURL)
            guard !pullRes.timedOut, pullRes.exitCode == 0 else {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "git_pull_failed",
                    message: "git pull --ff-only 失败（\(formatFailureTail(pullRes))），已中止安装。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            guard validateSourceRepoDirectory(validDir) == validDir, isRegularNonSymlinkFile(installPath) else {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "install_script_unsafe",
                    message: "git pull 后复核发现 install.sh 或仓库清单文件异常"
                        + "（疑似符号链接或缺失），已中止执行。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            let instRes = try await runner("/bin/bash", ["./install.sh", "--upgrade"], repoURL)
            guard !instRes.timedOut, instRes.exitCode == 0 else {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "install_failed",
                    message: "执行 install.sh --upgrade 失败（\(formatFailureTail(instRes))）。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            guard let pluginJSON = readValidatedPluginJSON(in: validDir),
                let rawInstalledVer = pluginJSON["version"]?.stringValue,
                let installedSem = SemVer.parse(rawInstalledVer)
            else {
                return UpdateApplyResult(
                    ok: false, applied: false, status: "version_verify_failed",
                    message: "升级脚本已执行完成，"
                        + "但无法从本地 plugin.json 读取有效 SemVer 版本号。",
                    commands: manualCmds, sourceRepoPath: validDir)
            }
            let installedVer = installedSem.normalizedString
            return UpdateApplyResult(
                ok: true, applied: true, status: "upgraded",
                message: "已在 '\(validDir)' 完成 git pull --ff-only "
                    + "与 install.sh --upgrade 升级部署（v\(installedVer)）。",
                commands: [], sourceRepoPath: validDir, installedVersion: installedVer)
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
        environment: [String: String] = ProcessInfo.processInfo.environment,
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
                environment: environment, subprocessRunner: subprocessRunner)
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
