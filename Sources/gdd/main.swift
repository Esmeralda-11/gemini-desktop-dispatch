import Darwin
import Foundation
import GDDCore
import GeminiAX

// MARK: - Zero-AppKit / Zero-AX / Zero-Socket Lifecycle Hook Fast-Path (~3-5ms read-only WAL exit)
let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.first == "hook" {
    let eventName = cliArgs.dropFirst().first ?? ""
    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    let out = HookEngine.handleEvent(eventName: eventName, stdinData: stdinData)
    try? FileHandle.standardOutput.write(contentsOf: out)
    exit(0)
}

// MARK: - Real Main-Thread AppKit (.prohibited) Resident Single-Engine Entry (`gdd daemon [serve]`)
if cliArgs.first == "daemon" {
    let daemonArgs = Array(cliArgs.dropFirst())
    if DaemonCommand.isForegroundServeInvocation(args: daemonArgs) {
        exit(DaemonCommand.runServeSynchronouslyOnMainThread(args: daemonArgs))
    }
}

func printUsage() {
    print("""
    gdd — Pure macOS Swift 6 Single-Engine Gemini Desktop Dispatch (v\(Tools.version))

    Usage:
      gdd [mcp]                                         Run thin MCP JSON-RPC 2.0 client over stdio -> gdd.sock
      gdd hook <PreInvocation|Stop|PreToolUse|codex-prompt|codex-stop>
                                                        Zero-AppKit / Zero-Socket read-only WAL hook (~3-5ms)
      gdd daemon [serve|status|ping|health|stop|stage-status|stage-on|stage-off|park|recall] [--json]
                                                        Single resident engine, virtual stage, cursor fence & background keeper
      gdd setup [--non-interactive] [--profile balanced|power|fast] [--open-settings] [--json]
                                                        Interactive onboarding & 6-slot readiness wizard
      gdd profile [balanced|power|fast] [--json]        Inspect or set persistent routing profile
      gdd dispatch --stdin-json [--no-wait]             Forward `dispatch` tool to resident daemon
      gdd continue --stdin-json [--no-wait]             Forward `continue` tool to resident daemon
      gdd inspect [summary|doctor|slots|api|profile] [--models] [--list-folders] [--json]
                                                        Forward `inspect` diagnostics & status to resident daemon
      gdd doctor [--models] [--list-folders] [--include-private-folders] [--self-test] [--json]
                                                        Check Gemini.app, Accessibility, SQLite WAL, hooks & 6 slots
      gdd ask "<text>" [--model M] [--level L] [--mode ask|task] [--folder P] [--repo P] [--diff D]
                                                        Parse and dispatch an @g / @g2 command or prompt
      gdd wait (--job-id <id> | --job-ids <a,b>) [--wait-mode all|any] [--timeout <1..1800>] [--output-file <path>]
                                                        Background wait for 1..12 runs via resident daemon
      gdd slot (--stdin-json | status | init | release) Manage ~/gemini-slots/slot-1..6 via resident daemon
      gdd api (--stdin-json | status)                   Check official Gemini API multimedia status
    """)
}

func readStdinJSONObject() throws -> [String: JSONValue] {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty else { throw CommandParseError.invalidInput("Expected JSON object on stdin, got empty input.") }
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    guard case .object(let dict) = decoded else { throw CommandParseError.invalidInput("Expected a JSON object on stdin.") }
    return dict
}

func runStdinTool(_ toolName: String, subcommand: String, args: [String], client: DaemonClient) async -> Int32 {
    guard args.contains("--stdin-json") else {
        print(ToolCallOutcome.error("Usage: gdd \(subcommand) --stdin-json [--no-wait]").payload.prettyPrintedJSONString())
        return 1
    }
    do {
        var payload = try readStdinJSONObject()
        if args.contains("--no-wait") && payload["detach"] == nil && payload["no_wait"] == nil { payload["detach"] = .bool(true) }
        let outcome = await client.executeTool(name: toolName, arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

func runProfile(args: [String], client: DaemonClient) async -> Int32 {
    var outputJSON = false, targetProfile: String? = nil
    for arg in args {
        if arg == "--json" { outputJSON = true }
        else if arg == "-h" || arg == "--help" { print("Usage: gdd profile [balanced|power|fast] [--json]"); return 0 }
        else if arg.hasPrefix("-") { StderrLog.write("Unknown option '\(arg)'"); return 1 }
        else if targetProfile == nil { targetProfile = arg }
    }
    var toolArgs: [String: JSONValue] = ["scope": .string("profile")]
    if let targetProfile { toolArgs["set_profile"] = .string(targetProfile) }
    let outcome = await client.executeTool(name: "inspect", arguments: .object(toolArgs))
    if outputJSON {
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    }
    if outcome.isError {
        StderrLog.write(outcome.payload["error"]?.stringValue ?? "Profile error.")
        return 1
    }
    let prof = outcome.payload["profile"]?.stringValue ?? "balanced"
    let conc = outcome.payload["default_concurrency"]?.intValue ?? 2
    let model = outcome.payload["default_desktop_model"]?.stringValue ?? "carbon"
    let verb = (outcome.payload["updated"]?.boolValue ?? false) ? "Updated routing profile" : "Active routing profile"
    print("\(verb): \(prof) (concurrency=\(conc), desktop_model=\(model))")
    return 0
}

func runInspect(args: [String], client: DaemonClient) async -> Int32 {
    do {
        var payload: [String: JSONValue] = [:]
        if args.contains("--stdin-json") {
            payload = try readStdinJSONObject()
        } else {
            var positional: [String] = [], i = 0
            while i < args.count {
                let arg = args[i]
                switch arg {
                case "--json": i += 1
                case "--models", "--include-models": payload["include_models"] = .bool(true); i += 1
                case "--list-folders": payload["list_folders"] = .bool(true); i += 1
                case "--set-profile", "--slot-action", "--slot":
                    guard i + 1 < args.count else { throw CommandParseError.invalidInput("Missing value for \(arg)") }
                    payload[String(arg.dropFirst(2)).replacingOccurrences(of: "-", with: "_")] = .string(args[i + 1]); i += 2
                default:
                    if arg.hasPrefix("--set-profile=") { payload["set_profile"] = .string(String(arg.dropFirst(14))) }
                    else if arg.hasPrefix("--slot-action=") { payload["slot_action"] = .string(String(arg.dropFirst(14))) }
                    else if arg.hasPrefix("--slot=") { payload["slot"] = .string(String(arg.dropFirst(7))) }
                    else if arg.hasPrefix("-") { throw CommandParseError.invalidInput("Unknown option '\(arg)'") }
                    else { positional.append(arg) }
                    i += 1
                }
            }
            if let scope = positional.first, !scope.isEmpty { payload["scope"] = .string(scope.lowercased()) }
            else if payload["set_profile"] == nil && payload["slot_action"] == nil { payload["scope"] = .string("summary") }
        }
        let outcome = await client.executeTool(name: "inspect", arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

func runWait(args: [String], client: DaemonClient) async -> Int32 {
    var jobIds: [String] = [], waitSeconds: Int? = nil, waitMode: String? = nil, outputFile: String? = nil
    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--job-id", i + 1 < args.count { jobIds.append(args[i + 1]); i += 2 }
        else if arg.hasPrefix("--job-id=") { jobIds.append(String(arg.dropFirst(9))); i += 1 }
        else if arg == "--job-ids", i + 1 < args.count {
            jobIds.append(contentsOf: args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }); i += 2
        } else if arg.hasPrefix("--job-ids=") {
            jobIds.append(contentsOf: String(arg.dropFirst(10)).split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }); i += 1
        } else if arg == "--wait-mode", i + 1 < args.count { waitMode = args[i + 1]; i += 2 }
        else if arg.hasPrefix("--wait-mode=") { waitMode = String(arg.dropFirst(12)); i += 1 }
        else if arg == "--output-file", i + 1 < args.count { outputFile = args[i + 1]; i += 2 }
        else if arg.hasPrefix("--output-file=") { outputFile = String(arg.dropFirst(14)); i += 1 }
        else if (arg == "--wait-seconds" || arg == "--timeout"), i + 1 < args.count, let v = Int(args[i + 1]) { waitSeconds = v; i += 2 }
        else if arg.hasPrefix("--timeout="), let v = Int(arg.dropFirst(10)) { waitSeconds = v; i += 1 }
        else if arg.hasPrefix("--wait-seconds="), let v = Int(arg.dropFirst(15)) { waitSeconds = v; i += 1 }
        else if arg.hasPrefix("-") {
            print(ToolCallOutcome.error("Unknown or malformed option '\(arg)' for `gdd wait`.").payload.prettyPrintedJSONString())
            return 1
        } else { i += 1 }
    }
    let cleanIds = jobIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !cleanIds.isEmpty else {
        print(ToolCallOutcome.error("Usage: gdd wait (--job-id <id> | --job-ids <a,b>) [--wait-mode all|any] [--timeout <1..1800>] [--output-file <path>]").payload.prettyPrintedJSONString())
        return 1
    }
    let resolvedWaitSec = waitSeconds.map { min(1800, max(1, $0)) } ?? 1200
    var toolArgs: [String: JSONValue] = ["action": .string("wait"), "wait_seconds": .int(resolvedWaitSec)]
    if cleanIds.count == 1 { toolArgs["job_id"] = .string(cleanIds[0]) }
    else { toolArgs["job_ids"] = .array(cleanIds.map(JSONValue.string)) }
    if let waitMode { toolArgs["wait_mode"] = .string(waitMode) }
    if let outputFile { toolArgs["output_file"] = .string(outputFile) }

    let started = Date()
    let heartbeat = Task.detached {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled else { break }
            StderrLog.write("[gdd wait] \(Int(Date().timeIntervalSince(started)))s elapsed waiting on \(cleanIds.joined(separator: ", "))")
        }
    }
    defer { heartbeat.cancel() }
    let outcome = await client.executeTool(name: "continue", arguments: .object(toolArgs))
    print(outcome.payload.prettyPrintedJSONString())
    return outcome.isError ? 1 : 0
}

func runAsk(args: [String], client: DaemonClient) async -> Int32 {
    var toolArgs: [String: JSONValue] = [:], positional: [String] = [], i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--model", "--level", "--preset", "--mode", "--folder", "--repo", "--diff", "--output-file", "--intent":
            guard i + 1 < args.count else { StderrLog.write("Missing value for \(arg)"); return 1 }
            toolArgs[String(arg.dropFirst(2)).replacingOccurrences(of: "-", with: "_")] = .string(args[i + 1]); i += 2
        case "--wait-seconds":
            guard i + 1 < args.count, let n = Int(args[i + 1]) else { StderrLog.write("Invalid --wait-seconds"); return 1 }
            toolArgs["wait_seconds"] = .int(n); i += 2
        case "--detach", "--no-wait": toolArgs["detach"] = .bool(true); i += 1
        case "--review-gate": toolArgs["review_gate"] = .bool(true); i += 1
        default: positional.append(arg); i += 1
        }
    }
    let prompt = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { StderrLog.write("Missing prompt text for `gdd ask`."); return 1 }
    toolArgs["prompt"] = .string(prompt)
    let outcome = await client.executeTool(name: "dispatch", arguments: .object(toolArgs))
    print(outcome.payload.prettyPrintedJSONString())
    return outcome.isError ? 1 : 0
}

struct DaemonBackedDoctorDriver: GeminiDriving {
    let client: DaemonClient

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        let outcome = await client.executeTool(
            name: "inspect",
            arguments: .object([
                "scope": .string("doctor"),
                "include_models": .bool(includeModels),
                "list_folders": .bool(includeFolders),
            ])
        )
        let errCode = outcome.payload["error_code"]?.stringValue ?? ""
        if errCode != "daemon_unavailable", errCode != "daemon_timeout",
           let obj = outcome.payload.objectValue, obj["app_installed"] != nil {
            let models = (obj["available_models"]?.arrayValue ?? []).compactMap(\.stringValue)
            var levels: [String: [String]] = [:]
            if let lvlObj = obj["available_levels_by_model"]?.objectValue {
                for (k, v) in lvlObj { levels[k] = (v.arrayValue ?? []).compactMap(\.stringValue) }
            }
            let folders: [AuthorizedFolderEntry] = includeFolders
                ? BookmarkReader.readAuthorizedFolders()
                : (obj["authorized_folders"]?.arrayValue ?? []).compactMap { item in
                    guard let p = item["path"]?.stringValue else { return nil }
                    return AuthorizedFolderEntry(path: p, name: item["name"]?.stringValue)
                }
            return DoctorReport(
                ok: obj["ok"]?.boolValue ?? false,
                version: obj["version"]?.stringValue ?? Tools.version,
                appInstalled: obj["app_installed"]?.boolValue ?? false,
                appRunning: obj["app_running"]?.boolValue ?? false,
                axTrusted: obj["ax_trusted"]?.boolValue ?? false,
                focusPreserved: obj["focus_preserved"]?.boolValue ?? true,
                availableModels: models,
                availableLevelsByModel: levels,
                authorizedFolders: folders,
                notes: (obj["notes"]?.arrayValue ?? []).compactMap(\.stringValue)
            )
        }
        var fallback = await GeminiDriver().doctor(includeModels: includeModels, includeFolders: includeFolders)
        fallback.notes.append("daemon_unreachable_local_readonly_fallback")
        return fallback
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        throw DriverError.notImplemented("Thin CLI shell does not submit directly.")
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        throw DriverError.notImplemented("Thin CLI shell does not read directly.")
    }

    func recallWindowToMainDisplay(reason: String) async {
        _ = try? await client.stage(.recall(reason: reason))
    }
}

func runDoctor(args: [String], client: DaemonClient) async -> Int32 {
    let includeModels = args.contains("--models") || args.contains("--include-models")
    let includePrivateFolders = args.contains("--include-private-folders")
    let listFolders = args.contains("--list-folders") || includePrivateFolders
    let outputJSON = args.contains("--json")
    let doctorDriver = DaemonBackedDoctorDriver(client: client)
    if args.contains("--self-test") {
        return await runSelfTest(listFolders: true, outputJSON: outputJSON, driver: doctorDriver)
    }
    if outputJSON {
        let outcome = await client.executeTool(
            name: "inspect",
            arguments: .object(["scope": .string("doctor"), "include_models": .bool(includeModels), "list_folders": .bool(listFolders)])
        )
        let errCode = outcome.payload["error_code"]?.stringValue ?? ""
        if errCode == "daemon_unavailable" || errCode == "daemon_timeout" {
            let fallback = await doctorDriver.doctor(includeModels: includeModels, includeFolders: listFolders)
            let shown = includePrivateFolders ? fallback.authorizedFolders : fallback.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
            let payload = JSONValue.object([
                "ok": .bool(fallback.ok), "version": .string(fallback.version), "scope": .string("doctor"),
                "execution_mode": .string("local_fallback"),
                "app_installed": .bool(fallback.appInstalled), "app_running": .bool(fallback.appRunning),
                "ax_trusted": .bool(fallback.axTrusted), "focus_preserved": .bool(fallback.focusPreserved),
                "available_models": .array(fallback.availableModels.map(JSONValue.string)),
                "available_levels_by_model": .object(fallback.availableLevelsByModel.mapValues { .array($0.map(JSONValue.string)) }),
                "authorized_folders": .array(shown.map { .object(["name": .string($0.name), "path": .string($0.path)]) }),
                "notes": .array(fallback.notes.map { .string(Security.scrubSecrets($0)) }),
            ])
            print(payload.prettyPrintedJSONString())
            return fallback.ok ? 0 : 1
        }
        var payload = outcome.payload
        if listFolders, includePrivateFolders, var obj = payload.objectValue {
            let diskFolders = BookmarkReader.readAuthorizedFolders()
            obj["authorized_folders"] = .array(diskFolders.map { .object(["name": .string($0.name), "path": .string($0.path)]) })
            payload = .object(obj)
        }
        print(payload.prettyPrintedJSONString())
        return (payload["ok"]?.boolValue ?? false) ? 0 : 1
    }
    let report = await doctorDriver.doctor(includeModels: includeModels, includeFolders: listFolders)
    print("Gemini Desktop Dispatch Doctor (v\(report.version))")
    print("  ok:              \(report.ok)")
    print("  app_installed:   \(report.appInstalled)")
    print("  app_running:     \(report.appRunning)")
    print("  ax_trusted:      \(report.axTrusted)")
    print("  focus_preserved: \(report.focusPreserved)")
    if includeModels {
        print("  models:          \(report.availableModels.isEmpty ? "(none)" : report.availableModels.joined(separator: ", "))")
        for m in report.availableModels {
            let lvls = report.availableLevelsByModel[m] ?? []
            print("    - \(m): \(lvls.isEmpty ? "(default)" : lvls.joined(separator: ", "))")
        }
    }
    if listFolders {
        let shown = includePrivateFolders ? report.authorizedFolders : report.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
        print("  folders (\(shown.count)):")
        for e in shown { print("    - \(e.name): \(e.path)") }
    }
    for note in report.notes { print("  note:            \(Security.scrubSecrets(note))") }
    return report.ok ? 0 : 1
}

func runSelfTest(listFolders: Bool, outputJSON: Bool, driver: any GeminiDriving) async -> Int32 {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    var sqliteOK = false, hookOK = false, hookLatencyMs = 0.0
    if let ledger = try? LedgerStore.persistent(stateDir: tmpDir) {
        _ = ledger.summary(); sqliteOK = true
        let t0 = Date()
        let preOut = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: Data(#"{"hookEventName":"PreInvocation","conversationId":"selftest","invocationNum":0,"lastUserInput":"@g[hydrogen low] test"}"#.utf8), stateDir: tmpDir)
        let stopOut = HookEngine.handleEvent(eventName: "Stop", stdinData: Data(#"{"hookEventName":"Stop","conversationId":"selftest","continuationActive":false}"#.utf8), stateDir: tmpDir)
        hookLatencyMs = (Date().timeIntervalSince(t0) * 1000.0).rounded()
        hookOK = !preOut.isEmpty && String(decoding: stopOut, as: UTF8.self).contains(#""stop""#) && ledger.latestActiveTurnIntent(conversationId: "selftest")?.allowDowngrade == true
    }
    let report = await driver.doctor(includeModels: false, includeFolders: listFolders)
    let slotsRoot = GDDPaths.defaultSlotsRootURL, totalSlots = WorkspaceEngine.defaultSlotCount
    let slotIds = (1...totalSlots).map { "slot-\($0)" }
    let existingSlots = slotIds.filter { FileManager.default.fileExists(atPath: slotsRoot.appendingPathComponent($0).path) }
    let authorizedSlots = slotIds.filter { BookmarkReader.matchAuthorizedFolder(slotsRoot.appendingPathComponent($0).path, in: report.authorizedFolders) != nil }
    let allPass = sqliteOK && hookOK && report.ok
    if outputJSON {
        print(JSONValue.object([
            "ok": .bool(allPass), "version": .string(Tools.version),
            "checks": .object([
                "sqlite_wal": .bool(sqliteOK), "hook_engine": .bool(hookOK), "hook_roundtrip_ms": .double(hookLatencyMs),
                "app_installed": .bool(report.appInstalled), "app_running": .bool(report.appRunning), "ax_trusted": .bool(report.axTrusted),
                "slots_total": .int(totalSlots), "slots_present": .int(existingSlots.count),
                "authorized_slots": .array(authorizedSlots.map(JSONValue.string)),
                "mcp_tools_count": .int(Tools.definitions.count),
            ]),
        ]).prettyPrintedJSONString())
    } else {
        print("Gemini Desktop Dispatch Self-Test (v\(Tools.version))")
        print("  sqlite_wal:        \(sqliteOK ? "✓" : "✗")")
        print("  hook_engine:       \(hookOK ? "✓" : "✗") (\(Int(hookLatencyMs))ms round-trip)")
        print("  gemini_app_ready:  \(report.ok ? "✓" : "✗")")
        print("  slots_authorized:  \(authorizedSlots.count)/\(totalSlots) ready")
    }
    return allPass ? 0 : 1
}

// MARK: - Main Command Router (Thin DaemonClient Shell)

let command = cliArgs.first ?? "mcp"
let subArgs = Array(cliArgs.dropFirst())
let client = DaemonClient()

switch command {
case "mcp":
    await MCPServer(client: client).run()
case "daemon":
    exit(await DaemonCommand.run(args: subArgs))
case "setup":
    exit(await SetupWizard.run(args: subArgs, driver: DaemonBackedDoctorDriver(client: client)))
case "profile":
    exit(await runProfile(args: subArgs, client: client))
case "dispatch", "batch":
    exit(await runStdinTool("dispatch", subcommand: command, args: subArgs, client: client))
case "continue", "followup":
    exit(await runStdinTool("continue", subcommand: command, args: subArgs, client: client))
case "inspect":
    exit(await runInspect(args: subArgs, client: client))
case "doctor":
    exit(await runDoctor(args: subArgs, client: client))
case "wait":
    exit(await runWait(args: subArgs, client: client))
case "ask":
    exit(await runAsk(args: subArgs, client: client))
case "slot":
    let act = subArgs.first ?? "status"
    var map: [String: JSONValue] = ["scope": .string("slots"), "slot_action": .string(act)]
    if subArgs.contains("--stdin-json"), let parsed = try? readStdinJSONObject() {
        map = parsed; map["scope"] = .string("slots")
    } else if subArgs.count > 1, !subArgs[1].hasPrefix("-") {
        map["slot"] = .string(subArgs[1])
    }
    let out = await client.executeTool(name: "inspect", arguments: .object(map))
    print(out.payload.prettyPrintedJSONString())
    exit(out.isError ? 1 : 0)
case "api":
    let out = await client.executeTool(name: "inspect", arguments: .object(["scope": .string("api")]))
    print(out.payload.prettyPrintedJSONString())
    exit(out.isError ? 1 : 0)
case "-h", "--help", "help":
    printUsage()
default:
    StderrLog.write("Unknown subcommand '\(command)'.")
    printUsage()
    exit(1)
}
