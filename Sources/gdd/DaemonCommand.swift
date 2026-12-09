import Darwin
import Foundation
import GDDCore
import GeminiAX

enum DaemonCommand {
    /// True when `cliArgs` invokes the resident daemon server (`gdd daemon` or `gdd daemon [...options...] serve`),
    /// which MUST run synchronously on the OS main thread before Swift's top-level `await`.
    static func isForegroundServeInvocation(args: [String]) -> Bool {
        DaemonCLIParser.isForegroundServeInvocation(args: args)
    }

    static func runServeSynchronouslyOnMainThread(args: [String]) -> Int32 {
        switch DaemonCLIParser.parse(args: args) {
        case .helpRequested:
            printUsageLine()
            return 0
        case .error(let msg, let outputJSON):
            return emitError(msg, outputJSON: outputJSON)
        case .options(let opts):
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
        let opts: DaemonCLIOptions
        switch DaemonCLIParser.parse(args: args) {
        case .helpRequested:
            printUsageLine()
            return 0
        case .error(let msg, let outputJSON):
            return emitError(msg, outputJSON: outputJSON)
        case .options(let parsed):
            opts = parsed
        }

        let action = (opts.subcommand ?? "serve").lowercased()
        let stateDir = opts.resolvedStateDirURL
        let socketPath = opts.socketPath ?? GDDPaths.daemonSocketPath(stateDir: stateDir)

        switch action {
        case "serve":
            // Never degrade silently to `useAppKitRunLoop: false`: Cursor Electronic Fence, hotplug notifications,
            // and NSWorkspace focus tracking require the OS main-thread AppKit RunLoop (`runServeSynchronouslyOnMainThread`).
            return emitError(
                "gdd daemon serve must run synchronously on the OS main thread with an active AppKit RunLoop (refusing headless fallback without StageEventMonitor).",
                outputJSON: opts.outputJSON
            )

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

    private static func makeDaemon(_ opts: DaemonCLIOptions) throws -> GDDDaemon {
        let stateDir = opts.resolvedStateDirURL
        let expectedDefaultSocket = GDDPaths.daemonSocketPath(stateDir: stateDir)
        let expectedDefaultLock = GDDPaths.daemonLockPath(stateDir: stateDir)
        let usesCanonicalEndpoints = (opts.socketPath == nil || opts.socketPath == expectedDefaultSocket)
            && (opts.lockPath == nil || opts.lockPath == expectedDefaultLock)
            && (stateDir == nil || stateDir?.standardizedFileURL.path == GDDPaths.stateDirectoryURL.standardizedFileURL.path)
        return try GDDDaemon(
            stateDir: stateDir,
            socketPath: opts.socketPath,
            lockPath: opts.lockPath,
            enableDefaultQueueKeeper: usesCanonicalEndpoints && !opts.noQueueKeeper,
            autoEnsureOnStart: opts.autoEnsure
        )
    }

    private static func printUsageLine() {
        print("Usage: gdd daemon [serve|status|ping|health|stop] [--state-dir PATH] [--socket PATH] [--lock PATH] [--auto-ensure] [--no-queue-keeper] [--json]")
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
