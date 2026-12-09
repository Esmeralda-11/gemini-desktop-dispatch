import Foundation

public struct MCPToolDefinition: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
    }
}

public struct ToolCallOutcome: Sendable, Equatable {
    public var payload: JSONValue
    public var isError: Bool

    public init(payload: JSONValue, isError: Bool = false) {
        self.payload = payload; self.isError = isError
    }

    public static func error(_ message: String, errorCode: String? = nil, recoverable: Bool = false) -> ToolCallOutcome {
        var obj: [String: JSONValue] = [
            "ok": .bool(false),
            "version": .string(Tools.version),
            "error": .string(Security.scrubSecrets(message)),
        ]
        if let errorCode, !errorCode.isEmpty { obj["error_code"] = .string(errorCode) }
        if recoverable { obj["recoverable"] = .bool(true) }
        return ToolCallOutcome(payload: .object(obj), isError: true)
    }

    public static func fromError(_ err: Error) -> ToolCallOutcome {
        if let d = err as? DriverError {
            var message = d.localizedDescription
            if case .unauthorizedFolder = d, !message.contains("slot_mode") {
                message += "\nRemediation: Omit 'folder' and pass slot_mode='git' with source_repo='<repo>' (or slot_mode='pack' with files/repo) to run inside pre-authorized isolated slots."
            }
            return .error(message, errorCode: d.errorCode, recoverable: d.isRecoverableTransient)
        }
        return .error(err.localizedDescription)
    }
}

/// Compact 3-tool MCP surface (`dispatch`, `continue`, `inspect`, schema < 7.5 KB)
/// with 6-slot pool + FIFO auto-queueing (`tasks` 1..12), 2x auto-resume + partial snapshot `resume`, and anti-downgrade guards.
public enum Tools {
    public static let version = "4.1.0"

    public static let definitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "dispatch",
            description: "Unified desktop-first dispatch: routes prompts or 1-12 parallel tasks across macOS Gemini.app (Ask/Task with anti-downgrade guard, File Bus 6-slot isolated git/pack builds with SQLite FIFO auto-queueing, >16KB zero-truncation escalation, 2x auto-resume, and optional Carbon->VerifyGate->Neon blind review) or official Gemini API for multimedia.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "prompt": .object(["type": .string("string"), "description": .string("Prompt text or @g/@g2 command.")]),
                    "tasks": .object(["type": .string("array"), "minItems": .int(1), "maxItems": .int(12), "description": .string("1-12 parallel prompts or {prompt} objects (6-slot fan-out; overflow auto-queued in SQLite WAL).")]),
                    "intent": .object(["type": .string("string"), "enum": .array(["auto", "quick", "deep", "brainstorm", "review", "build"].map(JSONValue.string)), "description": .string("Semantic intent (default auto).")]),
                    "parallel": .object(["type": .string("boolean"), "description": .string("Force or disable multi-perspective parallel tracks.")]),
                    "mode": .object(["type": .string("string"), "enum": .array(["ask", "task"].map(JSONValue.string)), "description": .string("Gemini.app mode: ask or task.")]),
                    "model": .object(["type": .string("string"), "description": .string("Model override (leave empty to honor active profile).")]),
                    "level": .object(["type": .string("string"), "description": .string("Ask thinking level: low | medium | high (always skipped in Task mode).")]),
                    "folder": .object(["type": .string("string"), "description": .string("Leave empty for daily work! Pass slot_mode ('git'|'pack') + source_repo/repo/files to use isolated slots; never pass unauthorized project dirs here.")]),
                    "source_repo": .object(["type": .string("string"), "description": .string("Local git repo for isolated 6-slot clone branch.")]),
                    "slot_mode": .object(["type": .string("string"), "enum": .array(["git", "pack", "none"].map(JSONValue.string)), "description": .string("Isolated slot mode: git | pack | none.")]),
                    "engine": .object(["type": .string("string"), "enum": .array(["auto", "desktop", "api"].map(JSONValue.string)), "description": .string("Engine (default auto = desktop_first).")]),
                    "verify": .object(["type": .string("string"), "enum": .array(["none", "auto", "build", "test", "html_check"].map(JSONValue.string)), "description": .string("Closed-set host verification profile (replaces freeform commands).")]),
                    "review_gate": .object(["type": .string("boolean"), "description": .string("Dispatch an independent Neon High blind-review run after verification and return its review_run_id.")]),
                    "detach": .object(["type": .string("boolean"), "description": .string("Run detached in background without waiting.")]),
                    "files": .object(["type": .string("array"), "description": .string("Context file paths or {path, start_line?, end_line?} objects.")]),
                    "repo": .object(["type": .string("string"), "description": .string("Local repo path (auto-escalates >16KB into zero-truncation File Bus slot).")]),
                    "diff": .object(["description": .string("Git diff: true/'working', 'staged', or ref/range.")]),
                    "output_file": .object(["type": .string("string"), "description": .string("Explicit output path to write final result atomically (persisted across wait calls).")]),
                    "session_id": .object(["type": .string("string"), "description": .string("Optional host conversation ID (auto-bound if omitted).")]),
                    "wait_seconds": .object(["type": .string("integer"), "minimum": .int(15), "maximum": .int(1500), "description": .string("Event-driven wait timeout (15..1500s, default 100).")]),
                ]),
            ])
        ),
        MCPToolDefinition(
            name: "continue",
            description: "Continue active/queued/interrupted runs: single or batch wait (job_id / job_ids, wait_mode all|any, auto-drains FIFO queue), follow-up reply, exact human-approved button click, resume from partial snapshot, harvest, or cancel.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "action": .object(["type": .string("string"), "enum": .array(["wait", "reply", "approve", "tick", "harvest", "cancel", "resume"].map(JSONValue.string)), "description": .string("Inferred automatically if omitted ('resume' restores partial_snapshot_path into an idle slot).")]),
                    "job_id": .object(["type": .string("string"), "description": .string("Single job/run ID.")]),
                    "job_ids": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Batch job/run IDs for parallel event-driven wait.")]),
                    "wait_mode": .object(["type": .string("string"), "enum": .array(["all", "any"].map(JSONValue.string)), "description": .string("Batch wait wakeup mode: all (default) or any.")]),
                    "conversation_id": .object(["type": .string("string"), "description": .string("Conversation ID to continue.")]),
                    "task_id": .object(["type": .string("string"), "description": .string("Alias for job_id.")]),
                    "prompt": .object(["type": .string("string"), "description": .string("Follow-up or resume instruction text.")]),
                    "approve_button": .object(["type": .string("string"), "description": .string("Exact approval button label confirmed by human.")]),
                    "files": .object(["type": .string("array"), "description": .string("Context files for follow-up.")]),
                    "repo": .object(["type": .string("string"), "description": .string("Local repo path for follow-up.")]),
                    "diff": .object(["description": .string("Git diff selector for follow-up.")]),
                    "output_file": .object(["type": .string("string"), "description": .string("Explicit output file path.")]),
                    "wait_seconds": .object(["type": .string("integer"), "minimum": .int(15), "maximum": .int(1500), "description": .string("Wait timeout (15..1500s, default 100; pass 1500 for single-call multi-slot wait).")]),
                ]),
            ])
        ),
        MCPToolDefinition(
            name: "inspect",
            description: "Fast SQLite WAL summary (survives restarts, hoists needs_approval & queued_tasks, reaps stale Ask runs), Gemini.app doctor diagnostics, 6-slot pool actions, API status, and routing profile configuration (balanced | power | fast).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "scope": .object(["type": .string("string"), "enum": .array(["summary", "doctor", "slots", "factory", "api", "profile"].map(JSONValue.string)), "description": .string("Inspection scope (default summary).")]),
                    "include_models": .object(["type": .string("boolean"), "description": .string("Include discovered models/levels in doctor (cached 600s).")]),
                    "list_folders": .object(["type": .string("boolean"), "description": .string("Read authorized folders zero-UI from Gemini.app bookmarks.")]),
                    "set_profile": .object(["type": .string("string"), "enum": .array(["balanced", "power", "fast"].map(JSONValue.string)), "description": .string("Atomically update persistent routing profile.")]),
                    "slot_action": .object(["type": .string("string"), "enum": .array(["init", "status", "release"].map(JSONValue.string)), "description": .string("Slot pool action when scope='slots'.")]),
                    "slot": .object(["type": .string("string"), "description": .string("Slot ID (slot-1..slot-6) or lease_id.")]),
                ]),
            ])
        ),
    ]
}

/// Unified ToolExecutor routing `dispatch`, `continue`, `inspect` (plus backward-compatible aliases)
/// into `ExecutionPipeline` and `LedgerStore`.
public struct ToolExecutor: Sendable {
    public let pipeline: ExecutionPipeline
    public let profileStateDir: URL?
    public let daemonClient: DaemonClient?
    public let environmentProvider: @Sendable () -> [String: String]
    public let defaultIdentity: DaemonClientIdentity?
    public let isInsideDaemon: Bool
    public let isProcessAlive: @Sendable (Int32) -> Bool

    public static func defaultIsProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 {
            return true
        }
        return Darwin.errno == EPERM
    }

    private init(
        pipeline: ExecutionPipeline,
        profileStateDir: URL?,
        daemonClient: DaemonClient?,
        environmentProvider: @escaping @Sendable () -> [String: String],
        defaultIdentity: DaemonClientIdentity?,
        isInsideDaemon: Bool,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool
    ) {
        self.pipeline = pipeline
        self.profileStateDir = profileStateDir
        self.daemonClient = daemonClient
        self.environmentProvider = environmentProvider
        self.defaultIdentity = defaultIdentity
        self.isInsideDaemon = isInsideDaemon
        self.isProcessAlive = isProcessAlive
    }

    public init(
        driver: any GeminiDriving,
        uiLock: UILock = UILock.persistent(),
        ledger: LedgerStore? = nil,
        workspace: WorkspaceEngine? = nil,
        apiClient: ApiMediaClient = ApiMediaClient(),
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil,
        profileStateDir: URL? = nil,
        slotsRoot: URL? = nil,
        daemonClient: DaemonClient? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        defaultIdentity: DaemonClientIdentity? = nil,
        isInsideDaemon: Bool = false,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool = ToolExecutor.defaultIsProcessAlive
    ) throws {
        let resolvedLedger: LedgerStore
        if let ledger {
            resolvedLedger = ledger
        } else {
            resolvedLedger = try LedgerStore.persistent(stateDir: profileStateDir)
        }
        let resolvedWS = workspace ?? WorkspaceEngine(
            ledger: resolvedLedger,
            slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL,
            runsRoot: (profileStateDir?.appendingPathComponent("runs", isDirectory: true)) ?? GDDPaths.defaultRunsDirectoryURL
        )
        let resolvedPipeline = ExecutionPipeline(
            driver: driver,
            uiLock: uiLock,
            ledger: resolvedLedger,
            workspace: resolvedWS,
            apiClient: apiClient,
            pollIntervalNanoseconds: pollIntervalNanoseconds,
            deadlineOverrideSeconds: deadlineOverrideSeconds,
            progressHeartbeatSeconds: progressHeartbeatSeconds
        )
        self.init(
            pipeline: resolvedPipeline,
            profileStateDir: profileStateDir,
            daemonClient: daemonClient,
            environmentProvider: environmentProvider,
            defaultIdentity: defaultIdentity,
            isInsideDaemon: isInsideDaemon,
            isProcessAlive: isProcessAlive
        )
    }

    /// Returns a copy bound inside `GDDEngine` (`isInsideDaemon == true`) so daemon RPC execution never re-proxies over `gdd.sock`.
    public func asDaemonInternalExecutor() -> ToolExecutor {
        ToolExecutor(
            pipeline: pipeline,
            profileStateDir: profileStateDir,
            daemonClient: nil,
            environmentProvider: environmentProvider,
            defaultIdentity: defaultIdentity,
            isInsideDaemon: true,
            isProcessAlive: isProcessAlive
        )
    }

    public func execute(
        name: String,
        arguments: JSONValue,
        boundIdentity: DaemonClientIdentity? = nil
    ) async -> ToolCallOutcome {
        if arguments.containsNulDeep {
            return .error("Security error: arguments contain an illegal NUL byte.")
        }
        guard case .object(let args) = arguments else {
            return .error("Tool arguments must be a JSON object.")
        }

        // Security P0 redline: reject arbitrary executable/command injection on ALL tool paths!
        for forbidden in ["bin_path", "shell_command", "detect_py"] {
            if args[forbidden] != nil && args[forbidden] != .null {
                return .error("Security redline: parameter '\(forbidden)' is forbidden on MCP surface.", errorCode: "security_blocked")
            }
        }
        if let pass = args["args"]?.objectValue {
            for forbidden in ["bin_path", "shell_command", "detect_py"] where pass[forbidden] != nil && pass[forbidden] != .null {
                return .error("Security redline: nested parameter '\(forbidden)' is forbidden on MCP surface.", errorCode: "security_blocked")
            }
        }

        let env = environmentProvider()
        if !isInsideDaemon && GDDDaemonProxy.isEnabled(environment: env) {
            let activeIdentity = boundIdentity ?? defaultIdentity ?? DaemonClientIdentity.resolved(environment: env)
            let client = (daemonClient ?? DaemonClient(stateDir: profileStateDir, identity: activeIdentity))
                .withIdentity(activeIdentity)
            return await client.executeTool(name: name, arguments: arguments)
        }

        let effectiveIdentity = boundIdentity ?? defaultIdentity

        switch name {
        case "dispatch", "gemini_desktop_batch", "ask":
            return await handleDispatch(args: args, boundIdentity: effectiveIdentity)
        case "continue", "gemini_desktop_wait", "wait", "gemini_desktop_followup", "reply":
            return await handleContinue(args: args, legacyTool: name, boundIdentity: effectiveIdentity)
        case "inspect", "gemini_desktop_doctor", "status":
            return await handleInspect(args: args, legacyTool: name, boundIdentity: effectiveIdentity)
        case "gemini_desktop_slot":
            var mapped = args; mapped["scope"] = .string("slots")
            if let act = args["action"]?.stringValue { mapped["slot_action"] = .string(act) }
            return await handleInspect(args: mapped, legacyTool: name, boundIdentity: effectiveIdentity)
        case "gemini_desktop_factory":
            let act = (args["action"]?.stringValue ?? "status").lowercased()
            if act == "enqueue" { return await handleDispatch(args: args, boundIdentity: effectiveIdentity) }
            if act == "tick" || act == "cancel" || act == "resume" {
                var c = args; c["action"] = .string(act)
                return await handleContinue(args: c, legacyTool: name, boundIdentity: effectiveIdentity)
            }
            var m = args; m["scope"] = .string("factory")
            return await handleInspect(args: m, legacyTool: name, boundIdentity: effectiveIdentity)
        case "gemini_api_run":
            let act = (args["action"]?.stringValue ?? "status").lowercased()
            if act == "run" {
                var d = args; d["engine"] = .string("api")
                return await handleDispatch(args: d, boundIdentity: effectiveIdentity)
            }
            return await handleInspect(args: ["scope": .string("api")], legacyTool: name, boundIdentity: effectiveIdentity)
        default:
            return .error("Unknown tool '\(name)'. Available tools: dispatch, continue, inspect.")
        }
    }

    private func resolveScopedSessionId(for identity: DaemonClientIdentity?) -> String? {
        guard let identity, !identity.isGlobalAdminScope else { return nil }
        let clean = identity.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if identity.isSyntheticSession {
            return pipeline.ledger.latestActiveHumanConversationId(withinSeconds: 1800) ?? clean
        }
        return clean
    }

    private func canAccessRun(
        _ run: RunRecord,
        scopedSessionId: String?,
        callerIdentity: DaemonClientIdentity?,
        allowExitedSameClientTakeover: Bool
    ) -> Bool {
        guard let scopedSessionId else { return true }
        if run.sessionId == scopedSessionId {
            return true
        }
        if let callerIdentity, callerIdentity.isSyntheticSession {
            let rawSession = callerIdentity.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawSession.isEmpty && run.sessionId == rawSession {
                return true
            }
            if let callerPID = callerIdentity.clientPID,
               callerPID > 0,
               run.ownerClientPID == callerPID,
               run.ownerClientKind == callerIdentity.clientKind.rawValue {
                return true
            }
        }
        let isUnfinishedOrUnharvested = !run.status.isTerminal
            || (run.strategy.usesSlot && !run.harvested)
            || run.backgroundCompleted
        if allowExitedSameClientTakeover,
           let callerIdentity,
           callerIdentity.clientKind != .cli,
           let ownerKind = run.ownerClientKind,
           ownerKind == callerIdentity.clientKind.rawValue,
           let ownerPID = run.ownerClientPID,
           ownerPID > 0,
           !isProcessAlive(ownerPID),
           isUnfinishedOrUnharvested {
            return true
        }
        return false
    }

    private func validateRunOwnership(
        _ run: RunRecord,
        scopedSessionId: String?,
        callerIdentity: DaemonClientIdentity?,
        allowExitedSameClientTakeover: Bool
    ) -> ToolCallOutcome? {
        if canAccessRun(
            run,
            scopedSessionId: scopedSessionId,
            callerIdentity: callerIdentity,
            allowExitedSameClientTakeover: allowExitedSameClientTakeover
        ) {
            return nil
        }
        return .error(
            "Session namespace isolation: job '\(run.runId)' belongs to another client session.",
            errorCode: GDDEngine.sessionMismatchErrorCode
        )
    }

    // MARK: - Tool 1: dispatch

    private func handleDispatch(args: [String: JSONValue], boundIdentity: DaemonClientIdentity?) async -> ToolCallOutcome {
        do {
            let rawPrompt = trim(args["prompt"])
            let rawTasks = args["tasks"]?.arrayValue
            let intentStr = trim(args["intent"]) ?? trim(args["preset"]).map { mapLegacyPreset($0) }
            let requestedIntent: DispatchIntent
            if let intentStr {
                guard let parsed = DispatchIntent.parse(intentStr) else {
                    return .error("Invalid intent '\(intentStr)'. Expected: auto, quick, deep, brainstorm, review, or build.")
                }
                requestedIntent = parsed
            } else {
                requestedIntent = .auto
            }

            let explicitMode = try parseMode(args["mode"])
            let explicitModelRaw = trim(args["model"])
            let explicitLevelRaw = trim(args["level"])
            let folder = try (trim(args["folder"]) ?? trim(args["workspace_dir"])).map { try Security.validateMountFolderPath($0) }
            if explicitMode == .ask && folder != nil {
                return .error("Parameter 'folder' can only be used in 'task' mode.")
            }
            let sourceRepo = try trim(args["source_repo"]).map { try Security.validateMountFolderPath($0) }
            let repoDir = try (trim(args["repo"]) ?? trim(args["repo_dir"])).map { try Security.validateMountFolderPath($0) }
            let slotMode = trim(args["slot_mode"])?.lowercased()
            if let slotMode, !["git", "pack", "none"].contains(slotMode) {
                return .error("Invalid slot_mode '\(slotMode)'. Expected: git, pack, or none.")
            }
            let engine = (trim(args["engine"]) ?? "auto").lowercased()
            guard ["auto", "desktop", "api"].contains(engine) else {
                return .error("Invalid engine '\(engine)'. Expected: auto, desktop, or api.")
            }
            let verifyProfile = try VerifyProfile.parse(args["verify"] ?? args["qc"])
            let reviewGate = args["review_gate"]?.boolValue ?? false
            let detach = args["detach"]?.boolValue ?? (args["no_wait"]?.boolValue ?? false)
            let requestedWaitSec = DaemonClient.parseRequestedWaitSeconds(from: .object(args))
            let outputFile = try trim(args["output_file"]).map { try Security.validateOutputPath($0) }
            let files = try parseFiles(args["files"] ?? args["context_files"])
            let diff = try parseDiff(args["diff"] ?? args["git_diff"])

            let isSynthetic = boundIdentity?.isSyntheticSession == true
            let explicitStableScope: String? = isSynthetic ? nil : resolveScopedSessionId(for: boundIdentity)
            let requestedSessionArg = trim(args["session_id"]) ?? trim(args["conversation_id"])
            if let explicitStableScope, let requestedSessionArg, requestedSessionArg != explicitStableScope {
                return .error(
                    "Session namespace mismatch: client bound to session '\(explicitStableScope)' cannot dispatch into '\(requestedSessionArg)'.",
                    errorCode: GDDEngine.sessionMismatchErrorCode
                )
            }
            let activeHumanConvId = pipeline.ledger.latestActiveHumanConversationId(withinSeconds: 1800)
            let fallbackSyntheticSession: String? = {
                guard isSynthetic, let sid = boundIdentity?.sessionId.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty else {
                    return nil
                }
                return sid
            }()
            // When bound to a stable host session ID, enforce it strictly; when unbound or using an MCP
            // connection-level synthetic fallback (`mcp-<pid>-<uuid>`), honor explicit `session_id` or
            // `latestActiveHumanConversationId` so `PreInvocation` and `Stop` hooks stay 100% linked.
            let sessionId = explicitStableScope
                ?? requestedSessionArg
                ?? activeHumanConvId
                ?? fallbackSyntheticSession
            let profile = ProfileStore.load(stateDir: profileStateDir)

            var cleanedPrompt = rawPrompt ?? ""
            var effIntent = requestedIntent
            var effModel = explicitModelRaw
            var effLevel = explicitLevelRaw
            var fromBracket = false
            var effDiff = diff
            var stringTasks: [String]? = nil

            if let rawTasks, !rawTasks.isEmpty {
                guard rawTasks.count <= 12 else { return .error("Maximum 12 parallel tasks allowed.") }
                stringTasks = try rawTasks.map { item in
                    if let s = trim(item) { return s }
                    if let o = item.objectValue, let p = trim(o["prompt"]) { return p }
                    throw CommandParseError.invalidInput("Each task must be a non-empty string or object with 'prompt'.")
                }
            } else if let rawPrompt {
                let parsed = try CommandParser.parse(rawPrompt)
                if parsed.isStatusCommand {
                    return await handleInspect(
                        args: ["scope": .string("doctor"), "include_models": .bool(parsed.includeModels)],
                        legacyTool: "inspect",
                        boundIdentity: boundIdentity
                    )
                }
                cleanedPrompt = parsed.cleanedPrompt
                if effIntent == .auto, let ei = parsed.explicitIntent { effIntent = ei }
                if parsed.fromBracketOverride {
                    fromBracket = true
                    if effModel == nil { effModel = parsed.bracketModel }
                    if effLevel == nil { effLevel = parsed.bracketLevel }
                }
                if effDiff == nil { effDiff = parsed.diffSpec }
                if let cmp = parsed.compareTasks { stringTasks = cmp }
            } else {
                return .error("Tool 'dispatch' requires a non-empty 'prompt' or 'tasks' array (1-12 items).")
            }

            // Estimate context size for zero-truncation auto-slot escalation (>16KB)
            let est = WorkspaceEngine.estimateContext(files: files, repoDir: repoDir ?? sourceRepo)
            let authFolders = await pipeline.currentAuthorizedFolders()
            let idleSlots = pipeline.workspace.idleSlotCount(authorizedFolders: authFolders)
            let humanIntent: TurnIntentRecord?
            if let explicitStableScope {
                humanIntent = pipeline.ledger.latestActiveTurnIntent(conversationId: explicitStableScope)
            } else {
                humanIntent = pipeline.ledger.latestActiveTurnIntent(conversationId: sessionId)
            }

            // Exclude tier-cooled models so rate-limited tiers fall back automatically.
            let activeCools = Set(pipeline.ledger.activeCooldowns().keys.map { $0.lowercased() })
            let filteredAvail: [String] = activeCools.isEmpty
                ? []
                : ["carbon", "neon", "hydrogen", "auto"].filter { !activeCools.contains($0) }

            let plan = try RouteCompiler.compile(
                prompt: cleanedPrompt,
                requestedIntent: effIntent,
                profile: profile,
                quotaPolicy: .desktopFirst,
                engine: engine,
                explicitMode: explicitMode,
                explicitModel: effModel,
                explicitLevel: effLevel,
                fromBracketOverride: fromBracket,
                humanTurnIntent: humanIntent,
                parallel: args["parallel"]?.boolValue,
                explicitFolder: folder,
                sourceRepo: sourceRepo,
                repoDir: repoDir,
                slotMode: slotMode,
                hasDiff: effDiff != nil,
                hasFiles: !files.isEmpty,
                estimatedContextBytes: est.bytes,
                hasIdleSlot: idleSlots > 0,
                idleSlotCount: idleSlots,
                isGitRepoDir: est.isGitRepo,
                apiCommand: trim(args["command"]),
                explicitTasks: stringTasks,
                keepHistory: args["keep_history"]?.boolValue,
                availableModels: filteredAvail
            )

            // API Media route (explicit engine="api" or image/analyze/deep_research)
            if plan.tracks.first?.strategy == .apiMedia {
                let packed = try await WorkspaceEngine.packSmallContext(basePrompt: cleanedPrompt, files: files, repoDir: repoDir, diff: effDiff)
                let inputs = (args["input_files"]?.arrayValue ?? []).compactMap(\.stringValue)
                let out = await pipeline.apiClient.run(
                    command: trim(args["command"]) ?? "generate",
                    prompt: packed.prompt,
                    model: effModel,
                    system: args["system"]?.stringValue,
                    inputFiles: inputs,
                    outputFile: outputFile,
                    dryRun: args["dry_run"]?.boolValue ?? false
                )
                return out
            }

            var (launched, warnings) = try await pipeline.launchPlan(
                tracks: plan.tracks,
                files: files,
                repoDir: repoDir,
                diff: effDiff,
                verifyProfile: verifyProfile,
                reviewGate: reviewGate,
                outputFile: outputFile,
                sessionId: sessionId,
                detach: detach,
                authorizedFolders: authFolders
            )
            if let boundIdentity {
                let kindRaw = boundIdentity.clientKind.rawValue
                let pidVal = boundIdentity.clientPID
                for i in launched.indices {
                    if let stamped = try? pipeline.ledger.mutateRun(launched[i].runId, {
                        $0.ownerClientKind = kindRaw
                        $0.ownerClientPID = pidVal
                    }) {
                        launched[i] = stamped
                    }
                }
            }

            let routingObj = routingJSON(plan: plan, warnings: warnings)
            if detach {
                return formatRunsOutcome(launched, routing: routingObj, outputFile: outputFile)
            }
            let defaultDispatchWaitSec = (plan.tracks.contains(where: { $0.strategy.usesSlot }) || reviewGate) ? 1_800 : 100
            let waitSec = min(1_800, max(15, requestedWaitSec ?? defaultDispatchWaitSec))
            let waited = try await pipeline.awaitRuns(
                runIds: launched.map(\.runId),
                waitMode: "all",
                waitSeconds: waitSec,
                verifyProfile: verifyProfile
            )
            return formatRunsOutcome(waited.runs, routing: routingObj, outputFile: outputFile)
        } catch {
            return .fromError(error)
        }
    }

    // MARK: - Tool 2: continue (Batch job_ids + all/any + resume)

    private func handleContinue(
        args: [String: JSONValue],
        legacyTool: String,
        boundIdentity: DaemonClientIdentity?
    ) async -> ToolCallOutcome {
        do {
            let scopedSessionId = resolveScopedSessionId(for: boundIdentity)
            let jobId = trim(args["job_id"]) ?? trim(args["task_id"])
            let jobIds = (args["job_ids"]?.arrayValue ?? []).compactMap { trim($0) }
            let convId = trim(args["conversation_id"]) ?? trim(args["conv_id"])
            let prompt = trim(args["prompt"])
            let approveButton = trim(args["approve_button"])
            let waitMode = (trim(args["wait_mode"]) ?? "all").lowercased()
            let requestedWaitSec = DaemonClient.parseRequestedWaitSeconds(from: .object(args))
            let waitSec = min(1_800, max(15, requestedWaitSec ?? 100))
            let outputFile = try trim(args["output_file"]).map { try Security.validateOutputPath($0) }
            let noWait = (args["no_wait"]?.boolValue ?? false) || (args["detach"]?.boolValue ?? false)

            // Enforce strict `session_id` namespace ownership on explicit run/conversation references
            // (allowing same-clientKind takeover only when the prior owning process PID has exited).
            var adoptedRunIds: [String] = []
            if let scopedSessionId {
                for explicitId in ([jobId].compactMap { $0 } + jobIds) {
                    if let existing = pipeline.ledger.getRun(explicitId) {
                        if let mismatch = validateRunOwnership(
                            existing,
                            scopedSessionId: scopedSessionId,
                            callerIdentity: boundIdentity,
                            allowExitedSameClientTakeover: true
                        ) {
                            return mismatch
                        }
                        if existing.sessionId != scopedSessionId {
                            adoptedRunIds.append(existing.runId)
                        }
                    }
                }
                if let convId,
                   let foundByConv = pipeline.ledger.findRun(byConversationId: convId) {
                    if let mismatch = validateRunOwnership(
                        foundByConv,
                        scopedSessionId: scopedSessionId,
                        callerIdentity: boundIdentity,
                        allowExitedSameClientTakeover: true
                    ) {
                        return mismatch
                    }
                    if foundByConv.sessionId != scopedSessionId {
                        adoptedRunIds.append(foundByConv.runId)
                    }
                }
                if !adoptedRunIds.isEmpty {
                    for adoptedId in Set(adoptedRunIds) {
                        _ = try? pipeline.ledger.mutateRun(adoptedId) {
                            $0.sessionId = scopedSessionId
                            if let boundIdentity {
                                $0.ownerClientKind = boundIdentity.clientKind.rawValue
                                $0.ownerClientPID = boundIdentity.clientPID
                            }
                        }
                    }
                }
            }

            let action: String
            if let explicit = trim(args["action"])?.lowercased() {
                action = explicit
            } else if legacyTool == "gemini_desktop_followup" || legacyTool == "reply" {
                action = approveButton != nil ? "approve" : "reply"
            } else if approveButton != nil {
                action = "approve"
            } else if prompt != nil {
                action = "reply"
            } else if jobId == nil && jobIds.isEmpty && convId == nil {
                action = "tick"
            } else {
                action = "wait"
            }

            // Strictly resolve implicit `reply` / `approve` / `cancel` targets inside `scopedSessionId`
            // so omitting `job_id` can NEVER fall back across sessions to another client's run.
            var resolvedSingleJobId: String? = jobId ?? jobIds.first
            if ["reply", "approve", "cancel"].contains(action),
               resolvedSingleJobId == nil,
               convId == nil,
               let scopedSessionId {
                let sessionRuns = pipeline.ledger.listRuns(limit: 20, activeOnly: false, sessionId: scopedSessionId)
                if action == "approve" {
                    resolvedSingleJobId = sessionRuns.first(where: { $0.status == .needsApproval })?.runId
                } else if action == "cancel" {
                    resolvedSingleJobId = sessionRuns.first(where: {
                        $0.status == .running || $0.status == .queued || $0.status == .needsApproval
                    })?.runId
                } else {
                    resolvedSingleJobId = sessionRuns.first(where: {
                        !$0.conversationId.isEmpty && !$0.conversationId.hasPrefix("pending-")
                    })?.runId ?? sessionRuns.first?.runId
                }
                guard resolvedSingleJobId != nil else {
                    return .error(
                        "Session namespace isolation: no matching target job found in session '\(scopedSessionId)' for '\(action)'. Pass explicit 'job_id'.",
                        errorCode: GDDEngine.sessionMismatchErrorCode
                    )
                }
            }

            switch action {
            case "wait", "tick", "harvest":
                if action == "tick" {
                    _ = pipeline.reapStaleRuns()
                    _ = await pipeline.drainQueueIfPossible()
                }
                var targetIds: [String] = jobIds
                if targetIds.isEmpty, let jobId { targetIds = [jobId] }
                if targetIds.isEmpty, let convId, let found = pipeline.ledger.findRun(byConversationId: convId) {
                    targetIds = [found.runId]
                }
                let preferBackgroundCompleted = (action == "harvest" || trim(args["action"]) == nil)
                let since24h = Date().timeIntervalSince1970 - 86_400
                if targetIds.isEmpty && preferBackgroundCompleted {
                    if let scopedSessionId {
                        targetIds = pipeline.ledger.sessionPendingAttentionRuns(sessionId: scopedSessionId, sinceEpoch: since24h, limit: 12).backgroundCompletedRuns.map(\.runId)
                    } else {
                        targetIds = pipeline.ledger.globalPendingAttentionSummary(sinceEpoch: since24h, limit: 12).backgroundCompletedRuns.map(\.runId)
                    }
                }
                if targetIds.isEmpty {
                    targetIds = pipeline.ledger.listRuns(limit: 12, activeOnly: true, sessionId: scopedSessionId).map(\.runId)
                }
                if targetIds.isEmpty && !preferBackgroundCompleted {
                    if let scopedSessionId {
                        targetIds = pipeline.ledger.sessionPendingAttentionRuns(sessionId: scopedSessionId, sinceEpoch: since24h, limit: 12).backgroundCompletedRuns.map(\.runId)
                    } else {
                        targetIds = pipeline.ledger.globalPendingAttentionSummary(sinceEpoch: since24h, limit: 12).backgroundCompletedRuns.map(\.runId)
                    }
                }
                guard !targetIds.isEmpty else {
                    return ToolCallOutcome(payload: .object([
                        "ok": .bool(true), "version": .string(Tools.version), "action": .string(action),
                        "active_count": .int(0), "runs": .array([]),
                    ]))
                }
                let res = try await pipeline.awaitRuns(runIds: targetIds, waitMode: waitMode, waitSeconds: waitSec)
                return consumeContinueRuns(res.runs, outputFile: outputFile)

            case "reply":
                guard let prompt else { return .error("Action 'reply' requires non-empty 'prompt'.") }
                let files = try parseFiles(args["files"] ?? args["context_files"])
                let repoDir = try (trim(args["repo"]) ?? trim(args["repo_dir"])).map { try Security.validateMountFolderPath($0) }
                var rec = try await pipeline.followup(
                    runId: resolvedSingleJobId, conversationId: convId, prompt: prompt, approveButton: nil,
                    files: files, repoDir: repoDir, diff: try parseDiff(args["diff"]),
                    outputFile: outputFile, waitSeconds: waitSec, noWait: noWait
                )
                if let scopedSessionId, rec.sessionId == nil {
                    rec = (try? pipeline.ledger.mutateRun(rec.runId) { $0.sessionId = scopedSessionId }) ?? rec
                }
                return consumeContinueRuns([rec], outputFile: outputFile)

            case "approve":
                guard let approveButton else {
                    return .error("Action 'approve' requires explicit 'approve_button' label (gdd never auto-approves).")
                }
                let rec = try await pipeline.followup(
                    runId: resolvedSingleJobId, conversationId: convId, prompt: nil, approveButton: approveButton,
                    outputFile: outputFile, waitSeconds: waitSec, noWait: noWait
                )
                return consumeContinueRuns([rec], outputFile: outputFile)

            case "resume":
                guard let id = resolvedSingleJobId else {
                    return .error("Action 'resume' requires 'job_id' (or 'task_id') with a saved partial_snapshot_path.")
                }
                let resumed = try await pipeline.resumeRun(
                    runId: id,
                    prompt: prompt,
                    outputFile: outputFile,
                    waitSeconds: waitSec,
                    noWait: noWait
                )
                return consumeContinueRuns([resumed], outputFile: outputFile)

            case "cancel":
                guard let id = resolvedSingleJobId else { return .error("Action 'cancel' requires 'job_id' or 'task_id'.") }
                let cancelled = try await pipeline.cancelRunAndDrain(id)
                return formatRunsOutcome([cancelled], routing: nil, outputFile: nil)

            default:
                return .error("Unsupported continue action '\(action)'.")
            }
        } catch {
            return .fromError(error)
        }
    }

    // MARK: - Tool 3: inspect (SQLite WAL Summary)

    private func handleInspect(
        args: [String: JSONValue],
        legacyTool: String,
        boundIdentity: DaemonClientIdentity?
    ) async -> ToolCallOutcome {
        let scope: String
        if let raw = trim(args["scope"])?.lowercased() { scope = raw }
        else if legacyTool == "gemini_desktop_doctor" || legacyTool == "status" { scope = "doctor" }
        else if args["set_profile"] != nil && args["set_profile"] != .null { scope = "profile" }
        else if args["slot_action"] != nil && args["slot_action"] != .null { scope = "slots" }
        else { scope = "summary" }

        let scopedSessionId = resolveScopedSessionId(for: boundIdentity)
        let proxyFlag = GDDDaemonProxy.isEnabled(environment: environmentProvider())
        let execMode = isInsideDaemon ? "daemon" : (proxyFlag ? "daemon_proxy" : "direct")

        switch scope {
        case "summary", "factory":
            _ = pipeline.reapStaleRuns()
            let profile = ProfileStore.load(stateDir: profileStateDir)
            let sum = pipeline.ledger.summary(limit: 20, sessionId: scopedSessionId)
            let queuedTasks = pipeline.ledger.listQueuedRuns(limit: 20, sessionId: scopedSessionId).map(runSummaryToJSON)
            let slots = pipeline.workspace.slotStatus()
            let now = Date().timeIntervalSince1970
            let idle = slots.filter { $0.effectiveState(at: now) == "idle" }.count
            let expired = slots.filter { $0.effectiveState(at: now) == "expired" }.count
            let busy = slots.filter { $0.effectiveState(at: now) == "busy" }.count
            let approvals = sum.approvalRuns.map { runToJSON($0) }
            let cooldowns = pipeline.ledger.activeCooldowns()
            var payloadObj: [String: JSONValue] = [
                "ok": .bool(true),
                "version": .string(Tools.version),
                "scope": .string(scope),
                "daemon_proxy_enabled": .bool(proxyFlag),
                "execution_mode": .string(execMode),
                "profile": .object([
                    "active": .string(profile.rawValue),
                    "default_concurrency": .int(profile.defaultConcurrency),
                    "default_desktop_model": .string(profile.defaultDesktopModel),
                    "quota_policy": .string("desktop_first"),
                ]),
                "needs_approval_tasks": .array(approvals),
                "queued_tasks": .array(queuedTasks),
                "counts": .object([
                    "total": .int(sum.totalRuns),
                    "queued": .int(sum.queuedRuns),
                    "running": .int(sum.runningRuns),
                    "needs_approval": .int(sum.needsApprovalRuns),
                    "unharvested_done": .int(sum.unharvestedDoneRuns),
                    "background_completed": .int(sum.backgroundCompletedRuns),
                ]),
                "slots": .object([
                    "total": .int(slots.count),
                    "idle": .int(idle),
                    "expired": .int(expired),
                    "available": .int(idle + expired),
                    "busy": .int(busy),
                    "slots": .array(slots.map { slotToJSON($0, scopedSessionId: scopedSessionId) }),
                ]),
                "tier_cooldowns": .object(cooldowns.mapValues(JSONValue.string)),
                "api": pipeline.apiClient.statusJSON(),
                "recent_runs": .array(sum.recentRuns.prefix(10).map(runSummaryToJSON)),
            ]
            if let boundIdentity {
                payloadObj["client_session"] = .object([
                    "client_kind": .string(boundIdentity.clientKind.rawValue),
                    "session_id": .string(boundIdentity.sessionId),
                ])
            }
            return ToolCallOutcome(payload: .object(payloadObj))

        case "doctor":
            _ = pipeline.reapStaleRuns()
            let incModels = args["include_models"]?.boolValue ?? false
            let listFolders = args["list_folders"]?.boolValue ?? false
            let doc: DoctorReport
            if incModels {
                do {
                    doc = try await pipeline.uiLock.withLock { await pipeline.driver.doctor(includeModels: true, includeFolders: listFolders) }
                } catch {
                    return .fromError(error)
                }
            } else {
                doc = await pipeline.driver.doctor(includeModels: false, includeFolders: listFolders)
            }
            let slotFolders = doc.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
            let hiddenCount = doc.authorizedFolders.count - slotFolders.count
            let sum = pipeline.ledger.summary(limit: 10, sessionId: scopedSessionId)
            return ToolCallOutcome(payload: .object([
                "ok": .bool(doc.ok),
                "version": .string(Tools.version),
                "scope": .string("doctor"),
                "daemon_proxy_enabled": .bool(proxyFlag),
                "execution_mode": .string(execMode),
                "profile": .string(ProfileStore.load(stateDir: profileStateDir).rawValue),
                "app_installed": .bool(doc.appInstalled),
                "app_running": .bool(doc.appRunning),
                "ax_trusted": .bool(doc.axTrusted),
                "focus_preserved": .bool(doc.focusPreserved),
                "available_models": .array(doc.availableModels.map(JSONValue.string)),
                "available_levels_by_model": .object(doc.availableLevelsByModel.mapValues { .array($0.map(JSONValue.string)) }),
                "authorized_folders": .array(slotFolders.map { .object(["name": .string($0.name), "path": .string($0.path)]) }),
                "other_authorized_folder_count": .int(hiddenCount),
                "notes": .array(doc.notes.map { .string(Security.scrubSecrets($0)) }),
                "queued_runs": .int(sum.queuedRuns),
                "running_runs": .int(sum.runningRuns),
                "needs_approval_runs": .int(sum.needsApprovalRuns),
            ]), isError: !doc.ok)

        case "slots":
            let act = (trim(args["slot_action"]) ?? "status").lowercased()
            do {
                if act == "init" {
                    let slots = try pipeline.workspace.initSlots(count: args["count"]?.intValue ?? WorkspaceEngine.defaultSlotCount)
                    return ToolCallOutcome(payload: .object([
                        "ok": .bool(true), "version": .string(Tools.version), "action": .string("init"),
                        "slots": .array(slots.map { slotToJSON($0, scopedSessionId: scopedSessionId) }),
                    ]))
                }
                if act == "release" {
                    guard let s = trim(args["slot"]) else { return .error("slot_action='release' requires 'slot'.") }
                    if let scopedSessionId {
                        let matchedSlot = pipeline.workspace.slotStatus().first { $0.slotId == s || $0.leaseId == s }
                        if let activeRunId = matchedSlot?.runId,
                           let ownerRun = pipeline.ledger.getRun(activeRunId),
                           !canAccessRun(
                               ownerRun,
                               scopedSessionId: scopedSessionId,
                               callerIdentity: boundIdentity,
                               allowExitedSameClientTakeover: true
                           ) {
                            return .error(
                                "Session namespace isolation: slot '\(matchedSlot?.slotId ?? s)' is leased by another client session.",
                                errorCode: GDDEngine.sessionMismatchErrorCode
                            )
                        }
                    }
                    let released = try pipeline.workspace.releaseSlot(s, force: args["force"]?.boolValue ?? true)
                    _ = await pipeline.drainQueueIfPossible()
                    return ToolCallOutcome(payload: .object([
                        "ok": .bool(true), "version": .string(Tools.version), "action": .string("release"),
                        "slot": slotToJSON(released, scopedSessionId: scopedSessionId),
                    ]))
                }
                let slots = pipeline.workspace.slotStatus()
                let now = Date().timeIntervalSince1970
                let idle = slots.filter { $0.effectiveState(at: now) == "idle" }.count
                let expired = slots.filter { $0.effectiveState(at: now) == "expired" }.count
                let busy = slots.filter { $0.effectiveState(at: now) == "busy" }.count
                return ToolCallOutcome(payload: .object([
                    "ok": .bool(true), "version": .string(Tools.version), "action": .string("status"),
                    "total": .int(slots.count), "idle": .int(idle), "expired": .int(expired), "available": .int(idle + expired), "busy": .int(busy),
                    "slots": .array(slots.map { slotToJSON($0, scopedSessionId: scopedSessionId) }),
                ]))
            } catch {
                return .fromError(error)
            }

        case "api":
            return ToolCallOutcome(payload: pipeline.apiClient.statusJSON())

        case "profile":
            if let rawNew = trim(args["set_profile"]) {
                guard let p = RoutingProfile.parse(rawNew) else {
                    return .error("Invalid profile '\(rawNew)'. Expected: balanced, power, or fast.")
                }
                do { try ProfileStore.save(p, stateDir: profileStateDir) } catch { return .fromError(error) }
                return ToolCallOutcome(payload: .object([
                    "ok": .bool(true), "version": .string(Tools.version), "scope": .string("profile"),
                    "updated": .bool(true), "profile": .string(p.rawValue),
                    "default_concurrency": .int(p.defaultConcurrency), "default_desktop_model": .string(p.defaultDesktopModel),
                ]))
            }
            let cur = ProfileStore.load(stateDir: profileStateDir)
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "version": .string(Tools.version), "scope": .string("profile"),
                "updated": .bool(false), "profile": .string(cur.rawValue),
                "default_concurrency": .int(cur.defaultConcurrency), "default_desktop_model": .string(cur.defaultDesktopModel),
            ]))

        default:
            return .error("Unsupported inspect scope '\(scope)'.")
        }
    }

    // MARK: - Formatting & Parsing Helpers

    private func consumeContinueRuns(_ runs: [RunRecord], outputFile: String?) -> ToolCallOutcome {
        var cleaned = runs
        for i in cleaned.indices where cleaned[i].status == .done && (cleaned[i].backgroundCompleted || !cleaned[i].notifiedStop) {
            cleaned[i].backgroundCompleted = false
            cleaned[i].notifiedStop = true
            _ = try? pipeline.ledger.mutateRun(cleaned[i].runId) {
                if $0.status == .done {
                    $0.backgroundCompleted = false
                    $0.notifiedStop = true
                }
            }
        }
        return formatRunsOutcome(cleaned, routing: nil, outputFile: outputFile)
    }

    private func formatRunsOutcome(_ runs: [RunRecord], routing: JSONValue?, outputFile: String?) -> ToolCallOutcome {
        if runs.count == 1, var r = runs.first {
            let effectiveSingleOut = outputFile ?? r.outputFile
            if let outPath = effectiveSingleOut, !outPath.isEmpty, r.status == .done, r.savedTo == nil, let md = r.markdown, !md.isEmpty {
                if let saved = try? Security.writeExplicitOutput(to: outPath, content: md) {
                    r.savedTo = saved
                    _ = try? pipeline.ledger.mutateRun(r.runId) { $0.savedTo = saved }
                }
            }
            var obj = runToDict(r)
            if let routing { obj["routing"] = routing }
            return ToolCallOutcome(payload: .object(obj), isError: r.status == .failed)
        }
        // Honor persisted `batchOutputFile` when finished in a subsequent `continue` or `gdd wait` call.
        let effectiveBatchOut = outputFile ?? runs.compactMap(\.batchOutputFile).first
        var combinedPath: String? = nil
        if let effectiveBatchOut, !effectiveBatchOut.isEmpty, runs.allSatisfy({ $0.status == .done }) {
            let body = runs.enumerated().map { idx, r -> String in
                let f = Presets.formatFooter(model: r.model, level: r.level, elapsedSeconds: r.elapsedSeconds, isTemporary: r.isTemporary, mode: r.mode)
                return "## \(r.title ?? "Track \(idx + 1)")\n\n\(r.markdown ?? "")\n\n\(f)"
            }.joined(separator: "\n\n---\n\n") + "\n"
            combinedPath = try? Security.writeExplicitOutput(to: effectiveBatchOut, content: body)
            if let combinedPath {
                for r in runs where r.savedTo == nil {
                    _ = try? pipeline.ledger.mutateRun(r.runId) { $0.savedTo = combinedPath }
                }
            }
        }
        let items = runs.map(runToJSON)
        let approvals = runs.filter { $0.status == .needsApproval }.map(runToJSON)
        let pendingIds = runs.filter { $0.status == .running || $0.status == .queued }.map(\.runId)
        let anyFailed = runs.contains { $0.status == .failed }
        let allTerminal = runs.allSatisfy { $0.status.isTerminal }
        var obj: [String: JSONValue] = [
            "ok": .bool(!anyFailed), "version": .string(Tools.version), "parallel": .bool(true),
            "all_terminal": .bool(allTerminal),
            "job_ids": .array(runs.map { .string($0.runId) }),
            "results": .array(items),
        ]
        if !pendingIds.isEmpty {
            obj["pending_job_ids"] = .array(pendingIds.map(JSONValue.string))
        }
        if let routing { obj["routing"] = routing }
        if !approvals.isEmpty { obj["approval_required"] = .array(approvals) }
        if let combinedPath { obj["output_file"] = .string(combinedPath); obj["saved_to"] = .string(combinedPath) }
        return ToolCallOutcome(payload: .object(obj), isError: anyFailed && allTerminal)
    }

    private func routingJSON(plan: CompiledPlan, warnings: [String]) -> JSONValue {
        var obj: [String: JSONValue] = [
            "intent": .string(plan.resolvedIntent.rawValue),
            "profile": .string(plan.profile.rawValue),
            "quota_policy": .string(plan.quotaPolicy.rawValue),
            "mode": .string(plan.tracks.first?.mode.rawValue ?? "ask"),
            "strategy": .string(plan.tracks.first?.strategy.rawValue ?? "ask"),
            "track_count": .int(plan.tracks.count),
            "roles": .array(plan.tracks.compactMap { $0.roleLabel.map(JSONValue.string) }),
            "escalated_to_slot": .bool(plan.escalatedToSlot),
            "downgrade_blocked": .bool(plan.tracks.contains(where: \.downgradeBlocked)),
        ]
        if let er = plan.escalationReason { obj["escalation_reason"] = .string(er) }
        if !warnings.isEmpty { obj["warnings"] = .array(warnings.map(JSONValue.string)) }
        return .object(obj)
    }

    private func runSummaryToJSON(_ r: RunRecord) -> JSONValue { .object(runSummaryToDict(r)) }

    private func runSummaryToDict(_ r: RunRecord) -> [String: JSONValue] {
        let hasMarkdown = !(r.markdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        var obj: [String: JSONValue] = [
            "ok": .bool(r.status != .failed),
            "version": .string(Tools.version),
            "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId),
            "conv_id": .string(r.conversationId),
            "status": .string(r.status.rawValue),
            "strategy": .string(r.strategy.rawValue),
            "stage": .string(r.stage),
            "mode": .string(r.mode.rawValue),
            "model": .string(r.model),
            "elapsed_seconds": .double((r.elapsedSeconds * 10).rounded() / 10),
            "temporary_chat": .bool(r.isTemporary),
            "has_markdown": .bool(hasMarkdown),
            "background_completed": .bool(r.backgroundCompleted),
            "footer": .string(Presets.formatFooter(model: r.model, level: r.level, elapsedSeconds: r.elapsedSeconds, isTemporary: r.isTemporary, mode: r.mode)),
        ]
        if let l = r.level { obj["level"] = .string(l) }
        if let t = r.title { obj["title"] = .string(t) }
        if let role = r.roleLabel { obj["role"] = .string(role) }
        if let s = r.slotId, s != "claiming" { obj["slot_id"] = .string(s) }
        if let br = r.branch { obj["branch"] = .string(br) }
        if let f = r.folder { obj["folder"] = .string(f) }
        if let st = r.savedTo { obj["saved_to"] = .string(st); obj["output_file"] = .string(st) }
        if let err = r.errorReason { obj["error"] = .string(err) }
        if let note = r.note { obj["note"] = .string(note) }
        if r.autoResumeCount > 0 { obj["auto_resume_count"] = .int(r.autoResumeCount) }
        if let psp = r.partialSnapshotPath {
            obj["partial_snapshot_path"] = .string(psp)
            if r.status == .failed {
                obj["resume_hint"] = .string("Call continue(action: \"resume\", job_id: \"\(r.runId)\") to restore partial snapshot into an idle slot and continue.")
            }
        }
        return obj
    }

    private func runToJSON(_ r: RunRecord) -> JSONValue { .object(runToDict(r)) }

    private func runToDict(_ r: RunRecord) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "ok": .bool(r.status != .failed),
            "version": .string(Tools.version),
            "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId),
            "conv_id": .string(r.conversationId),
            "status": .string(r.status.rawValue),
            "strategy": .string(r.strategy.rawValue),
            "stage": .string(r.stage),
            "mode": .string(r.mode.rawValue),
            "model": .string(r.model),
            "elapsed_seconds": .double((r.elapsedSeconds * 10).rounded() / 10),
            "temporary_chat": .bool(r.isTemporary),
            "background_completed": .bool(r.backgroundCompleted),
            "footer": .string(Presets.formatFooter(model: r.model, level: r.level, elapsedSeconds: r.elapsedSeconds, isTemporary: r.isTemporary, mode: r.mode)),
        ]
        if let l = r.level { obj["level"] = .string(l) }
        if let t = r.title { obj["title"] = .string(t) }
        if let role = r.roleLabel { obj["role"] = .string(role) }
        if let s = r.slotId, s != "claiming" { obj["slot_id"] = .string(s) }
        if let br = r.branch { obj["branch"] = .string(br) }
        if let f = r.folder { obj["folder"] = .string(f) }
        if let md = r.markdown { obj["markdown"] = .string(md) }
        if let st = r.savedTo { obj["saved_to"] = .string(st); obj["output_file"] = .string(st) }
        if let ap = r.approvalPrompt { obj["approval_prompt"] = .string(ap) }
        if !r.approvalButtons.isEmpty { obj["approval_buttons"] = .array(r.approvalButtons.map(JSONValue.string)) }
        if let err = r.errorReason { obj["error"] = .string(err) }
        if let note = r.note { obj["note"] = .string(note) }
        if r.autoResumeCount > 0 { obj["auto_resume_count"] = .int(r.autoResumeCount) }
        if let psp = r.partialSnapshotPath {
            obj["partial_snapshot_path"] = .string(psp)
            if r.status == .failed {
                obj["resume_hint"] = .string("Call continue(action: \"resume\", job_id: \"\(r.runId)\") to restore partial snapshot into an idle slot and continue.")
            }
        }
        if let v = r.verifyJSON, let d = v.data(using: .utf8), let j = try? JSONDecoder().decode(JSONValue.self, from: d) { obj["verify"] = j }
        if let h = r.harvestJSON, let d = h.data(using: .utf8), let j = try? JSONDecoder().decode(JSONValue.self, from: d) { obj["harvest"] = j }
        if let rv = r.reviewJSON, let d = rv.data(using: .utf8), let j = try? JSONDecoder().decode(JSONValue.self, from: d) { obj["blind_review"] = j }
        return obj
    }

    private func slotToJSON(_ s: SlotLeaseRecord, scopedSessionId: String? = nil) -> JSONValue {
        let belongsToOtherSession: Bool = {
            guard let scopedSessionId, let rid = s.runId, let owner = pipeline.ledger.getRun(rid) else {
                return false
            }
            return owner.sessionId != scopedSessionId
        }()
        return .object([
            "slot_id": .string(s.slotId), "path": .string(s.path),
            "state": .string(s.effectiveState()), "status": .string(s.status),
            "inode": s.inode.map { .int(Int(clamping: $0)) } ?? .null,
            "lease_id": belongsToOtherSession ? .null : (s.leaseId.map(JSONValue.string) ?? .null),
            "mode": s.mode.map(JSONValue.string) ?? .null,
            "branch": belongsToOtherSession ? .null : (s.branch.map(JSONValue.string) ?? .null),
            "run_id": belongsToOtherSession ? .null : (s.runId.map(JSONValue.string) ?? .null),
        ])
    }

    private func trim(_ val: JSONValue?) -> String? {
        guard let s = val?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private func parseMode(_ val: JSONValue?) throws -> GeminiMode? {
        guard let s = trim(val)?.lowercased() else { return nil }
        guard let m = GeminiMode(rawValue: s) else { throw CommandParseError.invalidInput("Invalid mode '\(s)'.") }
        return m
    }

    private func mapLegacyPreset(_ p: String) -> String {
        switch p.lowercased() {
        case "think": return "deep"
        case "compare": return "brainstorm"
        case "code": return "build"
        case "review": return "review"
        default: return "auto"
        }
    }

    private func parseFiles(_ val: JSONValue?) throws -> [ContextFileSpec] {
        guard let val, val != .null else { return [] }
        guard let arr = val.arrayValue else { throw CommandParseError.invalidInput("'files' must be an array.") }
        return try arr.map { item in
            if let s = trim(item) { return ContextFileSpec(path: s) }
            if let o = item.objectValue, let p = trim(o["path"]) {
                return ContextFileSpec(path: p, startLine: o["start_line"]?.intValue, endLine: o["end_line"]?.intValue)
            }
            throw CommandParseError.invalidInput("Each 'files' entry must be a path string or {path, start_line?, end_line?}.")
        }
    }

    private func parseDiff(_ val: JSONValue?) throws -> String? {
        guard let val, val != .null else { return nil }
        if let b = val.boolValue { return b ? "working" : nil }
        guard let raw = trim(val) else { return nil }
        return try Security.validateDiffSpec(raw)
    }
}
