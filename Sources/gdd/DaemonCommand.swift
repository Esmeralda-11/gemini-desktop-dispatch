import Darwin
import Foundation
import GDDCore
import GeminiAX

enum DaemonCommand {
    private struct Options {
        var subcommand: String?
        var socketPath: String?
        var lockPath: String?
        var outputJSON = false
        var noQueueKeeper = false
        var autoEnsure = false
    }

    private enum Parsed {
        case run(Options)
        case exited(Int32)
    }

    /// True when `cliArgs` invokes the resident daemon server (`gdd daemon` or `gdd daemon serve`),
    /// which MUST run synchronously on the OS main thread before Swift's top-level `await`.
    static func isForegroundServeInvocation(args: [String]) -> Bool {
        for arg in args {
            if ["-h", "--help", "help"].contains(arg) {
                return false
            }
            if arg.hasPrefix("-") {
                continue
            }
            return arg.lowercased() == "serve"
        }
        return true
    }

    private static func derivedStateDir(_ opts: Options) -> URL? {
        if let socketPath = opts.socketPath {
            if socketPath == GDDPaths.defaultDaemonSocketFilePath {
                return nil
            }
            return URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        }
        if let lockPath = opts.lockPath {
            if lockPath == GDDPaths.defaultDaemonLockFilePath {
                return nil
            }
            return URL(fileURLWithPath: lockPath).deletingLastPathComponent()
        }
        return nil
    }

    static func runServeSynchronouslyOnMainThread(args: [String]) -> Int32 {
        switch parseOrExit(args: args) {
        case .exited(let code):
            return code
        case .run(let opts):
            do {
                let daemon = try makeDaemon(opts)
                try daemon.runSynchronouslyOnMainThread(installSignalHandlers: true)
                return 0
            } catch {
                return emitError(error.localizedDescription, outputJSON: opts.outputJSON)
            }
        }
    }

    static func run(args: [String]) async -> Int32 {
        let opts: Options
        switch parseOrExit(args: args) {
        case .exited(let code):
            return code
        case .run(let parsed):
            opts = parsed
        }

        let action = (opts.subcommand ?? "serve").lowercased()
        let stateDir = derivedStateDir(opts)
        let socketPath = opts.socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)

        switch action {
        case "serve":
            do {
                let daemon = try makeDaemon(opts)
                try await daemon.run(installSignalHandlers: true, useAppKitRunLoop: false)
                return 0
            } catch {
                return emitError(error.localizedDescription, outputJSON: opts.outputJSON)
            }

        case "ping", "status", "health":
            let client = DaemonClient(
                stateDir: stateDir,
                socketPath: socketPath,
                timeoutMilliseconds: 2_000,
                enableAutoBootstrap: false
            )
            do {
                let health = try await client.ping()
                emitHealth(health, socketPath: socketPath, outputJSON: opts.outputJSON)
                return health.ok ? 0 : 1
            } catch {
                if opts.outputJSON {
                    let offline = JSONValue.object([
                        "ok": .bool(false),
                        "daemon_running": .bool(false),
                        "socket_path": .string(socketPath),
                        "daemon_proxy_enabled": .bool(GDDDaemonProxy.isEnabled()),
                        "error": .string(error.localizedDescription),
                    ])
                    print(offline.prettyPrintedJSONString())
                } else {
                    print("GDD Resident Daemon: offline (socket=\(socketPath), proxy_flag=\(GDDDaemonProxy.isEnabled()))")
                }
                return 1
            }

        case "stop", "off", "shutdown":
            let client = DaemonClient(
                stateDir: stateDir,
                socketPath: socketPath,
                timeoutMilliseconds: 5_000,
                enableAutoBootstrap: false
            )
            let req = DaemonRPCRequest(
                method: .shutdown,
                identity: DaemonClientIdentity.resolved()
            )
            do {
                let resp = try await client.call(req, timeoutOverrideMs: 5_000)
                if opts.outputJSON {
                    let json = (try? JSONValue.fromEncodable(resp).prettyPrintedJSONString())
                        ?? #"{"ok":true,"lifecycle_state":"stopped"}"#
                    print(json)
                } else {
                    print("GDD Resident Daemon: stopped (\(resp.lifecycleState.rawValue)).")
                }
                return resp.ok ? 0 : 1
            } catch {
                return emitError("gdd daemon is not running or stop failed: \(error.localizedDescription)", outputJSON: opts.outputJSON)
            }

        default:
            return emitError("Unknown daemon subcommand '\(action)'. Expected serve, status, ping, health, or stop.", outputJSON: opts.outputJSON)
        }
    }

    private static func makeDaemon(_ opts: Options) throws -> GDDDaemon {
        let stateDir = derivedStateDir(opts)
        let useDefaultSocket = (opts.socketPath == nil || opts.socketPath == GDDPaths.defaultDaemonSocketFilePath)
            && (opts.lockPath == nil || opts.lockPath == GDDPaths.defaultDaemonLockFilePath)
        return try GDDDaemon(
            stateDir: stateDir,
            socketPath: opts.socketPath,
            lockPath: opts.lockPath,
            enableDefaultQueueKeeper: useDefaultSocket && !opts.noQueueKeeper,
            autoEnsureOnStart: opts.autoEnsure
        )
    }

    private static func parseOrExit(args: [String]) -> Parsed {
        var opts = Options()
        var idx = 0
        let map: [String: WritableKeyPath<Options, String?>] = [
            "--socket": \.socketPath,
            "--lock": \.lockPath,
        ]
        while idx < args.count {
            let arg = args[idx]
            if arg == "--json" {
                opts.outputJSON = true
                idx += 1
            } else if arg == "--no-queue-keeper" {
                opts.noQueueKeeper = true
                idx += 1
            } else if arg == "--auto-ensure" {
                opts.autoEnsure = true
                idx += 1
            } else if ["-h", "--help", "help"].contains(arg) {
                print("Usage: gdd daemon [serve|status|ping|health|stop] [--socket PATH] [--lock PATH] [--auto-ensure] [--no-queue-keeper] [--json]")
                return .exited(0)
            } else if let eq = arg.firstIndex(of: "="), let kp = map[String(arg[..<eq])] {
                opts[keyPath: kp] = String(arg[arg.index(after: eq)...])
                idx += 1
            } else if let kp = map[arg] {
                guard idx + 1 < args.count else {
                    return .exited(emitError("Missing value for \(arg).", outputJSON: opts.outputJSON))
                }
                opts[keyPath: kp] = args[idx + 1]
                idx += 2
            } else if !arg.hasPrefix("-"), opts.subcommand == nil {
                opts.subcommand = arg.lowercased()
                idx += 1
            } else {
                return .exited(emitError("Unknown argument '\(arg)' for `gdd daemon`.", outputJSON: opts.outputJSON))
            }
        }
        return .run(opts)
    }

    private static func emitHealth(_ health: DaemonHealthSnapshot, socketPath: String, outputJSON: Bool) {
        if outputJSON {
            if var obj = (try? JSONValue.fromEncodable(health))?.objectValue {
                obj["daemon_running"] = .bool(true)
                obj["socket_path"] = .string(socketPath)
                obj["daemon_proxy_enabled"] = .bool(GDDDaemonProxy.isEnabled())
                print(JSONValue.object(obj).prettyPrintedJSONString())
            } else {
                print(#"{"ok":true,"daemon_running":true}"#)
            }
            return
        }
        print("GDD Resident Daemon (v\(health.version), pid=\(health.pid))")
        print("  lifecycle_state:   \(health.lifecycleState.rawValue)")
        print("  socket_path:       \(socketPath)")
        print("  proxy_flag:        \(GDDDaemonProxy.isEnabled())")
        print("  in_flight_ops:     \(health.inFlightOperations)")
        print("  active_sessions:   \(health.activeSessionCount)")
        print("  runs:              queued=\(health.queuedRuns), running=\(health.runningRuns), needs_approval=\(health.needsApprovalRuns)")
        if let stage = health.stageStatus {
            print("  stage_mode:        \(stage.activeMode.rawValue) (parked=\(stage.isGeminiParked))")
        }
    }

    private static func emitError(_ message: String, outputJSON: Bool) -> Int32 {
        if outputJSON {
            let err = JSONValue.object([
                "ok": .bool(false),
                "error_code": .string("DAEMON_COMMAND_ERROR"),
                "error": .string(message),
            ])
            print(err.prettyPrintedJSONString())
        } else {
            StderrLog.write(message)
        }
        return 1
    }
}
