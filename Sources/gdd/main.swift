import Darwin
import Foundation
import GDDCore
import GeminiAX

// MARK: - Zero-AppKit / Zero-AX Lifecycle Hook Fast-Path (~7ms fast-exit)
// Runs BEFORE instantiating `GeminiDriver()` so Antigravity lifecycle hooks never touch AppKit or Accessibility.
let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.first == "hook" {
    let eventName = cliArgs.dropFirst().first ?? ""
    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    let out = HookEngine.handleEvent(eventName: eventName, stdinData: stdinData)
    try? FileHandle.standardOutput.write(contentsOf: out)
    exit(0)
}

// MARK: - Real Main-Thread AppKit (.prohibited) Daemon Entries (`gdd daemon` & `gdd stage serve`)
// Must run synchronously on the OS main thread BEFORE Swift's top-level `await` enters `dispatch_main()`,
// so `NSApplication.shared.run()` and `CFRunLoopGetMain()` deliver `NSEvent` Cursor Electronic Fence,
// `NSWorkspace`, `didChangeScreenParameters`, and `AXObserver` events reliably.
if cliArgs.first == "daemon" {
    let daemonArgs = Array(cliArgs.dropFirst())
    if DaemonCommand.isForegroundServeInvocation(args: daemonArgs) {
        exit(DaemonCommand.runServeSynchronouslyOnMainThread(args: daemonArgs))
    }
}
if cliArgs.first == "stage", cliArgs.dropFirst().first == "serve" {
    exit(StageCommand.runServeSynchronouslyOnMainThread(args: Array(cliArgs.dropFirst(2))))
}

func makePersistentExecutor(
    driver: any GeminiDriving,
    deadlineOverrideSeconds: TimeInterval? = nil,
    progressHeartbeatSeconds: TimeInterval? = nil
) throws -> ToolExecutor {
    try ToolExecutor(
        driver: driver,
        uiLock: UILock.persistent(),
        deadlineOverrideSeconds: deadlineOverrideSeconds,
        progressHeartbeatSeconds: progressHeartbeatSeconds
    )
}

func printUsage() {
    print("""
    gdd — Pure macOS Swift 6 Single-Binary Gemini Desktop Dispatch (v\(Tools.version))

    Usage:
      gdd [mcp]                                         Run MCP JSON-RPC 2.0 server over stdio (default)
      gdd hook <PreInvocation|Stop|PreToolUse|codex-prompt|codex-stop>
                                                        Zero-AppKit Antigravity & Codex lifecycle hook handler (~7-14ms)
      gdd setup [--non-interactive] [--profile balanced|power|fast] [--open-settings] [--json]
                                                        Interactive onboarding & 6-slot readiness wizard
      gdd profile [balanced|power|fast] [--json]        Inspect or set persistent routing profile
      gdd dispatch --stdin-json [--no-wait]             Run `dispatch` tool from JSON on stdin
      gdd continue --stdin-json [--no-wait]             Run `continue` tool from JSON on stdin
      gdd inspect [summary|doctor|slots|factory|api|profile] [--models] [--list-folders] [--json]
                                                        Run `inspect` diagnostics & status
      gdd doctor [--models] [--list-folders] [--include-private-folders] [--self-test] [--json]
                                                        Check Gemini.app, Accessibility, SQLite WAL, hooks & 6 slots
      gdd ask "<text>" [--model M] [--level L] [--mode ask|task] [--folder P] [--repo P] [--diff D]
                                                        Parse and run an @g / @g2 command or prompt
      gdd wait (--job-id <id> | --job-ids <a,b>) [--wait-mode all|any] [--timeout <1..1800>] [--output-file <path>]
                                                        Zero-token background wait for 1..12 runs (auto-drains queue, 60s stderr heartbeat & writes output_file)
      gdd slot (--stdin-json | status | init)           Manage ~/gemini-slots/slot-1..6 natively
      gdd daemon [serve|status|ping|stop] [--json]      Unified resident engine, virtual stage, cursor fence & queue keeper
      gdd stage <serve|status|on|off|park|recall> [--json]
                                                        Manage zero-disturbance off-corner virtual stage
      gdd api (--stdin-json | status)                   Check official Gemini API multimedia status
    """)
}

func readStdinJSONObject() throws -> [String: JSONValue] {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard !data.isEmpty else {
        throw CommandParseError.invalidInput("Expected JSON object on stdin, got empty input.")
    }
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    guard case .object(let dict) = decoded else {
        throw CommandParseError.invalidInput("Expected a JSON object on stdin.")
    }
    return dict
}

func runDoctor(args: [String], driver: any GeminiDriving) async -> Int32 {
    let includeModels = args.contains("--models") || args.contains("--include-models")
    let includePrivateFolders = args.contains("--include-private-folders")
    let listFolders = args.contains("--list-folders") || includePrivateFolders
    let selfTest = args.contains("--self-test")
    let outputJSON = args.contains("--json")

    if selfTest {
        return await runSelfTest(driver: driver, listFolders: true, outputJSON: outputJSON)
    }

    if outputJSON {
        do {
            let outcome = try await makePersistentExecutor(driver: driver).execute(
                name: "inspect",
                arguments: .object([
                    "scope": .string("doctor"),
                    "include_models": .bool(includeModels),
                    "list_folders": .bool(listFolders),
                ])
            )
            var payload = outcome.payload
            if listFolders, includePrivateFolders, var obj = payload.objectValue {
                let fullDoc = await driver.doctor(includeModels: false, includeFolders: true)
                obj["authorized_folders"] = .array(
                    fullDoc.authorizedFolders.map { .object(["name": .string($0.name), "path": .string($0.path)]) }
                )
                payload = .object(obj)
            }
            print(payload.prettyPrintedJSONString())
            return (payload["ok"]?.boolValue ?? false) ? 0 : 1
        } catch {
            print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
            return 1
        }
    }

    let report: DoctorReport
    if includeModels {
        do {
            report = try await UILock.persistent().withLock {
                await driver.doctor(includeModels: true, includeFolders: listFolders)
            }
        } catch {
            StderrLog.write("Doctor lock error: \(error.localizedDescription)")
            return 1
        }
    } else {
        report = await driver.doctor(includeModels: false, includeFolders: listFolders)
    }

    print("Gemini Desktop Dispatch Doctor (v\(report.version))")
    print("  ok:              \(report.ok)")
    print("  app_installed:   \(report.appInstalled)")
    print("  app_running:     \(report.appRunning)")
    print("  ax_trusted:      \(report.axTrusted)")
    print("  focus_preserved: \(report.focusPreserved)")
    if includeModels {
        print("  models:          \(report.availableModels.isEmpty ? "(none)" : report.availableModels.joined(separator: ", "))")
        for model in report.availableModels {
            let lvls = report.availableLevelsByModel[model] ?? []
            print("    - \(model): \(lvls.isEmpty ? "(default)" : lvls.joined(separator: ", "))")
        }
    }
    if listFolders {
        if includePrivateFolders {
            print("  folders (\(report.authorizedFolders.count)):")
            for entry in report.authorizedFolders {
                print("    - \(entry.name): \(entry.path)")
            }
        } else {
            let slotFolders = report.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
            let hiddenCount = report.authorizedFolders.count - slotFolders.count
            print("  folders (\(slotFolders.count)):")
            for entry in slotFolders {
                print("    - \(entry.name): \(entry.path)")
            }
            if hiddenCount > 0 {
                print("    (+ \(hiddenCount) other authorized folder(s) omitted for privacy; pass --include-private-folders to inspect locally)")
            }
        }
    }
    for note in report.notes {
        print("  note:            \(Security.scrubSecrets(note))")
    }
    return report.ok ? 0 : 1
}

func runSelfTest(driver: any GeminiDriving, listFolders: Bool, outputJSON: Bool) async -> Int32 {
    var checks: [String: JSONValue] = [:]
    var allPass = true

    // 1. SQLite WAL ledger smoke check on an isolated temporary DB.
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-selftest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    var sqliteOK = false
    var hookOK = false
    var hookLatencyMs = 0.0
    do {
        let ledger = try LedgerStore.persistent(stateDir: tmpDir)
        let _ = ledger.summary()
        sqliteOK = true

        let t0 = Date()
        let samplePre = Data(#"{"hookEventName":"PreInvocation","conversationId":"selftest","invocationNum":0,"lastUserInput":"@g[hydrogen low] test"}"#.utf8)
        let preOut = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: samplePre, stateDir: tmpDir)
        let sampleStop = Data(#"{"hookEventName":"Stop","conversationId":"selftest","continuationActive":false}"#.utf8)
        let stopOut = HookEngine.handleEvent(eventName: "Stop", stdinData: sampleStop, stateDir: tmpDir)
        hookLatencyMs = (Date().timeIntervalSince(t0) * 1000.0).rounded()
        let intent = ledger.latestActiveTurnIntent(conversationId: "selftest")
        hookOK = !preOut.isEmpty
            && String(decoding: stopOut, as: UTF8.self).contains(#""stop""#)
            && intent?.allowDowngrade == true
    } catch {
        sqliteOK = false
    }
    checks["sqlite_wal"] = .bool(sqliteOK)
    checks["hook_engine"] = .bool(hookOK)
    checks["hook_roundtrip_ms"] = .double(hookLatencyMs)
    if !sqliteOK || !hookOK { allPass = false }

    // 2. Live Gemini.app & authorized 6-slot check.
    let report = await driver.doctor(includeModels: false, includeFolders: listFolders)
    let slotsRoot = GDDPaths.defaultSlotsRootURL
    let totalSlots = WorkspaceEngine.defaultSlotCount
    let slotIds = (1...totalSlots).map { "slot-\($0)" }
    let existingSlots = slotIds.filter {
        FileManager.default.fileExists(atPath: slotsRoot.appendingPathComponent($0).path)
    }
    let authorizedSlots = slotIds.filter { sid in
        let slotPath = slotsRoot.appendingPathComponent(sid).path
        return BookmarkReader.matchAuthorizedFolder(slotPath, in: report.authorizedFolders) != nil
    }
    let pendingSlots = slotIds.filter { !authorizedSlots.contains($0) }
    let profile = ProfileStore.load()
    checks["app_installed"] = .bool(report.appInstalled)
    checks["app_running"] = .bool(report.appRunning)
    checks["ax_trusted"] = .bool(report.axTrusted)
    checks["slots_total"] = .int(totalSlots)
    checks["slots_present"] = .int(existingSlots.count)
    checks["authorized_slots"] = .array(authorizedSlots.map(JSONValue.string))
    checks["pending_slots"] = .array(pendingSlots.map(JSONValue.string))
    checks["authorized_folders"] = .int(report.authorizedFolders.count)
    checks["profile"] = .string(profile.rawValue)
    checks["mcp_tools_count"] = .int(Tools.definitions.count)
    if !report.ok { allPass = false }

    let payload: JSONValue = .object([
        "ok": .bool(allPass),
        "version": .string(Tools.version),
        "checks": .object(checks),
    ])
    if outputJSON {
        print(payload.prettyPrintedJSONString())
    } else {
        print("Gemini Desktop Dispatch Self-Test (v\(Tools.version))")
        print("  sqlite_wal:        \(sqliteOK ? "✓" : "✗")")
        print("  hook_engine:       \(hookOK ? "✓" : "✗") (\(Int(hookLatencyMs))ms round-trip)")
        print("  gemini_app_ready:  \(report.ok ? "✓" : "✗") (installed=\(report.appInstalled), running=\(report.appRunning), ax=\(report.axTrusted))")
        print("  slots_present:     \(existingSlots.count)/\(totalSlots) (\(slotsRoot.path))")
        print("  slots_authorized:  \(authorizedSlots.count)/\(totalSlots) ready (\(authorizedSlots.isEmpty ? "none" : authorizedSlots.joined(separator: ", ")))")
        if !pendingSlots.isEmpty {
            print("  slots_pending:     \(pendingSlots.joined(separator: ", ")) (authorized slots work now; authorize pending slots in Gemini.app to unlock full \(totalSlots)-slot concurrency)")
        }
        print("  authorized_dirs:   \(report.authorizedFolders.count)")
        print("  routing_profile:   \(profile.rawValue) (concurrency=\(profile.defaultConcurrency), model=\(profile.defaultDesktopModel))")
        print("  mcp_tools_count:   \(Tools.definitions.count) (dispatch, continue, inspect)")
    }
    return allPass ? 0 : 1
}

func runStdinTool(_ toolName: String, subcommand: String, args: [String], driver: any GeminiDriving) async -> Int32 {
    guard args.contains("--stdin-json") else {
        print(ToolCallOutcome.error("Usage: gdd \(subcommand) --stdin-json [--no-wait]").payload.prettyPrintedJSONString())
        return 1
    }
    do {
        var payload = try readStdinJSONObject()
        if args.contains("--no-wait") && payload["detach"] == nil && payload["no_wait"] == nil {
            payload["detach"] = .bool(true)
        }
        let outcome = try await makePersistentExecutor(driver: driver).execute(name: toolName, arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

func runProfile(args: [String], driver: any GeminiDriving) async -> Int32 {
    var outputJSON = false
    var targetProfile: String? = nil
    for arg in args {
        if arg == "--json" { outputJSON = true }
        else if arg == "-h" || arg == "--help" { print("Usage: gdd profile [balanced|power|fast] [--json]"); return 0 }
        else if arg.hasPrefix("-") { StderrLog.write("Unknown option '\(arg)'"); return 1 }
        else if targetProfile == nil { targetProfile = arg }
    }
    var toolArgs: [String: JSONValue] = ["scope": .string("profile")]
    if let targetProfile { toolArgs["set_profile"] = .string(targetProfile) }
    let outcome: ToolCallOutcome
    do {
        outcome = try await makePersistentExecutor(driver: driver).execute(name: "inspect", arguments: .object(toolArgs))
    } catch {
        if outputJSON { print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString()) }
        else { StderrLog.write("Ledger error: \(error.localizedDescription)") }
        return 1
    }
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

func runInspect(args: [String], driver: any GeminiDriving) async -> Int32 {
    do {
        var payload: [String: JSONValue] = [:]
        if args.contains("--stdin-json") {
            payload = try readStdinJSONObject()
        } else {
            var positional: [String] = []
            var i = 0
            while i < args.count {
                let arg = args[i]
                switch arg {
                case "--json": i += 1
                case "--models", "--include-models": payload["include_models"] = .bool(true); i += 1
                case "--list-folders": payload["list_folders"] = .bool(true); i += 1
                case "--set-profile":
                    guard i + 1 < args.count else { throw CommandParseError.invalidInput("Missing value for --set-profile") }
                    payload["set_profile"] = .string(args[i + 1]); i += 2
                case "--slot-action":
                    guard i + 1 < args.count else { throw CommandParseError.invalidInput("Missing value for --slot-action") }
                    payload["slot_action"] = .string(args[i + 1]); i += 2
                case "--slot":
                    guard i + 1 < args.count else { throw CommandParseError.invalidInput("Missing value for --slot") }
                    payload["slot"] = .string(args[i + 1]); i += 2
                default:
                    if arg.hasPrefix("--set-profile=") { payload["set_profile"] = .string(String(arg.dropFirst(14))) }
                    else if arg.hasPrefix("--slot-action=") { payload["slot_action"] = .string(String(arg.dropFirst(14))) }
                    else if arg.hasPrefix("--slot=") { payload["slot"] = .string(String(arg.dropFirst(7))) }
                    else if arg.hasPrefix("-") { throw CommandParseError.invalidInput("Unknown option '\(arg)'") }
                    else { positional.append(arg) }
                    i += 1
                }
            }
            if let scope = positional.first, !scope.isEmpty {
                payload["scope"] = .string(scope.lowercased())
            } else if payload["set_profile"] == nil && payload["slot_action"] == nil {
                payload["scope"] = .string("summary")
            }
        }
        let outcome = try await makePersistentExecutor(driver: driver).execute(name: "inspect", arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

func runWait(args: [String], driver: any GeminiDriving) async -> Int32 {
    var jobIds: [String] = []
    var waitSeconds: Int? = nil
    var waitMode: String? = nil
    var outputFile: String? = nil
    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--job-id", i + 1 < args.count {
            jobIds.append(args[i + 1]); i += 2
        } else if arg.hasPrefix("--job-id=") {
            jobIds.append(String(arg.dropFirst(9))); i += 1
        } else if arg == "--job-ids", i + 1 < args.count {
            jobIds.append(contentsOf: args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            i += 2
        } else if arg.hasPrefix("--job-ids=") {
            let raw = String(arg.dropFirst(10))
            jobIds.append(contentsOf: raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            i += 1
        } else if arg == "--wait-mode", i + 1 < args.count {
            waitMode = args[i + 1]; i += 2
        } else if arg.hasPrefix("--wait-mode=") {
            waitMode = String(arg.dropFirst(12)); i += 1
        } else if arg == "--output-file", i + 1 < args.count {
            outputFile = args[i + 1]; i += 2
        } else if arg.hasPrefix("--output-file=") {
            outputFile = String(arg.dropFirst(14)); i += 1
        } else if (arg == "--wait-seconds" || arg == "--timeout"), i + 1 < args.count, let v = Int(args[i + 1]) {
            waitSeconds = v; i += 2
        } else if arg.hasPrefix("--timeout="), let v = Int(arg.dropFirst(10)) {
            waitSeconds = v; i += 1
        } else if arg.hasPrefix("--wait-seconds="), let v = Int(arg.dropFirst(15)) {
            waitSeconds = v; i += 1
        } else if arg.hasPrefix("-") {
            print(ToolCallOutcome.error("Unknown or malformed option '\(arg)' for `gdd wait`.").payload.prettyPrintedJSONString())
            return 1
        } else {
            i += 1
        }
    }
    let cleanIds = jobIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    guard !cleanIds.isEmpty else {
        print(ToolCallOutcome.error("Usage: gdd wait (--job-id <id> | --job-ids <a,b>) [--wait-mode all|any] [--timeout <1..1800>] [--output-file <path>]").payload.prettyPrintedJSONString())
        return 1
    }
    // CLI background wait safely allows 1..1800s (default 1200s) with 60s stderr progress heartbeat (stdout stays pure JSON).
    let resolvedWaitSec = waitSeconds.map { min(1800, max(1, $0)) } ?? 1200
    let deadlineOverride: TimeInterval? = TimeInterval(resolvedWaitSec)
    var toolArgs: [String: JSONValue] = [
        "action": .string("wait"),
        "wait_seconds": .int(resolvedWaitSec),
    ]
    if cleanIds.count == 1 {
        toolArgs["job_id"] = .string(cleanIds[0])
    } else {
        toolArgs["job_ids"] = .array(cleanIds.map(JSONValue.string))
    }
    if let waitMode { toolArgs["wait_mode"] = .string(waitMode) }
    if let outputFile { toolArgs["output_file"] = .string(outputFile) }
    do {
        let outcome = try await makePersistentExecutor(
            driver: driver,
            deadlineOverrideSeconds: deadlineOverride,
            progressHeartbeatSeconds: 60.0
        ).execute(name: "continue", arguments: .object(toolArgs))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

func runAsk(args: [String], driver: any GeminiDriving) async -> Int32 {
    var toolArgs: [String: JSONValue] = [:]
    var positional: [String] = []
    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--model", "--level", "--preset", "--mode", "--folder", "--repo", "--diff", "--output-file", "--intent":
            guard i + 1 < args.count else { StderrLog.write("Missing value for \(arg)"); return 1 }
            let key = String(arg.dropFirst(2)).replacingOccurrences(of: "-", with: "_")
            toolArgs[key] = .string(args[i + 1]); i += 2
        case "--wait-seconds":
            guard i + 1 < args.count, let n = Int(args[i + 1]) else { StderrLog.write("Invalid --wait-seconds"); return 1 }
            toolArgs["wait_seconds"] = .int(n); i += 2
        case "--detach", "--no-wait":
            toolArgs["detach"] = .bool(true); i += 1
        case "--review-gate":
            toolArgs["review_gate"] = .bool(true); i += 1
        default:
            positional.append(arg); i += 1
        }
    }
    let prompt = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { StderrLog.write("Missing prompt text for `gdd ask`."); return 1 }
    toolArgs["prompt"] = .string(prompt)
    do {
        let outcome = try await makePersistentExecutor(driver: driver).execute(name: "dispatch", arguments: .object(toolArgs))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

// MARK: - Main Command Router

let driver = GeminiDriver()
let command = cliArgs.first ?? "mcp"
let subArgs = Array(cliArgs.dropFirst())

switch command {
case "mcp":
    do {
        let server = MCPServer(executor: try makePersistentExecutor(driver: driver))
        await server.run()
    } catch {
        StderrLog.write("Failed to initialize gdd ledger: \(error.localizedDescription)")
        exit(1)
    }
case "setup":
    exit(await SetupWizard.run(args: subArgs, driver: driver))
case "profile":
    exit(await runProfile(args: subArgs, driver: driver))
case "dispatch", "batch":
    exit(await runStdinTool("dispatch", subcommand: command, args: subArgs, driver: driver))
case "continue", "followup":
    exit(await runStdinTool("continue", subcommand: command, args: subArgs, driver: driver))
case "inspect":
    exit(await runInspect(args: subArgs, driver: driver))
case "doctor":
    exit(await runDoctor(args: subArgs, driver: driver))
case "wait":
    exit(await runWait(args: subArgs, driver: driver))
case "ask":
    exit(await runAsk(args: subArgs, driver: driver))
case "slot":
    let act = subArgs.first ?? "status"
    let args: [String: JSONValue]
    if subArgs.contains("--stdin-json") {
        do {
            args = try readStdinJSONObject()
        } catch {
            print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
            exit(1)
        }
    } else {
        var map: [String: JSONValue] = ["scope": .string("slots"), "slot_action": .string(act)]
        if subArgs.count > 1, !subArgs[1].hasPrefix("-") { map["slot"] = .string(subArgs[1]) }
        args = map
    }
    do {
        let out = try await makePersistentExecutor(driver: driver).execute(name: "gemini_desktop_slot", arguments: .object(args))
        print(out.payload.prettyPrintedJSONString())
        exit(out.isError ? 1 : 0)
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        exit(1)
    }
case "factory":
    let act = subArgs.first ?? "status"
    let args: [String: JSONValue]
    if subArgs.contains("--stdin-json") {
        do {
            args = try readStdinJSONObject()
        } catch {
            print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
            exit(1)
        }
    } else {
        args = ["action": .string(act)]
    }
    do {
        let out = try await makePersistentExecutor(driver: driver).execute(name: "gemini_desktop_factory", arguments: .object(args))
        print(out.payload.prettyPrintedJSONString())
        exit(out.isError ? 1 : 0)
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        exit(1)
    }
case "api":
    let act = subArgs.first ?? "status"
    let args: [String: JSONValue]
    if subArgs.contains("--stdin-json") {
        do {
            args = try readStdinJSONObject()
        } catch {
            print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
            exit(1)
        }
    } else {
        args = ["action": .string(act)]
    }
    do {
        let out = try await makePersistentExecutor(driver: driver).execute(name: "gemini_api_run", arguments: .object(args))
        print(out.payload.prettyPrintedJSONString())
        exit(out.isError ? 1 : 0)
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        exit(1)
    }
case "daemon":
    exit(await DaemonCommand.run(args: subArgs))
case "stage":
    exit(await StageCommand.run(args: subArgs))
case "-h", "--help", "help":
    printUsage()
default:
    StderrLog.write("Unknown subcommand '\(command)'.")
    printUsage()
    exit(1)
}
