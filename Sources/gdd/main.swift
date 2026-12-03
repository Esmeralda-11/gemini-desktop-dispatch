import Foundation
import GDDCore
import GeminiAX

func makeActiveDriver() -> any GeminiDriving {
    GeminiDriver()
}

func makePersistentExecutor(
    driver: any GeminiDriving,
    deadlineOverrideSeconds: TimeInterval? = nil
) -> ToolExecutor {
    let uiLock = UILock.persistent()
    let jobStore = JobStore.persistent()
    let slotModule = SlotManager()
    let apiModule = ApiPool()
    let factoryModule = FactoryScheduler(
        driver: driver,
        uiLock: uiLock,
        jobStore: jobStore,
        slotModule: slotModule,
        apiModule: apiModule
    )
    return ToolExecutor(
        driver: driver,
        uiLock: uiLock,
        jobStore: jobStore,
        slotModule: slotModule,
        apiModule: apiModule,
        factoryModule: factoryModule,
        deadlineOverrideSeconds: deadlineOverrideSeconds
    )
}

func printUsage() {
    let usage = """
    gdd — Pure macOS Swift 6 Single-Binary Gemini Desktop Dispatch (v3.0.0)

    Usage:
      gdd [mcp]                                         Run MCP JSON-RPC 2.0 server over stdio (default)
      gdd setup [--non-interactive] [--profile balanced|power|fast] [--open-settings] [--json]
                                                        30-second onboarding & readiness wizard
      gdd profile [balanced|power|fast] [--json]        Inspect or set persistent routing profile
      gdd dispatch --stdin-json [--no-wait]             Run v3 Diamond `dispatch` tool from JSON on stdin
      gdd continue --stdin-json [--no-wait]             Run v3 Diamond `continue` tool from JSON on stdin
      gdd inspect [summary|doctor|slots|factory|api|profile] [--models] [--list-folders] [--json]
                                                        Run v3 Diamond `inspect` diagnostics & status
      gdd doctor [--models] [--list-folders] [--json]   Check Gemini.app, Accessibility, models, and folders
      gdd batch --stdin-json [--no-wait]                Run legacy gemini_desktop_batch from JSON on stdin
      gdd wait --job-id <id> [--wait-seconds <n>] [--json]
                                                        Wait for a persisted job to complete
      gdd followup --stdin-json [--no-wait]             Run legacy gemini_desktop_followup from JSON on stdin
      gdd ask "<text>" [options]                        Parse and run an @g / @g2 command or prompt
      gdd slot (--stdin-json | status | init)           Manage ~/gemini-slots/slot-1..4 natively in Swift
      gdd factory (--stdin-json | status | tick | config)
                                                        Control the 4-slot autonomous factory scheduler
      gdd api (--stdin-json | status | usage)           Run dual-engine official Gemini API pool

    Options for `gdd ask`:
      --model <name>         Model: auto | hydrogen/fast | neon/deep | carbon/code
      --level <level>        Thinking level: low/lo | medium/mid/standard | high/hi
      --preset <name>        Preset: default | think | code | review | compare
      --mode <ask|task>      Execution mode: ask (default) | task
      --folder <path>        Authorized local folder to mount in Task mode
      --repo <path>          Local repository directory to pack
      --diff <spec>          Git diff: working | staged | <git-ref>
      --output-file <path>   Explicit output file path
      --keep-history         Keep Ask chat in sidebar history
      --wait-seconds <n>     Bounded wait timeout (15..120)
    """
    print(usage)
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
    let includeModels = args.contains("--models")
    let listFolders = args.contains("--list-folders")
    let outputJSON = args.contains("--json")

    if outputJSON {
        let executor = makePersistentExecutor(driver: driver)
        let outcome = await executor.execute(
            name: "gemini_desktop_doctor",
            arguments: .object([
                "include_models": .bool(includeModels),
                "list_folders": .bool(listFolders),
            ])
        )
        print(outcome.payload.prettyPrintedJSONString())
        let ok = outcome.payload["ok"]?.boolValue ?? false
        return ok ? 0 : 1
    }

    let uiLock = UILock.persistent()
    let report: DoctorReport
    if includeModels {
        report = await uiLock.withLock {
            await driver.doctor(includeModels: true, includeFolders: listFolders)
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
        print("  folders (\(report.authorizedFolders.count)):")
        for entry in report.authorizedFolders {
            print("    - \(entry.name): \(entry.path)")
        }
    }
    for note in report.notes {
        print("  note:            \(Security.scrubSecrets(note))")
    }
    return report.ok ? 0 : 1
}

func runBatch(args: [String], driver: any GeminiDriving) async -> Int32 {
    guard args.contains("--stdin-json") else {
        let err = ToolCallOutcome.error("Usage: gdd batch --stdin-json [--no-wait]")
        print(err.payload.prettyPrintedJSONString())
        return 1
    }
    do {
        var payload = try readStdinJSONObject()
        if args.contains("--no-wait") && payload["no_wait"] == nil {
            payload["no_wait"] = .bool(true)
        }
        let executor = makePersistentExecutor(driver: driver)
        let outcome = await executor.execute(name: "gemini_desktop_batch", arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        let err = ToolCallOutcome.fromError(error)
        print(err.payload.prettyPrintedJSONString())
        return 1
    }
}

func runWait(args: [String], driver: any GeminiDriving) async -> Int32 {
    var jobId: String? = nil
    var waitSeconds: Int? = nil

    var i = 0
    while i < args.count {
        let arg = args[i]
        if arg == "--job-id" {
            guard i + 1 < args.count else {
                print(ToolCallOutcome.error("Missing value for --job-id").payload.prettyPrintedJSONString())
                return 1
            }
            jobId = args[i + 1]
            i += 2
        } else if arg.hasPrefix("--job-id=") {
            jobId = String(arg.dropFirst("--job-id=".count))
            i += 1
        } else if arg == "--wait-seconds" || arg == "--timeout" {
            guard i + 1 < args.count, let parsed = Double(args[i + 1]), parsed.isFinite else {
                print(ToolCallOutcome.error("Invalid numeric value for \(arg)").payload.prettyPrintedJSONString())
                return 1
            }
            waitSeconds = Int(parsed.rounded())
            i += 2
        } else if arg.hasPrefix("--wait-seconds=") {
            let raw = String(arg.dropFirst("--wait-seconds=".count))
            guard let parsed = Double(raw), parsed.isFinite else {
                print(ToolCallOutcome.error("Invalid numeric value for --wait-seconds").payload.prettyPrintedJSONString())
                return 1
            }
            waitSeconds = Int(parsed.rounded())
            i += 1
        } else if arg.hasPrefix("--timeout=") {
            let raw = String(arg.dropFirst("--timeout=".count))
            guard let parsed = Double(raw), parsed.isFinite else {
                print(ToolCallOutcome.error("Invalid numeric value for --timeout").payload.prettyPrintedJSONString())
                return 1
            }
            waitSeconds = Int(parsed.rounded())
            i += 1
        } else if arg == "--json" {
            i += 1
        } else {
            i += 1
        }
    }

    guard let jobId, !jobId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        print(ToolCallOutcome.error("Usage: gdd wait --job-id <id> [--wait-seconds <n>] [--json]").payload.prettyPrintedJSONString())
        return 1
    }

    // Allow short CLI wait slices (1..14s) for factory scheduler polling while clamping >=15 into 15..120.
    let shortOverride: TimeInterval?
    if let waitSeconds, (1..<JobStore.minWaitSeconds).contains(waitSeconds) {
        shortOverride = TimeInterval(waitSeconds)
    } else {
        shortOverride = nil
    }

    var toolArgs: [String: JSONValue] = ["job_id": .string(jobId)]
    if let waitSeconds {
        toolArgs["wait_seconds"] = .int(waitSeconds)
    }

    let executor = makePersistentExecutor(driver: driver, deadlineOverrideSeconds: shortOverride)
    let outcome = await executor.execute(name: "gemini_desktop_wait", arguments: .object(toolArgs))
    print(outcome.payload.prettyPrintedJSONString())
    return outcome.isError ? 1 : 0
}

func runFollowup(args: [String], driver: any GeminiDriving) async -> Int32 {
    guard args.contains("--stdin-json") else {
        let err = ToolCallOutcome.error("Usage: gdd followup --stdin-json [--no-wait]")
        print(err.payload.prettyPrintedJSONString())
        return 1
    }
    do {
        var payload = try readStdinJSONObject()
        if args.contains("--no-wait") && payload["no_wait"] == nil {
            payload["no_wait"] = .bool(true)
        }
        let executor = makePersistentExecutor(driver: driver)
        let outcome = await executor.execute(name: "gemini_desktop_followup", arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        let err = ToolCallOutcome.fromError(error)
        print(err.payload.prettyPrintedJSONString())
        return 1
    }
}

func runAsk(args: [String], driver: any GeminiDriving) async -> Int32 {
    var model: String? = nil
    var level: String? = nil
    var preset: String? = nil
    var mode: String? = nil
    var folder: String? = nil
    var repo: String? = nil
    var diff: String? = nil
    var outputFile: String? = nil
    var keepHistory = false
    var waitSeconds: Int? = nil
    var positional: [String] = []

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--model":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --model"); return 1 }
            model = args[i + 1]; i += 2
        case "--level":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --level"); return 1 }
            level = args[i + 1]; i += 2
        case "--preset":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --preset"); return 1 }
            preset = args[i + 1]; i += 2
        case "--mode":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --mode"); return 1 }
            mode = args[i + 1]; i += 2
        case "--folder":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --folder"); return 1 }
            folder = args[i + 1]; i += 2
        case "--repo":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --repo"); return 1 }
            repo = args[i + 1]; i += 2
        case "--diff":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --diff"); return 1 }
            diff = args[i + 1]; i += 2
        case "--output-file":
            guard i + 1 < args.count else { StderrLog.write("Missing value for --output-file"); return 1 }
            outputFile = args[i + 1]; i += 2
        case "--keep-history":
            keepHistory = true; i += 1
        case "--wait-seconds":
            guard i + 1 < args.count, let parsed = Int(args[i + 1]) else {
                StderrLog.write("Invalid value for --wait-seconds")
                return 1
            }
            waitSeconds = parsed; i += 2
        default:
            positional.append(arg)
            i += 1
        }
    }

    let prompt = positional.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else {
        StderrLog.write("Missing prompt text for `gdd ask`.")
        return 1
    }

    var toolArgs: [String: JSONValue] = ["prompt": .string(prompt)]
    if let model { toolArgs["model"] = .string(model) }
    if let level { toolArgs["level"] = .string(level) }
    if let preset { toolArgs["preset"] = .string(preset) }
    if let mode { toolArgs["mode"] = .string(mode) }
    if let folder { toolArgs["folder"] = .string(folder) }
    if let repo { toolArgs["repo"] = .string(repo) }
    if let diff { toolArgs["diff"] = .string(diff) }
    if let outputFile { toolArgs["output_file"] = .string(outputFile) }
    if keepHistory { toolArgs["keep_history"] = .bool(true) }
    if let waitSeconds { toolArgs["wait_seconds"] = .int(waitSeconds) }

    let executor = makePersistentExecutor(driver: driver)
    let outcome = await executor.execute(name: "gemini_desktop_batch", arguments: .object(toolArgs))
    print(outcome.payload.prettyPrintedJSONString())
    return outcome.isError ? 1 : 0
}

func runNativeModule(
    toolName: String,
    subcommand: String,
    allowedQuickActions: Set<String>,
    args: [String],
    driver: any GeminiDriving
) async -> Int32 {
    let usageHint = "Usage: gdd \(subcommand) --stdin-json | gdd \(subcommand) status"
    do {
        var payload: [String: JSONValue] = [:]
        if args.contains("--stdin-json") || args.contains("--mcp-json") {
            payload = try readStdinJSONObject()
        } else {
            var positional: [String] = []
            var i = 0
            while i < args.count {
                let arg = args[i]
                switch arg {
                case "--json":
                    i += 1
                case "--dry-run":
                    payload["dry_run"] = .bool(true)
                    i += 1
                case "--slots-root":
                    guard i + 1 < args.count else { throw CommandParseError.invalidInput("Missing value for --slots-root") }
                    payload["slots_root"] = .string(args[i + 1])
                    i += 2
                case "--count":
                    guard i + 1 < args.count, let n = Int(args[i + 1]) else {
                        throw CommandParseError.invalidInput("Invalid integer value for --count")
                    }
                    payload["count"] = .int(n)
                    i += 2
                case "--days":
                    guard i + 1 < args.count, let n = Int(args[i + 1]) else {
                        throw CommandParseError.invalidInput("Invalid integer value for --days")
                    }
                    payload["days"] = .int(n)
                    i += 2
                case "--recent":
                    guard i + 1 < args.count, let n = Int(args[i + 1]) else {
                        throw CommandParseError.invalidInput("Invalid integer value for --recent")
                    }
                    payload["recent"] = .int(n)
                    i += 2
                case "--max-wait-sec":
                    guard i + 1 < args.count, let n = Double(args[i + 1]), n.isFinite else {
                        throw CommandParseError.invalidInput("Invalid numeric value for --max-wait-sec")
                    }
                    payload["max_wait_sec"] = .double(n)
                    i += 2
                default:
                    positional.append(arg)
                    i += 1
                }
            }
            guard let action = positional.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  allowedQuickActions.contains(action) else {
                print(ToolCallOutcome.error(usageHint).payload.prettyPrintedJSONString())
                return 1
            }
            payload["action"] = .string(action)
        }

        let executor = makePersistentExecutor(driver: driver)
        let outcome = await executor.execute(name: toolName, arguments: .object(payload))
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
        if arg == "--json" {
            outputJSON = true
        } else if arg == "-h" || arg == "--help" {
            print("Usage: gdd profile [balanced|power|fast] [--json]")
            return 0
        } else if arg.hasPrefix("-") {
            let msg = "Unknown option '\(arg)' for `gdd profile`."
            if outputJSON {
                print(ToolCallOutcome.error(msg).payload.prettyPrintedJSONString())
            } else {
                StderrLog.write(msg)
            }
            return 1
        } else if targetProfile == nil {
            targetProfile = arg
        } else {
            let msg = "Unexpected extra argument '\(arg)'. Usage: gdd profile [balanced|power|fast] [--json]"
            if outputJSON {
                print(ToolCallOutcome.error(msg).payload.prettyPrintedJSONString())
            } else {
                StderrLog.write(msg)
            }
            return 1
        }
    }

    var toolArgs: [String: JSONValue] = ["scope": .string("profile")]
    if let targetProfile {
        toolArgs["set_profile"] = .string(targetProfile)
    }
    let executor = makePersistentExecutor(driver: driver)
    let outcome = await executor.execute(name: "inspect", arguments: .object(toolArgs))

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
    let updated = outcome.payload["updated"]?.boolValue ?? false
    let verb = updated ? "Updated routing profile" : "Active routing profile"
    print("\(verb): \(prof) (concurrency=\(conc), desktop_model=\(model))")
    if let envOver = outcome.payload["env_override"]?.stringValue {
        print("  note: GDD_PROFILE environment override active (\(envOver))")
    }
    return 0
}

func runDiamondStdinTool(
    toolName: String,
    subcommand: String,
    args: [String],
    driver: any GeminiDriving
) async -> Int32 {
    guard args.contains("--stdin-json") else {
        let err = ToolCallOutcome.error("Usage: gdd \(subcommand) --stdin-json [--no-wait]")
        print(err.payload.prettyPrintedJSONString())
        return 1
    }
    do {
        var payload = try readStdinJSONObject()
        if args.contains("--no-wait") && payload["no_wait"] == nil {
            payload["no_wait"] = .bool(true)
        }
        let executor = makePersistentExecutor(driver: driver)
        let outcome = await executor.execute(name: toolName, arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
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
                case "--json":
                    i += 1
                case "--models", "--include-models":
                    payload["include_models"] = .bool(true)
                    i += 1
                case "--list-folders":
                    payload["list_folders"] = .bool(true)
                    i += 1
                case "--set-profile":
                    guard i + 1 < args.count else {
                        throw CommandParseError.invalidInput("Missing value for --set-profile")
                    }
                    payload["set_profile"] = .string(args[i + 1])
                    i += 2
                case "--slot-action":
                    guard i + 1 < args.count else {
                        throw CommandParseError.invalidInput("Missing value for --slot-action")
                    }
                    payload["slot_action"] = .string(args[i + 1])
                    i += 2
                case "--slot":
                    guard i + 1 < args.count else {
                        throw CommandParseError.invalidInput("Missing value for --slot")
                    }
                    payload["slot"] = .string(args[i + 1])
                    i += 2
                default:
                    if arg.hasPrefix("--set-profile=") {
                        payload["set_profile"] = .string(String(arg.dropFirst("--set-profile=".count)))
                    } else if arg.hasPrefix("--slot-action=") {
                        payload["slot_action"] = .string(String(arg.dropFirst("--slot-action=".count)))
                    } else if arg.hasPrefix("--slot=") {
                        payload["slot"] = .string(String(arg.dropFirst("--slot=".count)))
                    } else if arg.hasPrefix("-") {
                        throw CommandParseError.invalidInput("Unknown option '\(arg)' for `gdd inspect`.")
                    } else {
                        positional.append(arg)
                    }
                    i += 1
                }
            }
            if let scope = positional.first?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty {
                payload["scope"] = .string(scope.lowercased())
            } else if payload["set_profile"] == nil && payload["slot_action"] == nil {
                payload["scope"] = .string("summary")
            }
        }

        let executor = makePersistentExecutor(driver: driver)
        let outcome = await executor.execute(name: "inspect", arguments: .object(payload))
        print(outcome.payload.prettyPrintedJSONString())
        return outcome.isError ? 1 : 0
    } catch {
        print(ToolCallOutcome.fromError(error).payload.prettyPrintedJSONString())
        return 1
    }
}

let driver = makeActiveDriver()
let cliArgs = Array(CommandLine.arguments.dropFirst())
let command = cliArgs.first ?? "mcp"

switch command {
case "mcp":
    let executor = makePersistentExecutor(driver: driver)
    let server = MCPServer(executor: executor)
    await server.run()

case "setup":
    let code = await SetupWizard.run(args: Array(cliArgs.dropFirst()), driver: driver, slotManager: SlotManager())
    exit(code)

case "profile":
    let code = await runProfile(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "dispatch":
    let code = await runDiamondStdinTool(
        toolName: "dispatch",
        subcommand: "dispatch",
        args: Array(cliArgs.dropFirst()),
        driver: driver
    )
    exit(code)

case "continue":
    let code = await runDiamondStdinTool(
        toolName: "continue",
        subcommand: "continue",
        args: Array(cliArgs.dropFirst()),
        driver: driver
    )
    exit(code)

case "inspect":
    let code = await runInspect(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "doctor":
    let code = await runDoctor(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "batch":
    let code = await runBatch(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "wait":
    let code = await runWait(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "followup":
    let code = await runFollowup(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "ask":
    let code = await runAsk(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "slot":
    let code = await runNativeModule(
        toolName: "gemini_desktop_slot",
        subcommand: "slot",
        allowedQuickActions: ["status", "init"],
        args: Array(cliArgs.dropFirst()),
        driver: driver
    )
    exit(code)

case "factory":
    let code = await runNativeModule(
        toolName: "gemini_desktop_factory",
        subcommand: "factory",
        allowedQuickActions: ["status", "tick", "config", "smoke_m2"],
        args: Array(cliArgs.dropFirst()),
        driver: driver
    )
    exit(code)

case "api":
    let code = await runNativeModule(
        toolName: "gemini_api_run",
        subcommand: "api",
        allowedQuickActions: ["status", "usage"],
        args: Array(cliArgs.dropFirst()),
        driver: driver
    )
    exit(code)

case "-h", "--help", "help":
    printUsage()

default:
    StderrLog.write("Unknown subcommand '\(command)'.")
    printUsage()
    exit(1)
}
