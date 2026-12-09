import Darwin
import Foundation
import GDDCore
import GeminiAX

enum DaemonCommand {
    static func isForegroundServeInvocation(args: [String]) -> Bool { DaemonCLIParser.isForegroundServeInvocation(args: args) }

    static func runServeSynchronouslyOnMainThread(args: [String]) -> Int32 {
        switch DaemonCLIParser.parse(args: args) {
        case .helpRequested: printUsage(); return 0
        case .error(let msg, let json): return emitError(msg, outputJSON: json)
        case .options(let opts):
            do { try makeDaemon(opts).runSynchronouslyOnMainThread(installSignalHandlers: true); return 0 }
            catch { return emitError(error.localizedDescription, outputJSON: opts.outputJSON) }
        }
    }

    static func run(args: [String]) async -> Int32 {
        let opts: DaemonCLIOptions
        switch DaemonCLIParser.parse(args: args) {
        case .helpRequested: printUsage(); return 0
        case .error(let msg, let json): return emitError(msg, outputJSON: json)
        case .options(let parsed): opts = parsed
        }
        let action = (opts.subcommand ?? "serve").lowercased()
        let stateDir = opts.resolvedStateDirURL
        let socketPath = opts.socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)

        switch action {
        case "serve":
            return emitError("gdd daemon serve must run synchronously on the OS main thread with an active AppKit RunLoop.", outputJSON: opts.outputJSON)
        case "ping", "status", "health":
            let client = DaemonClient(stateDir: stateDir, socketPath: socketPath, timeoutMilliseconds: 2_000, enableAutoBootstrap: false)
            do {
                let h = try await client.ping()
                if opts.outputJSON, var obj = (try? JSONValue.fromEncodable(h))?.objectValue {
                    obj["daemon_running"] = .bool(true); obj["socket_path"] = .string(socketPath)
                    print(JSONValue.object(obj).prettyPrintedJSONString())
                } else {
                    print("GDD Resident Daemon (v\(h.version), pid=\(h.pid), state=\(h.lifecycleState.rawValue), socket=\(socketPath))")
                    print("  in_flight=\(h.inFlightOperations), sessions=\(h.activeSessionCount), queued=\(h.queuedRuns), running=\(h.runningRuns), approval=\(h.needsApprovalRuns)")
                }
                return h.ok ? 0 : 1
            } catch {
                if opts.outputJSON {
                    print(JSONValue.object(["ok": .bool(false), "daemon_running": .bool(false), "socket_path": .string(socketPath), "error": .string(error.localizedDescription)]).prettyPrintedJSONString())
                } else { print("GDD Resident Daemon: offline (socket=\(socketPath))") }
                return 1
            }
        case "stage-status", "stage-on", "stage-off", "park", "recall":
            let dir: StageDirective = action == "stage-on" ? .ensure() : (action == "stage-off" ? .stop : (action == "park" ? .park : (action == "recall" ? .recall(reason: "cli") : .status)))
            let client = DaemonClient(stateDir: stateDir, socketPath: socketPath, timeoutMilliseconds: 6_000, enableAutoBootstrap: action != "stage-status" && action != "stage-off")
            do {
                let out = try await client.stage(dir)
                print(opts.outputJSON ? ((try? JSONValue.fromEncodable(out).prettyPrintedJSONString()) ?? #"{"ok":true}"#) : "Virtual Stage (\(action)): ok=\(out.ok), mode=\(out.status?.activeMode.rawValue ?? "unknown"), parked=\(out.status?.isGeminiParked ?? false)")
                return out.ok ? 0 : 1
            } catch { return emitError("Stage RPC failed: \(error.localizedDescription)", outputJSON: opts.outputJSON) }
        case "stop", "off", "shutdown":
            let client = DaemonClient(stateDir: stateDir, socketPath: socketPath, timeoutMilliseconds: 5_000, enableAutoBootstrap: false)
            do {
                let resp = try await client.call(DaemonRPCRequest(method: .shutdown, identity: .resolved()), timeoutOverrideMs: 5_000)
                print(opts.outputJSON ? ((try? JSONValue.fromEncodable(resp).prettyPrintedJSONString()) ?? #"{"ok":true,"lifecycle_state":"stopped"}"#) : "GDD Resident Daemon: stopped (\(resp.lifecycleState.rawValue)).")
                return resp.ok ? 0 : 1
            } catch { return emitError("gdd daemon is not running or stop failed: \(error.localizedDescription)", outputJSON: opts.outputJSON) }
        default:
            return emitError("Unknown daemon subcommand '\(action)'.", outputJSON: opts.outputJSON)
        }
    }

    private static func makeDaemon(_ opts: DaemonCLIOptions) throws -> GDDDaemon {
        let stateDir = opts.resolvedStateDirURL
        let canonical = (opts.socketPath == nil || opts.socketPath == GDDPaths.daemonSocketPath(stateDir: stateDir))
            && (opts.lockPath == nil || opts.lockPath == GDDPaths.daemonLockPath(stateDir: stateDir))
            && (stateDir == nil || stateDir?.standardizedFileURL.path == GDDPaths.stateDirectoryURL.standardizedFileURL.path)
        return try GDDDaemon(stateDir: stateDir, socketPath: opts.socketPath, lockPath: opts.lockPath, enableBackgroundKeeper: canonical && !opts.noBackgroundKeeper, autoEnsureOnStart: opts.autoEnsure)
    }

    private static func printUsage() {
        print("Usage: gdd daemon [serve|status|ping|health|stop|stage-status|stage-on|stage-off|park|recall] [--state-dir PATH] [--socket PATH] [--lock PATH] [--auto-ensure] [--no-keeper] [--json]")
    }
    private static func emitError(_ message: String, outputJSON: Bool) -> Int32 {
        if outputJSON { print(JSONValue.object(["ok": .bool(false), "error_code": .string("DAEMON_COMMAND_ERROR"), "error": .string(message)]).prettyPrintedJSONString()) }
        else { StderrLog.write(message) }
        return 1
    }
}
