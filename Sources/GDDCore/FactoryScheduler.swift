import Darwin
import Foundation

@_silgen_name("flock")
private func gddFactoryFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Models

public struct FactoryConfig: Codable, Sendable, Equatable {
    public var concurrency: Int
    public var staggerSec: Double
    public var desktopWaitSliceSec: Double
    public var maxRework: Int
    public var qcTimeoutSec: Double
    public var apiTimeoutSec: Double
    public var defaultDesktopModel: String
    public var defaultApiModel: String

    enum CodingKeys: String, CodingKey {
        case concurrency
        case staggerSec = "stagger_sec", desktopWaitSliceSec = "desktop_wait_slice_sec"
        case maxRework = "max_rework", qcTimeoutSec = "qc_timeout_sec", apiTimeoutSec = "api_timeout_sec"
        case defaultDesktopModel = "default_desktop_model", defaultApiModel = "default_api_model"
    }

    public init(
        concurrency: Int = 2, staggerSec: Double = 12.0, desktopWaitSliceSec: Double = 25.0,
        maxRework: Int = 1, qcTimeoutSec: Double = 120.0, apiTimeoutSec: Double = 180.0,
        defaultDesktopModel: String = "carbon", defaultApiModel: String = "gemini-4-hydrogen"
    ) {
        self.concurrency = concurrency; self.staggerSec = staggerSec; self.desktopWaitSliceSec = desktopWaitSliceSec
        self.maxRework = maxRework; self.qcTimeoutSec = qcTimeoutSec; self.apiTimeoutSec = apiTimeoutSec
        self.defaultDesktopModel = defaultDesktopModel; self.defaultApiModel = defaultApiModel
        clamp()
    }

    public mutating func clamp() {
        concurrency = min(4, max(1, concurrency))
        staggerSec = staggerSec.isFinite ? max(0.0, staggerSec) : 12.0
        desktopWaitSliceSec = desktopWaitSliceSec.isFinite ? min(180.0, max(1.0, desktopWaitSliceSec)) : 25.0
        maxRework = min(3, max(0, maxRework))
        qcTimeoutSec = qcTimeoutSec.isFinite ? min(600.0, max(5.0, qcTimeoutSec)) : 120.0
        apiTimeoutSec = apiTimeoutSec.isFinite ? min(600.0, max(5.0, apiTimeoutSec)) : 180.0
        if defaultDesktopModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { defaultDesktopModel = "carbon" }
        if defaultApiModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { defaultApiModel = "gemini-4-hydrogen" }
    }

    public static func defaultConfig(for profile: RoutingProfile) -> FactoryConfig {
        FactoryConfig(
            concurrency: profile.defaultConcurrency,
            defaultDesktopModel: profile.defaultDesktopModel
        )
    }

    public func toJSON() -> JSONValue {
        .object([
            "concurrency": .int(concurrency), "stagger_sec": .double(staggerSec),
            "desktop_wait_slice_sec": .double(desktopWaitSliceSec), "max_rework": .int(maxRework),
            "qc_timeout_sec": .double(qcTimeoutSec), "api_timeout_sec": .double(apiTimeoutSec),
            "default_desktop_model": .string(defaultDesktopModel), "default_api_model": .string(defaultApiModel),
        ])
    }
}

public enum FactoryTaskStatus: String, Codable, Sendable, Equatable {
    case queued, running
    case needsApproval = "needs_approval"
    case done, failed, cancelled

    public var isTerminal: Bool { self == .done || self == .failed || self == .cancelled }
    public var isInFlight: Bool { self == .running || self == .needsApproval }
}

public struct FactoryQCSpec: Codable, Sendable, Equatable {
    public var type: String
    public var command: [String]?
    public var shellCommand: String?
    public var targetFile: String?
    public var detectPy: String?
    public var timeoutSec: Double?
    public var maxAHits: Int
    public var maxBHits: Int

    enum CodingKeys: String, CodingKey {
        case type, command
        case shellCommand = "shell_command", targetFile = "target_file", detectPy = "detect_py"
        case timeoutSec = "timeout_sec", maxAHits = "max_a_hits", maxBHits = "max_b_hits"
    }

    public init(
        type: String = "none", command: [String]? = nil, shellCommand: String? = nil,
        targetFile: String? = nil, detectPy: String? = nil, timeoutSec: Double? = nil,
        maxAHits: Int = 3, maxBHits: Int = 5
    ) {
        self.type = type; self.command = command; self.shellCommand = shellCommand
        self.targetFile = targetFile; self.detectPy = detectPy; self.timeoutSec = timeoutSec
        self.maxAHits = max(0, maxAHits); self.maxBHits = max(0, maxBHits)
    }

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = ["type": .string(type)]
        if let command { obj["command"] = .array(command.map(JSONValue.string)) }
        if let shellCommand { obj["shell_command"] = .string(shellCommand) }
        if let targetFile { obj["target_file"] = .string(targetFile) }
        if let timeoutSec { obj["timeout_sec"] = .double(timeoutSec) }
        if type == "ai_tone" { obj["max_a_hits"] = .int(maxAHits); obj["max_b_hits"] = .int(maxBHits) }
        return .object(obj)
    }
}

public struct FactoryQCResult: Codable, Sendable, Equatable {
    public var type: String
    public var passed: Bool
    public var summary: String
    public var reason: String?
    public var nonReworkableReason: String?
    public var exitCode: Int?
    public var command: String?
    public var outputTail: String?
    public var issues: [String]
    public var checkedFiles: [String]
    public var durationSec: Double
    public var checkedAt: String

    enum CodingKeys: String, CodingKey {
        case type, passed, summary, reason, command, issues
        case nonReworkableReason = "non_reworkable_reason", exitCode = "exit_code"
        case outputTail = "output_tail", checkedFiles = "checked_files"
        case durationSec = "duration_sec", checkedAt = "checked_at"
    }

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "type": .string(type), "passed": .bool(passed), "summary": .string(summary),
            "duration_sec": .double((durationSec * 1000).rounded() / 1000), "checked_at": .string(checkedAt),
        ]
        if let reason { obj["reason"] = .string(reason) }
        if let nonReworkableReason { obj["non_reworkable_reason"] = .string(nonReworkableReason) }
        if let exitCode { obj["exit_code"] = .int(exitCode) }
        if let command { obj["command"] = .string(command) }
        if let outputTail, !outputTail.isEmpty { obj["output_tail"] = .string(outputTail) }
        if !issues.isEmpty { obj["issues"] = .array(issues.map(JSONValue.string)) }
        if !checkedFiles.isEmpty { obj["checked_files"] = .array(checkedFiles.map(JSONValue.string)) }
        return .object(obj)
    }
}

public struct FactoryTask: Codable, Sendable, Equatable {
    public var taskId: String, title: String, prompt: String
    public var engine: String, selectedEngine: String?, engineReason: String?
    public var model: String?, level: String?, agent: String?, command: String?, system: String?
    public var slotMode: String, preferredSlot: String?, sourceRepo: String?, gitStrategy: String
    public var baseRef: String?, branch: String?, folder: String?
    public var inputFiles: [String], expectedOutputs: [String], outputFile: String?, savedTo: String?
    public var qc: FactoryQCSpec, maxRework: Int, reworkCount: Int, status: FactoryTaskStatus
    public var slotId: String?, leaseId: String?, slotPath: String?, workDir: String?
    public var jobId: String?, convId: String?, interactionId: String?
    public var approvalPrompt: String?, approvalButtons: [String]
    public var pollTransientErrors: Int, lastTransientError: String?, note: String?
    public var lastResponseMarkdown: String?, qcResult: FactoryQCResult?, qcWarning: Bool
    public var harvestSummary: JSONValue?, error: String?, errorCode: String?
    public var createdAt: String, startedAt: String?, updatedAt: String, completedAt: String?

    public func publicJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "task_id": .string(taskId), "title": .string(title), "status": .string(status.rawValue),
            "engine": .string(selectedEngine ?? engine), "requested_engine": .string(engine),
            "slot_mode": .string(slotMode), "git_strategy": .string(gitStrategy),
            "rework_count": .int(reworkCount), "max_rework": .int(maxRework),
            "poll_transient_errors": .int(pollTransientErrors), "qc": qc.toJSON(),
            "qc_warning": .bool(qcWarning), "created_at": .string(createdAt), "updated_at": .string(updatedAt),
        ]
        if let engineReason, !engineReason.isEmpty { obj["engine_reason"] = .string(engineReason) }
        if let model { obj["model"] = .string(model) }
        if let level { obj["level"] = .string(level) }
        if let slotId { obj["slot_id"] = .string(slotId) }
        if let leaseId { obj["lease_id"] = .string(leaseId) }
        if let slotPath { obj["slot_path"] = .string(slotPath) }
        if let workDir { obj["work_dir"] = .string(workDir) }
        if let branch { obj["branch"] = .string(branch) }
        if let jobId { obj["job_id"] = .string(jobId) }
        if let convId { obj["conv_id"] = .string(convId) }
        if let interactionId { obj["interaction_id"] = .string(interactionId) }
        if let savedTo { obj["saved_to"] = .string(savedTo) }
        if let outputFile { obj["output_file"] = .string(outputFile) }
        if let approvalPrompt { obj["approval_prompt"] = .string(approvalPrompt) }
        if !approvalButtons.isEmpty { obj["approval_buttons"] = .array(approvalButtons.map(JSONValue.string)) }
        if let lastTransientError { obj["last_transient_error"] = .string(lastTransientError) }
        if let note { obj["note"] = .string(note) }
        if let qcResult { obj["qc_result"] = qcResult.toJSON() }
        if let harvestSummary { obj["harvest"] = harvestSummary }
        if let error { obj["error"] = .string(error) }
        if let errorCode { obj["error_code"] = .string(errorCode) }
        if let startedAt { obj["started_at"] = .string(startedAt) }
        if let completedAt { obj["completed_at"] = .string(completedAt) }
        return .object(obj)
    }

    public func approvalSummaryJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "task_id": .string(taskId), "title": .string(title),
            "approval_prompt": .string(approvalPrompt ?? "Gemini.app is waiting for manual approval."),
            "approval_buttons": .array(approvalButtons.map(JSONValue.string)),
        ]
        if let slotId { obj["slot_id"] = .string(slotId) }
        if let jobId { obj["job_id"] = .string(jobId) }
        if let convId { obj["conv_id"] = .string(convId) }
        return .object(obj)
    }
}

private struct FactoryState: Codable, Sendable {
    var version = "3.0.0"
    var config = FactoryConfig()
    var lastDesktopLaunchEpoch: Double = 0
    var tasks: [FactoryTask] = []
    var updatedAt: String = Date().ISO8601Format()

    init(config: FactoryConfig = FactoryConfig()) {
        self.config = config
    }
}

private enum FactoryError: Error, LocalizedError, Sendable {
    case invalidInput(String), taskNotFound(String)
    var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): return msg
        case .taskNotFound(let id): return "Task '\(id)' not found."
        }
    }
}

// MARK: - FactoryScheduler

/// Pure-Swift in-process 4-slot autonomous factory scheduler (`gemini_desktop_factory`).
public struct FactoryScheduler: NativeToolModule, Sendable {
    private static let maxTransientPollErrors = 3
    private static let maxApiTasksPerTick = 2
    private static let validEngines: Set<String> = ["auto", "desktop", "api"]
    private static let validSlotModes: Set<String> = ["git", "pack", "none"]
    private static let validQCTypes: Set<String> = ["none", "code_test", "html_check", "ai_tone"]
    private static let nonReworkableReasons: Set<String> = [
        "ai_tone_tool_missing", "tool_missing", "timeout", "invalid_config", "infra_error",
    ]

    public let driver: any GeminiDriving
    public let uiLock: UILock
    public let jobStore: JobStore
    public let slotModule: any NativeToolModule
    public let apiModule: any NativeToolModule
    public let stateDirOverride: URL?
    public let slotsRootOverride: URL?
    public let profileStateDirOverride: URL?

    public init(
        driver: any GeminiDriving,
        uiLock: UILock,
        jobStore: JobStore,
        slotModule: any NativeToolModule,
        apiModule: any NativeToolModule,
        stateDirOverride: URL? = nil,
        slotsRootOverride: URL? = nil,
        profileStateDirOverride: URL? = nil
    ) {
        self.driver = driver; self.uiLock = uiLock; self.jobStore = jobStore
        self.slotModule = slotModule; self.apiModule = apiModule
        self.stateDirOverride = stateDirOverride; self.slotsRootOverride = slotsRootOverride
        self.profileStateDirOverride = profileStateDirOverride
    }

    public func execute(args: [String: JSONValue]) async -> ToolCallOutcome {
        if JSONValue.object(args).containsNulDeep {
            return .error("Security error: factory arguments contain an illegal NUL byte.")
        }
        let action = (args["action"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
        guard !action.isEmpty else {
            return .error("Parameter 'action' is required (enqueue | tick | status | cancel | config | smoke_m2).")
        }
        do {
            let stateDir = try resolveStateDir(args: args)
            let slotsRoot = try resolveExplicitSlotsRoot(args: args)
            switch action {
            case "enqueue": return try await handleEnqueue(args: args, stateDir: stateDir)
            case "tick": return try await handleTick(args: args, stateDir: stateDir, slotsRoot: slotsRoot)
            case "status": return try await handleStatus(args: args, stateDir: stateDir, slotsRoot: slotsRoot)
            case "cancel": return try await handleCancel(args: args, stateDir: stateDir, slotsRoot: slotsRoot)
            case "config": return try await handleConfig(args: args, stateDir: stateDir)
            case "smoke_m2": return try await handleSmokeM2(args: args, stateDir: stateDir, slotsRoot: slotsRoot)
            case "dashboard": return try await handleDashboardDeprecated(args: args, stateDir: stateDir, slotsRoot: slotsRoot)
            default:
                return .error("Unsupported factory action '\(action)'. Expected: enqueue, tick, status, cancel, config, smoke_m2.")
            }
        } catch {
            return .fromError(error)
        }
    }

    // MARK: - Core Actions

    private func handleConfig(args: [String: JSONValue], stateDir: URL) async throws -> ToolCallOutcome {
        let keys = ["concurrency", "stagger_sec", "desktop_wait_slice_sec", "max_rework",
                    "qc_timeout_sec", "api_timeout_sec", "default_desktop_model", "default_api_model"]
        let hasUpdate = keys.contains { args[$0] != nil && args[$0] != .null }
        if hasUpdate { try validateConfigUpdateArgs(args) }

        let config: FactoryConfig = try await withStateLock(stateDir: stateDir) {
            var state = self.loadStateUnlocked(stateDir: stateDir)
            if hasUpdate {
                if let v = args["concurrency"]?.intValue { state.config.concurrency = v }
                if let v = Self.doubleValue(args["stagger_sec"]) { state.config.staggerSec = v }
                if let v = Self.doubleValue(args["desktop_wait_slice_sec"]) { state.config.desktopWaitSliceSec = v }
                if let v = args["max_rework"]?.intValue { state.config.maxRework = v }
                if let v = Self.doubleValue(args["qc_timeout_sec"]) { state.config.qcTimeoutSec = v }
                if let v = Self.doubleValue(args["api_timeout_sec"]) { state.config.apiTimeoutSec = v }
                if let s = Self.trimmed(args["default_desktop_model"]) { state.config.defaultDesktopModel = s }
                if let s = Self.trimmed(args["default_api_model"]) { state.config.defaultApiModel = s }
                state.config.clamp()
                try Self.saveStateUnlocked(state, stateDir: stateDir)
            }
            return state.config
        }
        return ToolCallOutcome(payload: .object([
            "ok": .bool(true), "version": .string("3.0.0"), "action": .string("config"), "config": config.toJSON(),
        ]))
    }

    private func handleEnqueue(args: [String: JSONValue], stateDir: URL) async throws -> ToolCallOutcome {
        let rawItems: [JSONValue]
        if let arr = args["tasks"]?.arrayValue {
            guard !arr.isEmpty else { throw FactoryError.invalidInput("Parameter 'tasks' must be non-empty.") }
            rawItems = arr
        } else if args["tasks"] != nil && args["tasks"] != .null {
            throw FactoryError.invalidInput("Parameter 'tasks' must be an array.")
        } else {
            rawItems = [.object(args)]
        }

        let created: [FactoryTask] = try await withStateLock(stateDir: stateDir) {
            var state = self.loadStateUnlocked(stateDir: stateDir)
            var ids = Set(state.tasks.map(\.taskId))
            let added = try rawItems.map { try Self.normalizeEnqueueItem($0, config: state.config, existingIds: &ids) }
            state.tasks.append(contentsOf: added)
            try Self.saveStateUnlocked(state, stateDir: stateDir)
            return added
        }
        return ToolCallOutcome(payload: .object([
            "ok": .bool(true), "version": .string("3.0.0"), "action": .string("enqueue"),
            "enqueued_count": .int(created.count), "task_ids": .array(created.map { .string($0.taskId) }),
            "tasks": .array(created.map { $0.publicJSON() }),
        ]))
    }

    private func handleStatus(args: [String: JSONValue], stateDir: URL, slotsRoot: URL?) async throws -> ToolCallOutcome {
        let includeArchived = args["include_archived"]?.boolValue ?? true
        let filterTaskId = Self.trimmed(args["task_id"])
        let state = try await withStateLock(stateDir: stateDir) { self.loadStateUnlocked(stateDir: stateDir) }
        let approvals = state.tasks.filter { $0.status == .needsApproval }.map { $0.approvalSummaryJSON() }

        if let tid = filterTaskId {
            guard let found = state.tasks.first(where: { $0.taskId == tid }) else { throw FactoryError.taskNotFound(tid) }
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "version": .string("3.0.0"), "action": .string("status"),
                "config": state.config.toJSON(), "counts": Self.countsJSON(for: state.tasks),
                "needs_approval_tasks": .array(approvals), "task": found.publicJSON(),
            ]))
        }

        let slotsOutcome = await callSlotStatus(slotsRoot: slotsRoot)
        let visible = includeArchived ? state.tasks : state.tasks.filter { !$0.status.isTerminal }
        return ToolCallOutcome(payload: .object([
            "ok": .bool(true), "version": .string("3.0.0"), "action": .string("status"),
            "config": state.config.toJSON(), "counts": Self.countsJSON(for: state.tasks),
            "needs_approval_tasks": .array(approvals), "tasks": .array(visible.map { $0.publicJSON() }),
            "slots": slotsOutcome.payload,
        ]))
    }

    private func handleDashboardDeprecated(args: [String: JSONValue], stateDir: URL, slotsRoot: URL?) async throws -> ToolCallOutcome {
        let statusOutcome = try await handleStatus(args: args, stateDir: stateDir, slotsRoot: slotsRoot)
        var obj = statusOutcome.payload.objectValue ?? [:]
        obj["ok"] = .bool(true)
        obj["action"] = .string("dashboard")
        obj["note"] = .string("HTML dashboard was removed in pure-native Swift v2.0.0; use action=status.")
        return ToolCallOutcome(payload: .object(obj), isError: false)
    }

    private func handleCancel(args: [String: JSONValue], stateDir: URL, slotsRoot: URL?) async throws -> ToolCallOutcome {
        guard let tid = Self.trimmed(args["task_id"]) else {
            throw FactoryError.invalidInput("Parameter 'task_id' is required for action=cancel.")
        }
        let forceRelease = args["force_release_slot"]?.boolValue ?? true
        let (task, alreadyTerminal, lease): (FactoryTask, Bool, String?) = try await withStateLock(stateDir: stateDir) {
            var state = self.loadStateUnlocked(stateDir: stateDir)
            guard let idx = state.tasks.firstIndex(where: { $0.taskId == tid }) else { throw FactoryError.taskNotFound(tid) }
            if state.tasks[idx].status.isTerminal { return (state.tasks[idx], true, nil) }
            let bound = state.tasks[idx].leaseId ?? state.tasks[idx].slotId
            let now = Date().ISO8601Format()
            state.tasks[idx].status = .cancelled
            state.tasks[idx].approvalPrompt = nil
            state.tasks[idx].approvalButtons = []
            state.tasks[idx].error = "Task cancelled."
            state.tasks[idx].completedAt = now
            state.tasks[idx].updatedAt = now
            try Self.saveStateUnlocked(state, stateDir: stateDir)
            return (state.tasks[idx], false, bound)
        }

        var slotReleased = false
        var releaseWarning: String? = nil
        if !alreadyTerminal, forceRelease, let lease, !lease.isEmpty {
            let rel = await releaseSlot(leaseOrSlot: lease, force: true, deleteBranch: false, slotsRoot: slotsRoot)
            slotReleased = !rel.isError && (rel.payload["ok"]?.boolValue ?? true)
            if !slotReleased { releaseWarning = rel.payload["error"]?.stringValue ?? "Slot release failed." }
        }

        var payload: [String: JSONValue] = [
            "ok": .bool(true), "version": .string("3.0.0"), "action": .string("cancel"),
            "task_id": .string(tid), "already_terminal": .bool(alreadyTerminal),
            "slot_released": .bool(slotReleased), "task": task.publicJSON(),
        ]
        if let releaseWarning { payload["release_warning"] = .string(releaseWarning) }
        return ToolCallOutcome(payload: .object(payload))
    }

    // MARK: - Tick Lifecycle

    private func handleTick(args: [String: JSONValue], stateDir: URL, slotsRoot: URL?) async throws -> ToolCallOutcome {
        let tickStart = Date()
        guard let tickFD = try Self.tryAcquireNonBlockingLock(at: stateDir.appendingPathComponent("tick.lock")) else {
            let state = try await withStateLock(stateDir: stateDir) { self.loadStateUnlocked(stateDir: stateDir) }
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "version": .string("3.0.0"), "action": .string("tick"),
                "skipped": .bool(true), "reason": .string("tick_in_progress"),
                "counts": Self.countsJSON(for: state.tasks), "config": state.config.toJSON(),
            ]))
        }
        defer { Self.releaseFileLock(fd: tickFD) }

        var actions: [JSONValue] = []
        let initial = try await withStateLock(stateDir: stateDir) { self.loadStateUnlocked(stateDir: stateDir) }
        let maxWaitArg = Self.doubleValue(args["max_wait_sec"]).map { min(120.0, max(0.0, $0)) }
        let checkApi = args["check_api"]?.boolValue ?? true
        let totalBudget = maxWaitArg ?? initial.config.desktopWaitSliceSec

        // Phase 1: Poll active running & needs_approval desktop tasks (NEVER holding factory.lock)
        let activeDesktop = initial.tasks.filter {
            $0.status.isInFlight && ($0.selectedEngine ?? $0.engine) == "desktop" && $0.convId != nil
        }
        if !activeDesktop.isEmpty {
            let runningCount = max(1, activeDesktop.filter { $0.status == .running }.count)
            let perSlice = min(initial.config.desktopWaitSliceSec, totalBudget / Double(runningCount))
            for task in activeDesktop {
                let rem = max(0.0, totalBudget - Date().timeIntervalSince(tickStart))
                let slice = maxWaitArg == 0 ? 0.0 : (task.status == .needsApproval ? min(2.0, rem) : min(perSlice, rem))
                let updated = await pollDesktopTask(task, sliceSec: slice, config: initial.config, stateDir: stateDir, slotsRoot: slotsRoot)
                actions.append(.object(["action": .string("poll_desktop"), "task_id": .string(task.taskId), "status": .string(updated.status.rawValue)]))
            }
        }

        // Phase 2: Route & dispatch queued tasks up to concurrency (respecting stagger_sec)
        let snap = try await withStateLock(stateDir: stateDir) { self.loadStateUnlocked(stateDir: stateDir) }
        let liveCfg = snap.config
        let queued = snap.tasks.filter { $0.status == .queued }
        var activeDesktopCount = snap.tasks.filter { $0.status.isInFlight && ($0.selectedEngine ?? $0.engine) == "desktop" }.count
        var lastLaunchEpoch = snap.lastDesktopLaunchEpoch
        var staggerWaitSec = 0.0
        var apiCount = 0

        if !queued.isEmpty {
            let slotStatus = await callSlotStatus(slotsRoot: slotsRoot)
            var freeSlots = Self.extractAvailableSlotCount(from: slotStatus.payload)

            for task in queued {
                let effectiveFree = min(freeSlots, max(0, liveCfg.concurrency - activeDesktopCount))
                let (chosenEngine, reason) = await routeTask(task, freeSlots: effectiveFree, checkApi: checkApi)

                if chosenEngine == "api" {
                    guard apiCount < Self.maxApiTasksPerTick else { continue }
                    apiCount += 1
                    let res = await executeApiTask(task, engineReason: reason, config: liveCfg, stateDir: stateDir)
                    actions.append(.object(["action": .string("run_api"), "task_id": .string(task.taskId), "status": .string(res.status.rawValue)]))
                    continue
                }

                guard activeDesktopCount < liveCfg.concurrency else { continue }
                let needsSlot = task.slotMode == "git" || task.slotMode == "pack"
                if needsSlot && freeSlots <= 0 { continue }

                let nowEpoch = Date().timeIntervalSince1970
                if lastLaunchEpoch > 0 && liveCfg.staggerSec > 0 && (nowEpoch - lastLaunchEpoch) < liveCfg.staggerSec {
                    staggerWaitSec = max(staggerWaitSec, ((liveCfg.staggerSec - (nowEpoch - lastLaunchEpoch)) * 1000).rounded() / 1000)
                    continue
                }

                let (launched, updated) = await launchDesktopTask(task, engineReason: reason, config: liveCfg, stateDir: stateDir, slotsRoot: slotsRoot)
                if launched {
                    activeDesktopCount += 1
                    if needsSlot { freeSlots = max(0, freeSlots - 1) }
                    lastLaunchEpoch = Date().timeIntervalSince1970
                }
                actions.append(.object([
                    "action": .string(launched ? "launch_desktop" : "launch_desktop_skipped"),
                    "task_id": .string(task.taskId), "status": .string(updated.status.rawValue),
                ]))
            }
        }

        let finalState = try await withStateLock(stateDir: stateDir) { self.loadStateUnlocked(stateDir: stateDir) }
        return ToolCallOutcome(payload: .object([
            "ok": .bool(true), "version": .string("3.0.0"), "action": .string("tick"),
            "duration_sec": .double((Date().timeIntervalSince(tickStart) * 1000).rounded() / 1000),
            "actions": .array(actions), "stagger_wait_sec": .double(staggerWaitSec),
            "has_work": .bool(finalState.tasks.contains { !$0.status.isTerminal }),
            "counts": Self.countsJSON(for: finalState.tasks),
            "needs_approval_tasks": .array(finalState.tasks.filter { $0.status == .needsApproval }.map { $0.approvalSummaryJSON() }),
            "config": finalState.config.toJSON(),
        ]))
    }

    private func pollDesktopTask(
        _ snapshot: FactoryTask, sliceSec: Double, config: FactoryConfig, stateDir: URL, slotsRoot: URL?
    ) async -> FactoryTask {
        guard let convId = snapshot.convId, !convId.isEmpty else {
            return await failAndReleaseTask(snapshot, reason: "Active desktop task missing conv_id.", errorCode: "missing_conv_id", stateDir: stateDir, slotsRoot: slotsRoot)
        }
        let convRef = ConversationRef(id: convId, title: snapshot.title, isTemporary: false)
        let deadline = Date().addingTimeInterval(max(0.0, sliceSec))

        while true {
            do {
                let turn = try await uiLock.withLock { try await driver.read(convRef) }
                if let jobId = snapshot.jobId { _ = try? await jobStore.applyTurnState(jobId: jobId, state: turn) }

                switch turn {
                case .running:
                    let updated = await mutateTask(snapshot.taskId, stateDir: stateDir) { t in
                        guard !t.status.isTerminal else { return }
                        t.status = .running; t.pollTransientErrors = 0; t.lastTransientError = nil
                        t.note = nil; t.approvalPrompt = nil; t.approvalButtons = []
                    } ?? snapshot
                    if Date() >= deadline { return updated }
                    await driver.waitForTurnSignal(convRef, maxWait: min(0.25, max(0.01, deadline.timeIntervalSinceNow)))

                case .needsApproval(let prompt, let buttons):
                    // Hard-stop: NEVER auto-approve and NEVER harvest/release the slot!
                    let safePrompt = Security.scrubSecrets(prompt)
                    return await mutateTask(snapshot.taskId, stateDir: stateDir) { t in
                        guard !t.status.isTerminal else { return }
                        t.status = .needsApproval; t.pollTransientErrors = 0; t.lastTransientError = nil
                        t.approvalPrompt = safePrompt; t.approvalButtons = buttons
                    } ?? snapshot

                case .done(let markdown, _):
                    let updated = await mutateTask(snapshot.taskId, stateDir: stateDir) { t in
                        guard !t.status.isTerminal else { return }
                        t.pollTransientErrors = 0; t.lastTransientError = nil; t.note = nil
                        t.approvalPrompt = nil; t.approvalButtons = []; t.lastResponseMarkdown = markdown
                    } ?? snapshot
                    if updated.status == .cancelled { return updated }
                    return await handleDesktopCompletion(updated, markdown: markdown, config: config, stateDir: stateDir, slotsRoot: slotsRoot)

                case .failed(let reason):
                    return await failAndReleaseTask(snapshot, reason: Security.scrubSecrets(reason), errorCode: "desktop_turn_failed", stateDir: stateDir, slotsRoot: slotsRoot)
                }
            } catch {
                let (isTransient, errCode) = Self.classifyPollError(error)
                let scrubbed = Security.scrubSecrets(error.localizedDescription)
                if isTransient {
                    // CRITICAL <3 TRANSIENT SLOT-GUARD: keep task running & NEVER harvest/release slot while <3!
                    let updated = await mutateTask(snapshot.taskId, stateDir: stateDir) { t in
                        guard !t.status.isTerminal else { return }
                        t.pollTransientErrors += 1
                        t.lastTransientError = scrubbed
                        if t.pollTransientErrors < Self.maxTransientPollErrors {
                            t.note = "poll_transient_retry (\(t.pollTransientErrors)/\(Self.maxTransientPollErrors)): \(scrubbed)"
                        }
                    } ?? snapshot
                    if updated.status.isTerminal || updated.pollTransientErrors < Self.maxTransientPollErrors {
                        return updated
                    }
                    return await failAndReleaseTask(
                        updated,
                        reason: "Exceeded \(Self.maxTransientPollErrors) consecutive transient poll errors (\(updated.pollTransientErrors)): \(scrubbed)",
                        errorCode: errCode, stateDir: stateDir, slotsRoot: slotsRoot
                    )
                }
                return await failAndReleaseTask(snapshot, reason: scrubbed, errorCode: errCode, stateDir: stateDir, slotsRoot: slotsRoot)
            }
        }
    }

    private func handleDesktopCompletion(
        _ snapshot: FactoryTask, markdown: String, config: FactoryConfig, stateDir: URL, slotsRoot: URL?
    ) async -> FactoryTask {
        var current = snapshot
        if current.slotMode != "none", let lease = current.leaseId ?? current.slotId {
            var hArgs: [String: JSONValue] = [
                "action": .string("harvest"), "slot": .string(lease),
                "auto_commit": .bool(true), "create_patch": .bool(true),
                "commit_message": .string("gdd(factory): \(current.taskId) - \(String(current.title.prefix(60)))"),
            ]
            if let slotsRoot { hArgs["slots_root"] = .string(slotsRoot.path) }
            let hOut = await slotModule.execute(args: hArgs)
            current = await mutateTask(current.taskId, stateDir: stateDir) { $0.harvestSummary = hOut.payload } ?? current
        }

        if let outPath = current.outputFile, !outPath.isEmpty {
            do {
                let written = try Security.writeExplicitOutput(to: outPath, content: markdown)
                current = await mutateTask(current.taskId, stateDir: stateDir) { $0.savedTo = written } ?? current
            } catch {
                return await failAndReleaseTask(current, reason: "Failed to write output_file: \(Security.scrubSecrets(error.localizedDescription))", errorCode: "output_write_failed", stateDir: stateDir, slotsRoot: slotsRoot)
            }
        }

        let qcResult = await runLocalQC(for: current, config: config)
        current = await mutateTask(current.taskId, stateDir: stateDir) { $0.qcResult = qcResult } ?? current

        if !qcResult.passed, !Self.isNonReworkable(qcResult), current.reworkCount < current.maxRework,
           let convId = current.convId, !convId.isEmpty {
            let nextRound = current.reworkCount + 1
            let submitMode: GeminiMode = (current.slotPath ?? current.folder) != nil ? .task : .ask
            let req = SubmitRequest(
                prompt: Self.buildReworkPrompt(task: current, qcResult: qcResult, nextRound: nextRound),
                mode: submitMode,
                model: current.model ?? config.defaultDesktopModel,
                level: submitMode == .task ? nil : current.level,
                keepHistory: true,
                folder: current.slotPath ?? current.folder,
                conversation: ConversationRef(id: convId, title: current.title, isTemporary: false)
            )
            do {
                let submitRes = try await uiLock.withLock { try await driver.submit(req) }
                let newJob = await jobStore.createJob(
                    conversation: submitRes.conversation, model: submitRes.appliedModel, level: submitRes.appliedLevel,
                    mode: submitRes.appliedMode, keepHistory: true, folder: current.slotPath ?? current.folder,
                    outputFile: current.outputFile, title: "\(current.title) [rework #\(nextRound)]"
                )
                if let lease = current.leaseId ?? current.slotId {
                    _ = await bindSlot(leaseOrSlot: lease, jobId: newJob.jobId, convId: submitRes.conversation.id, taskId: current.taskId, slotsRoot: slotsRoot)
                }
                return await mutateTask(current.taskId, stateDir: stateDir) { t in
                    guard !t.status.isTerminal else { return }
                    t.reworkCount = nextRound; t.status = .running
                    t.jobId = newJob.jobId; t.convId = submitRes.conversation.id
                    t.note = "auto_rework round \(nextRound)/\(t.maxRework)"
                    t.approvalPrompt = nil; t.approvalButtons = []; t.pollTransientErrors = 0; t.lastTransientError = nil
                } ?? current
            } catch {
                let msg = Security.scrubSecrets(error.localizedDescription)
                current = await mutateTask(current.taskId, stateDir: stateDir) { $0.note = "rework_submit_failed: \(msg)" } ?? current
            }
        }

        if let lease = current.leaseId ?? current.slotId {
            _ = await releaseSlot(leaseOrSlot: lease, force: false, deleteBranch: false, slotsRoot: slotsRoot)
        }
        return await mutateTask(current.taskId, stateDir: stateDir) { t in
            guard !t.status.isTerminal else { return }
            t.status = .done; t.qcResult = qcResult; t.qcWarning = !qcResult.passed; t.completedAt = Date().ISO8601Format()
        } ?? current
    }

    private func launchDesktopTask(
        _ snapshot: FactoryTask, engineReason: String, config: FactoryConfig, stateDir: URL, slotsRoot: URL?
    ) async -> (Bool, FactoryTask) {
        var leaseId: String? = nil, slotId: String? = nil
        var slotPath: String? = snapshot.folder, workDir: String? = snapshot.folder, branch: String? = snapshot.branch

        if snapshot.slotMode == "git" || snapshot.slotMode == "pack" {
            var acqArgs: [String: JSONValue] = [
                "action": .string("acquire"), "mode": .string(snapshot.slotMode),
                "owner": .string("factory"), "task_id": .string(snapshot.taskId), "reclaim_expired": .bool(true),
            ]
            if let preferred = snapshot.preferredSlot { acqArgs["slot"] = .string(preferred) }
            if let slotsRoot { acqArgs["slots_root"] = .string(slotsRoot.path) }
            if snapshot.slotMode == "git" {
                if let repo = snapshot.sourceRepo { acqArgs["source_repo"] = .string(repo) }
                acqArgs["git_strategy"] = .string(snapshot.gitStrategy)
                if let baseRef = snapshot.baseRef { acqArgs["base_ref"] = .string(baseRef) }
                if let b = snapshot.branch { acqArgs["branch"] = .string(b) }
            } else {
                acqArgs["brief"] = .string("# \(snapshot.title)\n\n\(snapshot.prompt)\n")
                if !snapshot.inputFiles.isEmpty { acqArgs["input_files"] = .array(snapshot.inputFiles.map(JSONValue.string)) }
                if !snapshot.expectedOutputs.isEmpty { acqArgs["expected_outputs"] = .array(snapshot.expectedOutputs.map(JSONValue.string)) }
            }

            let acq = await slotModule.execute(args: acqArgs)
            if acq.isError || acq.payload["ok"]?.boolValue == false {
                let errMsg = acq.payload["error"]?.stringValue ?? "Failed to acquire slot."
                if Self.isBusySlotError(errMsg) { return (false, snapshot) }
                return (false, await failAndReleaseTask(snapshot, reason: errMsg, errorCode: "slot_acquire_failed", stateDir: stateDir, slotsRoot: slotsRoot))
            }
            slotId = acq.payload["slot_id"]?.stringValue ?? acq.payload["slot"]?.stringValue
            leaseId = acq.payload["lease_id"]?.stringValue
            slotPath = acq.payload["slot_path"]?.stringValue ?? acq.payload["path"]?.stringValue
            workDir = acq.payload["work_dir"]?.stringValue ?? slotPath
            branch = acq.payload["branch"]?.stringValue ?? branch
        }

        let submitMode: GeminiMode = slotPath != nil ? .task : .ask
        let req = SubmitRequest(
            prompt: snapshot.prompt,
            mode: submitMode,
            model: Self.resolveDesktopModel(snapshot.model ?? config.defaultDesktopModel),
            level: submitMode == .task ? nil : snapshot.level,
            keepHistory: true,
            folder: slotPath
        )
        let submitRes: SubmitResult
        do {
            submitRes = try await uiLock.withLock { try await driver.submit(req) }
        } catch {
            if let lease = leaseId ?? slotId { _ = await releaseSlot(leaseOrSlot: lease, force: true, deleteBranch: false, slotsRoot: slotsRoot) }
            let code = (error as? DriverError)?.errorCode ?? "desktop_submit_failed"
            return (false, await failAndReleaseTask(snapshot, reason: Security.scrubSecrets(error.localizedDescription), errorCode: code, stateDir: stateDir, slotsRoot: slotsRoot))
        }

        let job = await jobStore.createJob(
            conversation: submitRes.conversation, model: submitRes.appliedModel, level: submitMode == .task ? nil : submitRes.appliedLevel,
            mode: submitRes.appliedMode, keepHistory: true, folder: slotPath, outputFile: snapshot.outputFile, title: snapshot.title
        )
        if let lease = leaseId ?? slotId {
            _ = await bindSlot(leaseOrSlot: lease, jobId: job.jobId, convId: submitRes.conversation.id, taskId: snapshot.taskId, slotsRoot: slotsRoot)
        }

        let (finalSlotId, finalLeaseId, finalSlotPath, finalWorkDir, finalBranch) = (slotId, leaseId, slotPath, workDir, branch)
        let (launchEpoch, launchISO) = (Date().timeIntervalSince1970, Date().ISO8601Format())
        let (updated, cancelled): (FactoryTask, Bool) = (try? await withStateLock(stateDir: stateDir) {
            var state = self.loadStateUnlocked(stateDir: stateDir)
            guard let idx = state.tasks.firstIndex(where: { $0.taskId == snapshot.taskId }) else { return (snapshot, false) }
            if state.tasks[idx].status == .cancelled { return (state.tasks[idx], true) }
            state.tasks[idx].status = .running; state.tasks[idx].selectedEngine = "desktop"
            state.tasks[idx].engineReason = engineReason; state.tasks[idx].slotId = finalSlotId
            state.tasks[idx].leaseId = finalLeaseId; state.tasks[idx].slotPath = finalSlotPath
            state.tasks[idx].workDir = finalWorkDir; state.tasks[idx].branch = finalBranch
            state.tasks[idx].jobId = job.jobId; state.tasks[idx].convId = submitRes.conversation.id
            state.tasks[idx].model = submitRes.appliedModel
            state.tasks[idx].level = submitMode == .task ? nil : submitRes.appliedLevel
            state.tasks[idx].startedAt = state.tasks[idx].startedAt ?? launchISO
            state.tasks[idx].updatedAt = launchISO; state.lastDesktopLaunchEpoch = launchEpoch
            try Self.saveStateUnlocked(state, stateDir: stateDir)
            return (state.tasks[idx], false)
        }) ?? (snapshot, false)

        if cancelled, let lease = finalLeaseId ?? finalSlotId {
            _ = await releaseSlot(leaseOrSlot: lease, force: true, deleteBranch: false, slotsRoot: slotsRoot)
            return (false, updated)
        }
        return (true, updated)
    }

    private func executeApiTask(
        _ snapshot: FactoryTask, engineReason: String, config: FactoryConfig, stateDir: URL
    ) async -> FactoryTask {
        let nowISO = Date().ISO8601Format()
        var current = await mutateTask(snapshot.taskId, stateDir: stateDir) { t in
            guard t.status == .queued else { return }
            t.status = .running; t.selectedEngine = "api"; t.engineReason = engineReason; t.startedAt = t.startedAt ?? nowISO
        } ?? snapshot
        guard current.status == .running else { return current }

        var promptToRun = current.prompt
        var prevInteractionId: String? = nil

        while true {
            var runArgs: [String: JSONValue] = [
                "action": .string("run"), "prompt": .string(promptToRun),
                "model": .string(current.model ?? config.defaultApiModel),
                "command": .string(current.command ?? "generate"),
                "timeout_sec": .double(config.apiTimeoutSec), "task_id": .string(current.taskId),
            ]
            if let s = current.system { runArgs["system"] = .string(s) }
            if let a = current.agent { runArgs["agent"] = .string(a) }
            if !current.inputFiles.isEmpty && prevInteractionId == nil {
                runArgs["input_files"] = .array(current.inputFiles.map(JSONValue.string))
            }
            if let outFile = current.outputFile { runArgs["output_file"] = .string(outFile) }
            if let prev = prevInteractionId { runArgs["previous_interaction_id"] = .string(prev) }

            // Runs strictly OFF uiLock!
            let outcome = await apiModule.execute(args: runArgs)
            if outcome.isError || outcome.payload["ok"]?.boolValue == false {
                let errMsg = Security.scrubSecrets(outcome.payload["error"]?.stringValue ?? "API execution failed.")
                let errCode = outcome.payload["error_code"]?.stringValue ?? "api_failed"
                return await mutateTask(current.taskId, stateDir: stateDir) { t in
                    guard !t.status.isTerminal else { return }
                    t.status = .failed; t.error = errMsg; t.errorCode = errCode; t.completedAt = Date().ISO8601Format()
                } ?? current
            }

            let text = outcome.payload["text"]?.stringValue ?? outcome.payload["output"]?.stringValue ?? outcome.payload["markdown"]?.stringValue ?? ""
            let interactionId = outcome.payload["interaction_id"]?.stringValue ?? current.interactionId
            let resolvedModel = outcome.payload["model"]?.stringValue ?? current.model ?? config.defaultApiModel
            let resolvedSavedTo: String?
            if let s = outcome.payload["saved_to"]?.stringValue ?? current.savedTo {
                resolvedSavedTo = s
            } else if let outPath = current.outputFile, !outPath.isEmpty {
                do { resolvedSavedTo = try Security.writeExplicitOutput(to: outPath, content: text) }
                catch {
                    let msg = Security.scrubSecrets(error.localizedDescription)
                    return await mutateTask(current.taskId, stateDir: stateDir) { t in
                        t.status = .failed; t.error = "Failed to write output_file: \(msg)"
                        t.errorCode = "output_write_failed"; t.completedAt = Date().ISO8601Format()
                    } ?? current
                }
            } else {
                resolvedSavedTo = nil
            }

            current = await mutateTask(current.taskId, stateDir: stateDir) { t in
                t.interactionId = interactionId; t.model = resolvedModel; t.savedTo = resolvedSavedTo; t.lastResponseMarkdown = text
            } ?? current

            let qcResult = await runLocalQC(for: current, config: config)
            current = await mutateTask(current.taskId, stateDir: stateDir) { $0.qcResult = qcResult } ?? current

            if !qcResult.passed, !Self.isNonReworkable(qcResult), current.reworkCount < current.maxRework {
                let nextRound = current.reworkCount + 1
                promptToRun = Self.buildReworkPrompt(task: current, qcResult: qcResult, nextRound: nextRound)
                prevInteractionId = interactionId
                current = await mutateTask(current.taskId, stateDir: stateDir) { t in
                    t.reworkCount = nextRound; t.note = "auto_rework round \(nextRound)/\(t.maxRework)"
                } ?? current
                continue
            }

            return await mutateTask(current.taskId, stateDir: stateDir) { t in
                guard !t.status.isTerminal else { return }
                t.status = .done; t.qcResult = qcResult; t.qcWarning = !qcResult.passed; t.completedAt = Date().ISO8601Format()
            } ?? current
        }
    }

    // MARK: - Smoke M2

    private func handleSmokeM2(args: [String: JSONValue], stateDir: URL, slotsRoot: URL?) async throws -> ToolCallOutcome {
        let slotName = Self.trimmed(args["slot"]) ?? "slot-1"
        guard Self.isValidSlotId(slotName) else { throw FactoryError.invalidInput("Invalid slot '\(slotName)'.") }
        let gitStrategy = (Self.trimmed(args["git_strategy"]) ?? "clone").lowercased()
        guard gitStrategy == "clone" || gitStrategy == "worktree" else {
            throw FactoryError.invalidInput("Invalid git_strategy '\(gitStrategy)'.")
        }
        let dryRun = args["dry_run"]?.boolValue ?? false
        let validatedRepo = try Self.trimmed(args["repo"]).map { try Security.validateMountFolderPath($0) }

        let state = try await withStateLock(stateDir: stateDir) { self.loadStateUnlocked(stateDir: stateDir) }
        let slotsStatus = await callSlotStatus(slotsRoot: slotsRoot)
        let doctor = await driver.doctor(includeModels: false, includeFolders: false)

        if dryRun {
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "version": .string("3.0.0"), "action": .string("smoke_m2"), "dry_run": .bool(true),
                "slot": .string(slotName), "git_strategy": .string(gitStrategy),
                "config": state.config.toJSON(), "slots": slotsStatus.payload, "driver_ready": .bool(doctor.ok),
                "doctor": .object([
                    "ok": .bool(doctor.ok), "app_installed": .bool(doctor.appInstalled),
                    "app_running": .bool(doctor.appRunning), "ax_trusted": .bool(doctor.axTrusted),
                    "focus_preserved": .bool(doctor.focusPreserved),
                ]),
            ]))
        }

        guard let targetRepo = validatedRepo else {
            throw FactoryError.invalidInput("Live smoke_m2 requires a validated 'repo' path (or pass dry_run=true).")
        }
        var initArgs: [String: JSONValue] = ["action": .string("init")]
        if let slotsRoot { initArgs["slots_root"] = .string(slotsRoot.path) }
        _ = await slotModule.execute(args: initArgs)

        var acqArgs: [String: JSONValue] = [
            "action": .string("acquire"), "mode": .string("git"), "slot": .string(slotName),
            "owner": .string("smoke-m2"), "task_id": .string("smoke-m2-\(UUID().uuidString.prefix(8).lowercased())"),
            "source_repo": .string(targetRepo), "git_strategy": .string(gitStrategy), "reclaim_expired": .bool(true),
        ]
        if let slotsRoot { acqArgs["slots_root"] = .string(slotsRoot.path) }
        let acq = await slotModule.execute(args: acqArgs)
        if acq.isError || acq.payload["ok"]?.boolValue == false {
            return .error(acq.payload["error"]?.stringValue ?? "smoke_m2 failed to acquire slot.")
        }

        let lease = acq.payload["lease_id"]?.stringValue ?? acq.payload["slot_id"]?.stringValue ?? slotName
        let slotPath = acq.payload["slot_path"]?.stringValue ?? acq.payload["path"]?.stringValue
        let model = Self.resolveDesktopModel(Self.trimmed(args["model"]) ?? state.config.defaultDesktopModel)
        let timeoutSec = min(135.0, max(1.0, Self.doubleValue(args["timeout_sec"]) ?? 60.0))

        var statusLabel = "failed", note: String? = nil, harvested = false
        do {
            let sub = try await uiLock.withLock {
                try await driver.submit(SubmitRequest(prompt: "Verify workspace readiness and report git status.", mode: .task, model: model, level: nil, keepHistory: true, folder: slotPath))
            }
            let deadline = Date().addingTimeInterval(timeoutSec)
            while true {
                switch try await uiLock.withLock({ try await driver.read(sub.conversation) }) {
                case .done:
                    var hArgs: [String: JSONValue] = ["action": .string("harvest"), "slot": .string(lease), "auto_commit": .bool(true)]
                    if let slotsRoot { hArgs["slots_root"] = .string(slotsRoot.path) }
                    let hOut = await slotModule.execute(args: hArgs)
                    harvested = !hOut.isError && (hOut.payload["ok"]?.boolValue ?? true)
                    statusLabel = "done"
                case .needsApproval(let p, _):
                    statusLabel = "needs_approval"; note = Security.scrubSecrets(p)
                case .failed(let r):
                    statusLabel = "failed"; note = Security.scrubSecrets(r)
                case .running:
                    if Date() >= deadline { statusLabel = "timeout"; note = "Timed out after \(Int(timeoutSec))s." }
                    else { await driver.waitForTurnSignal(sub.conversation, maxWait: min(0.25, max(0.01, deadline.timeIntervalSinceNow))); continue }
                }
                break
            }
        } catch {
            statusLabel = "failed"; note = Security.scrubSecrets(error.localizedDescription)
        }

        // Guaranteed slot cleanup on every live smoke_m2 exit path.
        let rel = await releaseSlot(leaseOrSlot: lease, force: true, deleteBranch: true, slotsRoot: slotsRoot)
        let released = !rel.isError && (rel.payload["ok"]?.boolValue ?? true)
        var payload: [String: JSONValue] = [
            "ok": .bool(statusLabel == "done" && released), "version": .string("3.0.0"),
            "action": .string("smoke_m2"), "dry_run": .bool(false), "slot": .string(slotName),
            "status": .string(statusLabel), "harvest_ok": .bool(harvested), "slot_released": .bool(released),
        ]
        if let note { payload["note"] = .string(note) }
        return ToolCallOutcome(payload: .object(payload), isError: statusLabel == "failed")
    }

    // MARK: - Local QC Hooks

    private func runLocalQC(for task: FactoryTask, config: FactoryConfig) async -> FactoryQCResult {
        switch task.qc.type {
        case "none":
            return FactoryQCResult(type: "none", passed: true, summary: "QC skipped (none).", reason: nil, nonReworkableReason: nil, exitCode: nil, command: nil, outputTail: nil, issues: [], checkedFiles: [], durationSec: 0, checkedAt: Date().ISO8601Format())
        case "code_test": return await runCodeTestQC(for: task, config: config)
        case "html_check": return runHTMLCheckQC(for: task)
        case "ai_tone": return await runAIToneQC(for: task, config: config)
        default:
            return makeQCFailure(type: task.qc.type, summary: "Unsupported QC type '\(task.qc.type)'.", reason: "invalid_config", nonReworkableReason: "invalid_config", start: Date())
        }
    }

    private func runCodeTestQC(for task: FactoryTask, config: FactoryConfig) async -> FactoryQCResult {
        let start = Date()
        guard let wdPath = task.workDir ?? task.slotPath ?? task.sourceRepo ?? task.folder, !wdPath.isEmpty else {
            return makeQCFailure(type: "code_test", summary: "Missing working directory for code_test.", reason: "invalid_config", nonReworkableReason: "invalid_config", start: start)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: wdPath, isDirectory: &isDir), isDir.boolValue else {
            return makeQCFailure(type: "code_test", summary: "Working directory not found: \(wdPath)", reason: "invalid_config", nonReworkableReason: "invalid_config", start: start)
        }
        let wdURL = URL(fileURLWithPath: wdPath, isDirectory: true)
        let executable: String, arguments: [String], displayCmd: String

        if let cmd = task.qc.command, !cmd.isEmpty {
            displayCmd = cmd.joined(separator: " ")
            (executable, arguments) = cmd[0].hasPrefix("/") ? (cmd[0], Array(cmd.dropFirst())) : ("/usr/bin/env", cmd)
        } else if let shellCmd = task.qc.shellCommand, !shellCmd.isEmpty {
            displayCmd = shellCmd; executable = "/bin/sh"; arguments = ["-c", shellCmd]
        } else if let detected = Self.detectDefaultTestCommand(in: wdURL) {
            displayCmd = detected.joined(separator: " "); executable = "/usr/bin/env"; arguments = detected
        } else {
            return makeQCFailure(type: "code_test", summary: "No test command configured or detected.", reason: "invalid_config", nonReworkableReason: "invalid_config", start: start)
        }

        let timeout = task.qc.timeoutSec ?? config.qcTimeoutSec
        do {
            let res = try await SubprocessRunner.run(executable: executable, arguments: arguments, currentDirectory: wdURL, timeoutSeconds: timeout)
            let combined = [res.stdoutString, res.stderrString].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
            let tail = Security.scrubSecrets(String(combined.suffix(3000)))
            let dur = Date().timeIntervalSince(start)
            if res.timedOut {
                return FactoryQCResult(type: "code_test", passed: false, summary: "code_test timed out after \(Int(timeout))s.", reason: "timeout", nonReworkableReason: "timeout", exitCode: -1, command: displayCmd, outputTail: tail, issues: [], checkedFiles: [], durationSec: dur, checkedAt: Date().ISO8601Format())
            }
            let passed = res.exitCode == 0
            return FactoryQCResult(type: "code_test", passed: passed, summary: passed ? "code_test passed (exit 0)." : "code_test failed (exit \(res.exitCode)).", reason: passed ? nil : "exit_\(res.exitCode)", nonReworkableReason: nil, exitCode: Int(res.exitCode), command: displayCmd, outputTail: tail, issues: passed ? [] : ["Command '\(displayCmd)' exited with \(res.exitCode)."], checkedFiles: [], durationSec: dur, checkedAt: Date().ISO8601Format())
        } catch {
            return makeQCFailure(type: "code_test", summary: "code_test error: \(Security.scrubSecrets(error.localizedDescription))", reason: "infra_error", nonReworkableReason: "infra_error", command: displayCmd, start: start)
        }
    }

    private func runHTMLCheckQC(for task: FactoryTask) -> FactoryQCResult {
        let start = Date()
        let (files, configIssue) = Self.discoverHTMLFiles(for: task)
        if let configIssue {
            return makeQCFailure(type: "html_check", summary: configIssue, reason: "invalid_config", nonReworkableReason: "invalid_config", start: start)
        }
        var issues: [String] = [], checked: [String] = []
        if files.isEmpty {
            if let md = task.lastResponseMarkdown, md.lowercased().contains("<html") || md.lowercased().contains("<!doctype") {
                checked.append("(inline_response)")
                issues.append(contentsOf: Self.validateHTMLContent(md, label: "(inline_response)"))
            } else {
                issues.append("No HTML file found to inspect.")
            }
        } else {
            for url in files {
                checked.append(url.path)
                guard let data = try? Data(contentsOf: url) else { issues.append("\(url.lastPathComponent): unreadable."); continue }
                guard let content = String(data: data, encoding: .utf8) else { issues.append("\(url.lastPathComponent): invalid UTF-8."); continue }
                issues.append(contentsOf: Self.validateHTMLContent(content, label: url.lastPathComponent))
            }
        }
        let passed = issues.isEmpty
        return FactoryQCResult(type: "html_check", passed: passed, summary: passed ? "html_check passed (\(checked.count) file(s))." : "html_check failed (\(issues.count) issue(s)): \(issues.first ?? "")", reason: passed ? nil : "html_validation_failed", nonReworkableReason: nil, exitCode: nil, command: nil, outputTail: nil, issues: issues, checkedFiles: checked, durationSec: Date().timeIntervalSince(start), checkedAt: Date().ISO8601Format())
    }

    private func runAIToneQC(for task: FactoryTask, config: FactoryConfig) async -> FactoryQCResult {
        let start = Date()
        guard let detectPy = Self.resolveAIToneScript(spec: task.qc) else {
            return makeQCFailure(type: "ai_tone", summary: "lieflat-less-ai-tone script not found; skipping rework.", reason: "ai_tone_tool_missing", nonReworkableReason: "ai_tone_tool_missing", start: start)
        }
        let (targetPath, tempURL) = Self.discoverAIToneTarget(for: task)
        defer { if let tempURL { try? FileManager.default.removeItem(at: tempURL) } }
        guard let target = targetPath else {
            return FactoryQCResult(type: "ai_tone", passed: true, summary: "No markdown/text output; ai_tone skipped.", reason: "no_text_target", nonReworkableReason: nil, exitCode: nil, command: nil, outputTail: nil, issues: [], checkedFiles: [], durationSec: Date().timeIntervalSince(start), checkedAt: Date().ISO8601Format())
        }
        do {
            let res = try await SubprocessRunner.run(executable: "/usr/bin/env", arguments: ["python3", detectPy, target, "--json"], timeoutSeconds: task.qc.timeoutSec ?? config.qcTimeoutSec)
            let dur = Date().timeIntervalSince(start)
            if res.timedOut { return makeQCFailure(type: "ai_tone", summary: "ai_tone detect.py timed out.", reason: "timeout", nonReworkableReason: "timeout", start: start) }
            if res.exitCode == 1 && (res.stderrString.contains("<500") || res.stderrString.contains("汉字过少")) {
                return FactoryQCResult(type: "ai_tone", passed: true, summary: "ai_tone skipped (<500 Hanzi).", reason: "text_too_short", nonReworkableReason: nil, exitCode: 0, command: nil, outputTail: nil, issues: [], checkedFiles: [target], durationSec: dur, checkedAt: Date().ISO8601Format())
            }
            guard res.exitCode == 0, let report = try? JSONDecoder().decode(JSONValue.self, from: res.stdout), let hits = report["hits"]?.objectValue else {
                return makeQCFailure(type: "ai_tone", summary: "ai_tone detect.py invalid output (exit \(res.exitCode)).", reason: "infra_error", nonReworkableReason: "infra_error", start: start)
            }
            let aTotal = ["翻案腔", "提示语冒号", "起手式", "当…时从句", "前置话题壳", "句首连接词"].reduce(0) { $0 + (hits[$1]?.arrayValue?.count ?? 0) }
            let bTotal = ["顿号并列≥3", "过长前置定语"].reduce(0) { $0 + (hits[$1]?.arrayValue?.count ?? 0) }
            let passed = aTotal <= task.qc.maxAHits && bTotal <= task.qc.maxBHits
            var issues: [String] = []
            if aTotal > task.qc.maxAHits { issues.append("A-level hits \(aTotal) > \(task.qc.maxAHits)") }
            if bTotal > task.qc.maxBHits { issues.append("B-level hits \(bTotal) > \(task.qc.maxBHits)") }
            return FactoryQCResult(type: "ai_tone", passed: passed, summary: passed ? "ai_tone passed (A=\(aTotal), B=\(bTotal))." : "ai_tone exceeded: \(issues.joined(separator: ", ")).", reason: passed ? nil : "ai_tone_threshold_exceeded", nonReworkableReason: nil, exitCode: 0, command: nil, outputTail: nil, issues: issues, checkedFiles: [target], durationSec: dur, checkedAt: Date().ISO8601Format())
        } catch {
            return makeQCFailure(type: "ai_tone", summary: "ai_tone error: \(Security.scrubSecrets(error.localizedDescription))", reason: "infra_error", nonReworkableReason: "infra_error", start: start)
        }
    }

    // MARK: - Module Routing, Slot Helpers & Persistence

    private func routeTask(_ task: FactoryTask, freeSlots: Int, checkApi: Bool) async -> (String, String) {
        if task.slotMode == "git" || task.slotMode == "pack" || task.sourceRepo != nil || task.folder != nil {
            return ("desktop", "local_workspace_requires_desktop")
        }
        if task.engine == "desktop" { return ("desktop", "explicit_desktop") }
        var routeArgs: [String: JSONValue] = [
            "action": .string("route"), "engine": .string(task.engine),
            "slot_mode": .string(task.slotMode), "free_slots": .int(max(0, freeSlots)),
        ]
        if !checkApi && task.engine == "auto" { routeArgs["api_authenticated"] = .bool(false) }
        if let cmd = task.command { routeArgs["command"] = .string(cmd) }
        let out = await apiModule.execute(args: routeArgs)
        guard !out.isError, out.payload["ok"]?.boolValue != false else { return ("desktop", "route_fallback_desktop") }
        let chosen = (out.payload["engine"]?.stringValue ?? out.payload["selected_engine"]?.stringValue ?? "desktop").lowercased()
        let reason = out.payload["reason"]?.stringValue ?? "api_module_route"
        if chosen == "api" {
            if out.payload["ready"]?.boolValue == false && task.engine == "auto" { return ("desktop", "api_not_ready_fallback_desktop") }
            return ("api", reason)
        }
        return ("desktop", reason)
    }

    private func callSlotStatus(slotsRoot: URL?) async -> ToolCallOutcome {
        var args: [String: JSONValue] = ["action": .string("status")]
        if let slotsRoot { args["slots_root"] = .string(slotsRoot.path) }
        return await slotModule.execute(args: args)
    }

    private func bindSlot(leaseOrSlot: String, jobId: String, convId: String, taskId: String, slotsRoot: URL?) async -> ToolCallOutcome {
        var args: [String: JSONValue] = [
            "action": .string("bind"), "slot": .string(leaseOrSlot),
            "job_id": .string(jobId), "conv_id": .string(convId), "task_id": .string(taskId),
        ]
        if let slotsRoot { args["slots_root"] = .string(slotsRoot.path) }
        return await slotModule.execute(args: args)
    }

    private func releaseSlot(leaseOrSlot: String, force: Bool, deleteBranch: Bool, slotsRoot: URL?) async -> ToolCallOutcome {
        var args: [String: JSONValue] = [
            "action": .string("release"), "slot": .string(leaseOrSlot),
            "force": .bool(force), "delete_branch": .bool(deleteBranch),
        ]
        if let slotsRoot { args["slots_root"] = .string(slotsRoot.path) }
        return await slotModule.execute(args: args)
    }

    private func failAndReleaseTask(_ snapshot: FactoryTask, reason: String, errorCode: String, stateDir: URL, slotsRoot: URL?) async -> FactoryTask {
        let scrubbed = Security.scrubSecrets(reason)
        if let jobId = snapshot.jobId {
            _ = try? await jobStore.applyTurnState(jobId: jobId, state: .failed(reason: scrubbed))
        }
        if let lease = snapshot.leaseId ?? snapshot.slotId, !lease.isEmpty {
            _ = await releaseSlot(leaseOrSlot: lease, force: true, deleteBranch: false, slotsRoot: slotsRoot)
        }
        return await mutateTask(snapshot.taskId, stateDir: stateDir) { t in
            guard !t.status.isTerminal else { return }
            t.status = .failed; t.error = scrubbed; t.errorCode = errorCode
            t.approvalPrompt = nil; t.approvalButtons = []; t.completedAt = Date().ISO8601Format()
        } ?? snapshot
    }

    private func resolveStateDir(args: [String: JSONValue]) throws -> URL {
        if let raw = Self.trimmed(args["state_root"]) {
            return URL(fileURLWithPath: try Security.validateMountFolderPath(raw), isDirectory: true)
        }
        return stateDirOverride ?? GDDPaths.defaultFactoryDirectoryURL
    }

    private func resolveExplicitSlotsRoot(args: [String: JSONValue]) throws -> URL? {
        if let raw = Self.trimmed(args["slots_root"]) {
            return URL(fileURLWithPath: try Security.validateMountFolderPath(raw), isDirectory: true)
        }
        return slotsRootOverride
    }

    private func withStateLock<T: Sendable>(stateDir: URL, _ body: @Sendable () async throws -> T) async throws -> T {
        try await GDDPaths.withAdvisoryFileLock(at: stateDir.appendingPathComponent("factory.lock"), timeoutSeconds: 30.0, body)
    }

    private func mutateTask(_ taskId: String, stateDir: URL, _ mutator: @Sendable (inout FactoryTask) -> Void) async -> FactoryTask? {
        try? await withStateLock(stateDir: stateDir) {
            var state = self.loadStateUnlocked(stateDir: stateDir)
            guard let idx = state.tasks.firstIndex(where: { $0.taskId == taskId }) else { return nil }
            mutator(&state.tasks[idx])
            state.tasks[idx].updatedAt = Date().ISO8601Format()
            try Self.saveStateUnlocked(state, stateDir: stateDir)
            return state.tasks[idx]
        }
    }

    private func resolveActiveProfile(for factoryStateDir: URL) -> RoutingProfile {
        if let explicit = profileStateDirOverride {
            return ProfileStore.load(stateDir: explicit)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: ProfileStore.profileFileURL(stateDir: factoryStateDir).path) {
            return ProfileStore.load(stateDir: factoryStateDir)
        }
        let parent = factoryStateDir.deletingLastPathComponent()
        if factoryStateDir.lastPathComponent == "factory",
           fm.fileExists(atPath: ProfileStore.profileFileURL(stateDir: parent).path) {
            return ProfileStore.load(stateDir: parent)
        }
        if stateDirOverride == nil {
            return ProfileStore.load(stateDir: nil)
        }
        return ProfileStore.load(stateDir: factoryStateDir)
    }

    private func loadStateUnlocked(stateDir: URL) -> FactoryState {
        let url = stateDir.appendingPathComponent("factory_state.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url),
              var state = try? JSONDecoder().decode(FactoryState.self, from: data) else {
            let defaultProfile = resolveActiveProfile(for: stateDir)
            return FactoryState(config: FactoryConfig.defaultConfig(for: defaultProfile))
        }
        state.config.clamp()
        return state
    }

    private static func saveStateUnlocked(_ state: FactoryState, stateDir: URL) throws {
        var s = state; s.config.clamp(); s.updatedAt = Date().ISO8601Format()
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try GDDPaths.atomicWritePrivate(try enc.encode(s), to: stateDir.appendingPathComponent("factory_state.json"))
    }

    private static func tryAcquireNonBlockingLock(at url: URL) throws -> Int32? {
        try GDDPaths.ensurePrivateDirectory(url.deletingLastPathComponent())
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        _ = Darwin.fchmod(fd, 0o600)
        if gddFactoryFlock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        let code = errno; _ = Darwin.close(fd)
        if code == EWOULDBLOCK || code == EAGAIN || code == EINTR { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func releaseFileLock(fd: Int32) { _ = gddFactoryFlock(fd, LOCK_UN); _ = Darwin.close(fd) }

    // MARK: - Validation & Helpers

    private func validateConfigUpdateArgs(_ args: [String: JSONValue]) throws {
        if let v = args["concurrency"], v != .null, v.intValue == nil { throw FactoryError.invalidInput("'concurrency' must be an integer.") }
        if let v = args["max_rework"], v != .null, v.intValue == nil { throw FactoryError.invalidInput("'max_rework' must be an integer.") }
        for k in ["stagger_sec", "desktop_wait_slice_sec", "qc_timeout_sec", "api_timeout_sec"] {
            if let v = args[k], v != .null, Self.doubleValue(v) == nil { throw FactoryError.invalidInput("'\(k)' must be a finite number.") }
        }
    }

    private static func normalizeEnqueueItem(_ raw: JSONValue, config: FactoryConfig, existingIds: inout Set<String>) throws -> FactoryTask {
        let obj: [String: JSONValue]
        if let s = raw.stringValue { obj = ["prompt": .string(s)] }
        else if let d = raw.objectValue { obj = d }
        else { throw FactoryError.invalidInput("Each task must be an object or prompt string.") }

        guard let prompt = trimmed(obj["prompt"]) else { throw FactoryError.invalidInput("Enqueued task requires non-empty 'prompt'.") }
        let taskId: String
        if let rawTid = trimmed(obj["task_id"]) {
            guard isValidTaskId(rawTid) else { throw FactoryError.invalidInput("Invalid task_id '\(rawTid)'.") }
            guard !existingIds.contains(rawTid) else { throw FactoryError.invalidInput("Duplicate task_id '\(rawTid)'.") }
            taskId = rawTid
        } else {
            var cand = ""; repeat { cand = "ftask-\(UUID().uuidString.prefix(8).lowercased())" } while existingIds.contains(cand)
            taskId = cand
        }
        existingIds.insert(taskId)

        let engine = (trimmed(obj["engine"]) ?? "auto").lowercased()
        guard validEngines.contains(engine) else { throw FactoryError.invalidInput("Invalid engine '\(engine)'.") }

        let sourceRepo = try trimmed(obj["source_repo"]).map { try Security.validateMountFolderPath($0) }
        let folder = try trimmed(obj["folder"]).map { try Security.validateMountFolderPath($0) }
        let outputFile = try trimmed(obj["output_file"]).map { try Security.validateOutputPath($0) }

        var inputFiles: [String] = []
        if let rawIn = obj["input_files"], rawIn != .null {
            guard let arr = rawIn.arrayValue else { throw FactoryError.invalidInput("'input_files' must be an array.") }
            for item in arr {
                guard let p = item.stringValue else { throw FactoryError.invalidInput("'input_files' items must be strings.") }
                inputFiles.append(try Security.validateInputFile(p))
            }
        }
        var expectedOutputs: [String] = []
        if let rawExp = obj["expected_outputs"], rawExp != .null {
            guard let arr = rawExp.arrayValue else { throw FactoryError.invalidInput("'expected_outputs' must be an array.") }
            expectedOutputs = arr.compactMap { trimmed($0) }
        }

        let slotMode: String
        if let rawMode = trimmed(obj["slot_mode"])?.lowercased() {
            guard validSlotModes.contains(rawMode) else { throw FactoryError.invalidInput("Invalid slot_mode '\(rawMode)'.") }
            slotMode = rawMode
        } else {
            slotMode = sourceRepo != nil ? "git" : (!expectedOutputs.isEmpty ? "pack" : "none")
        }

        let gitStrategy = (trimmed(obj["git_strategy"]) ?? "clone").lowercased()
        guard gitStrategy == "clone" || gitStrategy == "worktree" else { throw FactoryError.invalidInput("Invalid git_strategy '\(gitStrategy)'.") }

        let preferredSlot = trimmed(obj["preferred_slot"]) ?? trimmed(obj["slot"])
        if let ps = preferredSlot, !isValidSlotId(ps) { throw FactoryError.invalidInput("Invalid preferred slot '\(ps)'.") }
        let baseRef = trimmed(obj["base_ref"])
        if let br = baseRef, !Security.isValidGitRef(br) { throw FactoryError.invalidInput("Invalid base_ref '\(br)'.") }
        let branch = trimmed(obj["branch"])
        if let b = branch, b.lowercased() == "main" || b.lowercased() == "master" || !Security.isValidGitRef(b) {
            throw FactoryError.invalidInput("Invalid or protected branch '\(b)'.")
        }

        let qcSpec = try parseQCSpec(obj["qc"])
        let maxRework: Int
        if let rawMR = obj["max_rework"], rawMR != .null {
            guard let mr = rawMR.intValue else { throw FactoryError.invalidInput("'max_rework' must be an integer.") }
            maxRework = min(3, max(0, mr))
        } else { maxRework = config.maxRework }

        let now = Date().ISO8601Format()
        return FactoryTask(
            taskId: taskId, title: trimmed(obj["title"]) ?? taskId, prompt: prompt,
            engine: engine, selectedEngine: nil, engineReason: nil,
            model: trimmed(obj["model"]), level: trimmed(obj["level"]), agent: trimmed(obj["agent"]),
            command: trimmed(obj["command"]), system: obj["system"]?.stringValue,
            slotMode: slotMode, preferredSlot: preferredSlot, sourceRepo: sourceRepo, gitStrategy: gitStrategy,
            baseRef: baseRef, branch: branch, folder: folder, inputFiles: inputFiles, expectedOutputs: expectedOutputs,
            outputFile: outputFile, savedTo: nil, qc: qcSpec, maxRework: maxRework, reworkCount: 0, status: .queued,
            slotId: nil, leaseId: nil, slotPath: nil, workDir: nil, jobId: nil, convId: nil, interactionId: nil,
            approvalPrompt: nil, approvalButtons: [], pollTransientErrors: 0, lastTransientError: nil, note: nil,
            lastResponseMarkdown: nil, qcResult: nil, qcWarning: false, harvestSummary: nil, error: nil, errorCode: nil,
            createdAt: now, startedAt: nil, updatedAt: now, completedAt: nil
        )
    }

    private static func parseQCSpec(_ raw: JSONValue?) throws -> FactoryQCSpec {
        guard let raw, raw != .null else { return FactoryQCSpec(type: "none") }
        if let s = raw.stringValue {
            let norm = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let t = norm.isEmpty ? "none" : norm
            guard validQCTypes.contains(t) else { throw FactoryError.invalidInput("Unsupported QC type '\(s)'.") }
            return FactoryQCSpec(type: t)
        }
        guard let obj = raw.objectValue else { throw FactoryError.invalidInput("'qc' must be a string or object.") }
        let qType = (trimmed(obj["type"]) ?? "none").lowercased()
        guard validQCTypes.contains(qType) else { throw FactoryError.invalidInput("Unsupported QC type '\(qType)'.") }
        var cmdArray: [String]? = nil, shellCmd: String? = nil
        let rawCmd = obj["cmd"] ?? obj["command"]
        if let arr = rawCmd?.arrayValue { let parts = arr.compactMap(\.stringValue).filter { !$0.isEmpty }; if !parts.isEmpty { cmdArray = parts } }
        else if let s = trimmed(rawCmd) { shellCmd = s }
        let tf = trimmed(obj["target_file"])
        if let tf, Security.isSensitivePath(tf) { throw SecurityError.sensitivePathBlocked(URL(fileURLWithPath: tf).lastPathComponent) }
        return FactoryQCSpec(
            type: qType, command: cmdArray, shellCommand: shellCmd, targetFile: tf, detectPy: trimmed(obj["detect_py"]),
            timeoutSec: doubleValue(obj["timeout_sec"]).map { min(600.0, max(1.0, $0)) },
            maxAHits: max(0, obj["max_a_hits"]?.intValue ?? 3), maxBHits: max(0, obj["max_b_hits"]?.intValue ?? 5)
        )
    }

    private static func countsJSON(for tasks: [FactoryTask]) -> JSONValue {
        var q = 0, r = 0, a = 0, d = 0, f = 0, c = 0
        for t in tasks {
            switch t.status {
            case .queued: q += 1; case .running: r += 1; case .needsApproval: a += 1
            case .done: d += 1; case .failed: f += 1; case .cancelled: c += 1
            }
        }
        return .object([
            "total": .int(tasks.count), "queued": .int(q), "running": .int(r), "needs_approval": .int(a),
            "done": .int(d), "failed": .int(f), "cancelled": .int(c), "in_flight": .int(r + a),
        ])
    }

    private static func extractAvailableSlotCount(from payload: JSONValue) -> Int {
        let expired = payload["expired"]?.intValue ?? payload["summary"]?["expired"]?.intValue ?? 0
        if let idle = payload["idle"]?.intValue { return max(0, idle + expired) }
        if let idle = payload["summary"]?["idle"]?.intValue { return max(0, idle + expired) }
        if let slots = payload["slots"]?.arrayValue {
            return slots.filter { ["idle", "expired"].contains(($0["state"]?.stringValue ?? $0["status"]?.stringValue ?? "").lowercased()) }.count
        }
        return 4
    }

    private static func classifyPollError(_ error: Error) -> (Bool, String) {
        if let d = error as? DriverError { return (d.isRecoverableTransient, d.errorCode) }
        let up = error.localizedDescription.uppercased()
        if up.contains("PERM_DENIED") || up.contains("NOT_IMPLEMENTED") || up.contains("FOLDER_NOT_AUTHORIZED") {
            return (false, "desktop_poll_failed")
        }
        let markers = ["WINDOW_NOT_FOUND", "WINDOW_LOST", "TIMED OUT", "TIMEOUT", "APP_UNRESPONSIVE", "-25204", "STALE_REF", "SNAPSHOT_NOT_FOUND"]
        return markers.contains(where: up.contains) ? (true, "WINDOW_NOT_FOUND") : (false, "desktop_poll_failed")
    }

    private static func isNonReworkable(_ qc: FactoryQCResult) -> Bool {
        if let nr = qc.nonReworkableReason, !nr.isEmpty { return true }
        return qc.reason.map { nonReworkableReasons.contains($0) } ?? false
    }

    private static func isBusySlotError(_ msg: String) -> Bool {
        let l = msg.lowercased()
        return l.contains("no idle slot") || l.contains("all slots") || l.contains("busy") || msg.contains("已占用")
    }

    private static func resolveDesktopModel(_ raw: String) -> String {
        Presets.normalizeModel(raw) ?? raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func detectDefaultTestCommand(in workDir: URL) -> [String]? {
        let fm = FileManager.default
        if fm.fileExists(atPath: workDir.appendingPathComponent("Package.swift").path) { return ["swift", "test"] }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: workDir.appendingPathComponent("tests").path, isDirectory: &isDir), isDir.boolValue {
            return ["python3", "-B", "-m", "unittest", "discover", "-s", "tests", "-v"]
        }
        if let d = try? Data(contentsOf: workDir.appendingPathComponent("package.json")),
           let pkg = try? JSONDecoder().decode(JSONValue.self, from: d), pkg["scripts"]?["test"]?.stringValue != nil {
            return ["npm", "test"]
        }
        return nil
    }

    private static func discoverHTMLFiles(for task: FactoryTask) -> ([URL], String?) {
        let fm = FileManager.default
        if let raw = task.qc.targetFile, !raw.isEmpty {
            if Security.isSensitivePath(raw) { return ([], "Refusing sensitive html_check target_file.") }
            let url = (raw.hasPrefix("/") || raw.hasPrefix("~"))
                ? URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath)
                : URL(fileURLWithPath: task.workDir ?? task.slotPath ?? task.folder ?? ".", isDirectory: true).appendingPathComponent(raw)
            if Security.isSymlink(url.path) { return ([], "Refusing symlink html_check target_file.") }
            return (fm.fileExists(atPath: url.path) ? [url] : [], nil)
        }
        var found: [URL] = []
        for cand in [task.savedTo, task.outputFile].compactMap({ $0 }) where (cand.lowercased().hasSuffix(".html") || cand.lowercased().hasSuffix(".htm")) {
            if !Security.isSymlink(cand), !Security.isSensitivePath(cand), fm.fileExists(atPath: cand) { found.append(URL(fileURLWithPath: cand)) }
        }
        if !found.isEmpty { return (found, nil) }
        if let wd = task.workDir ?? task.slotPath ?? task.folder {
            let out = URL(fileURLWithPath: wd, isDirectory: true).appendingPathComponent("outputs", isDirectory: true)
            let root = fm.fileExists(atPath: out.path) ? out : URL(fileURLWithPath: wd, isDirectory: true)
            if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                found = entries.filter {
                    let l = $0.lastPathComponent.lowercased()
                    return (l.hasSuffix(".html") || l.hasSuffix(".htm")) && !Security.isSymlink($0.path) && !Security.isSensitivePath($0.path)
                }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            }
        }
        return (found, nil)
    }

    private static func validateHTMLContent(_ html: String, label: String) -> [String] {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ["\(label): HTML file is empty."] }
        var issues: [String] = []
        let lower = stripRangePairs(in: html, open: "<!--", close: "-->").lowercased()
        if !lower.contains("<!doctype") { issues.append("\(label): missing <!DOCTYPE html> declaration.") }
        if !lower.contains("<html") || !lower.contains("</html>") { issues.append("\(label): missing <html>...</html> root tags.") }
        for rawTag in ["script", "style"] {
            let (o, c) = countTagBalance(in: lower, tag: rawTag)
            if o != c { issues.append("\(label): unbalanced <\(rawTag)> tags (open=\(o), close=\(c)).") }
        }
        let structural = stripBlockElements(in: stripBlockElements(in: lower, tag: "style"), tag: "script")
        for coreTag in ["html", "head", "body"] {
            let (o, c) = countTagBalance(in: structural, tag: coreTag)
            if o != c { issues.append("\(label): unbalanced <\(coreTag)> tags (open=\(o), close=\(c)).") }
        }
        if lower.contains("file://") {
            issues.append("\(label): contains unescaped file:// URL; use http://127.0.0.1:18890 preview or relative path.")
        }
        return issues
    }

    private static func stripRangePairs(in text: String, open: String, close: String) -> String {
        var out = "", idx = text.startIndex
        while let o = text.range(of: open, range: idx..<text.endIndex) {
            out.append(contentsOf: text[idx..<o.lowerBound])
            idx = text.range(of: close, range: o.upperBound..<text.endIndex)?.upperBound ?? text.endIndex
        }
        if idx < text.endIndex { out.append(contentsOf: text[idx..<text.endIndex]) }
        return out
    }

    private static func stripBlockElements(in lower: String, tag: String) -> String {
        var out = "", cur = lower.startIndex
        let openTok = "<\(tag)", closeTok = "</\(tag)"
        while let s = lower.range(of: openTok, range: cur..<lower.endIndex) {
            guard s.upperBound == lower.endIndex || isTagBoundary(lower[s.upperBound]),
                  let end = lower[s.upperBound...].firstIndex(of: ">") else {
                out.append(contentsOf: lower[cur..<s.upperBound]); cur = s.upperBound; continue
            }
            if lower[s.lowerBound...end].hasSuffix("/>") { out.append(contentsOf: lower[cur...end]); cur = lower.index(after: end); continue }
            out.append(contentsOf: lower[cur..<s.lowerBound])
            if let cs = lower.range(of: closeTok, range: lower.index(after: end)..<lower.endIndex),
               let ce = lower[cs.upperBound...].firstIndex(of: ">") { cur = lower.index(after: ce) }
            else { cur = lower.index(after: end) }
        }
        if cur < lower.endIndex { out.append(contentsOf: lower[cur..<lower.endIndex]) }
        return out
    }

    private static func countTagBalance(in lower: String, tag: String) -> (Int, Int) {
        var opens = 0, closes = 0, cur = lower.startIndex
        while let r = lower.range(of: "<\(tag)", range: cur..<lower.endIndex) {
            if r.upperBound < lower.endIndex, isTagBoundary(lower[r.upperBound]), let end = lower[r.upperBound...].firstIndex(of: ">") {
                if !lower[r.lowerBound...end].hasSuffix("/>") { opens += 1 }
                cur = lower.index(after: end)
            } else { cur = r.upperBound }
        }
        cur = lower.startIndex
        while let r = lower.range(of: "</\(tag)", range: cur..<lower.endIndex) {
            if r.upperBound < lower.endIndex, isTagBoundary(lower[r.upperBound]), let end = lower[r.upperBound...].firstIndex(of: ">") {
                closes += 1; cur = lower.index(after: end)
            } else { cur = r.upperBound }
        }
        return (opens, closes)
    }

    private static func isTagBoundary(_ ch: Character) -> Bool { ch == ">" || ch == "/" || ch.isWhitespace }

    private static func resolveAIToneScript(spec: FactoryQCSpec) -> String? {
        let fm = FileManager.default
        if let explicit = spec.detectPy, !explicit.isEmpty {
            let p = NSString(string: explicit).expandingTildeInPath
            return fm.fileExists(atPath: p) ? p : nil
        }
        if let envPath = ProcessInfo.processInfo.environment["LIEFLAT_DETECT_PY"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envPath.isEmpty {
            let p = NSString(string: envPath).expandingTildeInPath
            return fm.fileExists(atPath: p) ? p : nil
        }
        let home = fm.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".gemini/config/skills/lieflat-less-ai-tone/scripts/detect.py").path,
            home.appendingPathComponent(".agents/skills/lieflat-less-ai-tone/scripts/detect.py").path,
        ].first { fm.fileExists(atPath: $0) }
    }

    private static func discoverAIToneTarget(for task: FactoryTask) -> (String?, URL?) {
        let fm = FileManager.default
        if let tf = task.qc.targetFile, !tf.isEmpty {
            let p = NSString(string: tf).expandingTildeInPath
            if !Security.isSymlink(p), !Security.isSensitivePath(p), fm.fileExists(atPath: p) { return (p, nil) }
        }
        for cand in [task.savedTo, task.outputFile].compactMap({ $0 }) where cand.lowercased().hasSuffix(".md") || cand.lowercased().hasSuffix(".txt") {
            if !Security.isSymlink(cand), fm.fileExists(atPath: cand) { return (cand, nil) }
        }
        if let md = task.lastResponseMarkdown, !md.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-ai-tone-\(UUID().uuidString).md")
            if let data = md.data(using: .utf8), (try? data.write(to: tmp, options: .atomic)) != nil { return (tmp.path, tmp) }
        }
        return (nil, nil)
    }

    private func makeQCFailure(type: String, summary: String, reason: String, nonReworkableReason: String?, command: String? = nil, start: Date) -> FactoryQCResult {
        FactoryQCResult(type: type, passed: false, summary: summary, reason: reason, nonReworkableReason: nonReworkableReason, exitCode: nil, command: command, outputTail: nil, issues: [summary], checkedFiles: [], durationSec: Date().timeIntervalSince(start), checkedAt: Date().ISO8601Format())
    }

    private static func buildReworkPrompt(task: FactoryTask, qcResult: FactoryQCResult, nextRound: Int) -> String {
        var lines = [
            "[Auto-Rework Round \(nextRound)/\(task.maxRework)] Fix only the failed local QC checks below without redoing passing work or introducing secret files:",
            "- QC type: \(qcResult.type)", "- Summary: \(qcResult.summary)",
        ]
        if let cmd = qcResult.command { lines.append("- Command: `\(cmd)` (exit \(qcResult.exitCode.map(String.init) ?? "n/a"))") }
        if !qcResult.issues.isEmpty { lines.append("- Issues:\n" + qcResult.issues.prefix(10).map { "  * \($0)" }.joined(separator: "\n")) }
        if let tail = qcResult.outputTail, !tail.isEmpty { lines.append("- Output tail:\n```text\n\(String(tail.suffix(1800)))\n```") }
        return lines.joined(separator: "\n")
    }

    private static func trimmed(_ val: JSONValue?) -> String? {
        guard let s = val?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func doubleValue(_ val: JSONValue?) -> Double? {
        guard let val else { return nil }
        switch val {
        case .double(let d) where d.isFinite: return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    private static func isValidTaskId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 80, !id.contains(".."), !id.contains("/"), !id.contains("\\"), !id.contains("\0"),
              let first = id.first, first.isASCII && (first.isLetter || first.isNumber) else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
    }

    private static func isValidSlotId(_ slot: String) -> Bool {
        slot.hasPrefix("slot-") && slot.count == 6 && slot.last.map { ("1"..."8").contains($0) } == true
    }
}
