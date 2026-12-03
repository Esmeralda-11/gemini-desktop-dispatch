import Foundation
import GDDCore

// WAVE 2 (ax-author): Import `GeminiAX` and replace `PlaceholderDriver()` below with `GeminiDriver()`.
func makeActiveDriver() -> any GeminiDriving {
    PlaceholderDriver()
}

func printUsage() {
    let usage = """
    gdd — Mac-only Swift Gemini Desktop Dispatch (v2.0.0)

    Usage:
      gdd [mcp]                     Run MCP JSON-RPC 2.0 server over stdio (default)
      gdd doctor [--models]         Check Gemini.app, Accessibility trust, and models
      gdd ask "<text>" [options]    Parse and run an @g2 command or prompt

    Options for `gdd ask`:
      --model <name>     Model: auto | hydrogen/fast | neon/deep | carbon/code
      --level <level>    Thinking level: low/lo | medium/mid/standard | high/hi
      --preset <name>    Preset: default | think | code | review | compare
      --repo <path>      Local repository directory to pack
      --diff <spec>      Git diff: working | staged | <git-ref>
    """
    print(usage)
}

func runDoctor(args: [String], driver: any GeminiDriving) async -> Int32 {
    let includeModels = args.contains("--models")
    let report = await driver.doctor(includeModels: includeModels)
    print("Gemini Desktop Dispatch Doctor")
    print("  ok:            \(report.ok)")
    print("  app_installed: \(report.appInstalled)")
    print("  app_running:   \(report.appRunning)")
    print("  ax_trusted:    \(report.axTrusted)")
    if includeModels {
        print("  models:        \(report.availableModels.isEmpty ? "(none)" : report.availableModels.joined(separator: ", "))")
        for model in report.availableModels {
            let lvls = report.availableLevelsByModel[model] ?? []
            print("    - \(model): \(lvls.isEmpty ? "(default)" : lvls.joined(separator: ", "))")
        }
    }
    for note in report.notes {
        print("  note:          \(Security.scrubSecrets(note))")
    }
    return 0
}

func runAsk(args: [String], driver: any GeminiDriving) async -> Int32 {
    var model: String? = nil
    var level: String? = nil
    var preset: String? = nil
    var repo: String? = nil
    var diff: String? = nil
    var positional: [String] = []

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--model":
            guard i + 1 < args.count else {
                StderrLog.write("Missing value for --model")
                return 1
            }
            model = args[i + 1]
            i += 2
        case "--level":
            guard i + 1 < args.count else {
                StderrLog.write("Missing value for --level")
                return 1
            }
            level = args[i + 1]
            i += 2
        case "--preset":
            guard i + 1 < args.count else {
                StderrLog.write("Missing value for --preset")
                return 1
            }
            preset = args[i + 1]
            i += 2
        case "--repo":
            guard i + 1 < args.count else {
                StderrLog.write("Missing value for --repo")
                return 1
            }
            repo = args[i + 1]
            i += 2
        case "--diff":
            guard i + 1 < args.count else {
                StderrLog.write("Missing value for --diff")
                return 1
            }
            diff = args[i + 1]
            i += 2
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
    if let repo { toolArgs["repo"] = .string(repo) }
    if let diff { toolArgs["diff"] = .string(diff) }

    let executor = ToolExecutor(driver: driver)
    let outcome = await executor.execute(name: "ask", arguments: .object(toolArgs))
    print(outcome.payload.prettyPrintedJSONString())
    return outcome.isError ? 1 : 0
}

let driver = makeActiveDriver()
let cliArgs = Array(CommandLine.arguments.dropFirst())
let command = cliArgs.first ?? "mcp"

switch command {
case "mcp":
    let executor = ToolExecutor(driver: driver)
    let server = MCPServer(executor: executor)
    await server.run()

case "doctor":
    let code = await runDoctor(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "ask":
    let code = await runAsk(args: Array(cliArgs.dropFirst()), driver: driver)
    exit(code)

case "-h", "--help", "help":
    printUsage()

default:
    StderrLog.write("Unknown subcommand '\(command)'.")
    printUsage()
    exit(1)
}
