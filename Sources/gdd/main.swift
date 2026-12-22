import Darwin
import Foundation
import GDDCore
import GeminiAX

let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.first == "hook" {
    try? FileHandle.standardOutput.write(
        contentsOf: HookEngine.handleEvent(
            eventName: cliArgs.dropFirst().first ?? "",
            stdinData: (try? FileHandle.standardInput.readToEnd()) ?? Data()))
    exit(0)
}
if cliArgs.first == "daemon", DaemonCommand.isForegroundServeInvocation(args: Array(cliArgs.dropFirst())) {
    exit(DaemonCommand.runServeSynchronouslyOnMainThread(args: Array(cliArgs.dropFirst())))
}

func printUsage() {
    print(
        """
        gdd — Pure macOS Swift 6 Single-Engine Gemini Desktop Dispatch (v\(Tools.version))
          gdd [mcp] | gdd hook <event> | gdd daemon [serve|status|ping|health|stop] [--json]
          gdd stage [status|doctor|on|off|edge <auto|right|left|top|corner>|wall <on|off>|hotkey <ctrl+opt|opt|none>|park|recall] [--json]
          gdd setup [--non-interactive] [--profile balanced|power|fast] [--slots-root PATH] [--open-settings] [--json] | gdd profile [balanced|power|fast] [--json]
          gdd dispatch --stdin-json [--detach] | gdd continue --stdin-json [--detach]
          gdd inspect [summary|doctor|slots|profile] [--models] [--list-folders] [--live-smoke] [--json]
          gdd doctor [--models] [--list-folders] [--include-private-folders] [--self-test] [--live-smoke] [--json]
          gdd ask "<text>" [--model M] [--level L] [--mode ask|task] [--intent I] [--folder P]
                  [--repo P] [--diff D] [--output-file P] [--wait-seconds <15..1800>] [--detach] [--review-gate]
          gdd wait (--job-id <id> | --job-ids <a,b>) [--wait-mode all|any] [--timeout <15..1800>] [--output-file <path>] | gdd slot [status|init|release] [<slot|lease_id>]
          gdd gc [--dry-run] [--older-than <dur>] [--include-images] [--limit <1..200>] [--state-dir <path>] [--socket <path>] [--json]
          gdd update [--check | --set-source <dir> [--if-unset]] [--state-dir <path>] [--json]
          gdd version [--state-dir <path>] [--json]
        """)
}

func readStdinJSONObject() throws -> [String: JSONValue] {
    let data = (try? FileHandle.standardInput.readToEnd()) ?? Data()
    guard !data.isEmpty, case .object(let dict) = try JSONDecoder().decode(JSONValue.self, from: data) else {
        throw CommandParseError.invalidInput("Expected a non-empty JSON object on stdin.")
    }
    return dict
}

func emitCLIError(_ msg: String, json: Bool) -> Int32 {
    if json { print(ToolCallOutcome.error(msg).payload.prettyPrintedJSONString()) } else { StderrLog.write(msg) }
    return 1
}

func emitToolOutcome(_ out: ToolCallOutcome) -> Int32 {
    print(out.payload.prettyPrintedJSONString())
    return out.isError ? 1 : 0
}

func copyValuedFlags(_ keys: [String], from parsed: ParsedCLIArgs, into map: inout [String: JSONValue]) {
    for k in keys {
        if let v = parsed.last(k) {
            map[String(k.dropFirst(2)).replacingOccurrences(of: "-", with: "_")] = .string(v)
        }
    }
}

func parseWaitRange(_ raw: String, flagLabel: String) throws -> Int {
    guard let n = Int(raw.trimmed), (15...1800).contains(n) else {
        throw CommandParseError.invalidInput("Invalid \(flagLabel) '\(raw)'. Expected integer in 15..1800.")
    }
    return n
}

func printUpdateHintIfAvailable(latest: String?, current: String, indent: String = "") {
    if let latest, !latest.isEmpty {
        print("\(indent)[gdd] 检测到新版本 v\(latest)（当前 v\(current)），运行 `gdd update` 即可自动升级。")
    }
}

struct DaemonBackedDoctorDriver: GeminiDriving {
    let client: DaemonClient
    func doctorWithConfig(includeModels: Bool, includeFolders: Bool) async -> (
        report: DoctorReport, remoteConfig: JSONValue?, remoteUpdate: JSONValue?
    ) {
        let out = await client.executeTool(
            name: "inspect",
            arguments: .object([
                "scope": "doctor", "include_models": .bool(includeModels),
                "list_folders": .bool(includeFolders),
            ]))
        let code = out.payload["error_code"]?.stringValue ?? ""
        if code != "daemon_unavailable", code != "daemon_timeout", let obj = out.payload.objectValue,
            obj["app_installed"] != nil
        {
            let levels = (obj["available_levels_by_model"]?.objectValue ?? [:]).mapValues {
                ($0.arrayValue ?? []).compactMap(\.stringValue)
            }
            let folders: [AuthorizedFolderEntry] =
                includeFolders
                ? BookmarkReader.readAuthorizedFolders()
                : (obj["authorized_folders"]?.arrayValue ?? []).compactMap { item in
                    item["path"]?.stringValue.map { AuthorizedFolderEntry(path: $0, name: item["name"]?.stringValue) }
                }
            let report = DoctorReport(
                ok: obj["ok"]?.boolValue ?? false, version: obj["version"]?.stringValue ?? Tools.version,
                appInstalled: obj["app_installed"]?.boolValue ?? false,
                appRunning: obj["app_running"]?.boolValue ?? false, axTrusted: obj["ax_trusted"]?.boolValue ?? false,
                focusPreserved: obj["focus_preserved"]?.boolValue ?? true,
                availableModels: (obj["available_models"]?.arrayValue ?? []).compactMap(\.stringValue),
                availableLevelsByModel: levels, authorizedFolders: folders,
                notes: (obj["notes"]?.arrayValue ?? []).compactMap(\.stringValue))
            return (report, obj["config"], obj["update"])
        }
        var fb = await GeminiDriver().doctor(includeModels: includeModels, includeFolders: includeFolders)
        fb.notes.append("daemon_unreachable_local_readonly_fallback")
        return (fb, nil, nil)
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        await doctorWithConfig(includeModels: includeModels, includeFolders: includeFolders).report
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        throw DriverError.notImplemented("Thin CLI shell does not submit directly.")
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        throw DriverError.notImplemented("Thin CLI shell does not read directly.")
    }

    func recallWindowToMainDisplay(reason: String) async { _ = try? await client.stage(.recall(reason: reason)) }
    func releaseRecallHold(reason: String?) async { _ = try? await client.stage(.releaseHold(reason: reason)) }
}

func runStdinTool(_ toolName: String, subcommand: String, args: [String], client: DaemonClient) async -> Int32 {
    if args.contains("--no-wait") {
        return emitCLIError("Option '--no-wait' was removed in v5.7.0; use '--detach' instead.", json: true)
    }
    do {
        let parsed = try CLIParser.parse(
            args, valued: [], allowedFlags: ["--stdin-json", "--detach"], helpTokens: ["-h", "--help"],
            commandLabel: "`gdd \(subcommand)`")
        if parsed.helpRequested {
            print("Usage: gdd \(subcommand) --stdin-json [--detach]")
            return 0
        }
        guard parsed.has("--stdin-json"), parsed.positional.isEmpty else {
            return emitCLIError("Usage: gdd \(subcommand) --stdin-json [--detach]", json: true)
        }
        var payload = try readStdinJSONObject()
        if parsed.has("--detach") && payload["detach"] == nil { payload["detach"] = true }
        return emitToolOutcome(await client.executeTool(name: toolName, arguments: .object(payload)))
    } catch { return emitCLIError(error.localizedDescription, json: true) }
}

func runInspect(args: [String], client: DaemonClient) async -> Int32 {
    do {
        var payload: [String: JSONValue] = [:]
        if args.contains("--stdin-json") {
            payload = try readStdinJSONObject()
        } else {
            let p = try CLIParser.parse(
                args, valued: ["--set-profile", "--slot-action", "--slot"],
                allowedFlags: ["--json", "--models", "--include-models", "--list-folders", "--live-smoke"],
                commandLabel: "`gdd inspect`")
            if p.has("--models") || p.has("--include-models") { payload["include_models"] = true }
            if p.has("--list-folders") { payload["list_folders"] = true }
            if p.has("--live-smoke") { payload["live_smoke"] = true }
            copyValuedFlags(["--set-profile", "--slot-action", "--slot"], from: p, into: &payload)
            if let scope = p.positional.first, !scope.isEmpty {
                payload["scope"] = .string(scope.lowercased())
            }
        }
        let rpcOutcome = await client.executeTool(name: "inspect", arguments: .object(payload))
        if payload["live_smoke"]?.boolValue == true {
            let errCode = rpcOutcome.payload["error_code"]?.stringValue ?? ""
            if rpcOutcome.isError, !errCode.isEmpty,
                errCode != "daemon_unavailable", errCode != "daemon_timeout"
            {
                return emitToolOutcome(rpcOutcome)
            }
            let resolved = await GeminiDriver.resolveCLILiveSmokePayload(
                rpcOutcome: rpcOutcome, customStateDir: client.stateDir)
            let skipped = resolved["skipped"]?.boolValue ?? false
            let ok = resolved["ok"]?.boolValue ?? false
            let exitCode = Int32(
                resolved["exit_code"]?.intValue
                    ?? (skipped ? Int(LiveSmokeReport.skippedExitCode) : (ok ? 0 : 1)))
            print(resolved.prettyPrintedJSONString())
            return exitCode
        }
        return emitToolOutcome(rpcOutcome)
    } catch { return emitCLIError(error.localizedDescription, json: true) }
}

func runWait(args: [String], client: DaemonClient) async -> Int32 {
    do {
        let p = try CLIParser.parse(
            args, valued: ["--job-id", "--job-ids", "--wait-mode", "--output-file", "--wait-seconds", "--timeout"],
            allowedFlags: [], commandLabel: "`gdd wait`")
        let ids =
            ((p.values["--job-id"] ?? [])
            + (p.values["--job-ids"] ?? []).flatMap { $0.split(separator: ",").map(String.init) })
            .compactMap(\.nonEmptyTrimmed)
        guard !ids.isEmpty else {
            return emitCLIError(
                "Usage: gdd wait (--job-id <id> | --job-ids <a,b>) [--wait-mode all|any] "
                    + "[--timeout <15..1800>] [--output-file <path>]",
                json: true)
        }
        let waitSec = try (p.last("--timeout") ?? p.last("--wait-seconds"))
            .map { try parseWaitRange($0, flagLabel: "timeout") } ?? 1200
        var toolArgs: [String: JSONValue] = [
            "action": "wait", "wait_seconds": .int(waitSec),
            (ids.count == 1 ? "job_id" : "job_ids"): (ids.count == 1 ? .string(ids[0]) : .strings(ids)),
        ]
        copyValuedFlags(["--wait-mode", "--output-file"], from: p, into: &toolArgs)
        let started = Date()
        let hb = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                if !Task.isCancelled {
                    StderrLog.write(
                        "[gdd wait] \(Int(Date().timeIntervalSince(started)))s elapsed waiting on "
                            + "\(ids.joined(separator: ", "))")
                }
            }
        }
        defer { hb.cancel() }
        return emitToolOutcome(await client.executeTool(name: "continue", arguments: .object(toolArgs)))
    } catch { return emitCLIError(error.localizedDescription, json: true) }
}

func runDoctorLiveSmoke(effectiveClient: DaemonClient, customStateDir: URL?, json: Bool) async -> Int32 {
    let out = await effectiveClient.executeTool(
        name: "inspect", arguments: .object(["scope": "doctor", "live_smoke": true]))
    let payload = await GeminiDriver.resolveCLILiveSmokePayload(rpcOutcome: out, customStateDir: customStateDir)
    let skipped = payload["skipped"]?.boolValue ?? false
    let ok = payload["ok"]?.boolValue ?? false
    let exitCode = Int32(
        payload["exit_code"]?.intValue ?? (skipped ? Int(LiveSmokeReport.skippedExitCode) : (ok ? 0 : 1)))
    if json {
        print(payload.prettyPrintedJSONString())
        return exitCode
    }
    let session = payload["session_state"]?.stringValue ?? (skipped ? "unknown" : "active")
    if skipped {
        let reason = payload["skip_reason"]?.stringValue ?? "skipped"
        print(
            "Gemini Desktop Dispatch Live Smoke (v\(Tools.version)): SKIPPED (\(reason), "
                + "session=\(session), exit=\(exitCode))")
    } else {
        let focusStolen = payload["focus_stolen"]?.boolValue ?? false
        let clipOK = payload["clipboard_restored"]?.boolValue ?? false
        print(
            "Gemini Desktop Dispatch Live Smoke (v\(Tools.version)): \(ok ? "PASS" : "FAIL") | session=\(session) "
                + "| focus_stolen=\(focusStolen) | clipboard_restored=\(clipOK) | send_clicked=false")
        for step in payload["steps"]?.arrayValue ?? [] {
            let detail = step["detail"]?.stringValue ?? ""
            print(
                "  \((step["ok"]?.boolValue ?? false) ? "✓" : "✗") \(step["name"]?.stringValue ?? "step")"
                    + (detail.isEmpty ? "" : ": \(detail)"))
        }
    }
    for n in payload["notes"]?.arrayValue?.compactMap(\.stringValue) ?? [] { print("  note: \(n)") }
    return exitCode
}

func runDoctorSelfTest(driver: DaemonBackedDoctorDriver, json: Bool) async -> Int32 {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
        "gdd-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    var sqliteOK = false
    var hookOK = false
    var ms = 0.0
    if let ledger = try? LedgerStore.persistent(stateDir: tmp) {
        _ = ledger.summary()
        sqliteOK = true
        let t0 = Date()
        let pre = HookEngine.handleEvent(
            eventName: "PreInvocation",
            stdinData: Data(
                (#"{"hookEventName":"PreInvocation","conversationId":"selftest","#
                    + #""invocationNum":0,"lastUserInput":"@g[hydrogen low] test"}"#).utf8),
            stateDir: tmp)
        let stop = HookEngine.handleEvent(
            eventName: "Stop",
            stdinData: Data(#"{"hookEventName":"Stop","conversationId":"selftest","continuationActive":false}"#.utf8),
            stateDir: tmp)
        ms = (Date().timeIntervalSince(t0) * 1000.0).rounded()
        hookOK =
            !pre.isEmpty && String(decoding: stop, as: UTF8.self).contains(#""stop""#)
            && ledger.latestActiveTurnIntent(conversationId: "selftest")?.allowDowngrade == true
    }
    let r = await driver.doctor(includeModels: false, includeFolders: true)
    let total = WorkspaceEngine.defaultSlotCount
    let root = GDDPaths.defaultSlotsRootURL
    let slotIds = (1...total).map { "slot-\($0)" }
    let present = slotIds.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }.count
    let authed = slotIds.filter {
        BookmarkReader.matchAuthorizedFolder(root.appendingPathComponent($0).path, in: r.authorizedFolders) != nil
    }
    let ok = sqliteOK && hookOK && r.ok
    print(
        json
            ? JSONValue.object([
                "ok": .bool(ok), "version": .string(Tools.version),
                "checks": .object([
                    "sqlite_wal": .bool(sqliteOK), "hook_engine": .bool(hookOK), "hook_roundtrip_ms": .double(ms),
                    "app_installed": .bool(r.appInstalled), "app_running": .bool(r.appRunning),
                    "ax_trusted": .bool(r.axTrusted), "slots_total": .int(total), "slots_present": .int(present),
                    "authorized_slots": .strings(authed),
                    "mcp_tools_count": .int(Tools.definitions.count),
                ]),
            ]).prettyPrintedJSONString()
            : "Gemini Desktop Dispatch Self-Test (v\(Tools.version))\n  sqlite_wal: \(sqliteOK ? "✓" : "✗")  "
                + "hook_engine: \(hookOK ? "✓" : "✗") (\(Int(ms))ms)  gemini_app_ready: \(r.ok ? "✓" : "✗")  "
                + "slots_authorized: \(authed.count)/\(total)")
    return ok ? 0 : 1
}

func runDoctor(args: [String], client: DaemonClient) async -> Int32 {
    let wantJSON = args.contains("--json")
    let parsed: ParsedCLIArgs
    do {
        parsed = try CLIParser.parse(
            args, valued: ["--state-dir", "--socket"],
            allowedFlags: [
                "--models", "--include-models", "--list-folders", "--include-private-folders",
                "--self-test", "--live-smoke", "--json",
            ],
            helpTokens: ["-h", "--help"], commandLabel: "`gdd doctor`")
    } catch { return emitCLIError(error.localizedDescription, json: wantJSON) }
    if parsed.helpRequested {
        printUsage()
        return 0
    }
    guard parsed.positional.isEmpty else {
        return emitCLIError("Unexpected argument '\(parsed.positional[0])' for `gdd doctor`.", json: wantJSON)
    }
    let incM = parsed.has("--models") || parsed.has("--include-models")
    let incPriv = parsed.has("--include-private-folders")
    let listF = parsed.has("--list-folders") || incPriv
    let json = parsed.has("--json")
    let customStateDir = GDDPaths.resolveStateDirURL(
        stateDirPath: parsed.expandedPath("--state-dir"), socketPath: parsed.expandedPath("--socket"))
    let customSocket = parsed.expandedPath("--socket")
    let effectiveClient =
        (customStateDir != nil || customSocket != nil)
        ? DaemonClient(stateDir: customStateDir, socketPath: customSocket, identity: client.identity) : client
    let driver = DaemonBackedDoctorDriver(client: effectiveClient)
    if parsed.has("--live-smoke") {
        return await runDoctorLiveSmoke(effectiveClient: effectiveClient, customStateDir: customStateDir, json: json)
    }
    if parsed.has("--self-test") { return await runDoctorSelfTest(driver: driver, json: json) }
    let (r, remoteConfig, remoteUpdate) = await driver.doctorWithConfig(includeModels: incM, includeFolders: listF)
    let shown = incPriv ? r.authorizedFolders : r.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
    let localSnap = GDDConfigStore.loadSnapshot(stateDir: customStateDir)
    let cfgJSON = remoteConfig ?? localSnap.toJSON()
    let updateJSON =
        remoteUpdate
        ?? UpdateChecker.cachedSnapshot(stateDir: customStateDir, currentVersion: r.version).toInspectJSON()
    if json {
        let mode = r.notes.contains("daemon_unreachable_local_readonly_fallback") ? "local_fallback" : "daemon"
        print(
            JSONValue.object([
                "ok": .bool(r.ok), "version": .string(r.version), "scope": "doctor",
                "execution_mode": .string(mode), "update": updateJSON, "app_installed": .bool(r.appInstalled),
                "app_running": .bool(r.appRunning), "ax_trusted": .bool(r.axTrusted),
                "focus_preserved": .bool(r.focusPreserved), "config": cfgJSON,
                "available_models": .strings(r.availableModels),
                "available_levels_by_model": .object(r.availableLevelsByModel.mapValues(JSONValue.strings)),
                "authorized_folders": .array(
                    shown.map { .object(["name": .string($0.name), "path": .string($0.path)]) }),
                "notes": .strings(r.notes.map(Security.scrubSecrets)),
            ]).prettyPrintedJSONString())
    } else {
        let cfg = localSnap.config
        let wall = (cfgJSON["stage"]?["cursor_wall"]?.boolValue ?? cfg.stage.cursorWall) ? "on" : "off"
        let snapGC = (cfgJSON["snapshot_gc"]?["enabled"]?.boolValue ?? cfg.snapshotGC.enabled) ? "on" : "off"
        print(
            "Gemini Desktop Dispatch Doctor (v\(r.version))\n  ok: \(r.ok)  app_installed: \(r.appInstalled)  "
                + "app_running: \(r.appRunning)  ax_trusted: \(r.axTrusted)  focus_preserved: \(r.focusPreserved)\n  "
                + "config(\(cfgJSON["source"]?.stringValue ?? localSnap.source.rawValue)): "
                + "\(cfgJSON["file"]?.stringValue ?? localSnap.fileURL.path) | "
                + "profile=\(cfgJSON["profile"]?.stringValue ?? cfg.profile.rawValue), "
                + "stage=\(cfgJSON["stage"]?["backend"]?.stringValue ?? cfg.stage.backend.rawValue)/"
                + "\(cfgJSON["stage"]?["edge"]?.stringValue ?? cfg.stage.edge.rawValue), "
                + "wall=\(wall), sidebar_gc=manual, snapshot_gc=\(snapGC)")
        if incM {
            for m in r.availableModels {
                print("  model \(m): \((r.availableLevelsByModel[m] ?? []).joined(separator: ", "))")
            }
        }
        if listF { for e in shown { print("  folder \(e.name): \(e.path)") } }
        for n in r.notes { print("  note: \(Security.scrubSecrets(n))") }
        if updateJSON["update_available"]?.boolValue == true {
            printUpdateHintIfAvailable(
                latest: updateJSON["latest_version"]?.stringValue, current: r.version, indent: "  ")
        }
    }
    return r.ok ? 0 : 1
}

enum SetupWizard {
    static let accessibilityDeepLink = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    static func run(args: [String], driver: any GeminiDriving) async -> Int32 {
        let json = args.contains("--json")
        let parsed: ParsedCLIArgs
        do {
            parsed = try CLIParser.parse(
                args, valued: ["--profile", "--slots-root"],
                allowedFlags: ["--non-interactive", "-y", "--yes", "--open-settings", "--json"],
                helpTokens: ["-h", "--help"], commandLabel: "`gdd setup`")
            if parsed.helpRequested {
                print(
                    "Usage: gdd setup [--non-interactive] [--profile balanced|power|fast] "
                        + "[--open-settings] [--slots-root PATH] [--json]")
                return 0
            }
            if let bad = parsed.positional.first {
                return emitCLIError("Unknown option '\(bad)' for `gdd setup`.", json: json)
            }
        } catch { return emitCLIError(error.localizedDescription, json: json) }

        var reqProfile: RoutingProfile?
        if let raw = parsed.last("--profile") {
            guard let p = RoutingProfile.parse(raw) else {
                return emitCLIError("Invalid profile '\(raw)'. Expected: balanced, power, or fast.", json: json)
            }
            reqProfile = p
        }
        let interactive =
            parsed.flags.intersection(["--non-interactive", "-y", "--yes"]).isEmpty && !json
            && (isatty(STDIN_FILENO) != 0)
        if interactive { await driver.recallWindowToMainDisplay(reason: "setup") }
        let report = await driver.doctor(includeModels: false, includeFolders: true)
        var settingsOpened = false
        if !report.axTrusted
            && (parsed.has("--open-settings")
                || (interactive
                    && {
                        print(
                            "Step 1/4 — Accessibility Trust [✗] (\(accessibilityDeepLink))\n  Open settings now? [y/N]: ",
                            terminator: "")
                        fflush(stdout)
                        return ["y", "yes", "1"].contains(readLine()?.lowerTrimmed ?? "")
                    }()))
        {
            settingsOpened =
                (try? await SubprocessRunner.run(
                    executable: "/usr/bin/open", arguments: [accessibilityDeepLink], timeoutSeconds: 10.0)).map {
                    !$0.timedOut && $0.exitCode == 0
                } ?? false
        }

        var slotsInitOk = false
        var slotInitError: String?
        var slotChecks: [(id: String, path: String, authed: Bool)] = []
        do {
            let rootURL =
                parsed.expandedPath("--slots-root").map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? GDDPaths.defaultSlotsRootURL
            slotChecks = try WorkspaceEngine(ledger: try LedgerStore.persistent(), slotsRoot: rootURL).initSlots(
                count: WorkspaceEngine.defaultSlotCount
            ).map {
                ($0.slotId, $0.path, BookmarkReader.matchAuthorizedFolder($0.path, in: report.authorizedFolders) != nil)
            }
            slotsInitOk = true
        } catch { slotInitError = error.localizedDescription }

        let authedSlots = slotChecks.filter(\.authed).map(\.id)
        let missingSlots = slotChecks.filter { !$0.authed }.map(\.id)
        var profileUpdated = false
        var activeProfile = GDDConfigStore.load().profile
        if reqProfile == nil && interactive {
            print(
                "Step 4/4 — Routing Profile [balanced/power/fast] (Enter to keep '\(activeProfile.rawValue)'): ",
                terminator: "")
            fflush(stdout)
            if let line = readLine()?.nonEmptyTrimmed, let chosen = RoutingProfile.parse(line) { reqProfile = chosen }
        }
        if let reqProfile {
            do {
                _ = try GDDConfigStore.update { $0.profile = reqProfile }
                activeProfile = GDDConfigStore.load().profile
                profileUpdated = true
            } catch {
                if interactive { await driver.releaseRecallHold(reason: "setup") }
                return emitCLIError("Failed to save routing profile: \(error.localizedDescription)", json: json)
            }
        }
        let ready = report.axTrusted && report.appInstalled && report.appRunning && slotsInitOk
        if json {
            var obj: [String: JSONValue] = [
                "ok": .bool(ready), "version": .string(Tools.version), "ready": .bool(ready),
                "ax_trusted": .bool(report.axTrusted), "accessibility_deep_link": .string(accessibilityDeepLink),
                "settings_opened": .bool(settingsOpened), "app_installed": .bool(report.appInstalled),
                "app_running": .bool(report.appRunning), "focus_preserved": .bool(report.focusPreserved),
                "profile": .string(activeProfile.rawValue), "profile_updated": .bool(profileUpdated),
                "default_concurrency": .int(activeProfile.defaultConcurrency),
                "default_desktop_model": .string(activeProfile.defaultDesktopModel),
                "profile_file": .string(GDDConfigStore.configFileURL().path),
                "ledger_db": .string(GDDPaths.defaultLedgerDatabaseURL.path), "slots_initialized": .bool(slotsInitOk),
                "slots_total": .int(slotChecks.count), "usable_slot_concurrency": .int(authedSlots.count),
                "all_slots_authorized": .bool(!slotChecks.isEmpty && missingSlots.isEmpty),
                "authorized_slots": .strings(authedSlots),
                "pending_slots": .strings(missingSlots),
                "missing_slots": .strings(missingSlots),
                "slots": .array(
                    slotChecks.map {
                        .object([
                            "slot": .string($0.id), "path": .string($0.path), "authorized": .bool($0.authed),
                            "status": .string($0.authed ? "authorized" : "pending_authorization"),
                            "inode_preserved": true,
                        ])
                    }),
                "authorized_folder_count": .int(report.authorizedFolders.count),
                "notes": .strings(report.notes.map(Security.scrubSecrets)),
            ]
            if let slotInitError { obj["slot_init_error"] = .string(slotInitError) }
            print(JSONValue.object(obj).prettyPrintedJSONString())
        } else {
            print(
                "Gemini Desktop Dispatch Setup (v\(Tools.version))\n  1. Accessibility: \(report.axTrusted ? "✓" : "✗")"
                    + "  2. Gemini.app: installed=\(report.appInstalled ? "✓" : "✗"), "
                    + "running=\(report.appRunning ? "✓" : "✗")\n  3. Slots: \(authedSlots.count)/\(slotChecks.count) "
                    + "authorized  4. Profile: \(activeProfile.rawValue)\(profileUpdated ? " [saved]" : "")")
            for s in slotChecks { print("     \(s.authed ? "✓" : "○") \(s.id): \(s.path)") }
        }
        if interactive { await driver.releaseRecallHold(reason: "setup") }
        return ready ? 0 : 1
    }
}

func runGC(args: [String], client: DaemonClient) async -> Int32 {
    let wantJSON = args.contains("--json")
    do {
        let parsed = try SidebarGCCLIParser.parse(args: args)
        if parsed.help {
            print(
                """
                Usage: gdd gc [--dry-run] [--older-than <dur>] [--include-images] [--limit <1..200>]
                              [--state-dir <path>] [--socket <path>] [--json]
                  Recycles expired gdd-managed Gemini.app sidebar conversations and heavy disk snapshots.
                  User personal chats and lightweight run deliverables (outputs/, changes.patch) are never touched.
                  Sidebar defaults: done slot 0s, failed/cancelled slot >= 30m,
                                    ask keep 10 + 5m, ask_image keep 15 + 10m (on-demand manual sweep).
                  Disk defaults: completed snapshots >= 24h, failed partial >= 72h, total cap 4 GB (auto: every 10m).
                  Durations: e.g. 0s, 30m, 2h, 24h, 7d.
                """)
            return 0
        }
        let gcClient =
            (parsed.stateDirPath != nil || parsed.socketPath != nil)
            ? DaemonClient(stateDir: parsed.resolvedStateDirURL, socketPath: parsed.socketPath) : client
        let out = await gcClient.gc(parsed.request)
        func printDiskSnapshotSummary(_ p: JSONValue, dry: Bool) {
            guard let disk = p["disk_snapshots"]?.objectValue else { return }
            let dCand = disk["candidate_count"]?.intValue ?? 0
            let dRec = UInt64(max(0, disk["reclaimed_bytes"]?.intValue ?? 0))
            let dRem = UInt64(max(0, disk["remaining_bytes"]?.intValue ?? 0))
            let dDel = disk["deleted_count"]?.intValue ?? 0
            print(
                "GDD Disk Snapshot GC: \(dry ? "candidates=\(dCand)" : "deleted=\(dDel)/\(dCand)"), "
                    + "\(dry ? "reclaimable" : "reclaimed")=\(RunSnapshotGC.formatByteCount(dRec)), "
                    + "remaining=\(RunSnapshotGC.formatByteCount(dRem)), "
                    + "active_protected=\(disk["protected_active_count"]?.intValue ?? 0) "
                    + "| outputs_and_patches_preserved=true")
        }
        if parsed.json {
            print(out.payload.prettyPrintedJSONString())
        } else if out.isError {
            StderrLog.write(out.payload["error"]?.stringValue ?? "Sidebar GC failed.")
            printDiskSnapshotSummary(out.payload, dry: parsed.request.dryRun)
        } else {
            let p = out.payload
            let dry = p["dry_run"]?.boolValue ?? parsed.request.dryRun
            let candCount = p["candidate_count"]?.intValue ?? 0
            let totalElig = p["total_eligible"]?.intValue ?? candCount
            let prot = p["skipped_protected"]?.objectValue ?? [:]
            let pImg = prot["protected_images"]?.intValue ?? 0
            let pAct = prot["active"]?.intValue ?? 0
            if dry {
                print(
                    "GDD Sidebar GC Preview (v\(Tools.version), dry-run): candidates=\(candCount)/\(totalElig) "
                        + "| protected(images=\(pImg), active=\(pAct), "
                        + "within_ttl=\(prot["within_ttl"]?.intValue ?? 0), "
                        + "cleaned=\(prot["already_cleaned"]?.intValue ?? 0)) | personal_chats_untouched=true")
                if let items = p["candidates"]?.arrayValue {
                    for item in items.prefix(20) {
                        let title = item["title"]?.stringValue ?? ""
                        let cat = item["category"]?.stringValue ?? "ask"
                        let age = item["age_seconds"]?.intValue ?? 0
                        print(
                            "  - \(item["conversation_id"]?.stringValue ?? "") [\(cat), age=\(age)s]"
                                + (title.isEmpty ? "" : " (\(title))"))
                    }
                    if items.count > 20 { print("  ... and \(items.count - 20) more") }
                }
            } else {
                print(
                    "GDD Sidebar GC (v\(Tools.version)): deleted=\(p["deleted_count"]?.intValue ?? 0), "
                        + "already_missing=\(p["already_missing_count"]?.intValue ?? 0), "
                        + "not_visible_in_sidebar=\(p["not_visible_in_sidebar_count"]?.intValue ?? 0), "
                        + "failed_or_yielded=\(p["failed_or_yielded_count"]?.intValue ?? 0) "
                        + "| candidates=\(candCount)/\(totalElig) | protected(images=\(pImg), active=\(pAct)) "
                        + "| personal_chats_untouched=true")
            }
            printDiskSnapshotSummary(p, dry: dry)
        }
        return out.isError ? 1 : 0
    } catch { return emitCLIError(error.localizedDescription, json: wantJSON) }
}

func runProfile(args: [String], client: DaemonClient) async -> Int32 {
    let wantJSON = args.contains("--json")
    do {
        let p = try CLIParser.parse(
            args, valued: [], allowedFlags: ["--json"], helpTokens: ["-h", "--help"], commandLabel: "`gdd profile`")
        if p.helpRequested {
            print("Usage: gdd profile [balanced|power|fast] [--json]")
            return 0
        }
        let toolArgs: [String: JSONValue] =
            p.positional.first.map { ["scope": "profile", "set_profile": .string($0)] }
            ?? ["scope": "profile"]
        let out = await client.executeTool(name: "inspect", arguments: .object(toolArgs))
        if p.has("--json") { return emitToolOutcome(out) }
        if out.isError {
            StderrLog.write(out.payload["error"]?.stringValue ?? "Profile error.")
        } else {
            let verb = (out.payload["updated"]?.boolValue ?? false) ? "Updated" : "Active"
            print(
                "\(verb) routing profile: \(out.payload["profile"]?.stringValue ?? "balanced") "
                    + "(concurrency=\(out.payload["default_concurrency"]?.intValue ?? 2), "
                    + "desktop_model=\(out.payload["default_desktop_model"]?.stringValue ?? "carbon"))")
        }
        return out.isError ? 1 : 0
    } catch { return emitCLIError(error.localizedDescription, json: wantJSON) }
}

func runAsk(args: [String], client: DaemonClient) async -> Int32 {
    do {
        let valuedKeys = [
            "--model", "--level", "--mode", "--folder", "--repo", "--diff", "--output-file", "--intent",
        ]
        let p = try CLIParser.parse(
            args, valued: Set(valuedKeys + ["--wait-seconds"]), allowedFlags: ["--detach", "--review-gate"],
            commandLabel: "`gdd ask`")
        guard let prompt = p.positional.joined(separator: " ").nonEmptyTrimmed else {
            return emitCLIError("Missing prompt text for `gdd ask`.", json: false)
        }
        var map: [String: JSONValue] = ["prompt": .string(prompt)]
        copyValuedFlags(valuedKeys, from: p, into: &map)
        if let ws = p.last("--wait-seconds") {
            map["wait_seconds"] = .int(try parseWaitRange(ws, flagLabel: "--wait-seconds"))
        }
        if p.has("--detach") { map["detach"] = true }
        if p.has("--review-gate") { map["review_gate"] = true }
        return emitToolOutcome(await client.executeTool(name: "dispatch", arguments: .object(map)))
    } catch { return emitCLIError(error.localizedDescription, json: false) }
}

func runSlot(args: [String], client: DaemonClient) async -> Int32 {
    do {
        let p = try CLIParser.parse(
            args, valued: [], allowedFlags: ["--stdin-json"], helpTokens: ["-h", "--help"], commandLabel: "`gdd slot`")
        if p.helpRequested {
            print("Usage: gdd slot [status|init|release] [<slot|lease_id>] | gdd slot --stdin-json")
            return 0
        }
        var map = p.has("--stdin-json") ? try readStdinJSONObject() : [:]
        map["scope"] = "slots"
        if !p.has("--stdin-json") {
            map["slot_action"] = .string(p.positional.first ?? "status")
            if p.positional.count > 1 { map["slot"] = .string(p.positional[1]) }
        }
        return emitToolOutcome(await client.executeTool(name: "inspect", arguments: .object(map)))
    } catch { return emitCLIError(error.localizedDescription, json: true) }
}

func runVersion(args: [String]) -> Int32 {
    let wantJSON = args.contains("--json")
    do {
        let p = try CLIParser.parse(
            args, valued: ["--state-dir"], allowedFlags: ["--json"], helpTokens: ["-h", "--help"],
            commandLabel: "`gdd version`")
        if p.helpRequested {
            print("Usage: gdd version [--state-dir <path>] [--json]")
            return 0
        }
        guard p.positional.isEmpty else {
            return emitCLIError("Unexpected argument '\(p.positional[0])' for `gdd version`.", json: wantJSON)
        }
        let snap = UpdateChecker.cachedSnapshot(
            stateDir: GDDPaths.resolveStateDirURL(stateDirPath: p.expandedPath("--state-dir")))
        if p.has("--json") {
            print(
                JSONValue.object([
                    "ok": true, "version": .string(Tools.version), "update": snap.toInspectJSON(),
                ]).prettyPrintedJSONString())
        } else {
            print("gdd v\(Tools.version)")
            if snap.enabled, snap.updateAvailable {
                printUpdateHintIfAvailable(latest: snap.latestVersion, current: Tools.version)
            }
        }
        return 0
    } catch { return emitCLIError(error.localizedDescription, json: wantJSON) }
}

let command = cliArgs.first ?? "mcp"
let subArgs = Array(cliArgs.dropFirst())
let client = DaemonClient()
switch command {
case "mcp": await MCPServer(client: client).run()
case "daemon": exit(await DaemonCommand.run(args: subArgs))
case "stage": exit(await StageCommand.run(args: subArgs))
case "setup": exit(await SetupWizard.run(args: subArgs, driver: DaemonBackedDoctorDriver(client: client)))
case "profile": exit(await runProfile(args: subArgs, client: client))
case "dispatch", "continue": exit(await runStdinTool(command, subcommand: command, args: subArgs, client: client))
case "inspect": exit(await runInspect(args: subArgs, client: client))
case "doctor": exit(await runDoctor(args: subArgs, client: client))
case "wait": exit(await runWait(args: subArgs, client: client))
case "gc": exit(await runGC(args: subArgs, client: client))
case "ask": exit(await runAsk(args: subArgs, client: client))
case "slot": exit(await runSlot(args: subArgs, client: client))
case "update":
    let res = await UpdateChecker.runCLI(args: subArgs)
    if !res.stdout.isEmpty { print(res.stdout) }
    if !res.stderr.isEmpty { StderrLog.write(res.stderr) }
    exit(res.exitCode)
case "version", "--version", "-v": exit(runVersion(args: subArgs))
case "-h", "--help", "help": printUsage()
default:
    StderrLog.write("Unknown subcommand '\(command)'.")
    printUsage()
    exit(1)
}
