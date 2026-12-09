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
