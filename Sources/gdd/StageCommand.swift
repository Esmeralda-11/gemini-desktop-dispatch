import Darwin
import Foundation
import GDDCore
import GeminiAX

@_silgen_name("flock")
private func stageCmdPosixFlock(_ fd: Int32, _ operation: Int32) -> Int32

enum StageCommand {
    private struct Options {
        var subcommand, reason, source, socketPath, lockPath: String?
        var outputJSON = false, noQueueKeeper = false
    }
    private enum Parsed { case run(Options), exited(Int32) }

    static func run(args: [String]) async -> Int32 {
        let opts: Options
        switch parseOrExit(args: args, allowSubcommand: true) {
        case .exited(let code): return code
        case .run(let parsed): opts = parsed
        }
        let action = opts.subcommand ?? "status", client = StageClient(socketPath: opts.socketPath, lockPath: opts.lockPath)
        switch action {
        case "serve":
            do {
                try await makeDaemon(opts).run(installSignalHandlers: true, useAppKitRunLoop: false)
                return 0
            } catch { return emitError(error.localizedDescription, outputJSON: opts.outputJSON) }
        case "status": return await emitOrFallback(client.status(), outputJSON: opts.outputJSON) { StageIPCResponse(ok: true, status: await offlineManager().statusSnapshot(daemonRunning: false), message: "Virtual stage daemon is not running (passive display snapshot).") }
        case "on": return await runOn(client: client, opts: opts)
        case "off": return await runOff(client: client, outputJSON: opts.outputJSON)
        case "park": return emitOrRequireDaemon(client.park(), suffix: " Run `gdd stage on` first.", outputJSON: opts.outputJSON)
        case "recall": return await emitOrFallback(client.recall(reason: opts.reason), outputJSON: opts.outputJSON) { await offlineManager().recallGeminiWindow(reason: opts.reason ?? "offline_recall") }
        case "summon": return await emitOrFallback(client.summon(source: opts.source ?? opts.reason ?? "cli_summon"), outputJSON: opts.outputJSON) { await offlineManager().summonToMainDisplay(source: opts.source ?? opts.reason ?? "cli_summon") }
        case "release-hold", "release_hold": return emitOrRequireDaemon(client.releaseHold(reason: opts.reason), suffix: "", outputJSON: opts.outputJSON)
        default: return emitError("Unknown stage subcommand '\(action)'. Expected serve, status, on, off, park, recall, summon, or release-hold.", outputJSON: opts.outputJSON)
        }
    }
    static func runServeSynchronouslyOnMainThread(args: [String]) -> Int32 {
        switch parseOrExit(args: args, allowSubcommand: false) {
        case .exited(let code): return code
        case .run(let opts):
            do {
                let useDefaultSocket = (opts.socketPath == nil || opts.socketPath == GDDPaths.defaultStageSocketFilePath)
                    && (opts.lockPath == nil || opts.lockPath == GDDPaths.defaultStageLockFilePath)
                let keeper: QueueKeeper? = (useDefaultSocket && !opts.noQueueKeeper) ? QueueKeeper() : nil
                try makeDaemon(opts).runSynchronouslyOnMainThread(installSignalHandlers: true, queueKeeper: keeper)
                return 0
            } catch { return emitError(error.localizedDescription, outputJSON: opts.outputJSON) }
        }
    }
    private static func parseOrExit(args: [String], allowSubcommand: Bool) -> Parsed {
        var opts = Options(), idx = 0
        let map: [String: WritableKeyPath<Options, String?>] = allowSubcommand
            ? ["--reason": \.reason, "--source": \.source, "--socket": \.socketPath, "--lock": \.lockPath]
            : ["--socket": \.socketPath, "--lock": \.lockPath]
        while idx < args.count {
            let arg = args[idx]
            if arg == "--json" {
                opts.outputJSON = true; idx += 1
            } else if arg == "--no-queue-keeper" {
                opts.noQueueKeeper = true; idx += 1
            } else if ["-h", "--help", "help"].contains(arg) {
                print("Usage: gdd stage <status|on|off|park|recall|summon|release-hold|serve> [--reason R] [--source S] [--json]")
                return .exited(0)
            } else if let eq = arg.firstIndex(of: "="), let kp = map[String(arg[..<eq])] {
                opts[keyPath: kp] = String(arg[arg.index(after: eq)...])
                idx += 1
            } else if let kp = map[arg] {
                guard idx + 1 < args.count else { return .exited(emitError("Missing value for \(arg).", outputJSON: opts.outputJSON)) }
                opts[keyPath: kp] = args[idx + 1]
                idx += 2
            } else if allowSubcommand, !arg.hasPrefix("-"), opts.subcommand == nil {
                opts.subcommand = arg.lowercased()
                idx += 1
            } else {
                return .exited(emitError("\(arg.hasPrefix("-") ? "Unknown option" : "Unexpected argument") '\(arg)' for `\(allowSubcommand ? "gdd stage" : "gdd stage serve")`.", outputJSON: opts.outputJSON))
            }
        }
        return .run(opts)
    }
    private static func makeDaemon(_ opts: Options) -> VirtualStageDaemon {
        VirtualStageDaemon(stateDir: (opts.socketPath ?? opts.lockPath).map { URL(fileURLWithPath: $0).deletingLastPathComponent() }, socketPath: opts.socketPath, lockPath: opts.lockPath)
    }
    private static func offlineManager() -> VirtualStageManager { VirtualStageManager(prefsStore: StageWindowPrefsStore(), daemonPID: nil) }
    private static func emitOrFallback(_ result: StageClientResult, outputJSON: Bool, fallback: () async -> StageIPCResponse) async -> Int32 {
        let resp: StageIPCResponse = if case .response(let r) = result { r } else { await fallback() }
        emitResponse(resp, outputJSON: outputJSON)
        return resp.ok ? 0 : 1
    }
    private static func emitOrRequireDaemon(_ result: StageClientResult, suffix: String, outputJSON: Bool) -> Int32 {
        guard case .response(let resp) = result else {
            let detail = if case .unavailable(let d) = result { d } else { "offline" }
            return emitError("Virtual stage daemon is not running (\(detail)).\(suffix)", outputJSON: outputJSON)
        }
        emitResponse(resp, outputJSON: outputJSON)
        return resp.ok ? 0 : 1
    }
    private static func runOn(client: StageClient, opts: Options) async -> Int32 {
        if client.status().isUnavailable {
            do { try spawnBackgroundDaemon(socketPath: opts.socketPath, lockPath: opts.lockPath) } catch {
                return emitError("Failed to launch background stage daemon: \(error.localizedDescription)", outputJSON: opts.outputJSON)
            }
            for _ in 0..<40 where client.status().isUnavailable { try? await Task.sleep(nanoseconds: 50_000_000) }
            if client.status().isUnavailable { return emitError("Timed out waiting for VirtualStageDaemon socket at '\(client.socketPath)'.", outputJSON: opts.outputJSON) }
        }
        let winSize = LiveGeminiWindowPositioner().readGeminiWindowFrame()?.size
        guard case .response(let ensureResp) = client.ensure(windowSize: winSize) else { return emitError("Stage daemon unreachable during ensure.", outputJSON: opts.outputJSON) }
        if ensureResp.ok, winSize != nil { return emitOrRequireDaemon(client.park(respectRecallHold: false), suffix: "", outputJSON: opts.outputJSON) }
        emitResponse(ensureResp, outputJSON: opts.outputJSON)
        return ensureResp.ok ? 0 : 1
    }
    private static func runOff(client: StageClient, outputJSON: Bool) async -> Int32 {
        guard case .response(let resp) = client.stop() else {
            emitResponse(StageIPCResponse(ok: true, message: "Virtual stage daemon is already stopped."), outputJSON: outputJSON)
            return 0
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds + 2_500_000_000
        while FileManager.default.fileExists(atPath: client.socketPath), DispatchTime.now().uptimeNanoseconds < deadlineNs {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        while DispatchTime.now().uptimeNanoseconds < deadlineNs {
            let fd = Darwin.open(client.lockPath, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0, errno == ENOENT { break }
            if fd >= 0 {
                let locked = stageCmdPosixFlock(fd, LOCK_EX | LOCK_NB) == 0
                if locked { _ = stageCmdPosixFlock(fd, LOCK_UN) }
                _ = Darwin.close(fd)
                if locked { break }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        emitResponse(resp, outputJSON: outputJSON)
        return resp.ok ? 0 : 1
    }
    private static func spawnBackgroundDaemon(socketPath: String?, lockPath: String?) throws {
        let proc = Process()
        proc.executableURL = resolveCurrentExecutableURL()
        proc.arguments = ["stage", "serve"] + (socketPath.map { ["--socket", $0] } ?? []) + (lockPath.map { ["--lock", $0] } ?? [])
        (proc.standardInput, proc.standardOutput, proc.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
        try proc.run()
    }
    private static func resolveCurrentExecutableURL() -> URL {
        if let url = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: url.path) { return url }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buf = [CChar](repeating: 0, count: max(1, Int(size)))
        if size > 0, _NSGetExecutablePath(&buf, &size) == 0 {
            let path = String(decoding: buf[..<(buf.firstIndex(of: 0) ?? buf.endIndex)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path).standardizedFileURL }
        }
        return URL(fileURLWithPath: ProcessInfo.processInfo.arguments.first ?? CommandLine.arguments[0])
    }
    private static func emitResponse(_ response: StageIPCResponse, outputJSON: Bool) {
        if outputJSON {
            print((try? JSONValue.fromEncodable(response).prettyPrintedJSONString()) ?? #"{"ok":false,"errorCode":"JSON_ENCODE_ERROR"}"#)
            return
        }
        print("GDD Virtual Stage: \(response.message ?? (response.ok ? "Stage command succeeded." : "Stage command failed."))")
        guard let snap = response.status else { return }
        let fmt: (StageRect) -> String = { "\(Int($0.width))x\(Int($0.height)) @ (\(Int($0.x)),\(Int($0.y)))" }
        for (k, v) in [
            ("daemon_running:", "\(snap.daemonRunning)\(snap.daemonPID.map { " (pid=\($0))" } ?? "")"), ("virtual_display_available:", "\(snap.virtualDisplayAvailable)"),
            ("active_mode:", snap.activeMode.rawValue), ("window_state:", snap.windowState?.rawValue), ("headless:", "\(snap.isHeadless)"),
            ("online_displays:", "\(snap.onlineDisplayCount)"), ("main_display:", snap.mainDisplay.map { "id=\($0.id) \(fmt($0.frame))" }),
            ("stage_display:", snap.stageDisplay.map { "id=\($0.id) \(fmt($0.frame))\(snap.reusedExternalDisplay ? " [reused]" : "")" }),
            ("gemini_parked:", "\(snap.isGeminiParked)"), ("last_main_frame:", snap.lastMainScreenFrame.map(fmt)),
            ("recall_hold_reason:", snap.recallHoldReason), ("degraded_reason:", snap.degradedReason),
        ] as [(String, String?)] { if let v { print("  \(k.padding(toLength: 26, withPad: " ", startingAt: 0)) \(v)") } }
    }
    private static func emitError(_ message: String, outputJSON: Bool) -> Int32 {
        if outputJSON, let val = try? JSONValue.fromEncodable(StageIPCResponse(ok: false, message: message, errorCode: "STAGE_COMMAND_ERROR")) { print(val.prettyPrintedJSONString()) } else { StderrLog.write(message) }
        return 1
    }
}
