import Darwin
import Foundation
import os

@_silgen_name("stat")
private func enginePosixStat(_ path: UnsafePointer<CChar>, _ buf: UnsafeMutablePointer<Darwin.stat>) -> Int32

public enum DaemonClientKind: String, Codable, Sendable, Equatable, CaseIterable {
    case antigravity, codex, cli

    internal static func nonEmptyEnv(_ env: [String: String], _ key: String) -> String? {
        guard let trimmed = env[key]?.trimmed, !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public static func detect(
        environment: [String: String] = ProcessInfo.processInfo.environment, clientName: String? = nil
    ) -> DaemonClientKind {
        if let raw = nonEmptyEnv(environment, "GDD_CLIENT_KIND")?.lowercased(),
            let parsed = DaemonClientKind(rawValue: raw)
        {
            return parsed
        }
        if let n = clientName?.lowerTrimmed, !n.isEmpty {
            if n.contains("codex") { return .codex }
            if n.contains("antigravity") || n.contains("gemini") { return .antigravity }
            if n.contains("cli") { return .cli }
        }
        if nonEmptyEnv(environment, "CODEX_SESSION_ID") != nil { return .codex }
        if nonEmptyEnv(environment, "ANTIGRAVITY_SESSION_ID") != nil
            || nonEmptyEnv(environment, "ANTIGRAVITY_CONVERSATION_ID") != nil
        {
            return .antigravity
        }
        if nonEmptyEnv(environment, "CODEX_HOME") != nil || nonEmptyEnv(environment, "CODEX_ENV") != nil {
            return .codex
        }
        return nonEmptyEnv(environment, "ANTIGRAVITY_AGENT") != nil ? .antigravity : .cli
    }
}

public struct DaemonClientIdentity: Codable, Sendable, Equatable {
    public var clientKind: DaemonClientKind
    public var sessionId: String
    public var clientPID: Int32?
    public var isSyntheticSession: Bool

    enum CodingKeys: String, CodingKey {
        case clientKind = "client_kind"
        case sessionId = "session_id"
        case clientPID = "client_pid"
        case isSyntheticSession = "is_synthetic_session"
    }

    public init(
        clientKind: DaemonClientKind, sessionId: String, clientPID: Int32? = Darwin.getpid(),
        isSyntheticSession: Bool = false
    ) {
        let trimmed = sessionId.trimmed
        self.clientKind = clientKind
        self.clientPID = clientPID
        self.isSyntheticSession = isSyntheticSession
        self.sessionId = trimmed.isEmpty ? "\(clientKind.rawValue)-pid-\(clientPID ?? Darwin.getpid())" : trimmed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clientKind = try c.decode(DaemonClientKind.self, forKey: .clientKind)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        clientPID = try c.decodeIfPresent(Int32.self, forKey: .clientPID)
        isSyntheticSession =
            try c.decodeIfPresent(Bool.self, forKey: .isSyntheticSession)
            ?? Self.looksLikeSyntheticMCPFallback(sessionId)
    }

    public static func looksLikeSyntheticMCPFallback(_ sessionId: String) -> Bool {
        let p = sessionId.split(separator: "-")
        return p.count == 3 && p[0] == "mcp" && Int32(p[1]) != nil && p[2].count >= 6 && p[2].allSatisfy(\.isHexDigit)
    }

    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment, clientName: String? = nil,
        fallbackSessionId: String? = nil, fallbackIsSynthetic: Bool = false
    ) -> DaemonClientIdentity {
        let kind = DaemonClientKind.detect(environment: environment, clientName: clientName)
        let pid = Darwin.getpid()
        if kind == .cli {
            let envSid = DaemonClientKind.nonEmptyEnv(environment, "GDD_SESSION_ID")
            let sid = envSid ?? (fallbackSessionId ?? "").trimmed
            let synthetic =
                (envSid == nil && !sid.isEmpty) && (fallbackIsSynthetic || Self.looksLikeSyntheticMCPFallback(sid))
            return DaemonClientIdentity(
                clientKind: .cli, sessionId: sid.isEmpty ? "global" : sid, clientPID: pid,
                isSyntheticSession: synthetic)
        }
        let scopedEnvKeys: [String] =
            switch kind {
            case .codex: ["GDD_SESSION_ID", "CODEX_SESSION_ID"]
            case .antigravity: ["GDD_SESSION_ID", "ANTIGRAVITY_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID"]
            case .cli: ["GDD_SESSION_ID"]
            }
        if let envSid = scopedEnvKeys.compactMap({
            environment[$0]?.trimmed
        }).first(where: { !$0.isEmpty }) {
            return DaemonClientIdentity(clientKind: kind, sessionId: envSid, clientPID: pid)
        }
        let clean = (fallbackSessionId ?? "").trimmed
        return clean.isEmpty
            ? DaemonClientIdentity(
                clientKind: kind, sessionId: "\(kind.rawValue)-\(pid)", clientPID: pid, isSyntheticSession: true)
            : DaemonClientIdentity(
                clientKind: kind, sessionId: clean, clientPID: pid,
                isSyntheticSession: fallbackIsSynthetic || Self.looksLikeSyntheticMCPFallback(clean))
    }

    public var isGlobalAdminScope: Bool { clientKind == .cli && sessionId == "global" }
}

public struct DaemonCLIOptions: Sendable, Equatable {
    public var subcommand: String?
    public var stateDirPath: String?
    public var socketPath: String?
    public var lockPath: String?
    public var outputJSON = false
    public var noBackgroundKeeper = false
    public var autoEnsure = false

    public var resolvedStateDirURL: URL? {
        GDDPaths.resolveStateDirURL(stateDirPath: stateDirPath, socketPath: socketPath, lockPath: lockPath)
    }
}

public enum DaemonCLIParseResult: Sendable, Equatable {
    case options(DaemonCLIOptions)
    case helpRequested
    case error(message: String, outputJSON: Bool)
}

public enum DaemonCLIParser {
    private static let allowedSubcommands: Set<String> = [
        "serve", "status", "ping", "health", "stop", "off", "shutdown",
    ]

    public static func isForegroundServeInvocation(args: [String]) -> Bool {
        guard case .options(let opts) = parse(args: args) else { return false }
        return (opts.subcommand ?? "serve") == "serve"
    }

    public static func parse(args: [String]) -> DaemonCLIParseResult {
        let wantJSON = args.contains("--json")
        let parsed: ParsedCLIArgs
        do {
            parsed = try CLIParser.parse(
                args,
                valued: ["--socket", "--lock", "--state-dir"],
                allowedFlags: ["--json", "--no-keeper", "--auto-ensure"],
                helpTokens: ["-h", "--help", "help"],
                commandLabel: "`gdd daemon`"
            )
        } catch {
            return .error(message: error.localizedDescription, outputJSON: wantJSON)
        }
        if parsed.helpRequested { return .helpRequested }
        var opts = DaemonCLIOptions()
        opts.outputJSON = parsed.has("--json")
        opts.noBackgroundKeeper = parsed.has("--no-keeper")
        opts.autoEnsure = parsed.has("--auto-ensure")
        opts.socketPath = parsed.expandedPath("--socket")
        opts.lockPath = parsed.expandedPath("--lock")
        opts.stateDirPath = parsed.expandedPath("--state-dir")
        if let first = parsed.positional.first {
            let cmd = first.lowercased()
            guard allowedSubcommands.contains(cmd) else {
                return .error(message: "Unknown daemon subcommand '\(first)'.", outputJSON: opts.outputJSON)
            }
            if parsed.positional.count > 1 {
                return .error(
                    message: "Unknown argument '\(parsed.positional[1])' for `gdd daemon`.",
                    outputJSON: opts.outputJSON)
            }
            opts.subcommand = cmd
        }
        return .options(opts)
    }
}

public enum DaemonEngineLifecycleState: String, Codable, Sendable, Equatable {
    case running, draining
    case drainingForUpgrade = "draining_for_upgrade"
    case stopped
}

public struct DaemonHealthSnapshot: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String = Tools.version
    public var pid: Int32 = Darwin.getpid()
    public var lifecycleState: DaemonEngineLifecycleState
    public var inFlightOperations: Int
    public var activeSessionCount: Int
    public var queuedRuns: Int
    public var runningRuns: Int
    public var needsApprovalRuns: Int
    public var recoveredInFlightCount: Int
    public var bootInode: UInt64?
    public var stageStatus: StageStatusSnapshot?
}

public enum DaemonRPCMethod: String, Codable, Sendable, Equatable {
    case ping, health, stage, dispatch, inspect, gc, shutdown
    case continueTool = "continue"
}

public struct DaemonRPCRequest: Codable, Sendable, Equatable {
    public var requestId: String
    public var method: DaemonRPCMethod
    public var identity: DaemonClientIdentity
    public var toolName: String?
    public var arguments: JSONValue?
    public var stageDirective: StageDirective?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case method, identity
        case toolName = "tool_name"
        case arguments
        case stageDirective = "stage_directive"
    }

    public init(
        requestId: String = "rpc-\(String.lowerUUID(prefix: 12))", method: DaemonRPCMethod,
        identity: DaemonClientIdentity, toolName: String? = nil, arguments: JSONValue? = nil,
        stageDirective: StageDirective? = nil
    ) {
        self.requestId = requestId
        self.method = method
        self.identity = identity
        self.toolName = toolName
        self.arguments = arguments
        self.stageDirective = stageDirective
    }

    public var isIdempotent: Bool {
        let obj = arguments?.objectValue ?? [:]
        switch method {
        case .ping, .health: return true
        case .stage:
            return stageDirective.map {
                [.status, .ensure, .park, .recall, .releaseHold, .configure].contains($0.action)
            } ?? false
        case .inspect:
            let slotAction = obj["slot_action"]?.stringValue?.nonEmptyTrimmed?.lowercased() ?? ""
            return (obj["set_profile"] == nil || obj["set_profile"] == .null)
                && !["init", "release"].contains(slotAction)
        case .continueTool:
            let act = ToolExecutor.resolveEffectiveContinueAction(args: obj)
            return ["wait", "tick", "harvest"].contains(act)
        case .gc: return obj["dry_run"]?.boolValue == true
        case .dispatch, .shutdown: return false
        }
    }

    public var isBlockingReadOnlyWait: Bool {
        guard method == .continueTool, isIdempotent else { return false }
        if (toolName ?? "continue").lowercased() == "wait" { return true }
        let act = ToolExecutor.resolveEffectiveContinueAction(args: arguments?.objectValue ?? [:])
        return act == "wait" || act == "harvest"
    }
}

public struct DaemonRPCResponse: Codable, Sendable, Equatable {
    public var requestId: String?
    public var ok: Bool
    public var lifecycleState: DaemonEngineLifecycleState
    public var health: DaemonHealthSnapshot?
    public var toolPayload: JSONValue?
    public var toolIsError: Bool?
    public var stageOutcome: StageOutcome?
    public var errorCode: String?
    public var errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case ok
        case lifecycleState = "lifecycle_state"
        case health
        case toolPayload = "tool_payload"
        case toolIsError = "tool_is_error"
        case stageOutcome = "stage_outcome"
        case errorCode = "error_code"
        case errorMessage = "error_message"
    }

    public init(
        requestId: String? = nil, ok: Bool, lifecycleState: DaemonEngineLifecycleState,
        health: DaemonHealthSnapshot? = nil, toolPayload: JSONValue? = nil, toolIsError: Bool? = nil,
        stageOutcome: StageOutcome? = nil, errorCode: String? = nil, errorMessage: String? = nil
    ) {
        self.requestId = requestId
        self.ok = ok
        self.lifecycleState = lifecycleState
        self.health = health
        self.toolPayload = toolPayload
        self.toolIsError = toolIsError
        self.stageOutcome = stageOutcome
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }
}

public struct BinaryFingerprint: Sendable, Equatable {
    public var dev: dev_t = 0
    public var ino: UInt64
    public var size: Int64
    public var mtimeSec: Int
    public var mtimeNsec: Int = 0
    public var mtimeEpochNs: Int64 { Int64(mtimeSec) * 1_000_000_000 + Int64(mtimeNsec) }
}

extension BinaryFingerprint {
    public init(stat st: Darwin.stat) {
        self.init(
            dev: st.st_dev, ino: st.st_ino, size: st.st_size, mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec)
    }
}

public enum BinaryStatOutcome: Sendable {
    case stat(Darwin.stat)
    case missing
    case failed(Int32)
}

public final class DaemonUpgradeWatcher: Sendable {
    public static let defaultCheckIntervalNanoseconds: UInt64 = 5_000_000_000
    public static let settleWindowNanoseconds: Int64 = 250_000_000
    public typealias StatProvider = @Sendable (String) -> BinaryStatOutcome
    private let rawExecPath: String
    private let expectedUID: uid_t
    private let bootUID: uid_t?
    private let nowEpochNs: @Sendable () -> Int64
    private let statProvider: StatProvider
    public let execPath: String
    public let bootFingerprint: BinaryFingerprint

    public static func resolveExecutablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        let raw = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return raw.isEmpty ? nil : resolveCanonicalExecutablePath(raw)
    }

    public static func resolveCanonicalExecutablePath(_ path: String) -> String {
        var st = Darwin.stat()
        let url = path.fileURL
        return
            ((Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK)
            || FileManager.default.fileExists(atPath: path))
            ? url.resolvingSymlinksInPath().standardizedFileURL.path : url.standardizedFileURL.path
    }

    public static func liveStat(_ path: String) -> BinaryStatOutcome {
        var st = Darwin.stat()
        return path.withCString { enginePosixStat($0, &st) } == 0
            ? .stat(st) : (errno == ENOENT ? .missing : .failed(errno))
    }

    public init(
        execPath: String, bootFingerprint: BinaryFingerprint, expectedUID: uid_t = Darwin.geteuid(),
        bootUID: uid_t? = nil,
        nowEpochNs: @escaping @Sendable () -> Int64 = { Int64(Date.nowUnix * 1_000_000_000) },
        statProvider: @escaping StatProvider = DaemonUpgradeWatcher.liveStat
    ) {
        self.rawExecPath = execPath.fileURL.standardizedFileURL.path
        self.execPath = Self.resolveCanonicalExecutablePath(execPath)
        self.bootFingerprint = bootFingerprint
        self.expectedUID = expectedUID
        self.bootUID = bootUID
        self.nowEpochNs = nowEpochNs
        self.statProvider = statProvider
    }

    public static func liveForCurrentProcess() -> DaemonUpgradeWatcher? {
        guard let path = resolveExecutablePath(),
            case .stat(let st) = liveStat(path), (st.st_mode & S_IFMT) == S_IFREG, (st.st_mode & 0o022) == 0
        else { return nil }
        return DaemonUpgradeWatcher(
            execPath: path, bootFingerprint: BinaryFingerprint(stat: st), expectedUID: Darwin.geteuid(),
            bootUID: st.st_uid)
    }

    public func probeUpgradedBinary() -> BinaryFingerprint? {
        guard case .stat(let st) = statProvider(Self.resolveCanonicalExecutablePath(rawExecPath)),
            (st.st_mode & S_IFMT) == S_IFREG, (st.st_uid == expectedUID) || (bootUID.map { st.st_uid == $0 } ?? false),
            (st.st_mode & 0o022) == 0, (st.st_mode & 0o111) != 0, st.st_size > 0
        else { return nil }
        let cand = BinaryFingerprint(stat: st)
        return (cand != bootFingerprint && (nowEpochNs() - cand.mtimeEpochNs) >= Self.settleWindowNanoseconds)
            ? cand : nil
    }
}

public struct SessionNamespaceRecord: Codable, Sendable, Equatable {
    public var clientKind: DaemonClientKind
    public var sessionId: String
    public var firstSeenAt: Double
    public var lastSeenAt: Double
    public var requestCount: Int
}

/// Single-engine resident dispatcher coordinating SQLite WAL state, 6-slot execution,
/// virtual stage control, multi-client session namespace isolation, and 5s hot-upgrade draining.
///
/// Lifecycle invariant: while `.drainingForUpgrade`, incoming `inspect`/`harvest`/`tick` RPCs are
/// rejected with `DAEMON_DRAINING_FOR_UPGRADE` (zero side effects) so thin clients reconnect to the
/// replacement daemon within <1s, and `shouldAutoDrainProvider` suppresses queue dequeue until startup recovery.
public final class GDDEngine: Sendable {
    public static let drainingErrorCode = "DAEMON_DRAINING_FOR_UPGRADE"
    public static let stoppingErrorCode = "DAEMON_STOPPING"
    public static let sessionMismatchErrorCode = "SESSION_NAMESPACE_MISMATCH"
    public static let maxTrackedSessions = 256

    private struct EngineState {
        var lifecycle: DaemonEngineLifecycleState = .running
        var hasSeededStartupState = false
        var atomicWriteInFlight = 0
        var recoveredInFlightCount = 0
        var detectedUpgradeFingerprint: BinaryFingerprint?
        var sessions: [String: SessionNamespaceRecord] = [:]
        var waiterTasks: [UUID: Task<ToolCallOutcome, Never>] = [:]
    }

    public let executor: ToolExecutor
    public let stageController: (any StageControlling)?
    public let upgradeWatcher: DaemonUpgradeWatcher?
    public let daemonPID: Int32
    private let state = OSAllocatedUnfairLock<EngineState>(initialState: EngineState())

    public init(
        executor: ToolExecutor, stageController: (any StageControlling)? = nil,
        upgradeWatcher: DaemonUpgradeWatcher? = nil, daemonPID: Int32 = Darwin.getpid()
    ) {
        self.executor = executor
        self.stageController = stageController
        self.upgradeWatcher = upgradeWatcher
        self.daemonPID = daemonPID
        executor.pipeline.uiActor.installAtomicWriteHooks(
            begin: { [weak self] in self?.adjustInFlight(1) }, end: { [weak self] in self?.adjustInFlight(-1) })
        executor.pipeline.setShouldAutoDrainProvider { [weak self] in self?.lifecycleState == .running }
    }

    public convenience init(
        driver: any GeminiDriving, ledger: LedgerStore, workspace: WorkspaceEngine? = nil,
        stageController: (any StageControlling)? = nil, uiActor: UIActor = UIActor(),
        automationState: StageAutomationState = .shared,
        upgradeWatcher: DaemonUpgradeWatcher? = nil,
        pollIntervalNanoseconds: UInt64 = 400_000_000, deadlineOverrideSeconds: TimeInterval? = nil,
        profileStateDir: URL? = nil, slotsRoot: URL? = nil,
        daemonPID: Int32 = Darwin.getpid(),
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    ) throws {
        let exec = try ToolExecutor(
            driver: driver, uiActor: uiActor, ledger: ledger, workspace: workspace,
            automationState: automationState,
            pollIntervalNanoseconds: pollIntervalNanoseconds, deadlineOverrideSeconds: deadlineOverrideSeconds,
            profileStateDir: profileStateDir,
            slotsRoot: slotsRoot, environmentProvider: environmentProvider)
        self.init(
            executor: exec, stageController: stageController, upgradeWatcher: upgradeWatcher, daemonPID: daemonPID)
    }

    public var lifecycleState: DaemonEngineLifecycleState { state.withLock { $0.lifecycle } }
    public var inFlightOperationCount: Int { state.withLock { $0.atomicWriteInFlight } }
    public var activeWaiterCount: Int { state.withLock { $0.waiterTasks.count } }
    public var isDrainingForUpgrade: Bool { state.withLock { $0.lifecycle == .drainingForUpgrade } }

    private func adjustInFlight(_ delta: Int) {
        state.withLock { $0.atomicWriteInFlight = max(0, $0.atomicWriteInFlight + delta) }
    }

    public func seedInFlightStateBeforeServing(now: Double? = nil) {
        let shouldSeed = state.withLock { s -> Bool in
            guard !s.hasSeededStartupState else { return false }
            s.hasSeededStartupState = true
            return true
        }
        guard shouldSeed else { return }
        let ledger = executor.pipeline.ledger
        let workspace = executor.pipeline.workspace
        let refNow = now ?? workspace.wallNowProvider()
        _ = workspace.seedStartupLeaseProtection(now: refNow)
        let inFlightClaiming = ledger.inFlightClaimingRunIds.withLock { $0 }
        var liveIds = inFlightClaiming
        for s in workspace.slotStatus() where s.status != "idle" {
            let isInProcessAcquire =
                s.status == "acquiring"
                && (s.runId.map(inFlightClaiming.contains) == true
                    || workspace.isMonotonicLeaseActive(for: s, at: refNow))
            if isInProcessAcquire, let rid = s.runId {
                liveIds.insert(rid)
                continue
            }
            if ["acquiring", "cancelling", "releasing"].contains(s.status),
                !workspace.isMonotonicLeaseActive(for: s, at: refNow)
            {
                _ = try? workspace.releaseSlot(s.leaseId ?? s.slotId, force: true)
                continue
            }
            if !workspace.isSlotClaimable(s, at: refNow), let rid = s.runId,
                let st = ledger.getRun(rid)?.status, st == .running || st == .needsApproval
            {
                liveIds.insert(rid)
            }
        }
        for q in ledger.listQueuedRuns(limit: 64) where q.slotId == "claiming" && !liveIds.contains(q.runId) {
            _ = try? ledger.mutateRun(q.runId) {
                if $0.status == .queued && $0.slotId == "claiming" { $0.slotId = nil }
            }
        }
    }

    @discardableResult
    public func recoverInFlightRunsOnStartup(triggerContinuation: Bool = true) async -> Int {
        let ledger = executor.pipeline.ledger
        seedInFlightStateBeforeServing()
        let counts = ledger.activeRunningAndQueuedCounts()
        let recovered = counts.running + counts.queued
        state.withLock { $0.recoveredInFlightCount = recovered }
        if triggerContinuation && recovered > 0 && lifecycleState == .running { _ = await tickBackgroundKeeper() }
        return recovered
    }

    @discardableResult
    public func tickBackgroundKeeper(now: Double? = nil) async -> BackgroundKeeperTickReport {
        guard beginOperation(allowDuringDrain: false) else { return BackgroundKeeperTickReport(shortCircuited: true) }
        defer { adjustInFlight(-1) }
        let keeperNow = now ?? executor.pipeline.nowProvider()
        return await executor.pipeline.tickBackgroundKeeper(now: keeperNow)
    }

    @discardableResult
    public func evaluateBinaryUpgrade() -> BinaryFingerprint? {
        guard let upgraded = upgradeWatcher?.probeUpgradedBinary() else { return nil }
        beginDraining(forUpgrade: true, detectedFingerprint: upgraded)
        return upgraded
    }

    public func beginDraining(forUpgrade: Bool, detectedFingerprint: BinaryFingerprint? = nil) {
        transitionToNonRunning(
            target: forUpgrade ? .drainingForUpgrade : .draining, fingerprint: detectedFingerprint, forceStop: false)
    }

    public func markStopped() {
        transitionToNonRunning(target: .stopped, fingerprint: nil, forceStop: true)
    }

    private func transitionToNonRunning(
        target: DaemonEngineLifecycleState, fingerprint: BinaryFingerprint?, forceStop: Bool
    ) {
        state.withLock { s -> [Task<ToolCallOutcome, Never>] in
            if forceStop || s.lifecycle == .running || (target == .drainingForUpgrade && s.lifecycle == .draining) {
                s.lifecycle = target
            }
            if let fingerprint { s.detectedUpgradeFingerprint = fingerprint }
            defer { s.waiterTasks.removeAll() }
            return Array(s.waiterTasks.values)
        }.forEach { $0.cancel() }
    }

    public func waitForInFlightDrain(timeoutNanoseconds: UInt64 = 15_000_000_000) async -> Bool {
        let deadline = DispatchTime.nowNs + max(1_000_000, timeoutNanoseconds)
        while state.withLock({ $0.atomicWriteInFlight > 0 }) && DispatchTime.nowNs < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return state.withLock { $0.atomicWriteInFlight == 0 }
    }

    public func healthSnapshot() async -> DaemonHealthSnapshot {
        let snap = state.withLock {
            ($0.lifecycle, $0.atomicWriteInFlight, $0.sessions.count, $0.recoveredInFlightCount)
        }
        let counts = executor.pipeline.ledger.statusCounts()
        return DaemonHealthSnapshot(
            ok: snap.0 != .stopped, version: Tools.version, pid: daemonPID, lifecycleState: snap.0,
            inFlightOperations: snap.1, activeSessionCount: snap.2, queuedRuns: counts.queued,
            runningRuns: counts.running, needsApprovalRuns: counts.needsApproval, recoveredInFlightCount: snap.3,
            bootInode: upgradeWatcher?.bootFingerprint.ino,
            stageStatus: await stageController?.statusSnapshot(daemonRunning: snap.0 != .stopped))
    }

    private func recordSession(_ identity: DaemonClientIdentity, now: Double) {
        state.withLock { s in
            if s.sessions[identity.sessionId] == nil && s.sessions.count >= Self.maxTrackedSessions {
                s.sessions = s.sessions.filter { now - $0.value.lastSeenAt <= 86_400 }
                while s.sessions.count >= Self.maxTrackedSessions,
                    let oldest = s.sessions.min(by: { $0.value.lastSeenAt < $1.value.lastSeenAt })?.key
                {
                    s.sessions.removeValue(forKey: oldest)
                }
            }
            let prev = s.sessions[identity.sessionId]
            s.sessions[identity.sessionId] = SessionNamespaceRecord(
                clientKind: identity.clientKind, sessionId: identity.sessionId, firstSeenAt: prev?.firstSeenAt ?? now,
                lastSeenAt: now, requestCount: (prev?.requestCount ?? 0) + 1)
        }
    }

    public func handleRPC(_ request: DaemonRPCRequest) async -> DaemonRPCResponse {
        recordSession(request.identity, now: Date.nowUnix)
        switch request.method {
        case .ping, .health:
            let h = await healthSnapshot()
            return DaemonRPCResponse(
                requestId: request.requestId, ok: h.ok, lifecycleState: h.lifecycleState, health: h)
        case .shutdown:
            beginDraining(forUpgrade: false)
            _ = await waitForInFlightDrain(timeoutNanoseconds: 5_000_000_000)
            let out = await stageController?.handle(StageDirective(action: .stop, reason: "daemon_shutdown"))
            markStopped()
            return DaemonRPCResponse(
                requestId: request.requestId, ok: out?.ok ?? true, lifecycleState: .stopped, stageOutcome: out)
        case .stage:
            let dir = request.stageDirective ?? .status
            let isStopLike =
                (dir.action == .stop
                    || (dir.action == .configure && dir.backendPreference == StageBackendPreference.none))
            guard
                beginOperation(
                    allowDuringDrain: [.status, .stop, .recall, .releaseHold].contains(dir.action) || isStopLike)
            else {
                return drainingRejectionResponse(for: request)
            }
            defer { adjustInFlight(-1) }
            var out =
                await stageController?.handle(dir)
                ?? (isStopLike
                    ? StageOutcome(ok: true, message: "Stage stopped.")
                    : StageOutcome(ok: false, message: "Stage controller unavailable.", errorCode: "STAGE_UNAVAILABLE"))
            if isStopLike || dir.action == .configure, lifecycleState != .stopped, var st = out.status {
                st.daemonRunning = true
                st.daemonPID = st.daemonPID ?? daemonPID
                out.status = st
            }
            return DaemonRPCResponse(
                requestId: request.requestId, ok: out.ok, lifecycleState: lifecycleState, stageOutcome: out,
                errorCode: out.errorCode, errorMessage: out.ok ? nil : out.message)
        case .gc:
            let gcReq = SidebarGCRequest.fromJSON(request.arguments)
            if gcReq.dryRun {
                let res = await executor.pipeline.runSidebarGC(gcReq)
                return makeToolResponse(request.requestId, ToolCallOutcome(payload: res.toJSON(), isError: false))
            }
            guard beginOperation(allowDuringDrain: false) else { return drainingRejectionResponse(for: request) }
            defer { adjustInFlight(-1) }
            let res = await executor.pipeline.runSidebarGC(gcReq)
            let isPausedErr = (res.sessionPauseError != nil && !res.candidates.isEmpty)
            return makeToolResponse(
                request.requestId, ToolCallOutcome(payload: res.toJSON(), isError: isPausedErr))
        case .dispatch, .continueTool, .inspect:
            if request.method == .continueTool && request.isBlockingReadOnlyWait {
                return await executeCancellableWaitRPC(request)
            }
            guard beginOperation(allowDuringDrain: false) else { return drainingRejectionResponse(for: request) }
            defer { adjustInFlight(-1) }
            let defTool =
                request.method == .dispatch ? "dispatch" : (request.method == .continueTool ? "continue" : "inspect")
            return makeToolResponse(
                request.requestId,
                await executor.execute(
                    name: request.toolName ?? defTool, arguments: request.arguments ?? .object([:]),
                    boundIdentity: request.identity))
        }
    }

    public func handleWireFrame(_ lineSlice: Data) async -> (responseData: Data, shouldStopDaemon: Bool) {
        let enc = JSONEncoder()
        guard let req = try? JSONDecoder().decode(DaemonRPCRequest.self, from: lineSlice) else {
            let err = DaemonRPCResponse(
                ok: false, lifecycleState: lifecycleState, errorCode: "INVALID_WIRE_FRAME",
                errorMessage: "Malformed DaemonRPCRequest JSON.")
            return (
                (try? enc.encode(err))
                    ?? Data(#"{"ok":false,"lifecycle_state":"running","error_code":"INVALID_WIRE_FRAME"}"#.utf8), false
            )
        }
        return (
            (try? enc.encode(await handleRPC(req)))
                ?? Data(#"{"ok":false,"lifecycle_state":"stopped","error_code":"ENCODE_ERROR"}"#.utf8),
            req.method == .shutdown
        )
    }

    private func makeToolResponse(_ requestId: String, _ outcome: ToolCallOutcome) -> DaemonRPCResponse {
        DaemonRPCResponse(
            requestId: requestId, ok: !outcome.isError, lifecycleState: lifecycleState, toolPayload: outcome.payload,
            toolIsError: outcome.isError, errorCode: outcome.isError ? outcome.payload["error_code"]?.stringValue : nil,
            errorMessage: outcome.isError ? outcome.payload["error"]?.stringValue : nil)
    }

    private func executeCancellableWaitRPC(_ request: DaemonRPCRequest) async -> DaemonRPCResponse {
        guard lifecycleState == .running else { return drainingRejectionResponse(for: request) }
        let id = UUID()
        let task = Task { [self] in
            await self.executor.execute(
                name: request.toolName ?? "continue", arguments: request.arguments ?? .object([:]),
                boundIdentity: request.identity)
        }
        guard
            state.withLock({ s -> Bool in
                guard s.lifecycle == .running else { return false }
                s.waiterTasks[id] = task
                return true
            })
        else {
            task.cancel()
            return drainingRejectionResponse(for: request)
        }
        let out = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        _ = state.withLock { $0.waiterTasks.removeValue(forKey: id) }
        if lifecycleState != .running, out.isError,
            task.isCancelled || out.payload["error_code"]?.stringValue == "cancelled"
                || out.payload["error"]?.stringValue?.lowercased().contains("cancel") == true
        {
            return drainingRejectionResponse(for: request)
        }
        return makeToolResponse(request.requestId, out)
    }

    private func beginOperation(allowDuringDrain: Bool) -> Bool {
        state.withLock { s in
            guard
                s.lifecycle == .running
                    || ((s.lifecycle == .drainingForUpgrade || s.lifecycle == .draining) && allowDuringDrain)
            else { return false }
            s.atomicWriteInFlight += 1
            return true
        }
    }

    private func drainingRejectionResponse(for request: DaemonRPCRequest) -> DaemonRPCResponse {
        let cur = lifecycleState
        let stopping = cur == .draining || cur == .stopped
        return DaemonRPCResponse(
            requestId: request.requestId, ok: false, lifecycleState: cur == .running ? .drainingForUpgrade : cur,
            errorCode: stopping ? Self.stoppingErrorCode : Self.drainingErrorCode,
            errorMessage: stopping
                ? "gdd daemon is shutting down."
                : "gdd daemon is draining in-flight operations for binary upgrade, reconnect and retry.")
    }
}
