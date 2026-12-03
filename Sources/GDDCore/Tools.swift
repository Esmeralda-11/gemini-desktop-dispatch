import Foundation

public struct MCPToolDefinition: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct ToolCallOutcome: Sendable, Equatable {
    public var payload: JSONValue
    public var isError: Bool

    public init(payload: JSONValue, isError: Bool = false) {
        self.payload = payload
        self.isError = isError
    }

    public static func error(
        _ message: String,
        errorCode: String? = nil,
        recoverable: Bool = false
    ) -> ToolCallOutcome {
        let safeMsg = Security.scrubSecrets(message)
        var obj: [String: JSONValue] = [
            "ok": .bool(false),
            "version": .string(Tools.version),
            "error": .string(safeMsg),
        ]
        if let errorCode, !errorCode.isEmpty {
            obj["error_code"] = .string(errorCode)
        }
        if recoverable {
            obj["recoverable"] = .bool(true)
        }
        return ToolCallOutcome(payload: .object(obj), isError: true)
    }

    public static func fromError(_ err: Error) -> ToolCallOutcome {
        if let driverErr = err as? DriverError {
            return .error(
                driverErr.localizedDescription,
                errorCode: driverErr.errorCode,
                recoverable: driverErr.isRecoverableTransient
            )
        }
        return .error(err.localizedDescription)
    }
}

public enum Tools {
    public static let version = "3.0.0"

    /// Compact 3-tool Diamond MCP surface (`dispatch`, `continue`, `inspect`) kept strictly < 7 KB.
    public static let definitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "dispatch",
            description: "Smart universal entry: routes prompts or 1-4 tasks across macOS Gemini.app (Ask/Task with profile & multi-perspective expansion), 4-slot isolated Factory+QC (git/pack/source_repo), or official Gemini API pool. Supports @g/@g2 manual overrides.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "prompt": .object(["type": .string("string"), "description": .string("Prompt text or @g/@g2 command.")]),
                    "tasks": .object([
                        "type": .string("array"),
                        "minItems": .int(1),
                        "maxItems": .int(4),
                        "description": .string("1-4 parallel prompt strings or task objects."),
                    ]),
                    "intent": .object([
                        "type": .string("string"),
                        "enum": .array(["auto", "quick", "deep", "brainstorm", "review", "build"].map(JSONValue.string)),
                        "description": .string("Semantic intent (default auto)."),
                    ]),
                    "parallel": .object([
                        "type": .string("boolean"),
                        "description": .string("Force or disable multi-perspective parallel tracks."),
                    ]),
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array(["ask", "task"].map(JSONValue.string)),
                        "description": .string("Gemini.app mode: ask or task."),
                    ]),
                    "model": .object([
                        "type": .string("string"),
                        "description": .string("Model override: auto | hydrogen/fast | neon/deep | carbon/code."),
                    ]),
                    "level": .object([
                        "type": .string("string"),
                        "description": .string("Ask thinking level: low | medium | high (skipped in Task mode)."),
                    ]),
                    "folder": .object([
                        "type": .string("string"),
                        "description": .string("Authorized local folder to mount in Task mode."),
                    ]),
                    "source_repo": .object([
                        "type": .string("string"),
                        "description": .string("Local git repo path for 4-slot Factory isolation."),
                    ]),
                    "slot_mode": .object([
                        "type": .string("string"),
                        "enum": .array(["git", "pack", "none"].map(JSONValue.string)),
                        "description": .string("Factory slot mode: git | pack | none."),
                    ]),
                    "engine": .object([
                        "type": .string("string"),
                        "enum": .array(["auto", "desktop", "api"].map(JSONValue.string)),
                        "description": .string("Execution engine: auto | desktop | api."),
                    ]),
                    "qc": .object([
                        "description": .string("Factory QC spec: none | code_test | html_check | ai_tone or object."),
                    ]),
                    "files": .object([
                        "type": .string("array"),
                        "description": .string("Context file paths or {path, start_line?, end_line?} objects."),
                    ]),
                    "repo": .object([
                        "type": .string("string"),
                        "description": .string("Local repo path to pack as prompt context."),
                    ]),
                    "globs": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Glob filters for repo packing."),
                    ]),
                    "diff": .object([
                        "description": .string("Git diff: true/'working', 'staged', or ref/range."),
                    ]),
                    "output_file": .object([
                        "type": .string("string"),
                        "description": .string("Explicit output path to write final result atomically."),
                    ]),
                    "wait_seconds": .object([
                        "type": .string("integer"),
                        "minimum": .int(15),
                        "maximum": .int(120),
                        "description": .string("Bounded wait timeout (15..120s, default 100)."),
                    ]),
                ]),
            ])
        ),
        MCPToolDefinition(
            name: "continue",
            description: "Continue an active job, conversation, or factory queue: wait for completion, send a reply, click an explicit approval button (never auto-approves), tick the factory, or cancel a task.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array(["wait", "reply", "approve", "tick", "cancel"].map(JSONValue.string)),
                        "description": .string("Inferred automatically if omitted (approve/reply/tick/wait)."),
                    ]),
                    "job_id": .object(["type": .string("string"), "description": .string("Job ID to wait/reply/approve.")]),
                    "conversation_id": .object(["type": .string("string"), "description": .string("Conversation ID to continue.")]),
                    "task_id": .object(["type": .string("string"), "description": .string("Factory task ID (for cancel/wait/reply).")]),
                    "prompt": .object(["type": .string("string"), "description": .string("Follow-up prompt text.")]),
                    "approve_button": .object(["type": .string("string"), "description": .string("Exact approval button label to click.")]),
                    "files": .object(["type": .string("array"), "description": .string("Context files for follow-up.")]),
                    "repo": .object(["type": .string("string"), "description": .string("Local repo path for follow-up context.")]),
                    "globs": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Glob filters for repo context."),
                    ]),
                    "diff": .object(["description": .string("Git diff selector for follow-up.")]),
                    "output_file": .object(["type": .string("string"), "description": .string("Explicit output file path.")]),
                    "wait_seconds": .object([
                        "type": .string("integer"),
                        "minimum": .int(15),
                        "maximum": .int(120),
                        "description": .string("Bounded wait timeout (15..120s, default 100)."),
                    ]),
                ]),
            ])
        ),
        MCPToolDefinition(
            name: "inspect",
            description: "Fast 1-3ms summary, Gemini.app doctor diagnostics, 4-slot pool actions, factory/API status, and routing profile configuration (balanced | power | fast).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array(["summary", "doctor", "slots", "factory", "api", "profile"].map(JSONValue.string)),
                        "description": .string("Inspection scope (default summary)."),
                    ]),
                    "include_models": .object([
                        "type": .string("boolean"),
                        "description": .string("Include discovered models/levels in doctor (cached 600s)."),
                    ]),
                    "list_folders": .object([
                        "type": .string("boolean"),
                        "description": .string("Read authorized folders zero-UI from Gemini.app bookmarks."),
                    ]),
                    "set_profile": .object([
                        "type": .string("string"),
                        "enum": .array(["balanced", "power", "fast"].map(JSONValue.string)),
                        "description": .string("Atomically update persistent routing profile."),
                    ]),
                    "slot_action": .object([
                        "type": .string("string"),
                        "enum": .array(["init", "status", "acquire", "bind", "harvest", "release"].map(JSONValue.string)),
                        "description": .string("Slot pool action when scope='slots'."),
                    ]),
                    "slot": .object([
                        "type": .string("string"),
                        "description": .string("Slot ID (slot-1..slot-4) or lease_id."),
                    ]),
                    "args": .object([
                        "type": .string("object"),
                        "description": .string("Advanced passthrough parameters for slot/factory/api actions."),
                    ]),
                ]),
            ])
        ),
    ]
}

/// Executes the 3 Diamond MCP tools (`dispatch`, `continue`, `inspect`) plus 100% backward-compatible
/// legacy tool names natively in-process (zero subprocess bridges).
public struct ToolExecutor: Sendable {
    public let driver: any GeminiDriving
    public let uiLock: UILock
    public let jobStore: JobStore
    public let slotModule: any NativeToolModule
    public let apiModule: any NativeToolModule
    public let factoryModule: any NativeToolModule
    public let pollIntervalNanoseconds: UInt64
    public let deadlineOverrideSeconds: TimeInterval?
    public let profileStateDir: URL?

    public init(
        driver: any GeminiDriving,
        uiLock: UILock = UILock(),
        jobStore: JobStore = JobStore(),
        slotModule: (any NativeToolModule)? = nil,
        apiModule: (any NativeToolModule)? = nil,
        factoryModule: (any NativeToolModule)? = nil,
        pollIntervalNanoseconds: UInt64 = 500_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil,
        profileStateDir: URL? = nil
    ) {
        let resolvedSlot = slotModule ?? SlotManager()
        let resolvedApi = apiModule ?? ApiPool()
        let resolvedFactory = factoryModule ?? FactoryScheduler(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: resolvedSlot,
            apiModule: resolvedApi,
            profileStateDirOverride: profileStateDir
        )
        self.driver = driver
        self.uiLock = uiLock
        self.jobStore = jobStore
        self.slotModule = resolvedSlot
        self.apiModule = resolvedApi
        self.factoryModule = resolvedFactory
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
        self.profileStateDir = profileStateDir
    }

    public func execute(name: String, arguments: JSONValue) async -> ToolCallOutcome {
        if arguments.containsNulDeep {
            return .error("Security error: arguments contain an illegal NUL byte.")
        }
        guard case .object(let args) = arguments else {
            return .error("Tool arguments must be a JSON object.")
        }

        switch name {
        case "dispatch":
            return await handleDispatch(args: args)
        case "continue":
            return await handleContinue(args: args)
        case "inspect":
            return await handleInspect(args: args)
        case "gemini_desktop_batch", "ask":
            return await handleBatch(args: args)
        case "gemini_desktop_wait", "wait":
            return await handleWait(args: args)
        case "gemini_desktop_followup", "reply":
            return await handleFollowup(args: args)
        case "gemini_desktop_doctor", "status":
            return await handleDoctor(args: args)
        case "gemini_desktop_slot":
            return await slotModule.execute(args: args)
        case "gemini_desktop_factory":
            return await factoryModule.execute(args: args)
        case "gemini_api_run":
            return await apiModule.execute(args: args)
        default:
            return .error(
                "Unknown tool '\(name)'. Available tools: dispatch, continue, inspect."
            )
        }
    }

    // MARK: - Internal Task Specification

    private struct BatchTaskSpec {
        var title: String?
        var roleLabel: String? = nil
        var prompt: String
        var mode: GeminiMode
        var model: String
        var level: String?
        var strictModel: Bool
        var strictLevel: Bool
        var folder: String?
        var keepHistory: Bool
        var outputFile: String?
        var files: [ContextFileInput]
        var repoDir: String?
        var globs: [String]
        var diff: String?
        var diffWasExplicit: Bool
        var routingNote: String? = nil
    }

    // MARK: - v3 Diamond Tool 1: dispatch

    private func handleDispatch(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            let rawPrompt = trimmedString(args["prompt"])
            let hasTasksArg = args["tasks"] != nil && args["tasks"] != .null

            let requestedIntent: DispatchIntent
            if let intentStr = trimmedString(args["intent"]) {
                guard let parsed = DispatchIntent.parse(intentStr) else {
                    return .error("Invalid intent '\(intentStr)'. Expected: auto, quick, deep, brainstorm, review, or build.")
                }
                requestedIntent = parsed
            } else {
                requestedIntent = .auto
            }

            let parallel = args["parallel"]?.boolValue
            let topExplicitMode = try parseModeArg(args["mode"])
            let topExplicitModelRaw = trimmedString(args["model"])
            let topExplicitLevelRaw = trimmedString(args["level"])

            let topFolder: String? = try trimmedString(args["folder"]).map {
                try Security.validateMountFolderPath($0)
            }
            if topExplicitMode == .ask && topFolder != nil {
                return .error("Parameter 'folder' can only be used in 'task' mode.")
            }

            let topSourceRepo: String? = try trimmedString(args["source_repo"]).map {
                try Security.validateMountFolderPath($0)
            }

            let topSlotMode: String?
            if let sm = trimmedString(args["slot_mode"])?.lowercased() {
                guard ["git", "pack", "none"].contains(sm) else {
                    return .error("Invalid slot_mode '\(sm)'. Expected: git, pack, or none.")
                }
                topSlotMode = sm
            } else {
                topSlotMode = nil
            }

            let engine = (trimmedString(args["engine"]) ?? "auto").lowercased()
            guard ["auto", "desktop", "api"].contains(engine) else {
                return .error("Invalid engine '\(engine)'. Expected: auto, desktop, or api.")
            }

            let qcVal: JSONValue? = (args["qc"] != nil && args["qc"] != .null) ? args["qc"] : nil
            let hasNonNoneQC = Self.isNonNoneQC(qcVal)

            let waitSeconds = JobStore.clampWaitSeconds(args["wait_seconds"]?.intValue)
            let noWait = args["no_wait"]?.boolValue ?? false
            let topKeepHistory = args["keep_history"]?.boolValue

            let topValidatedOutputFile: String? = try trimmedString(args["output_file"]).map {
                try Security.validateOutputPath($0)
            }
            let topFiles = try parseFilesArg(firstPresent(args, keys: ["files", "context_files"]))
            let topRepoDir = trimmedString(firstPresent(args, keys: ["repo", "repo_dir"]))
            let topGlobs = try parseGlobsArg(firstPresent(args, keys: ["globs", "repo_globs"]))
            let topDiff = try parseDiffArg(firstPresent(args, keys: ["diff", "git_diff"]))
            let topDiffExplicit = topDiff != nil
            let activeProfile = ProfileStore.load(stateDir: profileStateDir)

            // Parse optional `@g` / `@g2` syntax when single prompt is provided.
            var cleanedPrompt = rawPrompt ?? ""
            var effectiveIntent = requestedIntent
            var effectiveModelRaw = topExplicitModelRaw
            var effectiveLevelRaw = topExplicitLevelRaw
            var strictModel = topExplicitModelRaw != nil
            var strictLevel = topExplicitLevelRaw != nil
            var effectiveDiff = topDiff
            var parsedCompareTasks: [String]? = nil
            var rawTaskItems: [JSONValue] = []

            if hasTasksArg {
                rawTaskItems = try parseRawTasksArray(args["tasks"])
            } else if let rawPrompt, !rawPrompt.isEmpty {
                let parsed = try CommandParser.parse(rawPrompt)
                switch parsed {
                case .status(let includeModels):
                    return await handleDoctor(args: ["include_models": .bool(includeModels)])
                case .ask(let askCmd):
                    cleanedPrompt = askCmd.prompt
                    if askCmd.strictModel && effectiveModelRaw == nil {
                        effectiveModelRaw = askCmd.model
                        strictModel = true
                    }
                    if askCmd.strictLevel && effectiveLevelRaw == nil {
                        effectiveLevelRaw = askCmd.level
                        strictLevel = true
                    }
                    if askCmd.hasExplicitIntent {
                        if effectiveIntent == .auto {
                            switch askCmd.preset {
                            case .think: effectiveIntent = .deep
                            case .review: effectiveIntent = .review
                            case .compare: effectiveIntent = .brainstorm
                            case .code:
                                effectiveIntent = .quick
                                if effectiveModelRaw == nil { effectiveModelRaw = askCmd.model }
                                if effectiveLevelRaw == nil { effectiveLevelRaw = askCmd.level }
                            case .default: break
                            }
                        }
                        if askCmd.preset == .review, effectiveDiff == nil, let cmdDiff = askCmd.diff {
                            effectiveDiff = cmdDiff
                        }
                        if askCmd.preset == .compare, askCmd.tasks.count > 1 {
                            parsedCompareTasks = askCmd.tasks
                        }
                    }
                }
            } else {
                return .error("Tool 'dispatch' requires a non-empty 'prompt' or 'tasks' array (1-4 items).")
            }

            let hasTaskObjects = rawTaskItems.contains { $0.objectValue != nil }
            let anyTaskNeedsFactory = rawTaskItems.contains { item in
                guard let obj = item.objectValue else { return false }
                let sm = trimmedString(obj["slot_mode"])?.lowercased()
                return sm == "git" || sm == "pack" || trimmedString(obj["source_repo"]) != nil || Self.isNonNoneQC(obj["qc"])
            }

            // 1. Factory delegation for isolated 4-slot builds (`slot_mode: git|pack`, `source_repo`, or local QC).
            if topSlotMode == "git" || topSlotMode == "pack" || topSourceRepo != nil || hasNonNoneQC || anyTaskNeedsFactory {
                if engine == "api" {
                    return .error("Engine 'api' cannot be combined with isolated slot_mode/source_repo/qc; use engine='auto' or 'desktop'.")
                }
                return try await handleDispatchFactory(
                    args: args,
                    cleanedPrompt: cleanedPrompt,
                    rawTaskItems: rawTaskItems,
                    parsedCompareTasks: parsedCompareTasks,
                    requestedIntent: effectiveIntent,
                    profile: activeProfile,
                    explicitModelRaw: effectiveModelRaw,
                    topFolder: topFolder,
                    topSourceRepo: topSourceRepo,
                    topSlotMode: topSlotMode,
                    engine: engine,
                    qcVal: qcVal,
                    topFiles: topFiles,
                    topRepoDir: topRepoDir,
                    topGlobs: topGlobs,
                    topDiff: effectiveDiff,
                    topOutputFile: topValidatedOutputFile,
                    waitSeconds: waitSeconds,
                    noWait: noWait
                )
            }

            // 2. Explicit API engine delegation (runs strictly off UILock, zero Gemini.app popovers).
            if engine == "api" {
                if topFolder != nil || topExplicitMode == .task {
                    return .error("Engine 'api' cannot run Task mode or mount a local folder; use engine='desktop' or omit 'folder'.")
                }
                return try await handleDispatchApi(
                    args: args,
                    cleanedPrompt: cleanedPrompt,
                    rawTaskItems: rawTaskItems,
                    parsedCompareTasks: parsedCompareTasks,
                    requestedIntent: effectiveIntent,
                    profile: activeProfile,
                    parallel: parallel,
                    explicitModelRaw: effectiveModelRaw,
                    topFiles: topFiles,
                    topRepoDir: topRepoDir,
                    topGlobs: topGlobs,
                    topDiff: effectiveDiff,
                    topDiffExplicit: topDiffExplicit,
                    topOutputFile: topValidatedOutputFile
                )
            }

            // 3. SmartRouter dry pre-plan (0ms, zero UI) to check auto-API eligibility & capability need.
            if !hasTaskObjects {
                let stringTasks: [String]? = hasTasksArg
                    ? try rawTaskItems.map { item -> String in
                        guard let s = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                            throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string or task object.")
                        }
                        return s
                    }
                    : parsedCompareTasks

                let prePlan = try SmartRouter.resolvePlan(
                    prompt: cleanedPrompt,
                    requestedIntent: effectiveIntent,
                    profile: activeProfile,
                    explicitMode: topExplicitMode,
                    explicitModel: effectiveModelRaw,
                    explicitLevel: effectiveLevelRaw,
                    strictModel: strictModel,
                    strictLevel: strictLevel,
                    parallel: parallel,
                    hasFolder: topFolder != nil,
                    hasSourceRepo: false,
                    hasDiff: effectiveDiff != nil,
                    hasFiles: !topFiles.isEmpty,
                    availableModels: [],
                    availableLevelsByModel: [:],
                    tasks: stringTasks,
                    keepHistory: topKeepHistory
                )

                // Auto-API routing when engine == "auto", pure text single Ask turn, and API pool reports ready.
                if engine == "auto",
                   !hasTasksArg,
                   prePlan.mode == .ask,
                   prePlan.tracks.count == 1,
                   topFolder == nil,
                   topRepoDir == nil,
                   effectiveDiff == nil,
                   !strictModel,
                   !strictLevel {
                    let routeOut = await apiModule.execute(args: [
                        "action": .string("route"),
                        "engine": .string("auto"),
                        "slot_mode": .string("none"),
                    ])
                    if !routeOut.isError,
                       routeOut.payload["engine"]?.stringValue?.lowercased() == "api",
                       routeOut.payload["ready"]?.boolValue == true {
                        return try await handleDispatchApi(
                            args: args,
                            cleanedPrompt: cleanedPrompt,
                            rawTaskItems: [],
                            parsedCompareTasks: nil,
                            requestedIntent: prePlan.resolvedIntent,
                            profile: activeProfile,
                            parallel: false,
                            explicitModelRaw: effectiveModelRaw,
                            topFiles: topFiles,
                            topRepoDir: nil,
                            topGlobs: [],
                            topDiff: nil,
                            topDiffExplicit: false,
                            topOutputFile: topValidatedOutputFile
                        )
                    }
                }

                // Query real driver capabilities ONLY when model/level resolution actually needs them.
                let needsCapabilities = Self.planNeedsCapabilityProbe(
                    plan: prePlan,
                    strictModel: strictModel,
                    strictLevel: strictLevel
                )
                let availModels: [String]
                let availLevels: [String: [String]]
                if needsCapabilities {
                    let doc = await uiLock.withLock {
                        await driver.doctor(includeModels: true, includeFolders: false)
                    }
                    availModels = doc.availableModels
                    availLevels = doc.availableLevelsByModel
                } else {
                    availModels = []
                    availLevels = [:]
                }

                let plan = needsCapabilities
                    ? try SmartRouter.resolvePlan(
                        prompt: cleanedPrompt,
                        requestedIntent: effectiveIntent,
                        profile: activeProfile,
                        explicitMode: topExplicitMode,
                        explicitModel: effectiveModelRaw,
                        explicitLevel: effectiveLevelRaw,
                        strictModel: strictModel,
                        strictLevel: strictLevel,
                        parallel: parallel,
                        hasFolder: topFolder != nil,
                        hasSourceRepo: false,
                        hasDiff: effectiveDiff != nil,
                        hasFiles: !topFiles.isEmpty,
                        availableModels: availModels,
                        availableLevelsByModel: availLevels,
                        tasks: stringTasks,
                        keepHistory: topKeepHistory
                    )
                    : prePlan

                let specs: [BatchTaskSpec] = plan.tracks.map { track in
                    let effDiff = effectiveDiff ?? (track.attachDiff ? "working" : nil)
                    return BatchTaskSpec(
                        title: track.roleLabel,
                        roleLabel: track.roleLabel,
                        prompt: track.prompt,
                        mode: plan.mode,
                        model: track.model,
                        level: plan.mode == .task ? nil : track.level,
                        strictModel: strictModel,
                        strictLevel: strictLevel,
                        folder: topFolder,
                        keepHistory: track.keepHistory,
                        outputFile: plan.tracks.count == 1 ? topValidatedOutputFile : nil,
                        files: topFiles,
                        repoDir: topRepoDir,
                        globs: topGlobs,
                        diff: effDiff,
                        diffWasExplicit: topDiffExplicit,
                        routingNote: track.note
                    )
                }

                return try await executePlannedDesktopSpecs(
                    specs: specs,
                    routing: Self.routingSummaryJSON(plan: plan, engine: "desktop"),
                    topValidatedOutputFile: topValidatedOutputFile,
                    waitSeconds: waitSeconds,
                    noWait: noWait
                )
            }

            // 4. Multi-task dispatch with task objects in `tasks`.
            var taskObjectsNeedingCaps = false
            struct ParsedTaskObj {
                var title: String?
                var prompt: String
                var explicitMode: GeminiMode?
                var explicitModel: String?
                var explicitLevel: String?
                var strictModel: Bool
                var strictLevel: Bool
                var folder: String?
                var keepHistory: Bool?
                var outputFile: String?
                var files: [ContextFileInput]
                var repoDir: String?
                var globs: [String]
                var diff: String?
                var diffWasExplicit: Bool
                var prePlan: RoutingPlan
            }

            var parsedObjs: [ParsedTaskObj] = []
            for item in rawTaskItems {
                if let text = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    guard !text.isEmpty else {
                        throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string or task object.")
                    }
                    let subPlan = try SmartRouter.resolvePlan(
                        prompt: text,
                        requestedIntent: effectiveIntent,
                        profile: activeProfile,
                        explicitMode: topExplicitMode,
                        explicitModel: effectiveModelRaw,
                        explicitLevel: effectiveLevelRaw,
                        strictModel: strictModel,
                        strictLevel: strictLevel,
                        parallel: false,
                        hasFolder: topFolder != nil,
                        hasSourceRepo: false,
                        hasDiff: effectiveDiff != nil,
                        hasFiles: !topFiles.isEmpty,
                        keepHistory: (topKeepHistory ?? false) || rawTaskItems.count > 1
                    )
                    if Self.planNeedsCapabilityProbe(plan: subPlan, strictModel: strictModel, strictLevel: strictLevel) {
                        taskObjectsNeedingCaps = true
                    }
                    parsedObjs.append(
                        ParsedTaskObj(
                            title: nil,
                            prompt: text,
                            explicitMode: topExplicitMode,
                            explicitModel: effectiveModelRaw,
                            explicitLevel: effectiveLevelRaw,
                            strictModel: strictModel,
                            strictLevel: strictLevel,
                            folder: topFolder,
                            keepHistory: (topKeepHistory ?? false) || rawTaskItems.count > 1,
                            outputFile: rawTaskItems.count == 1 ? topValidatedOutputFile : nil,
                            files: topFiles,
                            repoDir: topRepoDir,
                            globs: topGlobs,
                            diff: effectiveDiff,
                            diffWasExplicit: topDiffExplicit,
                            prePlan: subPlan
                        )
                    )
                } else if let obj = item.objectValue {
                    guard let pText = trimmedString(obj["prompt"]) else {
                        throw CommandParseError.invalidInput("Each task object in 'tasks' requires a non-empty 'prompt' string.")
                    }
                    let tTitle = trimmedString(obj["title"])
                    let tFolderRaw = trimmedString(obj["folder"]) ?? trimmedString(obj["workspace_dir"])
                    let tFolder: String? = try tFolderRaw.map { try Security.validateMountFolderPath($0) } ?? topFolder
                    let tExplicitMode = try parseModeArg(obj["mode"]) ?? topExplicitMode
                    if tExplicitMode == .ask && tFolder != nil {
                        return .error("Parameter 'folder' can only be used in 'task' mode.")
                    }
                    let tModel = trimmedString(obj["model"]) ?? effectiveModelRaw
                    let tLevel = trimmedString(obj["level"]) ?? effectiveLevelRaw
                    let tStrictModel = tModel != nil
                    let tStrictLevel = tLevel != nil
                    let tKeepHistory = (obj["keep_history"]?.boolValue ?? topKeepHistory ?? false) || rawTaskItems.count > 1
                    let tOutput: String? = try trimmedString(obj["output_file"]).map { try Security.validateOutputPath($0) }
                        ?? (rawTaskItems.count == 1 ? topValidatedOutputFile : nil)
                    let tFilesVal = firstPresent(obj, keys: ["files", "context_files"])
                    let tFiles = tFilesVal != nil ? try parseFilesArg(tFilesVal) : topFiles
                    let tRepo = trimmedString(firstPresent(obj, keys: ["repo", "repo_dir"])) ?? topRepoDir
                    let tGlobsVal = firstPresent(obj, keys: ["globs", "repo_globs"])
                    let tGlobs = tGlobsVal != nil ? try parseGlobsArg(tGlobsVal) : topGlobs
                    let tDiffVal = firstPresent(obj, keys: ["diff", "git_diff"])
                    let tDiff = tDiffVal != nil ? try parseDiffArg(tDiffVal) : effectiveDiff
                    let tDiffExplicit = tDiffVal != nil ? (tDiff != nil) : topDiffExplicit

                    let subPlan = try SmartRouter.resolvePlan(
                        prompt: pText,
                        requestedIntent: effectiveIntent,
                        profile: activeProfile,
                        explicitMode: tExplicitMode,
                        explicitModel: tModel,
                        explicitLevel: tLevel,
                        strictModel: tStrictModel,
                        strictLevel: tStrictLevel,
                        parallel: false,
                        hasFolder: tFolder != nil,
                        hasSourceRepo: false,
                        hasDiff: tDiff != nil,
                        hasFiles: !tFiles.isEmpty,
                        keepHistory: tKeepHistory
                    )
                    if Self.planNeedsCapabilityProbe(plan: subPlan, strictModel: tStrictModel, strictLevel: tStrictLevel) {
                        taskObjectsNeedingCaps = true
                    }
                    parsedObjs.append(
                        ParsedTaskObj(
                            title: tTitle,
                            prompt: pText,
                            explicitMode: tExplicitMode,
                            explicitModel: tModel,
                            explicitLevel: tLevel,
                            strictModel: tStrictModel,
                            strictLevel: tStrictLevel,
                            folder: tFolder,
                            keepHistory: tKeepHistory,
                            outputFile: tOutput,
                            files: tFiles,
                            repoDir: tRepo,
                            globs: tGlobs,
                            diff: tDiff,
                            diffWasExplicit: tDiffExplicit,
                            prePlan: subPlan
                        )
                    )
                } else {
                    throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string or task object.")
                }
            }

            let availModels: [String]
            let availLevels: [String: [String]]
            if taskObjectsNeedingCaps {
                let doc = await uiLock.withLock {
                    await driver.doctor(includeModels: true, includeFolders: false)
                }
                availModels = doc.availableModels
                availLevels = doc.availableLevelsByModel
            } else {
                availModels = []
                availLevels = [:]
            }

            var specs: [BatchTaskSpec] = []
            var roles: [String] = []
            var resolvedMode: GeminiMode = .ask
            var firstIntent: DispatchIntent = effectiveIntent == .auto ? .quick : effectiveIntent

            for (idx, item) in parsedObjs.enumerated() {
                let finalSubPlan = taskObjectsNeedingCaps
                    ? try SmartRouter.resolvePlan(
                        prompt: item.prompt,
                        requestedIntent: effectiveIntent,
                        profile: activeProfile,
                        explicitMode: item.explicitMode,
                        explicitModel: item.explicitModel,
                        explicitLevel: item.explicitLevel,
                        strictModel: item.strictModel,
                        strictLevel: item.strictLevel,
                        parallel: false,
                        hasFolder: item.folder != nil,
                        hasSourceRepo: false,
                        hasDiff: item.diff != nil,
                        hasFiles: !item.files.isEmpty,
                        availableModels: availModels,
                        availableLevelsByModel: availLevels,
                        keepHistory: item.keepHistory
                    )
                    : item.prePlan
                if idx == 0 { firstIntent = finalSubPlan.resolvedIntent }
                if finalSubPlan.mode == .task { resolvedMode = .task }
                guard let track = finalSubPlan.tracks.first else { continue }
                let role = item.title ?? track.roleLabel
                if let role { roles.append(role) }
                specs.append(
                    BatchTaskSpec(
                        title: role,
                        roleLabel: role,
                        prompt: track.prompt,
                        mode: finalSubPlan.mode,
                        model: track.model,
                        level: finalSubPlan.mode == .task ? nil : track.level,
                        strictModel: item.strictModel,
                        strictLevel: item.strictLevel,
                        folder: item.folder,
                        keepHistory: track.keepHistory || parsedObjs.count > 1,
                        outputFile: item.outputFile,
                        files: item.files,
                        repoDir: item.repoDir,
                        globs: item.globs,
                        diff: item.diff ?? (track.attachDiff ? "working" : nil),
                        diffWasExplicit: item.diffWasExplicit,
                        routingNote: track.note
                    )
                )
            }

            let routingJSON: JSONValue = .object([
                "intent": .string(firstIntent.rawValue),
                "profile": .string(activeProfile.rawValue),
                "mode": .string(resolvedMode.rawValue),
                "engine": .string("desktop"),
                "track_count": .int(specs.count),
                "roles": .array(roles.map(JSONValue.string)),
            ])

            return try await executePlannedDesktopSpecs(
                specs: specs,
                routing: routingJSON,
                topValidatedOutputFile: topValidatedOutputFile,
                waitSeconds: waitSeconds,
                noWait: noWait
            )
        } catch {
            return ToolCallOutcome.fromError(error)
        }
    }

    private func handleDispatchFactory(
        args: [String: JSONValue],
        cleanedPrompt: String,
        rawTaskItems: [JSONValue],
        parsedCompareTasks: [String]?,
        requestedIntent: DispatchIntent,
        profile: RoutingProfile,
        explicitModelRaw: String?,
        topFolder: String?,
        topSourceRepo: String?,
        topSlotMode: String?,
        engine: String,
        qcVal: JSONValue?,
        topFiles: [ContextFileInput],
        topRepoDir: String?,
        topGlobs: [String],
        topDiff: String?,
        topOutputFile: String?,
        waitSeconds: Int,
        noWait: Bool
    ) async throws -> ToolCallOutcome {
        let effectiveSlotMode = topSlotMode ?? (topSourceRepo != nil ? "git" : "pack")
        let dryPlan = try SmartRouter.resolvePlan(
            prompt: cleanedPrompt,
            requestedIntent: requestedIntent == .auto ? .build : requestedIntent,
            profile: profile,
            explicitMode: .task,
            explicitModel: explicitModelRaw,
            explicitLevel: nil,
            strictModel: false,
            strictLevel: false,
            parallel: false,
            hasFolder: topFolder != nil,
            hasSourceRepo: topSourceRepo != nil,
            hasDiff: topDiff != nil,
            hasFiles: !topFiles.isEmpty,
            tasks: parsedCompareTasks
        )
        let defaultModel = dryPlan.tracks.first?.model ?? profile.defaultDesktopModel

        var enqueueArgs: [String: JSONValue] = ["action": .string("enqueue")]
        if let stateRoot = trimmedString(args["state_root"]) { enqueueArgs["state_root"] = .string(stateRoot) }
        if let slotsRoot = trimmedString(args["slots_root"]) { enqueueArgs["slots_root"] = .string(slotsRoot) }

        if !rawTaskItems.isEmpty {
            var factoryTasks: [JSONValue] = []
            for item in rawTaskItems {
                var tObj: [String: JSONValue]
                if let s = item.stringValue {
                    tObj = ["prompt": .string(s)]
                } else if let d = item.objectValue {
                    tObj = d
                } else {
                    throw CommandParseError.invalidInput("Each item in 'tasks' must be a string or object.")
                }
                if tObj["engine"] == nil { tObj["engine"] = .string(engine) }
                if tObj["model"] == nil { tObj["model"] = .string(defaultModel) }
                if tObj["slot_mode"] == nil { tObj["slot_mode"] = .string(effectiveSlotMode) }
                if tObj["source_repo"] == nil, let topSourceRepo { tObj["source_repo"] = .string(topSourceRepo) }
                if tObj["folder"] == nil, let topFolder { tObj["folder"] = .string(topFolder) }
                if tObj["qc"] == nil, let qcVal { tObj["qc"] = qcVal }
                if tObj["output_file"] == nil, rawTaskItems.count == 1, let topOutputFile { tObj["output_file"] = .string(topOutputFile) }
                // Task mode selects model only; strip level cleanly.
                tObj.removeValue(forKey: "level")
                factoryTasks.append(.object(tObj))
            }
            enqueueArgs["tasks"] = .array(factoryTasks)
        } else {
            let finalPrompt: String
            if !topFiles.isEmpty || topRepoDir != nil || topDiff != nil {
                finalPrompt = try ContextPacker.pack(
                    basePrompt: cleanedPrompt,
                    files: topFiles,
                    repoDir: topRepoDir,
                    repoGlobs: topGlobs,
                    diff: topDiff
                ).prompt
            } else {
                finalPrompt = cleanedPrompt
            }
            enqueueArgs["prompt"] = .string(finalPrompt)
            enqueueArgs["engine"] = .string(engine)
            enqueueArgs["model"] = .string(defaultModel)
            enqueueArgs["slot_mode"] = .string(effectiveSlotMode)
            if let topSourceRepo { enqueueArgs["source_repo"] = .string(topSourceRepo) }
            if let topFolder { enqueueArgs["folder"] = .string(topFolder) }
            if let qcVal { enqueueArgs["qc"] = qcVal }
            if let topOutputFile { enqueueArgs["output_file"] = .string(topOutputFile) }
            if let title = trimmedString(args["title"]) { enqueueArgs["title"] = .string(title) }
            if let gitStrategy = trimmedString(args["git_strategy"]) { enqueueArgs["git_strategy"] = .string(gitStrategy) }
            if let baseRef = trimmedString(args["base_ref"]) { enqueueArgs["base_ref"] = .string(baseRef) }
            if let branch = trimmedString(args["branch"]) { enqueueArgs["branch"] = .string(branch) }
        }

        let enqOut = await factoryModule.execute(args: enqueueArgs)
        if enqOut.isError || enqOut.payload["ok"]?.boolValue == false {
            return enqOut
        }

        var tickArgs: [String: JSONValue] = ["action": .string("tick")]
        if let stateRoot = trimmedString(args["state_root"]) { tickArgs["state_root"] = .string(stateRoot) }
        if let slotsRoot = trimmedString(args["slots_root"]) { tickArgs["slots_root"] = .string(slotsRoot) }
        if noWait {
            tickArgs["max_wait_sec"] = .double(0)
        } else if let rawMax = args["max_wait_sec"] {
            tickArgs["max_wait_sec"] = rawMax
        } else if let override = deadlineOverrideSeconds {
            tickArgs["max_wait_sec"] = .double(min(120.0, max(0.0, override)))
        } else if args["wait_seconds"] != nil {
            tickArgs["max_wait_sec"] = .double(Double(waitSeconds))
        } else {
            tickArgs["max_wait_sec"] = .double(0)
        }

        let tickOut = await factoryModule.execute(args: tickArgs)
        let trackCount = rawTaskItems.isEmpty ? 1 : rawTaskItems.count
        let routingJSON: JSONValue = .object([
            "intent": .string(dryPlan.resolvedIntent.rawValue),
            "profile": .string(profile.rawValue),
            "mode": .string("task"),
            "engine": .string("factory"),
            "slot_mode": .string(effectiveSlotMode),
            "track_count": .int(trackCount),
            "roles": .array([]),
        ])

        var payload: [String: JSONValue] = [
            "ok": .bool(!tickOut.isError && (tickOut.payload["ok"]?.boolValue ?? true)),
            "version": .string(Tools.version),
            "delegated_to": .string("factory"),
            "routing": routingJSON,
            "enqueued_count": enqOut.payload["enqueued_count"] ?? .int(trackCount),
            "task_ids": enqOut.payload["task_ids"] ?? .array([]),
            "enqueued": enqOut.payload,
            "tick": tickOut.payload,
        ]
        if let approvals = tickOut.payload["needs_approval_tasks"]?.arrayValue, !approvals.isEmpty {
            payload["needs_approval_tasks"] = .array(approvals)
        }
        return ToolCallOutcome(payload: .object(payload), isError: tickOut.isError)
    }

    private func handleDispatchApi(
        args: [String: JSONValue],
        cleanedPrompt: String,
        rawTaskItems: [JSONValue],
        parsedCompareTasks: [String]?,
        requestedIntent: DispatchIntent,
        profile: RoutingProfile,
        parallel: Bool?,
        explicitModelRaw: String?,
        topFiles: [ContextFileInput],
        topRepoDir: String?,
        topGlobs: [String],
        topDiff: String?,
        topDiffExplicit: Bool,
        topOutputFile: String?
    ) async throws -> ToolCallOutcome {
        let resolvedIntent = requestedIntent == .auto
            ? SmartRouter.classifyIntent(
                prompt: cleanedPrompt,
                hasFolder: false,
                hasSourceRepo: false,
                hasDiff: topDiff != nil,
                hasFiles: !topFiles.isEmpty
            )
            : requestedIntent

        let apiModel = Self.mapModelForApi(explicitModelRaw)
        let promptsToRun: [(role: String?, prompt: String, outputFile: String?)]
        if !rawTaskItems.isEmpty {
            promptsToRun = try rawTaskItems.map { item in
                if let s = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    return (nil, s, rawTaskItems.count == 1 ? topOutputFile : nil)
                } else if let obj = item.objectValue, let p = trimmedString(obj["prompt"]) {
                    let out = try trimmedString(obj["output_file"]).map { try Security.validateOutputPath($0) }
                        ?? (rawTaskItems.count == 1 ? topOutputFile : nil)
                    return (trimmedString(obj["title"]), p, out)
                } else {
                    throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string or task object.")
                }
            }
        } else if let cmp = parsedCompareTasks, !cmp.isEmpty {
            promptsToRun = cmp.map { (nil, $0, nil) }
        } else {
            let packedPrompt: String
            let diffToPack = (topDiff != nil && !topDiffExplicit && topRepoDir == nil) ? nil : topDiff
            if !topFiles.isEmpty || topRepoDir != nil || diffToPack != nil {
                packedPrompt = try ContextPacker.pack(
                    basePrompt: cleanedPrompt,
                    files: topFiles,
                    repoDir: topRepoDir,
                    repoGlobs: topGlobs,
                    diff: diffToPack
                ).prompt
            } else {
                packedPrompt = cleanedPrompt
            }
            promptsToRun = [(nil, packedPrompt, topOutputFile)]
        }

        let roles = promptsToRun.compactMap(\.role)
        let routingJSON: JSONValue = .object([
            "intent": .string(resolvedIntent.rawValue),
            "profile": .string(profile.rawValue),
            "mode": .string("ask"),
            "engine": .string("api"),
            "track_count": .int(promptsToRun.count),
            "roles": .array(roles.map(JSONValue.string)),
        ])

        if promptsToRun.count == 1 {
            let item = promptsToRun[0]
            var runArgs: [String: JSONValue] = [
                "action": .string("run"),
                "prompt": .string(item.prompt),
            ]
            if let apiModel { runArgs["model"] = .string(apiModel) }
            if let out = item.outputFile { runArgs["output_file"] = .string(out) }
            if let cmd = trimmedString(args["command"]) { runArgs["command"] = .string(cmd) }
            if let sys = args["system"]?.stringValue { runArgs["system"] = .string(sys) }
            if let inputs = args["input_files"], inputs != .null { runArgs["input_files"] = inputs }
            if let dry = args["dry_run"]?.boolValue { runArgs["dry_run"] = .bool(dry) }

            let outcome = await apiModule.execute(args: runArgs)
            var obj = outcome.payload.objectValue ?? [:]
            obj["version"] = .string(Tools.version)
            obj["delegated_to"] = .string("api")
            obj["routing"] = routingJSON
            if obj["markdown"] == nil, let text = obj["text"]?.stringValue {
                obj["markdown"] = .string(text)
            }
            return ToolCallOutcome(payload: .object(obj), isError: outcome.isError)
        }

        var outcomes: [ToolCallOutcome] = Array(repeating: .error("pending"), count: promptsToRun.count)
        await withTaskGroup(of: (Int, ToolCallOutcome).self) { group in
            for (idx, item) in promptsToRun.enumerated() {
                group.addTask {
                    var runArgs: [String: JSONValue] = [
                        "action": .string("run"),
                        "prompt": .string(item.prompt),
                    ]
                    if let apiModel { runArgs["model"] = .string(apiModel) }
                    if let out = item.outputFile { runArgs["output_file"] = .string(out) }
                    let res = await apiModule.execute(args: runArgs)
                    return (idx, res)
                }
            }
            for await (idx, res) in group {
                outcomes[idx] = res
            }
        }

        let anyFailed = outcomes.contains { $0.isError || $0.payload["ok"]?.boolValue == false }
        let itemsJSON: [JSONValue] = outcomes.enumerated().map { idx, out in
            var obj = out.payload.objectValue ?? [:]
            if let role = promptsToRun[idx].role { obj["role"] = .string(role) }
            if obj["markdown"] == nil, let text = obj["text"]?.stringValue { obj["markdown"] = .string(text) }
            return .object(obj)
        }
        return ToolCallOutcome(
            payload: .object([
                "ok": .bool(!anyFailed),
                "version": .string(Tools.version),
                "delegated_to": .string("api"),
                "parallel": .bool(true),
                "routing": routingJSON,
                "results": .array(itemsJSON),
                "tasks": .array(itemsJSON),
            ]),
            isError: anyFailed
        )
    }

    private func executePlannedDesktopSpecs(
        specs: [BatchTaskSpec],
        routing: JSONValue,
        topValidatedOutputFile: String?,
        waitSeconds: Int,
        noWait: Bool
    ) async throws -> ToolCallOutcome {
        // Enforce non-overlapping folder guard across concurrent tasks.
        if specs.count > 1 {
            for i in 0..<specs.count {
                guard let folderI = specs[i].folder else { continue }
                for j in (i + 1)..<specs.count {
                    guard let folderJ = specs[j].folder else { continue }
                    if Security.pathsOverlap(folderI, folderJ) {
                        return .error(
                            "Security redline: concurrent tasks \(i + 1) and \(j + 1) mount overlapping folders ('\(folderI)' vs '\(folderJ)'). Assign distinct non-overlapping folders per task."
                        )
                    }
                }
            }
        }

        // Pack context per track cleanly without sentinel collision.
        var packedPrompts: [String] = []
        packedPrompts.reserveCapacity(specs.count)
        for spec in specs {
            let repoDirClean = spec.repoDir?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasRepo = repoDirClean != nil && !(repoDirClean!.isEmpty)
            let diffToPack: String?
            if spec.diff != nil && !spec.diffWasExplicit && !hasRepo {
                diffToPack = nil
            } else {
                diffToPack = spec.diff
            }
            let packed = try ContextPacker.pack(
                basePrompt: spec.prompt,
                files: spec.files,
                repoDir: hasRepo ? repoDirClean : nil,
                repoGlobs: spec.globs,
                diff: diffToPack
            )
            packedPrompts.append(packed.prompt)
        }

        // Submit serially under UILock (Task mode strictly enforces level: nil).
        var submittedJobs: [JobState] = []
        submittedJobs.reserveCapacity(specs.count)
        for (idx, spec) in specs.enumerated() {
            let effectiveLevel = spec.mode == .task ? nil : spec.level
            let req = SubmitRequest(
                prompt: packedPrompts[idx],
                mode: spec.mode,
                model: spec.model,
                level: effectiveLevel,
                keepHistory: spec.keepHistory,
                folder: spec.folder
            )
            let submitRes = try await uiLock.withLock {
                try await driver.submit(req)
            }
            let combinedNote = [spec.routingNote, submitRes.note]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "; ")
            let job = await jobStore.createJob(
                conversation: submitRes.conversation,
                model: submitRes.appliedModel,
                level: spec.mode == .task ? nil : submitRes.appliedLevel,
                mode: spec.mode,
                keepHistory: spec.keepHistory,
                note: combinedNote.isEmpty ? nil : combinedNote,
                folder: submitRes.appliedFolder ?? spec.folder,
                outputFile: spec.outputFile,
                title: spec.title ?? spec.roleLabel
            )
            submittedJobs.append(job)
        }

        if noWait {
            if submittedJobs.count == 1 {
                var obj = jobToJSONObj(submittedJobs[0])
                obj["routing"] = routing
                if let role = specs[0].roleLabel { obj["role"] = .string(role) }
                return ToolCallOutcome(payload: .object(obj), isError: submittedJobs[0].status == .failed)
            }
            let items: [JSONValue] = submittedJobs.enumerated().map { idx, job in
                var obj = jobToJSONObj(job)
                if let role = specs[idx].roleLabel { obj["role"] = .string(role) }
                return .object(obj)
            }
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(true),
                    "version": .string(Tools.version),
                    "parallel": .bool(true),
                    "routing": routing,
                    "results": .array(items),
                    "tasks": .array(items),
                ]),
                isError: false
            )
        }

        // Wait concurrently while preserving sibling results if one track encounters a DriverError.
        var waitResults: [Result<JobState, Error>] = submittedJobs.map { .success($0) }
        await withTaskGroup(of: (Int, Result<JobState, Error>).self) { group in
            for (idx, job) in submittedJobs.enumerated() {
                group.addTask {
                    do {
                        let waited = try await JobWaiter.waitForTurn(
                            jobId: job.jobId,
                            jobStore: jobStore,
                            driver: driver,
                            uiLock: uiLock,
                            waitSeconds: waitSeconds,
                            pollIntervalNanoseconds: pollIntervalNanoseconds,
                            deadlineOverrideSeconds: deadlineOverrideSeconds
                        )
                        return (idx, .success(waited))
                    } catch {
                        return (idx, .failure(error))
                    }
                }
            }
            for await (idx, outcome) in group {
                waitResults[idx] = outcome
            }
        }

        if waitResults.count == 1 {
            switch waitResults[0] {
            case .failure(let err):
                return ToolCallOutcome.fromError(err)
            case .success(let job):
                let finalJob = try await flushJobOutputIfNeeded(job)
                var obj = jobToJSONObj(finalJob)
                obj["routing"] = routing
                if let role = specs[0].roleLabel { obj["role"] = .string(role) }
                if let saved = finalJob.savedTo {
                    obj["output_file"] = .string(saved)
                    obj["saved_to"] = .string(saved)
                }
                return ToolCallOutcome(payload: .object(obj), isError: finalJob.status == .failed)
            }
        }

        var finalJobsOrErrors: [(job: JobState?, error: Error?)] = []
        for res in waitResults {
            switch res {
            case .success(let job):
                let flushed = try await flushJobOutputIfNeeded(job)
                finalJobsOrErrors.append((flushed, nil))
            case .failure(let err):
                finalJobsOrErrors.append((nil, err))
            }
        }

        var writtenCombinedPath: String? = nil
        if let topValidatedOutputFile,
           finalJobsOrErrors.allSatisfy({ $0.job?.status == .done }) {
            let completedJobs = finalJobsOrErrors.compactMap(\.job)
            let sections = completedJobs.enumerated().map { idx, job -> String in
                let footer = JobStore.formatFooter(
                    model: job.model,
                    level: job.level,
                    elapsedSeconds: job.elapsedSeconds,
                    isTemporary: job.conversation.isTemporary,
                    mode: job.mode
                )
                let heading = job.title ?? "Task \(idx + 1)"
                return "## \(heading)\n\n\(job.markdown ?? "")\n\n\(footer)"
            }
            writtenCombinedPath = try Security.writeExplicitOutput(
                to: topValidatedOutputFile,
                content: sections.joined(separator: "\n\n---\n\n") + "\n"
            )
        }

        var items: [JSONValue] = []
        var approvals: [JSONValue] = []
        var anyFailed = false
        for (idx, entry) in finalJobsOrErrors.enumerated() {
            if let job = entry.job {
                if job.status == .failed { anyFailed = true }
                if job.status == .needsApproval {
                    approvals.append(approvalEntryJSON(for: job))
                }
                var obj = jobToJSONObj(job)
                if let role = specs[idx].roleLabel { obj["role"] = .string(role) }
                items.append(.object(obj))
            } else if let err = entry.error {
                anyFailed = true
                let baseJob = submittedJobs[idx]
                var errObj = ToolCallOutcome.fromError(err).payload.objectValue ?? [:]
                errObj["job_id"] = .string(baseJob.jobId)
                errObj["conversation_id"] = .string(baseJob.conversation.id)
                errObj["conv_id"] = .string(baseJob.conversation.id)
                errObj["status"] = .string(JobStatus.failed.rawValue)
                if let role = specs[idx].roleLabel { errObj["role"] = .string(role) }
                items.append(.object(errObj))
            }
        }

        var obj: [String: JSONValue] = [
            "ok": .bool(!anyFailed),
            "version": .string(Tools.version),
            "parallel": .bool(true),
            "routing": routing,
            "results": .array(items),
            "tasks": .array(items),
        ]
        if !approvals.isEmpty {
            obj["approval_required"] = .array(approvals)
        }
        if let writtenCombinedPath {
            obj["output_file"] = .string(writtenCombinedPath)
            obj["saved_to"] = .string(writtenCombinedPath)
        }
        return ToolCallOutcome(payload: .object(obj), isError: false)
    }

    // MARK: - v3 Diamond Tool 2: continue

    private func handleContinue(args: [String: JSONValue]) async -> ToolCallOutcome {
        let rawAction = trimmedString(args["action"])?.lowercased()
        let jobId = trimmedString(args["job_id"])
        let convId = trimmedString(args["conversation_id"]) ?? trimmedString(args["conv_id"])
        let taskId = trimmedString(args["task_id"])
        let prompt = trimmedString(args["prompt"])
        let approveButton = trimmedString(args["approve_button"])

        let action: String
        if let rawAction {
            guard ["wait", "reply", "approve", "tick", "cancel"].contains(rawAction) else {
                return .error("Invalid continue action '\(rawAction)'. Expected: wait, reply, approve, tick, or cancel.")
            }
            action = rawAction
        } else if approveButton != nil {
            action = "approve"
        } else if prompt != nil {
            action = "reply"
        } else if jobId == nil && convId == nil && taskId == nil {
            action = "tick"
        } else {
            action = "wait"
        }

        switch action {
        case "wait":
            if jobId != nil {
                return await handleWait(args: args)
            }
            if let convId {
                guard let found = await jobStore.findJob(byConversationId: convId) else {
                    return .error("No active job found for conversation '\(convId)'. Pass 'job_id' or send a 'reply'.")
                }
                var waitArgs = args
                waitArgs["job_id"] = .string(found.jobId)
                return await handleWait(args: waitArgs)
            }
            if let taskId {
                var statusArgs: [String: JSONValue] = ["action": .string("status"), "task_id": .string(taskId)]
                if let sr = trimmedString(args["state_root"]) { statusArgs["state_root"] = .string(sr) }
                if let slr = trimmedString(args["slots_root"]) { statusArgs["slots_root"] = .string(slr) }
                return await factoryModule.execute(args: statusArgs)
            }
            return .error("Continue action 'wait' requires 'job_id', 'conversation_id', or 'task_id'.")

        case "reply":
            guard prompt != nil else {
                return .error("Continue action 'reply' requires a non-empty 'prompt'.")
            }
            var replyArgs = args
            // Guard against accidental approval click during a plain reply.
            replyArgs.removeValue(forKey: "approve_button")
            if jobId == nil && convId == nil, let taskId {
                let resolved = await resolveFactoryTaskIds(taskId: taskId, args: args)
                if let rJob = resolved.jobId { replyArgs["job_id"] = .string(rJob) }
                if let rConv = resolved.convId { replyArgs["conversation_id"] = .string(rConv) }
            }
            return await handleFollowup(args: replyArgs)

        case "approve":
            // CRITICAL SAFETY GUARD: NEVER auto-approve without an explicit `approve_button` label!
            guard approveButton != nil else {
                return .error("Continue action 'approve' requires an explicit 'approve_button' label (gdd never auto-approves).")
            }
            var approveArgs = args
            if jobId == nil && convId == nil, let taskId {
                let resolved = await resolveFactoryTaskIds(taskId: taskId, args: args)
                if let rJob = resolved.jobId { approveArgs["job_id"] = .string(rJob) }
                if let rConv = resolved.convId { approveArgs["conversation_id"] = .string(rConv) }
            }
            return await handleFollowup(args: approveArgs)

        case "tick":
            var tickArgs: [String: JSONValue] = ["action": .string("tick")]
            if let maxWait = args["max_wait_sec"], maxWait != .null {
                tickArgs["max_wait_sec"] = maxWait
            } else if let waitSec = args["wait_seconds"]?.intValue {
                tickArgs["max_wait_sec"] = .double(Double(JobStore.clampWaitSeconds(waitSec)))
            }
            if let checkApi = args["check_api"]?.boolValue { tickArgs["check_api"] = .bool(checkApi) }
            if let sr = trimmedString(args["state_root"]) { tickArgs["state_root"] = .string(sr) }
            if let slr = trimmedString(args["slots_root"]) { tickArgs["slots_root"] = .string(slr) }
            return await factoryModule.execute(args: tickArgs)

        case "cancel":
            guard let taskId else {
                return .error("Continue action 'cancel' requires 'task_id'.")
            }
            var cancelArgs: [String: JSONValue] = ["action": .string("cancel"), "task_id": .string(taskId)]
            if let forceRel = args["force_release_slot"]?.boolValue { cancelArgs["force_release_slot"] = .bool(forceRel) }
            if let sr = trimmedString(args["state_root"]) { cancelArgs["state_root"] = .string(sr) }
            if let slr = trimmedString(args["slots_root"]) { cancelArgs["slots_root"] = .string(slr) }
            return await factoryModule.execute(args: cancelArgs)

        default:
            return .error("Unsupported continue action '\(action)'.")
        }
    }

    private func resolveFactoryTaskIds(taskId: String, args: [String: JSONValue]) async -> (jobId: String?, convId: String?) {
        var statusArgs: [String: JSONValue] = ["action": .string("status"), "task_id": .string(taskId)]
        if let sr = trimmedString(args["state_root"]) { statusArgs["state_root"] = .string(sr) }
        if let slr = trimmedString(args["slots_root"]) { statusArgs["slots_root"] = .string(slr) }
        let st = await factoryModule.execute(args: statusArgs)
        guard !st.isError, let taskObj = st.payload["task"]?.objectValue else { return (nil, nil) }
        return (trimmedString(taskObj["job_id"]), trimmedString(taskObj["conv_id"]))
    }

    // MARK: - v3 Diamond Tool 3: inspect

    private func handleInspect(args: [String: JSONValue]) async -> ToolCallOutcome {
        let passthrough: [String: JSONValue]
        if let rawPass = args["args"], rawPass != .null {
            guard let dict = rawPass.objectValue else {
                return .error("Parameter 'args' must be a JSON object.")
            }
            passthrough = dict
        } else {
            passthrough = [:]
        }

        let scope: String
        if let rawScope = trimmedString(args["scope"])?.lowercased() {
            guard ["summary", "doctor", "slots", "factory", "api", "profile"].contains(rawScope) else {
                return .error("Invalid inspect scope '\(rawScope)'. Expected: summary, doctor, slots, factory, api, or profile.")
            }
            scope = rawScope
        } else if args["set_profile"] != nil && args["set_profile"] != .null {
            scope = "profile"
        } else if args["slot_action"] != nil && args["slot_action"] != .null {
            scope = "slots"
        } else {
            scope = "summary"
        }

        switch scope {
        case "summary":
            let activeProfile = ProfileStore.load(stateDir: profileStateDir)
            var factoryArgs: [String: JSONValue] = ["action": .string("status")]
            if let sr = trimmedString(passthrough["state_root"]) ?? trimmedString(args["state_root"]) {
                factoryArgs["state_root"] = .string(sr)
            }
            if let slr = trimmedString(passthrough["slots_root"]) ?? trimmedString(args["slots_root"]) {
                factoryArgs["slots_root"] = .string(slr)
            }
            let factoryOut = await factoryModule.execute(args: factoryArgs)
            let slotsPayload: JSONValue
            if let embeddedSlots = factoryOut.payload["slots"], embeddedSlots != .null {
                slotsPayload = embeddedSlots
            } else {
                var slotArgs: [String: JSONValue] = ["action": .string("status")]
                if let slr = trimmedString(passthrough["slots_root"]) ?? trimmedString(args["slots_root"]) {
                    slotArgs["slots_root"] = .string(slr)
                }
                slotsPayload = (await slotModule.execute(args: slotArgs)).payload
            }
            let apiOut = await apiModule.execute(args: ["action": .string("status")])
            let metrics = await jobStore.summary()
            let metricsJSON: JSONValue
            do {
                metricsJSON = try JSONValue.fromEncodable(metrics)
            } catch {
                return .error("Failed to encode session_metrics: \(error.localizedDescription)")
            }

            let approvals = factoryOut.payload["needs_approval_tasks"] ?? .array([])
            let profileObj: JSONValue = .object([
                "active": .string(activeProfile.rawValue),
                "default_concurrency": .int(activeProfile.defaultConcurrency),
                "default_desktop_model": .string(activeProfile.defaultDesktopModel),
            ])
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(true),
                    "version": .string(Tools.version),
                    "scope": .string("summary"),
                    "profile": profileObj,
                    "needs_approval_tasks": approvals,
                    "slots": slotsPayload,
                    "factory": factoryOut.payload,
                    "api": apiOut.payload,
                    "session_metrics": metricsJSON,
                ]),
                isError: false
            )

        case "doctor":
            var docArgs = passthrough
            if let inc = args["include_models"]?.boolValue { docArgs["include_models"] = .bool(inc) }
            if let lf = args["list_folders"]?.boolValue { docArgs["list_folders"] = .bool(lf) }
            let out = await handleDoctor(args: docArgs)
            var obj = out.payload.objectValue ?? [:]
            obj["scope"] = .string("doctor")
            obj["profile"] = .string(ProfileStore.load(stateDir: profileStateDir).rawValue)
            return ToolCallOutcome(payload: .object(obj), isError: out.isError)

        case "slots":
            var slotArgs = passthrough
            let slotAction = (trimmedString(args["slot_action"]) ?? trimmedString(passthrough["action"]) ?? "status").lowercased()
            slotArgs["action"] = .string(slotAction)
            if let slot = trimmedString(args["slot"]) { slotArgs["slot"] = .string(slot) }
            return await slotModule.execute(args: slotArgs)

        case "factory":
            var factoryArgs = passthrough
            let factoryAction = (trimmedString(passthrough["action"]) ?? trimmedString(args["action"]) ?? "status").lowercased()
            factoryArgs["action"] = .string(factoryAction)
            return await factoryModule.execute(args: factoryArgs)

        case "api":
            var apiArgs = passthrough
            let apiAction = (trimmedString(passthrough["action"]) ?? trimmedString(args["action"]) ?? "status").lowercased()
            apiArgs["action"] = .string(apiAction)
            return await apiModule.execute(args: apiArgs)

        case "profile":
            if let rawNew = trimmedString(args["set_profile"]) {
                guard let parsed = RoutingProfile.parse(rawNew) else {
                    return .error("Invalid profile '\(rawNew)'. Expected: balanced, power, or fast.")
                }
                do {
                    try ProfileStore.save(parsed, stateDir: profileStateDir)
                } catch {
                    return .fromError(error)
                }
                var obj: [String: JSONValue] = [
                    "ok": .bool(true),
                    "version": .string(Tools.version),
                    "scope": .string("profile"),
                    "updated": .bool(true),
                    "profile": .string(parsed.rawValue),
                    "default_concurrency": .int(parsed.defaultConcurrency),
                    "default_desktop_model": .string(parsed.defaultDesktopModel),
                    "available_profiles": .array(RoutingProfile.allCases.map { .string($0.rawValue) }),
                    "profile_file": .string(ProfileStore.profileFileURL(stateDir: profileStateDir).path),
                ]
                if let envRaw = ProcessInfo.processInfo.environment[ProfileStore.environmentKey],
                   let envProfile = RoutingProfile.parse(envRaw), envProfile != parsed {
                    obj["env_override"] = .string(envProfile.rawValue)
                }
                return ToolCallOutcome(payload: .object(obj), isError: false)
            }
            let active = ProfileStore.load(stateDir: profileStateDir)
            var obj: [String: JSONValue] = [
                "ok": .bool(true),
                "version": .string(Tools.version),
                "scope": .string("profile"),
                "updated": .bool(false),
                "profile": .string(active.rawValue),
                "default_concurrency": .int(active.defaultConcurrency),
                "default_desktop_model": .string(active.defaultDesktopModel),
                "available_profiles": .array(RoutingProfile.allCases.map { .string($0.rawValue) }),
                "profile_file": .string(ProfileStore.profileFileURL(stateDir: profileStateDir).path),
            ]
            if let envRaw = ProcessInfo.processInfo.environment[ProfileStore.environmentKey],
               let envProfile = RoutingProfile.parse(envRaw) {
                obj["env_override"] = .string(envProfile.rawValue)
            }
            return ToolCallOutcome(payload: .object(obj), isError: false)

        default:
            return .error("Unsupported inspect scope '\(scope)'.")
        }
    }

    private static func planNeedsCapabilityProbe(
        plan: RoutingPlan,
        strictModel: Bool,
        strictLevel: Bool
    ) -> Bool {
        // CRITICAL ASK vs TASK BOUNDARY: Task mode selects model only directly inside Task mode;
        // never call Ask-mode `doctor(includeModels: true)` before switching to Task mode!
        if plan.mode == .task {
            return false
        }
        if strictModel || strictLevel {
            return true
        }
        return plan.tracks.contains { $0.model != "auto" || $0.level != nil }
    }

    private static func routingSummaryJSON(plan: RoutingPlan, engine: String) -> JSONValue {
        .object([
            "intent": .string(plan.resolvedIntent.rawValue),
            "profile": .string(plan.profile.rawValue),
            "mode": .string(plan.mode.rawValue),
            "engine": .string(engine),
            "track_count": .int(plan.tracks.count),
            "roles": .array(plan.tracks.compactMap { $0.roleLabel.map(JSONValue.string) }),
        ])
    }

    private static func isNonNoneQC(_ val: JSONValue?) -> Bool {
        guard let val, val != .null else { return false }
        if let s = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return !s.isEmpty && s != "none"
        }
        if let obj = val.objectValue {
            let t = obj["type"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "none"
            return !t.isEmpty && t != "none"
        }
        return true
    }

    private static func mapModelForApi(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "hydrogen", "fast": return "gemini-4-hydrogen"
        case "neon", "deep": return "gemini-4-neon"
        case "carbon", "code": return "gemini-4-carbon"
        case "auto": return nil
        default: return trimmed
        }
    }

    private func trimmedString(_ val: JSONValue?) -> String? {
        guard let s = val?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        return s
    }

    // MARK: - gemini_desktop_batch / ask

    private func handleBatch(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            let rawPrompt = args["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasTasksArg = args["tasks"] != nil && args["tasks"] != .null

            let explicitPreset: IntentPreset?
            if let presetStr = args["preset"]?.stringValue {
                let key = presetStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard let parsedPreset = IntentPreset(rawValue: key) else {
                    return .error("Invalid preset '\(presetStr)'. Valid presets: default, think, code, review, compare.")
                }
                explicitPreset = parsedPreset
            } else {
                explicitPreset = nil
            }

            let explicitModel: String?
            if let rawModel = args["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawModel.isEmpty {
                guard let norm = Presets.normalizeModel(rawModel) else {
                    throw PresetError.unknownModel(rawModel)
                }
                explicitModel = norm
            } else {
                explicitModel = nil
            }

            let explicitLevel: String?
            if let rawLevel = args["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLevel.isEmpty {
                guard let norm = Presets.normalizeLevel(rawLevel) else {
                    throw PresetError.unknownLevel(rawLevel)
                }
                explicitLevel = norm
            } else {
                explicitLevel = nil
            }

            let topFolderRaw = args["folder"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let topFolder: String? = try topFolderRaw.flatMap {
                $0.isEmpty ? nil : try Security.validateMountFolderPath($0)
            }

            let topExplicitMode = try parseModeArg(args["mode"])
            if topExplicitMode == .ask && topFolder != nil {
                return .error("Parameter 'folder' can only be used in 'task' mode.")
            }

            let topKeepHistory = args["keep_history"]?.boolValue ?? false
            let waitSeconds = JobStore.clampWaitSeconds(args["wait_seconds"]?.intValue)
            let noWait = args["no_wait"]?.boolValue ?? false

            let topOutputFileRaw = args["output_file"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let topValidatedOutputFile: String? = try topOutputFileRaw.flatMap {
                $0.isEmpty ? nil : try Security.validateOutputPath($0)
            }

            let topFiles = try parseFilesArg(firstPresent(args, keys: ["context_files", "files"]))
            let topRepoDir = firstPresent(args, keys: ["repo_dir", "repo"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let topGlobs = try parseGlobsArg(firstPresent(args, keys: ["repo_globs", "globs"]))
            let topDiffRaw = firstPresent(args, keys: ["git_diff", "diff"])
            let topDiff = try parseDiffArg(topDiffRaw)
            let topDiffExplicit = topDiff != nil

            var taskSpecs: [BatchTaskSpec] = []

            if hasTasksArg {
                let rawItems = try parseRawTasksArray(args["tasks"])
                let basePreset = explicitPreset ?? (rawItems.count > 1 ? .compare : .default)

                for item in rawItems {
                    if let text = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                        guard !text.isEmpty else {
                            throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string or task object.")
                        }
                        let model = explicitModel ?? basePreset.model
                        var level: String? = explicitLevel ?? (explicitModel != nil && explicitPreset == nil ? nil : basePreset.level)
                        let strictModel = explicitModel != nil
                        let strictLevel = explicitLevel != nil
                        if model == "auto" && !strictLevel {
                            level = nil
                        }
                        let mode = topExplicitMode ?? (topFolder != nil ? .task : basePreset.mode)
                        let keepHistory = topKeepHistory || rawItems.count > 1 || mode == .task
                        let effDiff = topDiff ?? (basePreset.attachDiff ? "working" : nil)
                        let taskOutput = rawItems.count == 1 ? topValidatedOutputFile : nil

                        taskSpecs.append(
                            BatchTaskSpec(
                                title: nil,
                                prompt: text,
                                mode: mode,
                                model: model,
                                level: level,
                                strictModel: strictModel,
                                strictLevel: strictLevel,
                                folder: topFolder,
                                keepHistory: keepHistory,
                                outputFile: taskOutput,
                                files: topFiles,
                                repoDir: topRepoDir,
                                globs: topGlobs,
                                diff: effDiff,
                                diffWasExplicit: topDiffExplicit
                            )
                        )
                    } else if let obj = item.objectValue {
                        guard let promptText = obj["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !promptText.isEmpty else {
                            throw CommandParseError.invalidInput("Each task object in 'tasks' requires a non-empty 'prompt' string.")
                        }
                        let title = obj["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

                        let taskFolderRaw = (obj["folder"]?.stringValue ?? obj["workspace_dir"]?.stringValue)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let taskFolder: String?
                        if let taskFolderRaw, !taskFolderRaw.isEmpty {
                            taskFolder = try Security.validateMountFolderPath(taskFolderRaw)
                        } else {
                            taskFolder = topFolder
                        }

                        let taskExplicitMode = try parseModeArg(obj["mode"]) ?? topExplicitMode
                        if taskExplicitMode == .ask && taskFolder != nil {
                            return .error("Parameter 'folder' can only be used in 'task' mode.")
                        }
                        let taskMode = taskExplicitMode ?? (taskFolder != nil ? .task : basePreset.mode)

                        let taskModelRaw = obj["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let taskExplicitModel: String?
                        if let taskModelRaw, !taskModelRaw.isEmpty {
                            guard let norm = Presets.normalizeModel(taskModelRaw) else {
                                throw PresetError.unknownModel(taskModelRaw)
                            }
                            taskExplicitModel = norm
                        } else {
                            taskExplicitModel = explicitModel
                        }

                        let taskLevelRaw = obj["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let taskExplicitLevel: String?
                        if let taskLevelRaw, !taskLevelRaw.isEmpty {
                            guard let norm = Presets.normalizeLevel(taskLevelRaw) else {
                                throw PresetError.unknownLevel(taskLevelRaw)
                            }
                            taskExplicitLevel = norm
                        } else {
                            taskExplicitLevel = explicitLevel
                        }

                        let strictModel = taskExplicitModel != nil
                        let strictLevel = taskExplicitLevel != nil
                        let model = taskExplicitModel ?? basePreset.model
                        var level: String? = taskExplicitLevel ?? (strictModel && explicitPreset == nil ? nil : basePreset.level)
                        if model == "auto" && !strictLevel {
                            level = nil
                        }

                        let taskKeepHistory = (obj["keep_history"]?.boolValue ?? topKeepHistory) || rawItems.count > 1 || taskMode == .task

                        let taskOutputRaw = obj["output_file"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let taskOutput: String?
                        if let taskOutputRaw, !taskOutputRaw.isEmpty {
                            taskOutput = try Security.validateOutputPath(taskOutputRaw)
                        } else {
                            taskOutput = rawItems.count == 1 ? topValidatedOutputFile : nil
                        }

                        let taskFilesVal = firstPresent(obj, keys: ["context_files", "files"])
                        let taskFiles = taskFilesVal != nil ? try parseFilesArg(taskFilesVal) : topFiles
                        let taskRepoDir = firstPresent(obj, keys: ["repo_dir", "repo"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? topRepoDir
                        let taskGlobsVal = firstPresent(obj, keys: ["repo_globs", "globs"])
                        let taskGlobs = taskGlobsVal != nil ? try parseGlobsArg(taskGlobsVal) : topGlobs

                        let taskDiffVal = firstPresent(obj, keys: ["git_diff", "diff"])
                        let taskDiff: String?
                        let taskDiffExplicit: Bool
                        if let taskDiffVal {
                            taskDiff = try parseDiffArg(taskDiffVal)
                            taskDiffExplicit = taskDiff != nil
                        } else if let topDiff {
                            taskDiff = topDiff
                            taskDiffExplicit = topDiffExplicit
                        } else if basePreset.attachDiff {
                            taskDiff = "working"
                            taskDiffExplicit = false
                        } else {
                            taskDiff = nil
                            taskDiffExplicit = false
                        }

                        taskSpecs.append(
                            BatchTaskSpec(
                                title: (title?.isEmpty == false) ? title : nil,
                                prompt: promptText,
                                mode: taskMode,
                                model: model,
                                level: level,
                                strictModel: strictModel,
                                strictLevel: strictLevel,
                                folder: taskFolder,
                                keepHistory: taskKeepHistory,
                                outputFile: taskOutput,
                                files: taskFiles,
                                repoDir: taskRepoDir,
                                globs: taskGlobs,
                                diff: taskDiff,
                                diffWasExplicit: taskDiffExplicit
                            )
                        )
                    } else {
                        throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string or task object.")
                    }
                }
            } else if let rawPrompt, !rawPrompt.isEmpty {
                let parsed = try CommandParser.parse(rawPrompt)
                switch parsed {
                case .status(let includeModels):
                    return await handleDoctor(args: ["include_models": .bool(includeModels)])

                case .ask(let askCmd):
                    var effectivePreset = askCmd.preset
                    var resolvedModel = askCmd.model
                    var resolvedLevel = askCmd.level
                    var strictModel = askCmd.strictModel
                    var strictLevel = askCmd.strictLevel
                    var effectiveDiff = topDiff ?? askCmd.diff
                    let diffWasExplicit = topDiffExplicit

                    // Honor explicit MCP `preset` when prompt is plain text (no explicit `@g`/`@g2` intent keyword or bracket override).
                    if let explicitPreset {
                        if !askCmd.hasExplicitIntent {
                            effectivePreset = explicitPreset
                            if !strictModel {
                                resolvedModel = explicitPreset.model
                            }
                            if !strictLevel {
                                resolvedLevel = explicitPreset.level
                            }
                        }
                        if explicitPreset.attachDiff && effectiveDiff == nil {
                            effectiveDiff = "working"
                        }
                    }

                    if let explicitModel {
                        resolvedModel = explicitModel
                        strictModel = true
                        if explicitLevel == nil && !strictLevel && explicitPreset == nil && !askCmd.hasExplicitIntent {
                            resolvedLevel = nil
                        }
                    }
                    if let explicitLevel {
                        resolvedLevel = explicitLevel
                        strictLevel = true
                    }
                    if resolvedModel == "auto" && !strictLevel {
                        resolvedLevel = nil
                    }

                    let mode = topExplicitMode ?? (topFolder != nil ? .task : effectivePreset.mode)
                    let effectiveKeepHistory = topKeepHistory || askCmd.tasks.count > 1 || mode == .task
                    let singleTaskOut = askCmd.tasks.count == 1 ? topValidatedOutputFile : nil

                    for promptItem in askCmd.tasks {
                        taskSpecs.append(
                            BatchTaskSpec(
                                title: nil,
                                prompt: promptItem,
                                mode: mode,
                                model: resolvedModel,
                                level: resolvedLevel,
                                strictModel: strictModel,
                                strictLevel: strictLevel,
                                folder: topFolder,
                                keepHistory: effectiveKeepHistory,
                                outputFile: singleTaskOut,
                                files: topFiles,
                                repoDir: topRepoDir,
                                globs: topGlobs,
                                diff: effectiveDiff,
                                diffWasExplicit: diffWasExplicit
                            )
                        )
                    }
                }
            } else {
                return .error("Tool 'gemini_desktop_batch' requires a non-empty 'prompt' or 'tasks' array (1-4 items).")
            }

            // Enforce non-overlapping folder guard across concurrent tasks.
            if taskSpecs.count > 1 {
                for i in 0..<taskSpecs.count {
                    guard let folderI = taskSpecs[i].folder else { continue }
                    for j in (i + 1)..<taskSpecs.count {
                        guard let folderJ = taskSpecs[j].folder else { continue }
                        if Security.pathsOverlap(folderI, folderJ) {
                            return .error(
                                "Security redline: concurrent tasks \(i + 1) and \(j + 1) mount overlapping folders ('\(folderI)' vs '\(folderJ)'). Assign distinct non-overlapping folders per task."
                            )
                        }
                    }
                }
            }

            // Discover available models/levels once under UILock.
            let doc = await uiLock.withLock {
                await driver.doctor(includeModels: true, includeFolders: false)
            }

            var resolvedSpecs: [(spec: BatchTaskSpec, model: String, level: String?, note: String?)] = []
            for spec in taskSpecs {
                var chosenModel = spec.model
                var chosenLevel = spec.level
                var levelNote: String? = nil

                if !doc.availableModels.isEmpty {
                    let modelRes = try Presets.resolveModel(
                        requested: chosenModel,
                        available: doc.availableModels,
                        strict: spec.strictModel
                    )
                    chosenModel = modelRes.chosen
                    if let mNote = modelRes.note {
                        levelNote = mNote
                    }
                }
                if spec.mode == .task {
                    chosenLevel = nil
                } else {
                    if chosenModel == "auto" && !spec.strictLevel {
                        chosenLevel = nil
                    }
                    if let reqLevel = chosenLevel,
                       (!doc.availableModels.isEmpty || !doc.availableLevelsByModel.isEmpty) {
                        let availLevels = doc.availableLevelsByModel[chosenModel] ?? []
                        let lvlRes = try Presets.resolveLevel(
                            requested: reqLevel,
                            available: availLevels,
                            strict: spec.strictLevel
                        )
                        chosenLevel = lvlRes.chosen
                        if let lNote = lvlRes.note {
                            levelNote = [levelNote, lNote].compactMap { $0 }.joined(separator: "; ")
                        }
                    }
                }
                resolvedSpecs.append((spec, chosenModel, chosenLevel, levelNote))
            }

            // Pack context per task cleanly without sentinel collision.
            var packedPrompts: [String] = []
            for entry in resolvedSpecs {
                let spec = entry.spec
                let repoDirClean = spec.repoDir?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasRepo = repoDirClean != nil && !(repoDirClean!.isEmpty)
                let diffToPack: String?
                if spec.diff != nil && !spec.diffWasExplicit && !hasRepo {
                    // Auto-attached review diff without a repo falls back gracefully instead of crashing.
                    diffToPack = nil
                } else {
                    diffToPack = spec.diff
                }

                let packed = try ContextPacker.pack(
                    basePrompt: spec.prompt,
                    files: spec.files,
                    repoDir: hasRepo ? repoDirClean : nil,
                    repoGlobs: spec.globs,
                    diff: diffToPack
                )
                packedPrompts.append(packed.prompt)
            }

            // Submit serially under UILock.
            var submittedJobs: [JobState] = []
            for (idx, entry) in resolvedSpecs.enumerated() {
                let spec = entry.spec
                let req = SubmitRequest(
                    prompt: packedPrompts[idx],
                    mode: spec.mode,
                    model: entry.model,
                    level: entry.level,
                    keepHistory: spec.keepHistory,
                    folder: spec.folder
                )
                let submitRes = try await uiLock.withLock {
                    try await driver.submit(req)
                }
                let combinedNote = [entry.note, submitRes.note]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: "; ")
                let job = await jobStore.createJob(
                    conversation: submitRes.conversation,
                    model: submitRes.appliedModel,
                    level: submitRes.appliedLevel,
                    mode: spec.mode,
                    keepHistory: spec.keepHistory,
                    note: combinedNote.isEmpty ? nil : combinedNote,
                    folder: submitRes.appliedFolder ?? spec.folder,
                    outputFile: spec.outputFile,
                    title: spec.title
                )
                submittedJobs.append(job)
            }

            if noWait {
                if submittedJobs.count == 1 {
                    return formatJobOutcome(submittedJobs[0], outputFile: nil)
                }
                let items = submittedJobs.map { jobToJSON($0) }
                return ToolCallOutcome(
                    payload: .object([
                        "ok": .bool(true),
                        "version": .string(Tools.version),
                        "parallel": .bool(true),
                        "results": .array(items),
                        "tasks": .array(items),
                    ]),
                    isError: false
                )
            }

            // Wait concurrently while preserving sibling results if one task encounters a DriverError.
            var waitResults: [Result<JobState, Error>] = submittedJobs.map { .success($0) }
            await withTaskGroup(of: (Int, Result<JobState, Error>).self) { group in
                for (idx, job) in submittedJobs.enumerated() {
                    group.addTask {
                        do {
                            let waited = try await JobWaiter.waitForTurn(
                                jobId: job.jobId,
                                jobStore: jobStore,
                                driver: driver,
                                uiLock: uiLock,
                                waitSeconds: waitSeconds,
                                pollIntervalNanoseconds: pollIntervalNanoseconds,
                                deadlineOverrideSeconds: deadlineOverrideSeconds
                            )
                            return (idx, .success(waited))
                        } catch {
                            return (idx, .failure(error))
                        }
                    }
                }
                for await (idx, outcome) in group {
                    waitResults[idx] = outcome
                }
            }

            if waitResults.count == 1 {
                switch waitResults[0] {
                case .failure(let err):
                    return ToolCallOutcome.fromError(err)
                case .success(let job):
                    let finalJob = try await flushJobOutputIfNeeded(job)
                    return formatJobOutcome(finalJob, outputFile: finalJob.savedTo)
                }
            }

            // Multi-task batch output
            var finalJobsOrErrors: [(job: JobState?, error: Error?)] = []
            for res in waitResults {
                switch res {
                case .success(let job):
                    let flushed = try await flushJobOutputIfNeeded(job)
                    finalJobsOrErrors.append((flushed, nil))
                case .failure(let err):
                    finalJobsOrErrors.append((nil, err))
                }
            }

            var writtenCombinedPath: String? = nil
            if let topValidatedOutputFile,
               finalJobsOrErrors.allSatisfy({ $0.job?.status == .done }) {
                let completedJobs = finalJobsOrErrors.compactMap(\.job)
                let sections = completedJobs.enumerated().map { idx, job -> String in
                    let footer = JobStore.formatFooter(
                        model: job.model,
                        level: job.level,
                        elapsedSeconds: job.elapsedSeconds,
                        isTemporary: job.conversation.isTemporary,
                        mode: job.mode
                    )
                    let heading = job.title ?? "Task \(idx + 1)"
                    return "## \(heading)\n\n\(job.markdown ?? "")\n\n\(footer)"
                }
                writtenCombinedPath = try Security.writeExplicitOutput(
                    to: topValidatedOutputFile,
                    content: sections.joined(separator: "\n\n---\n\n") + "\n"
                )
            }

            var items: [JSONValue] = []
            var approvals: [JSONValue] = []
            var anyFailed = false
            for (idx, entry) in finalJobsOrErrors.enumerated() {
                if let job = entry.job {
                    if job.status == .failed { anyFailed = true }
                    if job.status == .needsApproval {
                        approvals.append(approvalEntryJSON(for: job))
                    }
                    items.append(jobToJSON(job))
                } else if let err = entry.error {
                    anyFailed = true
                    let baseJob = submittedJobs[idx]
                    var errObj = ToolCallOutcome.fromError(err).payload.objectValue ?? [:]
                    errObj["job_id"] = .string(baseJob.jobId)
                    errObj["conversation_id"] = .string(baseJob.conversation.id)
                    errObj["conv_id"] = .string(baseJob.conversation.id)
                    errObj["status"] = .string(JobStatus.failed.rawValue)
                    items.append(.object(errObj))
                }
            }

            var obj: [String: JSONValue] = [
                "ok": .bool(!anyFailed),
                "version": .string(Tools.version),
                "parallel": .bool(true),
                "results": .array(items),
                "tasks": .array(items),
            ]
            if !approvals.isEmpty {
                obj["approval_required"] = .array(approvals)
            }
            if let writtenCombinedPath {
                obj["output_file"] = .string(writtenCombinedPath)
                obj["saved_to"] = .string(writtenCombinedPath)
            }
            return ToolCallOutcome(payload: .object(obj), isError: false)
        } catch {
            return ToolCallOutcome.fromError(error)
        }
    }

    // MARK: - gemini_desktop_wait / wait

    private func handleWait(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            guard let rawJobId = args["job_id"]?.stringValue else {
                return .error("Tool 'gemini_desktop_wait' requires 'job_id'.")
            }
            let jobId = try Security.validateJobId(rawJobId)
            let waitSeconds = JobStore.clampWaitSeconds(args["wait_seconds"]?.intValue)
            let updated = try await JobWaiter.waitForTurn(
                jobId: jobId,
                jobStore: jobStore,
                driver: driver,
                uiLock: uiLock,
                waitSeconds: waitSeconds,
                pollIntervalNanoseconds: pollIntervalNanoseconds,
                deadlineOverrideSeconds: deadlineOverrideSeconds
            )
            let finalJob = try await flushJobOutputIfNeeded(updated)
            return formatJobOutcome(finalJob, outputFile: finalJob.savedTo)
        } catch {
            return ToolCallOutcome.fromError(error)
        }
    }

    // MARK: - gemini_desktop_followup / reply

    private func handleFollowup(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            let jobIdRaw = args["job_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let convIdRaw = (args["conversation_id"]?.stringValue ?? args["conv_id"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let promptRaw = args["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let approveButton = args["approve_button"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

            if (jobIdRaw == nil || jobIdRaw?.isEmpty == true) && (convIdRaw == nil || convIdRaw?.isEmpty == true) {
                return .error("Tool 'gemini_desktop_followup' requires 'job_id', 'conversation_id', or 'conv_id'.")
            }
            if (promptRaw == nil || promptRaw?.isEmpty == true) && (approveButton == nil || approveButton?.isEmpty == true) {
                return .error("Tool 'gemini_desktop_followup' requires 'prompt' or 'approve_button'.")
            }

            let existingJob: JobState?
            if let jobIdRaw, !jobIdRaw.isEmpty {
                let validId = try Security.validateJobId(jobIdRaw)
                guard let found = await jobStore.getJob(validId) else {
                    return .error("Job '\(validId)' not found.")
                }
                existingJob = found
            } else if let convIdRaw, !convIdRaw.isEmpty {
                existingJob = await jobStore.findJob(byConversationId: convIdRaw)
            } else {
                existingJob = nil
            }

            let convRef = existingJob?.conversation ?? ConversationRef(id: convIdRaw!, isTemporary: false)
            var model = existingJob?.model ?? IntentPreset.default.model
            var level = existingJob?.level
            var strictModel = false
            var strictLevel = false

            if let explicitModel = args["model"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitModel.isEmpty {
                guard let norm = Presets.normalizeModel(explicitModel) else {
                    throw PresetError.unknownModel(explicitModel)
                }
                model = norm
                strictModel = true
                if args["level"] == nil && norm == "auto" {
                    level = nil
                }
            }
            if let explicitLevel = args["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitLevel.isEmpty {
                guard let norm = Presets.normalizeLevel(explicitLevel) else {
                    throw PresetError.unknownLevel(explicitLevel)
                }
                level = norm
                strictLevel = true
            }

            let outputFileRaw = args["output_file"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validatedOutputFile: String? = try outputFileRaw.flatMap {
                $0.isEmpty ? nil : try Security.validateOutputPath($0)
            }

            if strictModel || strictLevel {
                let doc = await uiLock.withLock {
                    await driver.doctor(includeModels: true, includeFolders: false)
                }
                if strictModel && !doc.availableModels.isEmpty {
                    model = try Presets.resolveModel(requested: model, available: doc.availableModels, strict: true).chosen
                }
                if strictLevel, let reqLevel = level {
                    let avail = doc.availableLevelsByModel[model] ?? []
                    level = try Presets.resolveLevel(requested: reqLevel, available: avail, strict: true).chosen
                }
            }

            let files = try parseFilesArg(firstPresent(args, keys: ["context_files", "files"]))
            let repoDir = firstPresent(args, keys: ["repo_dir", "repo"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let globs = try parseGlobsArg(firstPresent(args, keys: ["repo_globs", "globs"]))
            let diffSpec = try parseDiffArg(firstPresent(args, keys: ["git_diff", "diff"]))

            let finalPrompt: String
            if let promptRaw, !promptRaw.isEmpty {
                finalPrompt = try ContextPacker.pack(
                    basePrompt: promptRaw,
                    files: files,
                    repoDir: (repoDir?.isEmpty == false) ? repoDir : nil,
                    repoGlobs: globs,
                    diff: diffSpec
                ).prompt
            } else {
                finalPrompt = ""
            }

            // Preserve actual job mode if known; for unknown cross-session conversations, honor explicit
            // `mode` if supplied, otherwise default to `.ask` so Ask chats are never mislabeled as Task.
            let explicitMode = try parseModeArg(args["mode"])
            let replyMode = existingJob?.mode ?? explicitMode ?? .ask

            let req = SubmitRequest(
                prompt: finalPrompt,
                mode: replyMode,
                model: model,
                level: replyMode == .task ? nil : level,
                keepHistory: existingJob?.keepHistory ?? !convRef.isTemporary,
                folder: nil,
                conversation: convRef,
                approvalButton: approveButton
            )
            let submitRes = try await uiLock.withLock {
                try await driver.submit(req)
            }

            let resolvedMode = existingJob?.mode ?? explicitMode ?? submitRes.appliedMode
            let targetJob: JobState
            if let existingJob {
                let outputOverride: String?? = validatedOutputFile != nil ? .some(validatedOutputFile) : nil
                targetJob = try await jobStore.reopenJob(
                    existingJob.jobId,
                    model: submitRes.appliedModel,
                    level: submitRes.appliedLevel,
                    note: submitRes.note,
                    outputFile: outputOverride
                )
            } else {
                targetJob = await jobStore.createJob(
                    conversation: submitRes.conversation,
                    model: submitRes.appliedModel,
                    level: submitRes.appliedLevel,
                    mode: resolvedMode,
                    keepHistory: !submitRes.conversation.isTemporary,
                    note: submitRes.note,
                    outputFile: validatedOutputFile
                )
            }

            if args["no_wait"]?.boolValue == true {
                return formatJobOutcome(targetJob, outputFile: nil)
            }

            let waitSeconds = JobStore.clampWaitSeconds(args["wait_seconds"]?.intValue)
            let updated = try await JobWaiter.waitForTurn(
                jobId: targetJob.jobId,
                jobStore: jobStore,
                driver: driver,
                uiLock: uiLock,
                waitSeconds: waitSeconds,
                pollIntervalNanoseconds: pollIntervalNanoseconds,
                deadlineOverrideSeconds: deadlineOverrideSeconds
            )

            let finalJob = try await flushJobOutputIfNeeded(updated)
            return formatJobOutcome(finalJob, outputFile: finalJob.savedTo)
        } catch {
            return ToolCallOutcome.fromError(error)
        }
    }

    // MARK: - gemini_desktop_doctor / status

    private func handleDoctor(args: [String: JSONValue]) async -> ToolCallOutcome {
        let includeModels = args["include_models"]?.boolValue ?? false
        let listFolders = args["list_folders"]?.boolValue ?? false

        let doc: DoctorReport
        if includeModels {
            doc = await uiLock.withLock {
                await driver.doctor(includeModels: true, includeFolders: listFolders)
            }
        } else {
            doc = await driver.doctor(includeModels: false, includeFolders: listFolders)
        }

        let summary = await jobStore.summary()
        do {
            let summaryJSON = try JSONValue.fromEncodable(summary)
            let levelsJSON: [String: JSONValue] = doc.availableLevelsByModel.mapValues {
                .array($0.map(JSONValue.string))
            }
            let foldersJSON: [JSONValue] = doc.authorizedFolders.map { entry in
                .object([
                    "path": .string(entry.path),
                    "name": .string(entry.name),
                ])
            }
            let folderPathsJSON: [JSONValue] = doc.authorizedFolders.map { .string($0.path) }
            let obj: [String: JSONValue] = [
                "ok": .bool(doc.ok),
                "version": .string(doc.version.isEmpty ? Tools.version : doc.version),
                "app_installed": .bool(doc.appInstalled),
                "app_running": .bool(doc.appRunning),
                "ax_trusted": .bool(doc.axTrusted),
                "focus_preserved": .bool(doc.focusPreserved),
                "available_models": .array(doc.availableModels.map(JSONValue.string)),
                "available_levels_by_model": .object(levelsJSON),
                "authorized_folders": .array(foldersJSON),
                "authorized_folder_paths": .array(folderPathsJSON),
                "notes": .array(doc.notes.map { .string(Security.scrubSecrets($0)) }),
                "session_metrics": summaryJSON,
            ]
            return ToolCallOutcome(payload: .object(obj), isError: false)
        } catch {
            return .error("Failed to encode doctor payload: \(error.localizedDescription)")
        }
    }

    // MARK: - Argument & Result Helpers

    private func firstPresent(_ args: [String: JSONValue], keys: [String]) -> JSONValue? {
        for key in keys {
            if let val = args[key], val != .null {
                return val
            }
        }
        return nil
    }

    private func parseModeArg(_ value: JSONValue?) throws -> GeminiMode? {
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "current" {
            return nil
        }
        guard let parsed = GeminiMode(rawValue: lower) else {
            throw CommandParseError.invalidInput("Invalid mode '\(raw)'. Expected 'ask', 'task', or 'current'.")
        }
        return parsed
    }

    private func parseRawTasksArray(_ value: JSONValue?) throws -> [JSONValue] {
        guard let value, value != .null else { return [] }
        guard let arr = value.arrayValue else {
            throw CommandParseError.invalidInput("Parameter 'tasks' must be an array of 1-4 strings or task objects.")
        }
        guard !arr.isEmpty else {
            throw CommandParseError.invalidInput("Parameter 'tasks' cannot be empty.")
        }
        guard arr.count <= CommandParser.maxCompareTasks else {
            throw CommandParseError.tooManyCompareTasks(arr.count)
        }
        return arr
    }

    private func parseFilesArg(_ value: JSONValue?) throws -> [ContextFileInput] {
        guard let value, value != .null else { return [] }
        guard let arr = value.arrayValue else {
            throw CommandParseError.invalidInput("Parameter 'files' / 'context_files' must be an array.")
        }
        var result: [ContextFileInput] = []
        for item in arr {
            if let path = item.stringValue {
                result.append(ContextFileInput(path: path))
            } else if let obj = item.objectValue, let path = obj["path"]?.stringValue {
                result.append(
                    ContextFileInput(
                        path: path,
                        startLine: obj["start_line"]?.intValue,
                        endLine: obj["end_line"]?.intValue
                    )
                )
            } else {
                throw CommandParseError.invalidInput("Each item in 'files' must be a string path or {path, start_line?, end_line?}.")
            }
        }
        return result
    }

    private func parseGlobsArg(_ value: JSONValue?) throws -> [String] {
        guard let value, value != .null else { return [] }
        guard let arr = value.arrayValue else {
            throw CommandParseError.invalidInput("Parameter 'globs' / 'repo_globs' must be an array of strings.")
        }
        var globs: [String] = []
        for item in arr {
            guard let g = item.stringValue else {
                throw CommandParseError.invalidInput("Each item in 'globs' must be a string.")
            }
            globs.append(g)
        }
        return globs
    }

    private func parseDiffArg(_ value: JSONValue?) throws -> String? {
        guard let value, value != .null else { return nil }
        if let b = value.boolValue {
            return b ? "working" : nil
        }
        if let s = value.stringValue {
            return try ContextPacker.normalizeGitDiffArg(s)
        }
        throw CommandParseError.invalidInput("Parameter 'diff' / 'git_diff' must be a boolean or string git ref.")
    }

    private func flushJobOutputIfNeeded(_ job: JobState) async throws -> JobState {
        guard job.status == .done,
              job.savedTo == nil,
              let outFile = job.outputFile,
              !outFile.isEmpty,
              let md = job.markdown else {
            return job
        }
        let footer = JobStore.formatFooter(
            model: job.model,
            level: job.level,
            elapsedSeconds: job.elapsedSeconds,
            isTemporary: job.conversation.isTemporary,
            mode: job.mode
        )
        let written = try Security.writeExplicitOutput(to: outFile, content: "\(md)\n\n\(footer)\n")
        return await jobStore.markOutputWritten(jobId: job.jobId, savedTo: written) ?? job
    }

    private func approvalEntryJSON(for job: JobState) -> JSONValue {
        .object([
            "job_id": .string(job.jobId),
            "conversation_id": .string(job.conversation.id),
            "conv_id": .string(job.conversation.id),
            "approval_prompt": .string(job.approvalPrompt ?? "Gemini.app is waiting for approval."),
            "approval_buttons": .array(job.approvalButtons.map(JSONValue.string)),
        ])
    }

    private func formatJobOutcome(_ job: JobState, outputFile: String?) -> ToolCallOutcome {
        var obj = jobToJSONObj(job)
        if let saved = outputFile ?? job.savedTo {
            obj["output_file"] = .string(saved)
            obj["saved_to"] = .string(saved)
        }
        return ToolCallOutcome(payload: .object(obj), isError: job.status == .failed)
    }

    private func jobToJSON(_ job: JobState) -> JSONValue {
        .object(jobToJSONObj(job))
    }

    private func jobToJSONObj(_ job: JobState) -> [String: JSONValue] {
        let footer = JobStore.formatFooter(
            model: job.model,
            level: job.level,
            elapsedSeconds: job.elapsedSeconds,
            isTemporary: job.conversation.isTemporary,
            mode: job.mode
        )
        var obj: [String: JSONValue] = [
            "ok": .bool(job.status != .failed),
            "version": .string(Tools.version),
            "job_id": .string(job.jobId),
            "conversation_id": .string(job.conversation.id),
            "conv_id": .string(job.conversation.id),
            "status": .string(job.status.rawValue),
            "mode": .string(job.mode.rawValue),
            "model": .string(job.model),
            "level": job.level.map(JSONValue.string) ?? .null,
            "elapsed_seconds": .double((job.elapsedSeconds * 10).rounded() / 10),
            "temporary_chat": .bool(job.conversation.isTemporary),
            "footer": .string(footer),
        ]
        if let folder = job.folder {
            obj["folder"] = .string(folder)
        }
        if let title = job.title {
            obj["title"] = .string(title)
        }
        if let md = job.markdown {
            obj["markdown"] = .string(md)
        }
        if !job.steps.isEmpty {
            obj["steps"] = .array(job.steps.map(JSONValue.string))
        }
        if let approvalPrompt = job.approvalPrompt {
            obj["approval_prompt"] = .string(approvalPrompt)
        }
        if !job.approvalButtons.isEmpty {
            obj["approval_buttons"] = .array(job.approvalButtons.map(JSONValue.string))
        }
        if job.status == .needsApproval {
            obj["approval_required"] = .array([approvalEntryJSON(for: job)])
        }
        if let errorReason = job.errorReason {
            obj["error"] = .string(errorReason)
        }
        if let note = job.note {
            obj["note"] = .string(note)
        }
        if let saved = job.savedTo {
            obj["output_file"] = .string(saved)
            obj["saved_to"] = .string(saved)
        }
        return obj
    }
}
