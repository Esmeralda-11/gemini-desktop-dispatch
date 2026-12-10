import Darwin
import Foundation
import GDDCore
import GeminiAX

enum DaemonCommand {
    static func isForegroundServeInvocation(args: [String]) -> Bool {
        DaemonCLIParser.isForegroundServeInvocation(args: args)
    }

    private static func parseOptions(args: [String]) -> (opts: DaemonCLIOptions?, code: Int32) {
        switch DaemonCLIParser.parse(args: args) {
        case .helpRequested:
            print(
                "Usage: gdd daemon [serve|status|ping|health|stop|stage-status|stage-on|stage-off|park|recall] [--state-dir PATH] [--socket PATH] [--lock PATH] [--auto-ensure] [--no-keeper] [--json]"
            )
            return (nil, 0)
        case .error(let msg, let json): return (nil, emitError(msg, outputJSON: json))
        case .options(let opts): return (opts, 0)
        }
    }

    static func runServeSynchronouslyOnMainThread(args: [String]) -> Int32 {
        let parsed = parseOptions(args: args)
        guard let opts = parsed.opts else { return parsed.code }
        do {
            try makeDaemon(opts).runSynchronouslyOnMainThread(installSignalHandlers: true)
            return 0
        } catch { return emitError(error.localizedDescription, outputJSON: opts.outputJSON) }
    }

    static func run(args: [String]) async -> Int32 {
        let parsed = parseOptions(args: args)
        guard let opts = parsed.opts else { return parsed.code }
        let action = (opts.subcommand ?? "serve").lowercased()
        let stateDir = opts.resolvedStateDirURL
        let socketPath =
            opts.socketPath.map { NSString(string: $0).expandingTildeInPath }
            ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        switch action {
        case "serve":
            return emitError(
                "gdd daemon serve must run synchronously on the OS main thread.", outputJSON: opts.outputJSON)
        case "ping", "status", "health":
            do {
                let h = try await DaemonClient(
                    stateDir: stateDir, socketPath: socketPath, timeoutMilliseconds: 2_000, enableAutoBootstrap: false
                ).ping()
                if opts.outputJSON, var obj = (try? JSONValue.fromEncodable(h))?.objectValue {
                    (obj["daemon_running"], obj["socket_path"]) = (.bool(true), .string(socketPath))
                    print(JSONValue.object(obj).prettyPrintedJSONString())
                } else {
                    print(
                        "GDD Resident Daemon (v\(h.version), pid=\(h.pid), state=\(h.lifecycleState.rawValue), socket=\(socketPath))\n  in_flight=\(h.inFlightOperations), sessions=\(h.activeSessionCount), queued=\(h.queuedRuns), running=\(h.runningRuns), approval=\(h.needsApprovalRuns)"
                    )
                }
                return h.ok ? 0 : 1
            } catch {
                print(
                    opts.outputJSON
                        ? JSONValue.object([
                            "ok": .bool(false), "daemon_running": .bool(false), "socket_path": .string(socketPath),
                            "error": .string(error.localizedDescription),
                        ]).prettyPrintedJSONString() : "GDD Resident Daemon: offline (socket=\(socketPath))")
                return 1
            }
        case "stage-status", "stage-on", "stage-off", "park", "recall":
            let dir: StageDirective =
                action == "stage-on"
                ? .ensure()
                : (action == "stage-off"
                    ? .stop : (action == "park" ? .park : (action == "recall" ? .recall(reason: "cli") : .status)))
            do {
                let out = try await DaemonClient(
                    stateDir: stateDir, socketPath: socketPath, timeoutMilliseconds: 6_000,
                    enableAutoBootstrap: action != "stage-status" && action != "stage-off"
                ).stage(dir)
                print(
                    opts.outputJSON
                        ? ((try? JSONValue.fromEncodable(out).prettyPrintedJSONString()) ?? #"{"ok":true}"#)
                        : "Virtual Stage (\(action)): ok=\(out.ok), mode=\(out.status?.activeMode.rawValue ?? "unknown"), parked=\(out.status?.isGeminiParked ?? false)"
                )
                return out.ok ? 0 : 1
            } catch { return emitError("Stage RPC failed: \(error.localizedDescription)", outputJSON: opts.outputJSON) }
        case "stop", "off", "shutdown":
            do {
                let resp = try await DaemonClient(
                    stateDir: stateDir, socketPath: socketPath, timeoutMilliseconds: 5_000, enableAutoBootstrap: false
                ).call(DaemonRPCRequest(method: .shutdown, identity: .resolved()), timeoutOverrideMs: 5_000)
                print(
                    opts.outputJSON
                        ? ((try? JSONValue.fromEncodable(resp).prettyPrintedJSONString())
                            ?? #"{"ok":true,"lifecycle_state":"stopped"}"#)
                        : "GDD Resident Daemon: stopped (\(resp.lifecycleState.rawValue)).")
                return resp.ok ? 0 : 1
            } catch {
                return emitError(
                    "gdd daemon is not running or stop failed: \(error.localizedDescription)",
                    outputJSON: opts.outputJSON)
            }
        default: return emitError("Unknown daemon subcommand '\(action)'.", outputJSON: opts.outputJSON)
        }
    }

    private static func makeDaemon(_ opts: DaemonCLIOptions) throws -> GDDDaemon {
        let stateDir = opts.resolvedStateDirURL
        let sock = opts.socketPath.map { NSString(string: $0).expandingTildeInPath }
        let lock = opts.lockPath.map { NSString(string: $0).expandingTildeInPath }
        let canonical =
            (sock == nil || sock == GDDPaths.daemonSocketPath(stateDir: stateDir))
            && (lock == nil || lock == GDDPaths.daemonLockPath(stateDir: stateDir))
            && (stateDir == nil
                || stateDir?.standardizedFileURL.path == GDDPaths.stateDirectoryURL.standardizedFileURL.path)
        return try GDDDaemon(
            stateDir: stateDir, socketPath: sock, lockPath: lock,
            enableBackgroundKeeper: canonical && !opts.noBackgroundKeeper, autoEnsureOnStart: opts.autoEnsure)
    }

    private static func emitError(_ message: String, outputJSON: Bool) -> Int32 {
        if outputJSON {
            print(
                JSONValue.object([
                    "ok": .bool(false), "error_code": .string("DAEMON_COMMAND_ERROR"), "error": .string(message),
                ]).prettyPrintedJSONString())
        } else {
            StderrLog.write(message)
        }
        return 1
    }
}

enum StageCommand {
    static func run(args: [String]) async -> Int32 {
        let opts: StageCLIOptions
        switch StageCLIParser.parse(args: args) {
        case .helpRequested:
            print(StageCLIParser.usageLine)
            return 0
        case .error(let msg, let json):
            return emitError(msg, outputJSON: json)
        case .options(let parsed):
            opts = parsed
        }

        let stateDir = opts.resolvedStateDirURL
        let socketPath =
            opts.socketPath.map { NSString(string: $0).expandingTildeInPath }
            ?? GDDPaths.daemonSocketPath(stateDir: stateDir)
        let prefsStore = StageUserPrefsStore(stateDir: stateDir)

        do {
            let out = try await DaemonClient(
                stateDir: stateDir,
                socketPath: socketPath,
                timeoutMilliseconds: 6_000,
                enableAutoBootstrap: opts.subcommand.shouldAutoBootstrapDaemon
            ).stage(opts.subcommand.directive)
            renderOutcome(out, subcommand: opts.subcommand, prefsPath: prefsStore.fileURL.path, json: opts.outputJSON)
            return out.ok ? 0 : 1
        } catch {
            switch opts.subcommand {
            case .status, .doctor, .off:
                if opts.subcommand == .off {
                    _ = prefsStore.update { $0.backend = .none }
                }
                let snap = buildOfflineSnapshot(stateDir: stateDir, prefsStore: prefsStore)
                let msg =
                    (opts.subcommand == .off)
                    ? "Persisted virtual stage backend=none while daemon is offline."
                    : "Daemon offline; showing local stage diagnostics."
                let ok = (opts.subcommand == .off) ? true : (snap.axTrusted ?? false)
                let out = StageOutcome(ok: ok, status: snap, message: msg)
                renderOutcome(
                    out, subcommand: opts.subcommand, prefsPath: prefsStore.fileURL.path, json: opts.outputJSON)
                return (opts.subcommand == .off) ? 0 : (ok ? 0 : 1)
            default:
                return emitError("Stage RPC failed: \(error.localizedDescription)", outputJSON: opts.outputJSON)
            }
        }
    }

    private static func buildOfflineSnapshot(stateDir: URL?, prefsStore: StageUserPrefsStore) -> StageStatusSnapshot {
        let displayCtrl = LiveSystemDisplayController()
        let winPos = LiveGeminiWindowPositioner()
        let displays = displayCtrl.onlineDisplays()
        let mainDisp = displays.first(where: \.isMain) ?? displays.first
        let env = StageSystemEnvironmentResolver.liveRead(
            mainFrame: mainDisp?.frame, visibleMainFrame: winPos.visibleMainDisplayFrame())
        let prefs = prefsStore.loadPrefs()
        let winPrefs = StageWindowPrefsStore(stateDir: stateDir).loadLastMainScreenFrame()
        return StageStatusSnapshot(
            daemonRunning: false,
            daemonPID: nil,
            virtualDisplayAvailable: displayCtrl.isVirtualDisplayAvailable,
            activeMode: .keepBehind,
            isHeadless: StageTopologyPlanner.isHeadlessEnvironment(displays: displays),
            reusedExternalDisplay: false,
            mainDisplay: mainDisp,
            stageDisplay: nil,
            geminiWindowFrame: winPos.readGeminiWindowFrame(),
            isGeminiParked: false,
            recallHoldReason: nil,
            degradedReason: prefs.backend == .none ? "manual_stage_off" : nil,
            onlineDisplayCount: displays.count,
            windowState: .backgroundMain,
            lastMainScreenFrame: winPrefs,
            attachedEdge: nil,
            hostDisplayID: nil,
            cornerMargins: nil,
            cursorWallBackend: .disabled,
            cursorWallActive: false,
            cursorWallTripped: false,
            dockOrientation: env.dockOrientation,
            hotCorners: env.hotCorners,
            stagePrefs: prefs,
            axTrusted: env.axTrusted
        )
    }

    private static func renderOutcome(
        _ out: StageOutcome, subcommand: StageCLISubcommand, prefsPath: String, json: Bool
    ) {
        if json {
            if var obj = (try? JSONValue.fromEncodable(out))?.objectValue {
                obj["prefs_file"] = .string(prefsPath)
                print(JSONValue.object(obj).prettyPrintedJSONString())
            } else {
                print(#"{"ok":true}"#)
            }
            return
        }
        guard let st = out.status else {
            print("GDD Virtual Stage: ok=\(out.ok)\(out.message.map { " — \($0)" } ?? "")")
            return
        }
        let prefs = st.stagePrefs ?? StageUserPrefs(updatedAtMs: 0)
        let axLabel = (st.axTrusted ?? true) ? "trusted" : "untrusted"
        let daemonLabel = st.daemonRunning ? "running(pid=\(st.daemonPID ?? 0))" : "offline"
        let stageFrameDesc: String =
            if let sd = st.stageDisplay {
                "online id=\(sd.id) \(Int(sd.frame.width))x\(Int(sd.frame.height))@(\(Int(sd.frame.x)),\(Int(sd.frame.y))) edge=\(st.attachedEdge?.rawValue ?? "diagonal_corner")"
            } else {
                "offline"
            }
        let marginsDesc: String =
            if let m = st.cornerMargins {
                [
                    m.top.map { "top=\(Int($0))pt" },
                    m.bottom.map { "bottom=\(Int($0))pt" },
                    m.left.map { "left=\(Int($0))pt" },
                    m.right.map { "right=\(Int($0))pt" },
                ].compactMap { $0 }.joined(separator: ", ")
            } else {
                "none"
            }
        let hc = st.hotCorners ?? .allDisabled
        let hcDesc =
            "tl=\(hc.topLeft ? "on" : "off"), tr=\(hc.topRight ? "on" : "off"), bl=\(hc.bottomLeft ? "on" : "off"), br=\(hc.bottomRight ? "on" : "off")"
        let wallBackend = st.cursorWallBackend?.rawValue ?? "disabled"
        let wallActive = st.cursorWallActive ?? false
        let wallTripped = st.cursorWallTripped ?? false
        let header = (subcommand == .doctor) ? "GDD Virtual Stage Doctor" : "GDD Virtual Stage"
        print(
            """
            \(header) (v\(Tools.version)) — ok=\(out.ok), daemon=\(daemonLabel), ax=\(axLabel)
              stage: \(stageFrameDesc) | mode=\(st.activeMode.rawValue) | parked=\(st.isGeminiParked)
              corner_hard_walls: \(marginsDesc.isEmpty ? "none" : marginsDesc)
              dock_and_hot_corners: dock=\(st.dockOrientation?.rawValue ?? "unknown") | hot_corners(\(hcDesc))
              cursor_air_wall: backend=\(wallBackend) | active=\(wallActive) | circuit_tripped=\(wallTripped)
              prefs(\(prefsPath)): backend=\(prefs.backend.rawValue), edge=\(prefs.edge.rawValue), wall=\(prefs.cursorWall ? "on" : "off"), hotkey=\(prefs.passthroughHotkey.rawValue)
            """)
        if let msg = out.message, !msg.isEmpty {
            print("  note: \(msg)")
        }
    }

    private static func emitError(_ message: String, outputJSON: Bool) -> Int32 {
        if outputJSON {
            print(
                JSONValue.object([
                    "ok": .bool(false), "error_code": .string("STAGE_COMMAND_ERROR"), "error": .string(message),
                ]).prettyPrintedJSONString())
        } else {
            StderrLog.write(message)
        }
        return 1
    }
}
