import Darwin
import Foundation
import os

/// Host client classification attached to every unified `gdd.sock` RPC call.
public enum DaemonClientKind: String, Codable, Sendable, Equatable, CaseIterable {
    case antigravity
    case codex
    case cli

    public static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        clientName: String? = nil
    ) -> DaemonClientKind {
        if let explicit = environment["GDD_CLIENT_KIND"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsed = DaemonClientKind(rawValue: explicit) {
            return parsed
        }
        if let rawName = clientName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawName.isEmpty {
            if rawName.contains("codex") { return .codex }
            if rawName.contains("antigravity") || rawName.contains("gemini") { return .antigravity }
            if rawName.contains("cli") { return .cli }
        }
        if environment["CODEX_SESSION_ID"] != nil || environment["CODEX_HOME"] != nil || environment["CODEX_ENV"] != nil {
            return .codex
        }
        if environment["ANTIGRAVITY_SESSION_ID"] != nil || environment["ANTIGRAVITY_AGENT"] != nil {
            return .antigravity
        }
        return .cli
    }
}

/// Per-connection / per-request client identity enforcing strict `session_id` namespace isolation inside `GDDEngine`.
public struct DaemonClientIdentity: Codable, Sendable, Equatable {
    public var clientKind: DaemonClientKind
    public var sessionId: String
    public var clientPID: Int32?
    /// True when `sessionId` is a connection-level synthetic fallback (`mcp-<pid>-<uuid>`) rather than a stable host session ID.
    public var isSyntheticSession: Bool

    enum CodingKeys: String, CodingKey {
        case clientKind = "client_kind"
        case sessionId = "session_id"
        case clientPID = "client_pid"
        case isSyntheticSession = "is_synthetic_session"
    }

    public init(
        clientKind: DaemonClientKind,
        sessionId: String,
        clientPID: Int32? = Darwin.getpid(),
        isSyntheticSession: Bool = false
    ) {
        self.clientKind = clientKind
        let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionId = trimmed.isEmpty ? "\(clientKind.rawValue)-pid-\(clientPID ?? Darwin.getpid())" : trimmed
        self.clientPID = clientPID
        self.isSyntheticSession = isSyntheticSession
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.clientKind = try c.decode(DaemonClientKind.self, forKey: .clientKind)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.clientPID = try c.decodeIfPresent(Int32.self, forKey: .clientPID)
        self.isSyntheticSession = try c.decodeIfPresent(Bool.self, forKey: .isSyntheticSession)
            ?? Self.looksLikeSyntheticMCPFallback(self.sessionId)
    }

    public static func looksLikeSyntheticMCPFallback(_ sessionId: String) -> Bool {
        let parts = sessionId.split(separator: "-")
        guard parts.count == 3, parts[0] == "mcp", Int32(parts[1]) != nil else {
            return false
        }
        return parts[2].count >= 6 && parts[2].allSatisfy(\.isHexDigit)
    }

    public static func extractPIDFromSessionId(_ sessionId: String) -> Int32? {
        let parts = sessionId.split(separator: "-")
        if parts.count >= 2, let pid = Int32(parts[1]), pid > 0 {
            return pid
        }
        if parts.count >= 3, parts[1] == "pid", let pid = Int32(parts[2]), pid > 0 {
            return pid
        }
        return nil
    }

    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        clientName: String? = nil,
        fallbackSessionId: String? = nil,
        fallbackIsSynthetic: Bool = false
    ) -> DaemonClientIdentity {
        let kind = DaemonClientKind.detect(environment: environment, clientName: clientName)
        let pid = Darwin.getpid()

        // Local CLI without an explicit `GDD_SESSION_ID` defaults to shared local scope `"global"`
        // (`isGlobalAdminScope == true`) so sequential `gdd dispatch` -> `gdd wait` / `gdd inspect` commands never self-lock.
        if kind == .cli {
            let explicitCLI = (environment["GDD_SESSION_ID"] ?? fallbackSessionId ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let finalSid = explicitCLI.isEmpty ? "global" : explicitCLI
            return DaemonClientIdentity(
                clientKind: .cli,
                sessionId: finalSid,
                clientPID: pid,
                isSyntheticSession: false
            )
        }

        let envSid = [
            environment["GDD_SESSION_ID"],
            environment["CODEX_SESSION_ID"],
            environment["ANTIGRAVITY_SESSION_ID"],
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })

        if let envSid {
            return DaemonClientIdentity(
                clientKind: kind,
                sessionId: envSid,
                clientPID: pid,
                isSyntheticSession: false
            )
        }
        let cleanFallback = (fallbackSessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanFallback.isEmpty {
            let synthetic = fallbackIsSynthetic || Self.looksLikeSyntheticMCPFallback(cleanFallback)
            return DaemonClientIdentity(
                clientKind: kind,
                sessionId: cleanFallback,
                clientPID: pid,
                isSyntheticSession: synthetic
            )
        }
        return DaemonClientIdentity(
            clientKind: kind,
            sessionId: "\(kind.rawValue)-\(pid)",
            clientPID: pid,
            isSyntheticSession: true
        )
    }

    /// True when a local CLI operator runs in shared local admin scope (`session_id == "global"`).
    public var isGlobalAdminScope: Bool {
        clientKind == .cli && sessionId == "global"
    }
}

/// Shared CLI argument parser for `gdd daemon` ensuring pre-`dispatch_main()` foreground detection
/// (`isForegroundServeInvocation`) and full option parsing (`--socket`, `--lock`, `--state-dir`) stay 100% consistent.
public struct DaemonCLIOptions: Sendable, Equatable {
    public var subcommand: String?
    public var stateDirPath: String?
    public var socketPath: String?
    public var lockPath: String?
    public var outputJSON: Bool
    public var noQueueKeeper: Bool
    public var autoEnsure: Bool

    public init(
        subcommand: String? = nil,
        stateDirPath: String? = nil,
        socketPath: String? = nil,
        lockPath: String? = nil,
        outputJSON: Bool = false,
        noQueueKeeper: Bool = false,
        autoEnsure: Bool = false
    ) {
        self.subcommand = subcommand
        self.stateDirPath = stateDirPath
        self.socketPath = socketPath
        self.lockPath = lockPath
        self.outputJSON = outputJSON
        self.noQueueKeeper = noQueueKeeper
        self.autoEnsure = autoEnsure
    }

    public var resolvedStateDirURL: URL? {
        if let rawState = stateDirPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawState.isEmpty {
            let expanded = NSString(string: rawState).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        if let lockPath = lockPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lockPath.isEmpty,
           lockPath != GDDPaths.defaultDaemonLockFilePath {
            let expanded = NSString(string: lockPath).expandingTildeInPath
            return URL(fileURLWithPath: expanded).deletingLastPathComponent().standardizedFileURL
        }
        if let socketPath = socketPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !socketPath.isEmpty,
           socketPath != GDDPaths.defaultDaemonSocketFilePath,
           !GDDPaths.isShortSocketFallbackPath(socketPath) {
            let expanded = NSString(string: socketPath).expandingTildeInPath
            return URL(fileURLWithPath: expanded).deletingLastPathComponent().standardizedFileURL
        }
        return nil
    }
}

public enum DaemonCLIParseResult: Sendable, Equatable {
    case options(DaemonCLIOptions)
    case helpRequested
    case error(message: String, outputJSON: Bool)
}

public enum DaemonCLIParser {
    private static let valueOptionKeys: Set<String> = ["--socket", "--lock", "--state-dir"]

    /// True when `args` invokes the foreground resident daemon (`gdd daemon` or `gdd daemon [...options...] serve`),
    /// explicitly stepping past `--socket`, `--lock`, and `--state-dir` path arguments (`idx += 2`).
    public static func isForegroundServeInvocation(args: [String]) -> Bool {
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if ["-h", "--help", "help"].contains(arg) {
                return false
            }
            if let eq = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eq])
                if valueOptionKeys.contains(flag) {
                    idx += 1
                    continue
                }
            }
            if valueOptionKeys.contains(arg) {
                guard idx + 1 < args.count else {
                    return false
                }
                idx += 2
                continue
            }
            if arg.hasPrefix("-") {
                idx += 1
                continue
            }
            return arg.lowercased() == "serve"
        }
        return true
    }

    public static func parse(args: [String]) -> DaemonCLIParseResult {
        var opts = DaemonCLIOptions()
        var idx = 0
        let map: [String: WritableKeyPath<DaemonCLIOptions, String?>] = [
            "--socket": \.socketPath,
            "--lock": \.lockPath,
            "--state-dir": \.stateDirPath,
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
                return .helpRequested
            } else if let eq = arg.firstIndex(of: "="), let kp = map[String(arg[..<eq])] {
                opts[keyPath: kp] = String(arg[arg.index(after: eq)...])
                idx += 1
            } else if let kp = map[arg] {
                guard idx + 1 < args.count else {
                    return .error(message: "Missing value for \(arg).", outputJSON: opts.outputJSON)
                }
                opts[keyPath: kp] = args[idx + 1]
                idx += 2
            } else if !arg.hasPrefix("-"), opts.subcommand == nil {
                opts.subcommand = arg.lowercased()
                idx += 1
            } else {
                return .error(message: "Unknown argument '\(arg)' for `gdd daemon`.", outputJSON: opts.outputJSON)
            }
        }
        return .options(opts)
    }
}

/// Lifecycle state of the unified resident `gdd daemon` engine.
public enum DaemonEngineLifecycleState: String, Codable, Sendable, Equatable {
    case running
    case drainingForUpgrade = "draining_for_upgrade"
    case stopped
}

/// Health and runtime telemetry snapshot returned by `gdd.sock` `ping` / `health` RPCs.
public struct DaemonHealthSnapshot: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String
    public var pid: Int32
    public var lifecycleState: DaemonEngineLifecycleState
    public var inFlightOperations: Int
    public var activeSessionCount: Int
    public var queuedRuns: Int
    public var runningRuns: Int
    public var needsApprovalRuns: Int
    public var recoveredInFlightCount: Int
    public var bootInode: UInt64?
    public var stageStatus: StageStatusSnapshot?

    public init(
        ok: Bool,
        version: String = Tools.version,
        pid: Int32 = Darwin.getpid(),
        lifecycleState: DaemonEngineLifecycleState,
        inFlightOperations: Int,
        activeSessionCount: Int,
        queuedRuns: Int,
        runningRuns: Int,
        needsApprovalRuns: Int,
        recoveredInFlightCount: Int,
        bootInode: UInt64? = nil,
        stageStatus: StageStatusSnapshot? = nil
    ) {
        self.ok = ok
        self.version = version
        self.pid = pid
        self.lifecycleState = lifecycleState
        self.inFlightOperations = inFlightOperations
        self.activeSessionCount = activeSessionCount
        self.queuedRuns = queuedRuns
        self.runningRuns = runningRuns
        self.needsApprovalRuns = needsApprovalRuns
        self.recoveredInFlightCount = recoveredInFlightCount
        self.bootInode = bootInode
        self.stageStatus = stageStatus
    }
}

public enum DaemonRPCMethod: String, Codable, Sendable, Equatable {
    case ping
    case health
    case stage
    case dispatch
    case continueTool = "continue"
    case inspect
    case shutdown
}

public struct DaemonRPCRequest: Codable, Sendable, Equatable {
    public var requestId: String
    public var method: DaemonRPCMethod
    public var identity: DaemonClientIdentity
    public var toolName: String?
    public var arguments: JSONValue?
    public var stageRequest: StageIPCRequest?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case method
        case identity
        case toolName = "tool_name"
        case arguments
        case stageRequest = "stage_request"
    }

    public init(
        requestId: String = "rpc-\(UUID().uuidString.prefix(12).lowercased())",
        method: DaemonRPCMethod,
        identity: DaemonClientIdentity,
        toolName: String? = nil,
        arguments: JSONValue? = nil,
        stageRequest: StageIPCRequest? = nil
    ) {
        self.requestId = requestId
        self.method = method
        self.identity = identity
        self.toolName = toolName
        self.arguments = arguments
        self.stageRequest = stageRequest
    }

    /// Returns `true` when retrying the RPC after a transient socket disconnect / daemon upgrade restart is safe.
    public var isIdempotent: Bool {
        switch method {
        case .ping, .health:
            return true
        case .stage:
            guard let act = stageRequest?.action else { return false }
            return act == .status || act == .ensure || act == .park || act == .recall || act == .releaseHold
        case .inspect:
            let obj = arguments?.objectValue ?? [:]
            if obj["set_profile"] != nil && obj["set_profile"] != .null { return false }
            if let slotAct = obj["slot_action"]?.stringValue?.lowercased(), slotAct == "init" || slotAct == "release" {
                return false
            }
            return true
        case .continueTool:
            let obj = arguments?.objectValue ?? [:]
            if obj["approve_button"] != nil && obj["approve_button"] != .null { return false }
            if obj["prompt"] != nil && obj["prompt"] != .null { return false }
            let act = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return act == nil || act == "wait" || act == "tick" || act == "harvest"
        case .dispatch, .shutdown:
            return false
        }
    }

    /// True when this RPC is a long-blocking read-only wait (`continue(wait)`) that holds zero UI/write invariants
    /// and can be safely cancelled with `DAEMON_DRAINING_FOR_UPGRADE` so clients reconnect to the upgraded engine.
    public var isBlockingReadOnlyWait: Bool {
        guard method == .continueTool, isIdempotent else { return false }
        let obj = arguments?.objectValue ?? [:]
        let legacy = (toolName ?? "continue").lowercased()
        if legacy == "wait" || legacy == "gemini_desktop_wait" {
            return true
        }
        let act = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if act == "wait" {
            return true
        }
        if act == nil {
            return obj["job_id"] != nil || obj["task_id"] != nil || obj["job_ids"] != nil
                || obj["conversation_id"] != nil || obj["conv_id"] != nil
        }
        return false
    }
}

public struct DaemonRPCResponse: Codable, Sendable, Equatable {
    public var requestId: String?
    public var ok: Bool
    public var lifecycleState: DaemonEngineLifecycleState
    public var health: DaemonHealthSnapshot?
    public var toolPayload: JSONValue?
    public var toolIsError: Bool?
    public var stageResponse: StageIPCResponse?
    public var errorCode: String?
    public var errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case ok
        case lifecycleState = "lifecycle_state"
        case health
        case toolPayload = "tool_payload"
        case toolIsError = "tool_is_error"
        case stageResponse = "stage_response"
        case errorCode = "error_code"
        case errorMessage = "error_message"
    }

    public init(
        requestId: String? = nil,
        ok: Bool,
        lifecycleState: DaemonEngineLifecycleState,
        health: DaemonHealthSnapshot? = nil,
        toolPayload: JSONValue? = nil,
        toolIsError: Bool? = nil,
        stageResponse: StageIPCResponse? = nil,
        errorCode: String? = nil,
        errorMessage: String? = nil
    ) {
        self.requestId = requestId
        self.ok = ok
        self.lifecycleState = lifecycleState
        self.health = health
        self.toolPayload = toolPayload
        self.toolIsError = toolIsError
        self.stageResponse = stageResponse
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }
}

/// Lightweight 5-second `stat` watcher detecting new on-disk `gdd` binary generations (`inode` / `mtime`)
/// so `gdd daemon` can enter `drainingForUpgrade` and exit cleanly once in-flight work completes.
public final class DaemonUpgradeWatcher: Sendable {
    public static let defaultCheckIntervalNanoseconds: UInt64 = 5_000_000_000
    public static let settleWindowNanoseconds: Int64 = BinaryHotReloader.settleWindowNanoseconds

    private let rawExecPath: String
    public let execPath: String
    public let bootFingerprint: BinaryFingerprint
    private let expectedUID: uid_t
    private let bootUID: uid_t?
    private let nowEpochNs: @Sendable () -> Int64
    private let statProvider: BinaryHotReloader.StatProvider

    public static func resolveCanonicalExecutablePath(_ path: String) -> String {
        var isSymlink = false
        var st = Darwin.stat()
        if Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            isSymlink = true
        }
        if isSymlink || FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    public init(
        execPath: String,
        bootFingerprint: BinaryFingerprint,
        expectedUID: uid_t = Darwin.geteuid(),
        bootUID: uid_t? = nil,
        nowEpochNs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000_000_000) },
        statProvider: @escaping BinaryHotReloader.StatProvider = BinaryHotReloader.liveStat
    ) {
        self.rawExecPath = URL(fileURLWithPath: execPath).standardizedFileURL.path
        self.execPath = Self.resolveCanonicalExecutablePath(execPath)
        self.bootFingerprint = bootFingerprint
        self.expectedUID = expectedUID
        self.bootUID = bootUID
        self.nowEpochNs = nowEpochNs
        self.statProvider = statProvider
    }

    public static func liveForCurrentProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DaemonUpgradeWatcher? {
        if environment["GDD_DISABLE_DAEMON_UPGRADE_WATCH"] == "1" { return nil }
        guard let rawPath = BinaryHotReloader.resolveExecutablePath() else {
            return nil
        }
        let resolvedPath = resolveCanonicalExecutablePath(rawPath)
        guard case .stat(let st) = BinaryHotReloader.liveStat(resolvedPath),
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & 0o022) == 0 else {
            return nil
        }
        return DaemonUpgradeWatcher(
            execPath: resolvedPath,
            bootFingerprint: BinaryFingerprint(stat: st),
            expectedUID: Darwin.geteuid(),
            bootUID: st.st_uid
        )
    }

    /// Returns the newly settled `BinaryFingerprint` when the on-disk executable's `inode` or `mtime`
    /// changed safely and finished settling (>= 250ms old, valid owner & executable permissions).
    public func probeUpgradedBinary() -> BinaryFingerprint? {
        let probeTarget = Self.resolveCanonicalExecutablePath(rawExecPath)
        guard case .stat(let st) = statProvider(probeTarget) else {
            return nil
        }
        let uidAllowed = (st.st_uid == expectedUID) || (bootUID.map { st.st_uid == $0 } ?? false)
        guard (st.st_mode & S_IFMT) == S_IFREG,
              uidAllowed,
              (st.st_mode & 0o022) == 0,
              (st.st_mode & 0o111) != 0,
              st.st_size > 0 else {
            return nil
        }
        let candidate = BinaryFingerprint(stat: st)
        guard candidate.ino != bootFingerprint.ino
            || candidate.mtimeSec != bootFingerprint.mtimeSec
            || candidate.mtimeNsec != bootFingerprint.mtimeNsec
            || candidate.size != bootFingerprint.size else {
            return nil
        }
        guard (nowEpochNs() - candidate.mtimeEpochNs) >= Self.settleWindowNanoseconds else {
            return nil
        }
        return candidate
    }
}

public struct SessionNamespaceRecord: Codable, Sendable, Equatable {
    public var clientKind: DaemonClientKind
    public var sessionId: String
    public var firstSeenAt: Double
    public var lastSeenAt: Double
    public var requestCount: Int
}

/// Pure AppKit-free in-memory engine kernel backing `gdd daemon`.
/// Injects `GeminiDriving`, `LedgerStore`, `WorkspaceEngine`, and `StageControlling` via protocols
/// so 95%+ of engine, namespace-isolation, WAL recovery, and drain-for-upgrade tests run in memory in milliseconds.
public final class GDDEngine: Sendable {
    public static let drainingErrorCode = "DAEMON_DRAINING_FOR_UPGRADE"
    public static let sessionMismatchErrorCode = "SESSION_NAMESPACE_MISMATCH"

    private struct EngineState {
        var lifecycle: DaemonEngineLifecycleState = .running
        /// Short atomic UI / disk-harvest / ledger-write operations that MUST finish (<3s) before daemon upgrade exit.
        var atomicWriteInFlight: Int = 0
        var recoveredInFlightCount: Int = 0
        var detectedUpgradeFingerprint: BinaryFingerprint? = nil
        var sessions: [String: SessionNamespaceRecord] = [:]
        var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        /// Long-blocking read-only `continue(wait)` tasks cancelled immediately on `drainingForUpgrade` / `stopped`.
        var waiterTasks: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    public let executor: ToolExecutor
    public let stageController: (any StageControlling)?
    public let upgradeWatcher: DaemonUpgradeWatcher?
    public let daemonPID: Int32
    private let state = OSAllocatedUnfairLock<EngineState>(initialState: EngineState())

    public init(
        executor: ToolExecutor,
        stageController: (any StageControlling)? = nil,
        upgradeWatcher: DaemonUpgradeWatcher? = nil,
        daemonPID: Int32 = Darwin.getpid()
    ) {
        self.executor = executor.asDaemonInternalExecutor()
        self.stageController = stageController
        self.upgradeWatcher = upgradeWatcher
        self.daemonPID = daemonPID
    }

    public convenience init(
        driver: any GeminiDriving,
        ledger: LedgerStore,
        workspace: WorkspaceEngine? = nil,
        stageController: (any StageControlling)? = nil,
        uiLock: UILock = UILock.persistent(),
        apiClient: ApiMediaClient = ApiMediaClient(),
        upgradeWatcher: DaemonUpgradeWatcher? = nil,
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil,
        profileStateDir: URL? = nil,
        slotsRoot: URL? = nil,
        daemonPID: Int32 = Darwin.getpid()
    ) throws {
        let exec = try ToolExecutor(
            driver: driver,
            uiLock: uiLock,
            ledger: ledger,
            workspace: workspace,
            apiClient: apiClient,
            pollIntervalNanoseconds: pollIntervalNanoseconds,
            deadlineOverrideSeconds: deadlineOverrideSeconds,
            profileStateDir: profileStateDir,
            slotsRoot: slotsRoot,
            isInsideDaemon: true
        )
        self.init(
            executor: exec,
            stageController: stageController,
            upgradeWatcher: upgradeWatcher,
            daemonPID: daemonPID
        )
    }

    public var lifecycleState: DaemonEngineLifecycleState {
        state.withLock { $0.lifecycle }
    }

    /// Count of active short atomic UI / write operations (excludes cancellable long-blocking `continue(wait)` waiters).
    public var inFlightOperationCount: Int {
        state.withLock { $0.atomicWriteInFlight }
    }

    /// Count of currently suspended long-blocking read-only `continue(wait)` tasks.
    public var activeWaiterCount: Int {
        state.withLock { $0.waiterTasks.count }
    }

    public var isDrainingForUpgrade: Bool {
        state.withLock { $0.lifecycle == .drainingForUpgrade }
    }

    public func activeSessions() -> [SessionNamespaceRecord] {
        state.withLock { Array($0.sessions.values).sorted { $0.sessionId < $1.sessionId } }
    }

    /// Scans SQLite WAL on startup for `running` / `queued` runs, heals interrupted `"claiming"` or
    /// `"finalizing"` markers left by an unclean crash/upgrade, and triggers background continuation.
    @discardableResult
    public func recoverInFlightRunsOnStartup(triggerContinuation: Bool = true) async -> Int {
        let ledger = executor.pipeline.ledger
        let workspace = executor.pipeline.workspace

        // 1. Heal queued runs stranded in `"claiming"` without a live slot lease.
        let activeLeaseRunIds = Set(workspace.slotStatus().compactMap { $0.status != "idle" ? $0.runId : nil })
        for queued in ledger.listQueuedRuns(limit: 64) where queued.slotId == "claiming" && !activeLeaseRunIds.contains(queued.runId) {
            _ = try? ledger.mutateRun(queued.runId) { rec in
                if rec.status == .queued && rec.slotId == "claiming" {
                    rec.slotId = nil
                }
            }
        }

        // 2. Heal running slot runs stranded in `"finalizing"` so completed beacons harvest on first tick.
        for activeSlot in ledger.listActiveSlotRuns(limit: 64) where activeSlot.stage == "finalizing" {
            _ = try? ledger.mutateRun(activeSlot.runId) { rec in
                if rec.status == .running && rec.stage == "finalizing" {
                    rec.stage = rec.reviewGate ? "build" : "primary"
                }
            }
        }

        let counts = ledger.activeRunningAndQueuedCounts()
        let recovered = counts.running + counts.queued
        state.withLock { $0.recoveredInFlightCount = recovered }

        if triggerContinuation && recovered > 0 && lifecycleState == .running {
            _ = await tickBackgroundKeeper()
        }
        return recovered
    }

    /// Runs one background `QueueKeeper` cycle: when `drainingForUpgrade`, refuses to dequeue new tasks!
    @discardableResult
    public func tickBackgroundKeeper(now: Double = Date().timeIntervalSince1970) async -> BackgroundKeeperTickReport {
        guard beginOperation(allowDuringDrain: false) else {
            return BackgroundKeeperTickReport(shortCircuited: true)
        }
        defer { endOperation() }
        return await executor.pipeline.tickBackgroundKeeper(now: now)
    }

    /// Evaluates the 5-second binary `inode`/`mtime` probe and transitions into `.drainingForUpgrade` on change.
    @discardableResult
    public func evaluateBinaryUpgrade() -> BinaryFingerprint? {
        guard let upgraded = upgradeWatcher?.probeUpgradedBinary() else {
            return nil
        }
        beginDrainingForUpgrade(detectedFingerprint: upgraded)
        return upgraded
    }

    public func beginDrainingForUpgrade(detectedFingerprint: BinaryFingerprint? = nil) {
        let (drainToResume, longWaitersToCancel) = state.withLock {
            s -> ([CheckedContinuation<Void, Never>], [CheckedContinuation<Void, Never>]) in
            if s.lifecycle == .running {
                s.lifecycle = .drainingForUpgrade
            }
            if let detectedFingerprint {
                s.detectedUpgradeFingerprint = detectedFingerprint
            }
            let cancelledWaiters = Array(s.waiterTasks.values)
            s.waiterTasks.removeAll()
            guard s.atomicWriteInFlight == 0, !s.drainWaiters.isEmpty else {
                return ([], cancelledWaiters)
            }
            let allDrain = Array(s.drainWaiters.values)
            s.drainWaiters.removeAll()
            return (allDrain, cancelledWaiters)
        }
        longWaitersToCancel.forEach { $0.resume() }
        drainToResume.forEach { $0.resume() }
    }

    public func markStopped() {
        let (drainToResume, longWaitersToCancel) = state.withLock {
            s -> ([CheckedContinuation<Void, Never>], [CheckedContinuation<Void, Never>]) in
            s.lifecycle = .stopped
            let cancelledWaiters = Array(s.waiterTasks.values)
            s.waiterTasks.removeAll()
            let allDrain = Array(s.drainWaiters.values)
            s.drainWaiters.removeAll()
            return (allDrain, cancelledWaiters)
        }
        longWaitersToCancel.forEach { $0.resume() }
        drainToResume.forEach { $0.resume() }
    }

    /// Suspends until all in-flight atomic UI operations and disk harvests reach `0` (or `timeoutNanoseconds` elapses).
    public func waitForInFlightDrain(timeoutNanoseconds: UInt64 = 15_000_000_000) async -> Bool {
        if state.withLock({ $0.atomicWriteInFlight == 0 }) {
            return true
        }
        let waiterID = UUID()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [self] in
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    let immediate = self.state.withLock { s -> Bool in
                        if s.atomicWriteInFlight == 0 { return true }
                        s.drainWaiters[waiterID] = cont
                        return false
                    }
                    if immediate {
                        cont.resume()
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: max(1_000_000, timeoutNanoseconds))
            }
            _ = await group.next()
            group.cancelAll()
            let orphaned = self.state.withLock { $0.drainWaiters.removeValue(forKey: waiterID) }
            orphaned?.resume()
        }
        return state.withLock { $0.atomicWriteInFlight == 0 }
    }

    public func healthSnapshot() async -> DaemonHealthSnapshot {
        let snap = state.withLock {
            (
                lifecycle: $0.lifecycle,
                inFlight: $0.atomicWriteInFlight,
                sessions: $0.sessions.count,
                recovered: $0.recoveredInFlightCount
            )
        }
        let sum = executor.pipeline.ledger.summary(limit: 1)
        let stageSnap = await stageController?.statusSnapshot(daemonRunning: snap.lifecycle != .stopped)
        return DaemonHealthSnapshot(
            ok: snap.lifecycle != .stopped,
            version: Tools.version,
            pid: daemonPID,
            lifecycleState: snap.lifecycle,
            inFlightOperations: snap.inFlight,
            activeSessionCount: snap.sessions,
            queuedRuns: sum.queuedRuns,
            runningRuns: sum.runningRuns,
            needsApprovalRuns: sum.needsApprovalRuns,
            recoveredInFlightCount: snap.recovered,
            bootInode: upgradeWatcher.map { UInt64($0.bootFingerprint.ino) },
            stageStatus: stageSnap
        )
    }

    /// Handles a unified `DaemonRPCRequest` in memory with strict `session_id` isolation and drain-for-upgrade gating.
    public func handleRPC(_ request: DaemonRPCRequest) async -> DaemonRPCResponse {
        recordSessionTouch(request.identity)

        switch request.method {
        case .ping, .health:
            let health = await healthSnapshot()
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: health.ok,
                lifecycleState: health.lifecycleState,
                health: health
            )

        case .shutdown:
            beginDrainingForUpgrade()
            _ = await waitForInFlightDrain(timeoutNanoseconds: 5_000_000_000)
            let stageResp = await stageController?.handle(.stop)
            markStopped()
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: stageResp?.ok ?? true,
                lifecycleState: .stopped,
                stageResponse: stageResp
            )

        case .stage:
            let stageReq = request.stageRequest ?? .status
            // `gdd stage off` (`StageIPCRequest.stop`) tears down ONLY the virtual display and degrades to `.keepBehind`
            // without killing the multi-session resident `gdd daemon` (only `.shutdown` stops the daemon).
            let allowDuringDrain = (stageReq.action == .status || stageReq.action == .stop
                || stageReq.action == .recall || stageReq.action == .releaseHold)
            guard beginOperation(allowDuringDrain: allowDuringDrain) else {
                return drainingRejectionResponse(for: request)
            }
            defer { endOperation() }
            var resp: StageIPCResponse
            if let stageController {
                resp = await stageController.handle(stageReq)
                if stageReq.action == .stop, lifecycleState != .stopped, var st = resp.status {
                    st.daemonRunning = true
                    st.daemonPID = st.daemonPID ?? daemonPID
                    resp.status = st
                }
            } else if stageReq.action == .stop {
                resp = StageIPCResponse(ok: true, message: "Stage controller stopped.")
            } else {
                resp = StageIPCResponse(
                    ok: false,
                    status: nil,
                    message: "Virtual stage controller is not attached to this engine instance.",
                    errorCode: "STAGE_UNAVAILABLE"
                )
            }
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: resp.ok,
                lifecycleState: lifecycleState,
                stageResponse: resp,
                errorCode: resp.errorCode,
                errorMessage: resp.ok ? nil : resp.message
            )

        case .dispatch:
            // Stop accepting brand-new dispatches once `drainingForUpgrade` begins (zero side effects -> safe client retry!).
            guard beginOperation(allowDuringDrain: false) else {
                return drainingRejectionResponse(for: request)
            }
            defer { endOperation() }
            let resolvedTool = request.toolName ?? "dispatch"
            let outcome = await executor.execute(
                name: resolvedTool,
                arguments: request.arguments ?? .object([:]),
                boundIdentity: request.identity
            )
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: !outcome.isError,
                lifecycleState: lifecycleState,
                toolPayload: outcome.payload,
                toolIsError: outcome.isError,
                errorCode: outcome.isError ? outcome.payload["error_code"]?.stringValue : nil,
                errorMessage: outcome.isError ? outcome.payload["error"]?.stringValue : nil
            )

        case .continueTool:
            if request.isBlockingReadOnlyWait {
                return await executeCancellableWaitRPC(request)
            }
            let allowDuringDrain = request.isIdempotent
            guard beginOperation(allowDuringDrain: allowDuringDrain) else {
                return drainingRejectionResponse(for: request)
            }
            defer { endOperation() }
            let resolvedTool = request.toolName ?? "continue"
            let outcome = await executor.execute(
                name: resolvedTool,
                arguments: request.arguments ?? .object([:]),
                boundIdentity: request.identity
            )
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: !outcome.isError,
                lifecycleState: lifecycleState,
                toolPayload: outcome.payload,
                toolIsError: outcome.isError,
                errorCode: outcome.isError ? outcome.payload["error_code"]?.stringValue : nil,
                errorMessage: outcome.isError ? outcome.payload["error"]?.stringValue : nil
            )

        case .inspect:
            guard beginOperation(allowDuringDrain: request.isIdempotent) else {
                return drainingRejectionResponse(for: request)
            }
            defer { endOperation() }
            let resolvedTool = request.toolName ?? "inspect"
            let outcome = await executor.execute(
                name: resolvedTool,
                arguments: request.arguments ?? .object([:]),
                boundIdentity: request.identity
            )
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: !outcome.isError,
                lifecycleState: lifecycleState,
                toolPayload: outcome.payload,
                toolIsError: outcome.isError,
                errorCode: outcome.isError ? outcome.payload["error_code"]?.stringValue : nil,
                errorMessage: outcome.isError ? outcome.payload["error"]?.stringValue : nil
            )
        }
    }

    /// Dual-protocol wire handler for `gdd.sock`: seamlessly serves BOTH unified `DaemonRPCRequest`
    /// and legacy `StageIPCRequest` frames on the same Unix domain socket.
    /// Note: ONLY `.shutdown` (`gdd daemon stop`) stops the resident daemon (`shouldStopDaemon == true`);
    /// `StageIPCRequest.stop` (`gdd stage off`) only disables the virtual stage display (`shouldStopDaemon == false`).
    public func handleWireFrame(_ lineSlice: Data) async -> (responseData: Data, shouldStopDaemon: Bool) {
        let dec = JSONDecoder()
        let enc = JSONEncoder()

        if let rpcReq = try? dec.decode(DaemonRPCRequest.self, from: lineSlice) {
            let rpcResp = await handleRPC(rpcReq)
            let stopDaemon = (rpcReq.method == .shutdown)
            let encoded = (try? enc.encode(rpcResp)) ?? Data(#"{"ok":false,"lifecycle_state":"stopped","error_code":"ENCODE_ERROR"}"#.utf8)
            return (encoded, stopDaemon)
        }

        if let stageReq = try? dec.decode(StageIPCRequest.self, from: lineSlice) {
            let wrapped = DaemonRPCRequest(
                method: .stage,
                identity: DaemonClientIdentity(clientKind: .cli, sessionId: "global"),
                stageRequest: stageReq
            )
            let rpcResp = await handleRPC(wrapped)
            let stageResp: StageIPCResponse
            if let existing = rpcResp.stageResponse {
                stageResp = existing
            } else {
                let snap = await stageController?.statusSnapshot(daemonRunning: rpcResp.lifecycleState != .stopped)
                stageResp = StageIPCResponse(
                    ok: rpcResp.ok,
                    status: snap,
                    message: rpcResp.errorMessage,
                    errorCode: rpcResp.errorCode
                )
            }
            let encoded = (try? enc.encode(stageResp)) ?? Data(#"{"ok":false,"errorCode":"ENCODE_ERROR"}"#.utf8)
            return (encoded, false)
        }

        let errResp = DaemonRPCResponse(
            ok: false,
            lifecycleState: lifecycleState,
            errorCode: "INVALID_WIRE_FRAME",
            errorMessage: "Malformed DaemonRPCRequest or StageIPCRequest JSON."
        )
        let encoded = (try? enc.encode(errResp)) ?? Data(#"{"ok":false,"lifecycle_state":"running","error_code":"INVALID_WIRE_FRAME"}"#.utf8)
        return (encoded, false)
    }

    // MARK: - Private Lifecycle, Waiter Cancellation & Drain Helpers

    private enum WaitRaceResult: Sendable {
        case outcome(ToolCallOutcome)
        case interruptedByDrain
    }

    private func executeCancellableWaitRPC(_ request: DaemonRPCRequest) async -> DaemonRPCResponse {
        // Reject brand-new blocking `continue(wait)` immediately once `.drainingForUpgrade` / `.stopped` begins.
        guard state.withLock({ $0.lifecycle == .running }) else {
            return drainingRejectionResponse(for: request)
        }

        let waiterID = UUID()
        let resolvedTool = request.toolName ?? "continue"
        let race = await withTaskGroup(of: WaitRaceResult.self) { group -> WaitRaceResult in
            group.addTask { [self] in
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let immediateAbort = self.state.withLock { s -> Bool in
                            guard s.lifecycle == .running else { return true }
                            s.waiterTasks[waiterID] = cont
                            return false
                        }
                        if immediateAbort {
                            cont.resume()
                        }
                    }
                } onCancel: {
                    let removed = self.state.withLock { $0.waiterTasks.removeValue(forKey: waiterID) }
                    removed?.resume()
                }
                return .interruptedByDrain
            }

            group.addTask { [self] in
                let out = await self.executor.execute(
                    name: resolvedTool,
                    arguments: request.arguments ?? .object([:]),
                    boundIdentity: request.identity
                )
                return .outcome(out)
            }

            let first = await group.next() ?? .interruptedByDrain
            group.cancelAll()
            let leftover = self.state.withLock { $0.waiterTasks.removeValue(forKey: waiterID) }
            leftover?.resume()
            return first
        }

        switch race {
        case .interruptedByDrain:
            return drainingRejectionResponse(for: request)
        case .outcome(let outcome):
            if lifecycleState != .running, outcome.isError,
               (outcome.payload["error"]?.stringValue?.lowercased().contains("cancel") == true) {
                return drainingRejectionResponse(for: request)
            }
            return DaemonRPCResponse(
                requestId: request.requestId,
                ok: !outcome.isError,
                lifecycleState: lifecycleState,
                toolPayload: outcome.payload,
                toolIsError: outcome.isError,
                errorCode: outcome.isError ? outcome.payload["error_code"]?.stringValue : nil,
                errorMessage: outcome.isError ? outcome.payload["error"]?.stringValue : nil
            )
        }
    }

    private func recordSessionTouch(_ identity: DaemonClientIdentity) {
        let now = Date().timeIntervalSince1970
        state.withLock { s in
            if var existing = s.sessions[identity.sessionId] {
                existing.clientKind = identity.clientKind
                existing.lastSeenAt = now
                existing.requestCount += 1
                s.sessions[identity.sessionId] = existing
            } else {
                s.sessions[identity.sessionId] = SessionNamespaceRecord(
                    clientKind: identity.clientKind,
                    sessionId: identity.sessionId,
                    firstSeenAt: now,
                    lastSeenAt: now,
                    requestCount: 1
                )
            }
        }
    }

    private func beginOperation(allowDuringDrain: Bool) -> Bool {
        state.withLock { s in
            switch s.lifecycle {
            case .running:
                s.atomicWriteInFlight += 1
                return true
            case .drainingForUpgrade:
                guard allowDuringDrain else { return false }
                s.atomicWriteInFlight += 1
                return true
            case .stopped:
                return false
            }
        }
    }

    private func endOperation() {
        let waitersToResume = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.atomicWriteInFlight = max(0, s.atomicWriteInFlight - 1)
            guard s.atomicWriteInFlight == 0, s.lifecycle != .running, !s.drainWaiters.isEmpty else {
                return []
            }
            let all = Array(s.drainWaiters.values)
            s.drainWaiters.removeAll()
            return all
        }
        waitersToResume.forEach { $0.resume() }
    }

    private func drainingRejectionResponse(for request: DaemonRPCRequest) -> DaemonRPCResponse {
        let curState = lifecycleState
        let reportedState: DaemonEngineLifecycleState = (curState == .running) ? .drainingForUpgrade : curState
        return DaemonRPCResponse(
            requestId: request.requestId,
            ok: false,
            lifecycleState: reportedState,
            errorCode: Self.drainingErrorCode,
            errorMessage: "gdd daemon is draining in-flight operations for binary upgrade; reconnect and retry."
        )
    }
}
