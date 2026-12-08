import Darwin
import Foundation
import GDDCore
import GeminiAX

/// CLI subcommand handler for `gdd stage <serve|status|on|off|park|recall|summon|release-hold> [--json]`.
enum StageCommand {
    static func run(args: [String]) async -> Int32 {
        var subcommand: String? = nil
        var outputJSON = false
        var reason: String? = nil
        var source: String? = nil
        var customSocket: String? = nil
        var customLock: String? = nil

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--json":
                outputJSON = true
                idx += 1
            case "-h", "--help", "help":
                printStageUsage()
                return 0
            case "--reason":
                guard idx + 1 < args.count else {
                    return emitError("Missing value for --reason.", outputJSON: outputJSON)
                }
                reason = args[idx + 1]
                idx += 2
            case "--source":
                guard idx + 1 < args.count else {
                    return emitError("Missing value for --source.", outputJSON: outputJSON)
                }
                source = args[idx + 1]
                idx += 2
            case "--socket":
                guard idx + 1 < args.count else {
                    return emitError("Missing value for --socket.", outputJSON: outputJSON)
                }
                customSocket = args[idx + 1]
                idx += 2
            case "--lock":
                guard idx + 1 < args.count else {
                    return emitError("Missing value for --lock.", outputJSON: outputJSON)
                }
                customLock = args[idx + 1]
                idx += 2
            default:
                if arg.hasPrefix("--reason=") {
                    reason = String(arg.dropFirst("--reason=".count))
                    idx += 1
                } else if arg.hasPrefix("--source=") {
                    source = String(arg.dropFirst("--source=".count))
                    idx += 1
                } else if arg.hasPrefix("--socket=") {
                    customSocket = String(arg.dropFirst("--socket=".count))
                    idx += 1
                } else if arg.hasPrefix("--lock=") {
                    customLock = String(arg.dropFirst("--lock=".count))
                    idx += 1
                } else if arg.hasPrefix("-") {
                    return emitError("Unknown option '\(arg)' for `gdd stage`.", outputJSON: outputJSON)
                } else if subcommand == nil {
                    subcommand = arg.lowercased()
                    idx += 1
                } else {
                    return emitError("Unexpected argument '\(arg)' for `gdd stage`.", outputJSON: outputJSON)
                }
            }
        }

        let action = subcommand ?? "status"
        let client = StageClient(socketPath: customSocket, lockPath: customLock)

        switch action {
        case "serve":
            return await runServe(socketPath: customSocket, lockPath: customLock, outputJSON: outputJSON)
        case "status":
            return await runStatus(client: client, outputJSON: outputJSON)
        case "on":
            return await runOn(
                client: client,
                socketPath: customSocket,
                lockPath: customLock,
                outputJSON: outputJSON
            )
        case "off":
            return await runOff(client: client, outputJSON: outputJSON)
        case "park":
            return runPark(client: client, outputJSON: outputJSON)
        case "recall":
            return await runRecall(client: client, reason: reason, outputJSON: outputJSON)
        case "summon":
            return await runSummon(client: client, source: source ?? reason, outputJSON: outputJSON)
        case "release-hold", "release_hold":
            return runReleaseHold(client: client, reason: reason, outputJSON: outputJSON)
        default:
            return emitError(
                "Unknown stage subcommand '\(action)'. Expected serve, status, on, off, park, recall, summon, or release-hold.",
                outputJSON: outputJSON
            )
        }
    }

    // MARK: - Subcommands

    /// Synchronous main-thread entry point for `gdd stage serve`, invoked directly from top-level `main.swift`
    /// BEFORE Swift async main takes over the OS main thread.
    static func runServeSynchronouslyOnMainThread(args: [String]) -> Int32 {
        var outputJSON = false
        var customSocket: String? = nil
        var customLock: String? = nil

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "--json":
                outputJSON = true
                idx += 1
            case "-h", "--help", "help":
                printStageUsage()
                return 0
            case "--socket":
                guard idx + 1 < args.count else {
                    return emitError("Missing value for --socket.", outputJSON: outputJSON)
                }
                customSocket = args[idx + 1]
                idx += 2
            case "--lock":
                guard idx + 1 < args.count else {
                    return emitError("Missing value for --lock.", outputJSON: outputJSON)
                }
                customLock = args[idx + 1]
                idx += 2
            default:
                if arg.hasPrefix("--socket=") {
                    customSocket = String(arg.dropFirst("--socket=".count))
                    idx += 1
                } else if arg.hasPrefix("--lock=") {
                    customLock = String(arg.dropFirst("--lock=".count))
                    idx += 1
                } else {
                    return emitError("Unknown option '\(arg)' for `gdd stage serve`.", outputJSON: outputJSON)
                }
            }
        }

        let inferredStateDir = customSocket.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
            ?? customLock.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        let daemon = VirtualStageDaemon(
            stateDir: inferredStateDir,
            socketPath: customSocket,
            lockPath: customLock
        )
        do {
            try daemon.runSynchronouslyOnMainThread(installSignalHandlers: true)
            return 0
        } catch {
            return emitError(error.localizedDescription, outputJSON: outputJSON)
        }
    }

    private static func runServe(
        socketPath: String?,
        lockPath: String?,
        outputJSON: Bool
    ) async -> Int32 {
        let inferredStateDir = socketPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
            ?? lockPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        let daemon = VirtualStageDaemon(stateDir: inferredStateDir, socketPath: socketPath, lockPath: lockPath)
        do {
            try await daemon.run(installSignalHandlers: true, useAppKitRunLoop: false)
            return 0
        } catch {
            return emitError(error.localizedDescription, outputJSON: outputJSON)
        }
    }

    private static func runStatus(client: StageClient, outputJSON: Bool) async -> Int32 {
        switch client.status() {
        case .response(let resp):
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        case .unavailable:
            // Daemon is offline: build a passive, side-effect-free local topology snapshot.
            let localManager = VirtualStageManager(prefsStore: StageWindowPrefsStore(), daemonPID: nil)
            let snap = await localManager.statusSnapshot(daemonRunning: false)
            let offlineResp = StageIPCResponse(
                ok: true,
                status: snap,
                message: "Virtual stage daemon is not running (passive display snapshot)."
            )
            emitResponse(offlineResp, outputJSON: outputJSON)
            return 0
        }
    }

    private static func runOn(
        client: StageClient,
        socketPath: String?,
        lockPath: String?,
        outputJSON: Bool
    ) async -> Int32 {
        if client.status().isUnavailable {
            do {
                try spawnBackgroundDaemon(socketPath: socketPath, lockPath: lockPath)
            } catch {
                return emitError(
                    "Failed to launch background stage daemon: \(error.localizedDescription)",
                    outputJSON: outputJSON
                )
            }
            var ready = false
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if !client.status().isUnavailable {
                    ready = true
                    break
                }
            }
            if !ready {
                return emitError(
                    "Timed out waiting for VirtualStageDaemon socket at '\(client.socketPath)'.",
                    outputJSON: outputJSON
                )
            }
        }

        let winSize = LiveGeminiWindowPositioner().readGeminiWindowFrame()?.size
        switch client.ensure(windowSize: winSize) {
        case .response(let ensureResp):
            guard ensureResp.ok else {
                emitResponse(ensureResp, outputJSON: outputJSON)
                return 1
            }
            if winSize != nil {
                switch client.park(respectRecallHold: false) {
                case .response(let parkResp):
                    emitResponse(parkResp, outputJSON: outputJSON)
                    return parkResp.ok ? 0 : 1
                case .unavailable(let detail):
                    return emitError("Stage daemon unreachable during park: \(detail)", outputJSON: outputJSON)
                }
            }
            emitResponse(ensureResp, outputJSON: outputJSON)
            return 0
        case .unavailable(let detail):
            return emitError("Stage daemon unreachable during ensure: \(detail)", outputJSON: outputJSON)
        }
    }

    private static func runOff(client: StageClient, outputJSON: Bool) async -> Int32 {
        switch client.stop() {
        case .response(let resp):
            for _ in 0..<20 {
                if !FileManager.default.fileExists(atPath: client.socketPath) {
                    break
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        case .unavailable:
            let stopped = StageIPCResponse(
                ok: true,
                status: nil,
                message: "Virtual stage daemon is already stopped."
            )
            emitResponse(stopped, outputJSON: outputJSON)
            return 0
        }
    }

    private static func runPark(client: StageClient, outputJSON: Bool) -> Int32 {
        switch client.park() {
        case .response(let resp):
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        case .unavailable(let detail):
            return emitError(
                "Virtual stage daemon is not running (\(detail)). Run `gdd stage on` first.",
                outputJSON: outputJSON
            )
        }
    }

    private static func runRecall(
        client: StageClient,
        reason: String?,
        outputJSON: Bool
    ) async -> Int32 {
        switch client.recall(reason: reason) {
        case .response(let resp):
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        case .unavailable:
            let localManager = VirtualStageManager(prefsStore: StageWindowPrefsStore(), daemonPID: nil)
            let resp = await localManager.recallGeminiWindow(reason: reason ?? "offline_recall")
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        }
    }

    private static func runSummon(
        client: StageClient,
        source: String?,
        outputJSON: Bool
    ) async -> Int32 {
        let effectiveSource = source ?? "cli_summon"
        switch client.summon(source: effectiveSource) {
        case .response(let resp):
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        case .unavailable:
            let localManager = VirtualStageManager(prefsStore: StageWindowPrefsStore(), daemonPID: nil)
            let resp = await localManager.summonToMainDisplay(source: effectiveSource)
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        }
    }

    private static func runReleaseHold(
        client: StageClient,
        reason: String?,
        outputJSON: Bool
    ) -> Int32 {
        switch client.releaseHold(reason: reason) {
        case .response(let resp):
            emitResponse(resp, outputJSON: outputJSON)
            return resp.ok ? 0 : 1
        case .unavailable(let detail):
            return emitError(
                "Virtual stage daemon is not running (\(detail)).",
                outputJSON: outputJSON
            )
        }
    }

    // MARK: - Spawning & Output Formatting

    private static func spawnBackgroundDaemon(socketPath: String?, lockPath: String?) throws {
        let executableURL = resolveCurrentExecutableURL()
        let proc = Process()
        proc.executableURL = executableURL
        var daemonArgs = ["stage", "serve"]
        if let socketPath {
            daemonArgs.append(contentsOf: ["--socket", socketPath])
        }
        if let lockPath {
            daemonArgs.append(contentsOf: ["--lock", lockPath])
        }
        proc.arguments = daemonArgs
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private static func resolveCurrentExecutableURL() -> URL {
        if let bundleURL = Bundle.main.executableURL,
           FileManager.default.isExecutableFile(atPath: bundleURL.path) {
            return bundleURL
        }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buf = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buf, &size) == 0 {
                let nulIndex = buf.firstIndex(of: 0) ?? buf.endIndex
                let path = String(
                    decoding: buf[..<nulIndex].map { UInt8(bitPattern: $0) },
                    as: UTF8.self
                )
                if FileManager.default.isExecutableFile(atPath: path) {
                    return URL(fileURLWithPath: path).standardizedFileURL
                }
            }
        }
        return URL(fileURLWithPath: ProcessInfo.processInfo.arguments.first ?? CommandLine.arguments[0])
    }

    private static func emitResponse(_ response: StageIPCResponse, outputJSON: Bool) {
        if outputJSON {
            if let value = try? JSONValue.fromEncodable(response) {
                print(value.prettyPrintedJSONString())
            } else {
                print(#"{"ok":false,"errorCode":"JSON_ENCODE_ERROR"}"#)
            }
            return
        }

        let headline = response.message ?? (response.ok ? "Stage command succeeded." : "Stage command failed.")
        print("GDD Virtual Stage: \(headline)")
        if let snap = response.status {
            print("  daemon_running:            \(snap.daemonRunning)\(snap.daemonPID.map { " (pid=\($0))" } ?? "")")
            print("  virtual_display_available: \(snap.virtualDisplayAvailable)")
            print("  active_mode:               \(snap.activeMode.rawValue)")
            if let winState = snap.windowState {
                print("  window_state:              \(winState.rawValue)")
            }
            print("  headless:                  \(snap.isHeadless)")
            print("  online_displays:           \(snap.onlineDisplayCount)")
            if let main = snap.mainDisplay {
                print("  main_display:              id=\(main.id) \(Int(main.frame.width))x\(Int(main.frame.height)) @ (\(Int(main.frame.x)),\(Int(main.frame.y)))")
            }
            if let stage = snap.stageDisplay {
                let reuseTag = snap.reusedExternalDisplay ? " [reused]" : ""
                print("  stage_display:             id=\(stage.id) \(Int(stage.frame.width))x\(Int(stage.frame.height)) @ (\(Int(stage.frame.x)),\(Int(stage.frame.y)))\(reuseTag)")
            }
            print("  gemini_parked:             \(snap.isGeminiParked)")
            if let lastMain = snap.lastMainScreenFrame {
                print("  last_main_frame:           \(Int(lastMain.width))x\(Int(lastMain.height)) @ (\(Int(lastMain.x)),\(Int(lastMain.y)))")
            }
            if let hold = snap.recallHoldReason {
                print("  recall_hold_reason:        \(hold)")
            }
            if let degraded = snap.degradedReason {
                print("  degraded_reason:           \(degraded)")
            }
        }
    }

    private static func emitError(_ message: String, outputJSON: Bool) -> Int32 {
        if outputJSON {
            let resp = StageIPCResponse(ok: false, status: nil, message: message, errorCode: "STAGE_COMMAND_ERROR")
            if let val = try? JSONValue.fromEncodable(resp) {
                print(val.prettyPrintedJSONString())
            }
        } else {
            StderrLog.write(message)
        }
        return 1
    }

    private static func printStageUsage() {
        print("""
        Usage:
          gdd stage status [--json]            Inspect virtual stage daemon, displays & Gemini.app window placement
          gdd stage on [--json]                Start stage daemon if needed, ensure diagonal virtual stage & park window
          gdd stage off [--json]               Recall Gemini.app window to primary screen, destroy virtual stage & stop
          gdd stage park [--json]              Move Gemini.app window onto active virtual stage with 30ms verification
          gdd stage recall [--reason R] [--json]
                                               Recall Gemini.app window back onto primary visible screen with hold
          gdd stage summon [--source S] [--json]
                                               Summon Gemini.app onto primary visible screen at remembered frame & raise
          gdd stage release-hold [--reason R] [--json]
                                               Release primary-screen recall hold without moving Gemini.app off screen
          gdd stage serve                      Run single-instance VirtualStageDaemon in foreground
        """)
    }
}
