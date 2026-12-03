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

    public static func error(_ message: String) -> ToolCallOutcome {
        let safeMsg = Security.scrubSecrets(message)
        return ToolCallOutcome(
            payload: .object([
                "ok": .bool(false),
                "error": .string(safeMsg),
            ]),
            isError: true
        )
    }
}

public enum Tools {
    public static let definitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "ask",
            description: "Dispatch a prompt or compare tasks (1-4) to Gemini.app Task mode with optional files, repo, globs, and git diff context.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "prompt": .object(["type": .string("string"), "description": .string("Prompt text or @g2 command.")]),
                    "tasks": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "minItems": .int(1),
                        "maxItems": .int(4),
                        "description": .string("Optional list of 1-4 parallel prompts (e.g., for compare)."),
                    ]),
                    "preset": .object([
                        "type": .string("string"),
                        "enum": .array(["default", "think", "code", "review", "compare"].map(JSONValue.string)),
                        "description": .string("Optional routing preset."),
                    ]),
                    "model": .object([
                        "type": .string("string"),
                        "description": .string("Model name or alias: auto, hydrogen/fast, neon/deep, carbon/code."),
                    ]),
                    "level": .object([
                        "type": .string("string"),
                        "description": .string("Thinking level: low/lo, medium/mid/standard, high/hi."),
                    ]),
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("ask"), .string("task")]),
                        "description": .string("Gemini.app mode: task (default) or ask (only when user explicitly requests ask mode)."),
                    ]),
                    "files": .object([
                        "type": .string("array"),
                        "description": .string("Optional local file paths or {path, start_line, end_line} objects."),
                    ]),
                    "repo": .object([
                        "type": .string("string"),
                        "description": .string("Optional local repository directory path."),
                    ]),
                    "globs": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Optional glob filters for repo packing."),
                    ]),
                    "diff": .object([
                        "description": .string("Optional git diff selector: true/'working', 'staged', or a validated git ref/range."),
                    ]),
                    "folder": .object([
                        "type": .string("string"),
                        "description": .string("Optional local folder to mount in task mode."),
                    ]),
                    "keep_history": .object([
                        "type": .string("boolean"),
                        "description": .string("Keep chat in Gemini history instead of temporary chat (always true in task mode; default false in ask mode)."),
                    ]),
                    "output_file": .object([
                        "type": .string("string"),
                        "description": .string("Optional explicit output file path to write the final answer."),
                    ]),
                    "wait_seconds": .object([
                        "type": .string("integer"),
                        "minimum": .int(15),
                        "maximum": .int(120),
                        "description": .string("Wait timeout in seconds (15..120, default 100)."),
                    ]),
                ]),
            ])
        ),
        MCPToolDefinition(
            name: "wait",
            description: "Wait for an active Gemini job to finish, request approval, or hit the bounded wait timeout.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "job_id": .object(["type": .string("string"), "description": .string("Job ID returned by ask or reply.")]),
                    "wait_seconds": .object([
                        "type": .string("integer"),
                        "minimum": .int(15),
                        "maximum": .int(120),
                        "description": .string("Wait timeout in seconds (15..120, default 100)."),
                    ]),
                ]),
                "required": .array([.string("job_id")]),
            ])
        ),
        MCPToolDefinition(
            name: "reply",
            description: "Send a follow-up prompt or click an approval button on an existing Gemini job or conversation.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "job_id": .object(["type": .string("string"), "description": .string("Existing job ID.")]),
                    "conversation_id": .object(["type": .string("string"), "description": .string("Existing conversation ID (optional if job_id is given).")]),
                    "prompt": .object(["type": .string("string"), "description": .string("Follow-up message.")]),
                    "approve_button": .object(["type": .string("string"), "description": .string("Approval button label to click when status is needs_approval.")]),
                    "model": .object(["type": .string("string"), "description": .string("Optional model override.")]),
                    "level": .object(["type": .string("string"), "description": .string("Optional strict thinking level override.")]),
                    "files": .object(["type": .string("array"), "description": .string("Optional context files for the follow-up.")]),
                    "repo": .object(["type": .string("string"), "description": .string("Optional repository directory.")]),
                    "globs": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Optional glob filters.")]),
                    "diff": .object(["description": .string("Optional git diff selector.")]),
                    "output_file": .object(["type": .string("string"), "description": .string("Optional explicit output file path.")]),
                    "wait_seconds": .object([
                        "type": .string("integer"),
                        "minimum": .int(15),
                        "maximum": .int(120),
                        "description": .string("Wait timeout in seconds (15..120, default 100)."),
                    ]),
                ]),
            ])
        ),
        MCPToolDefinition(
            name: "status",
            description: "Check Gemini.app readiness, Accessibility trust, optional available models/levels, and in-memory session metrics.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "include_models": .object([
                        "type": .string("boolean"),
                        "description": .string("Include discovered models and thinking levels (default false)."),
                    ]),
                ]),
            ])
        ),
    ]
}

/// Executes MCP tool calls using `GeminiDriving`, `UILock`, and `JobStore`.
public struct ToolExecutor: Sendable {
    public let driver: any GeminiDriving
    public let uiLock: UILock
    public let jobStore: JobStore
    public let pollIntervalNanoseconds: UInt64
    public let deadlineOverrideSeconds: TimeInterval?

    public init(
        driver: any GeminiDriving,
        uiLock: UILock = UILock(),
        jobStore: JobStore = JobStore(),
        pollIntervalNanoseconds: UInt64 = 500_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil
    ) {
        self.driver = driver
        self.uiLock = uiLock
        self.jobStore = jobStore
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
    }

    public func execute(name: String, arguments: JSONValue) async -> ToolCallOutcome {
        if arguments.containsNulDeep {
            return .error("Security error: arguments contain an illegal NUL byte.")
        }
        guard case .object(let args) = arguments else {
            return .error("Tool arguments must be a JSON object.")
        }

        switch name {
        case "ask":
            return await handleAsk(args: args)
        case "wait":
            return await handleWait(args: args)
        case "reply":
            return await handleReply(args: args)
        case "status":
            return await handleStatus(args: args)
        default:
            return .error("Unknown tool '\(name)'. Available tools: ask, wait, reply, status.")
        }
    }

    // MARK: - ask

    private func handleAsk(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            let rawPrompt = args["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTasks = try parseTasksArg(args["tasks"])

            var effectivePreset = IntentPreset.default
            var effectiveModel: String? = nil
            var effectiveLevel: String? = nil
            var strictModel = false
            var strictLevel = false
            var effectiveDiff: String? = try parseDiffArg(args["diff"])
            var taskPrompts: [String] = []

            if let rawTasks {
                taskPrompts = rawTasks
                if rawTasks.count > 1 {
                    effectivePreset = .compare
                }
            } else if let rawPrompt, !rawPrompt.isEmpty {
                let parsed = try CommandParser.parse(rawPrompt)
                switch parsed {
                case .status(let includeModels):
                    return await handleStatus(args: ["include_models": .bool(includeModels)])
                case .ask(let askCmd):
                    effectivePreset = askCmd.preset
                    effectiveModel = askCmd.model
                    effectiveLevel = askCmd.level
                    strictModel = askCmd.strictModel
                    strictLevel = askCmd.strictLevel
                    if effectiveDiff == nil {
                        effectiveDiff = askCmd.diff
                    }
                    taskPrompts = askCmd.tasks
                }
            } else {
                return .error("Tool 'ask' requires a non-empty 'prompt' or 'tasks' array (1-4 items).")
            }

            if let presetStr = args["preset"]?.stringValue {
                let key = presetStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard let parsedPreset = IntentPreset(rawValue: key) else {
                    return .error("Invalid preset '\(presetStr)'. Valid presets: default, think, code, review, compare.")
                }
                effectivePreset = parsedPreset
                if effectiveModel == nil && !strictModel {
                    effectiveModel = parsedPreset.model
                }
                if effectiveLevel == nil && !strictLevel {
                    effectiveLevel = parsedPreset.level
                }
                if parsedPreset.attachDiff && effectiveDiff == nil {
                    effectiveDiff = "working"
                }
            }

            var resolvedModel = effectiveModel ?? effectivePreset.model
            var resolvedLevel = effectiveLevel ?? (strictModel ? nil : effectivePreset.level)

            if let explicitModel = args["model"]?.stringValue {
                guard let norm = Presets.normalizeModel(explicitModel) else {
                    throw PresetError.unknownModel(explicitModel)
                }
                resolvedModel = norm
                strictModel = true
            }
            if let explicitLevel = args["level"]?.stringValue {
                guard let norm = Presets.normalizeLevel(explicitLevel) else {
                    throw PresetError.unknownLevel(explicitLevel)
                }
                resolvedLevel = norm
                strictLevel = true
            }

            let folderRaw = args["folder"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validatedFolder: String? = try folderRaw.flatMap {
                $0.isEmpty ? nil : try Security.validateMountFolderPath($0)
            }

            let mode: GeminiMode
            if let modeStr = args["mode"]?.stringValue {
                guard let parsedMode = GeminiMode(rawValue: modeStr.lowercased()) else {
                    return .error("Invalid mode '\(modeStr)'. Expected 'ask' or 'task'.")
                }
                if parsedMode == .ask && validatedFolder != nil {
                    return .error("Parameter 'folder' can only be used in 'task' mode.")
                }
                mode = parsedMode
            } else {
                mode = validatedFolder != nil ? .task : effectivePreset.mode
            }

            let keepHistory = args["keep_history"]?.boolValue ?? false
            let effectiveKeepHistory = keepHistory || taskPrompts.count > 1 || mode == .task
            let waitSeconds = JobStore.clampWaitSeconds(args["wait_seconds"]?.intValue)

            let outputFileRaw = args["output_file"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let outputFileRaw, !outputFileRaw.isEmpty {
                _ = try Security.validateOutputPath(outputFileRaw)
            }

            let files = try parseFilesArg(args["files"])
            let repoDir = args["repo"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let globs = try parseGlobsArg(args["globs"])

            // Check model/level availability if reported by doctor
            let doc = await driver.doctor(includeModels: true)
            var levelNote: String? = nil
            if !doc.availableModels.isEmpty {
                let modelRes = try Presets.resolveModel(
                    requested: resolvedModel,
                    available: doc.availableModels,
                    strict: strictModel
                )
                resolvedModel = modelRes.chosen
                if let mNote = modelRes.note {
                    levelNote = mNote
                }
            }
            if let reqLevel = resolvedLevel,
               (!doc.availableModels.isEmpty || !doc.availableLevelsByModel.isEmpty) {
                let availLevels = doc.availableLevelsByModel[resolvedModel] ?? []
                let lvlRes = try Presets.resolveLevel(
                    requested: reqLevel,
                    available: availLevels,
                    strict: strictLevel
                )
                resolvedLevel = lvlRes.chosen
                if let lNote = lvlRes.note {
                    levelNote = [levelNote, lNote].compactMap { $0 }.joined(separator: "; ")
                }
            }

            // Pack shared context cleanly
            let packedPrompts: [String]
            if taskPrompts.count == 1 {
                let packed = try ContextPacker.pack(
                    basePrompt: taskPrompts[0],
                    files: files,
                    repoDir: repoDir,
                    repoGlobs: globs,
                    diff: effectiveDiff
                )
                packedPrompts = [packed.prompt]
            } else {
                let sentinel = "__GDD_TASK_PROMPT_SENTINEL__"
                let sharedPacked = try ContextPacker.pack(
                    basePrompt: sentinel,
                    files: files,
                    repoDir: repoDir,
                    repoGlobs: globs,
                    diff: effectiveDiff
                )
                packedPrompts = taskPrompts.map { task in
                    let scrubbedTask = Security.scrubSecrets(task)
                    return sharedPacked.prompt.replacingOccurrences(of: sentinel, with: scrubbedTask)
                }
            }

            var submittedJobs: [JobState] = []
            for packedPrompt in packedPrompts {
                let req = SubmitRequest(
                    prompt: packedPrompt,
                    mode: mode,
                    model: resolvedModel,
                    level: resolvedLevel,
                    keepHistory: effectiveKeepHistory,
                    folder: validatedFolder
                )
                let submitRes = try await uiLock.withLock {
                    try await driver.submit(req)
                }
                let combinedNote = [levelNote, submitRes.note]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: "; ")
                let job = await jobStore.createJob(
                    conversation: submitRes.conversation,
                    model: submitRes.appliedModel,
                    level: submitRes.appliedLevel,
                    mode: mode,
                    keepHistory: effectiveKeepHistory,
                    note: combinedNote.isEmpty ? nil : combinedNote
                )
                submittedJobs.append(job)
            }

            var finalJobs = [JobState](repeating: submittedJobs[0], count: submittedJobs.count)
            try await withThrowingTaskGroup(of: (Int, JobState).self) { group in
                for (idx, job) in submittedJobs.enumerated() {
                    group.addTask {
                        let waited = try await JobWaiter.waitForTurn(
                            jobId: job.jobId,
                            jobStore: jobStore,
                            driver: driver,
                            uiLock: uiLock,
                            waitSeconds: waitSeconds,
                            pollIntervalNanoseconds: pollIntervalNanoseconds,
                            deadlineOverrideSeconds: deadlineOverrideSeconds
                        )
                        return (idx, waited)
                    }
                }
                for try await (idx, waited) in group {
                    finalJobs[idx] = waited
                }
            }

            if finalJobs.count == 1 {
                let job = finalJobs[0]
                var writtenOutputPath: String? = nil
                if let outputFileRaw, !outputFileRaw.isEmpty, job.status == .done, let md = job.markdown {
                    let footer = JobStore.formatFooter(
                        model: job.model,
                        level: job.level,
                        elapsedSeconds: job.elapsedSeconds,
                        isTemporary: job.conversation.isTemporary,
                        mode: job.mode
                    )
                    writtenOutputPath = try Security.writeExplicitOutput(to: outputFileRaw, content: "\(md)\n\n\(footer)\n")
                }
                return formatJobOutcome(job, outputFile: writtenOutputPath)
            } else {
                var writtenOutputPath: String? = nil
                if let outputFileRaw, !outputFileRaw.isEmpty, finalJobs.allSatisfy({ $0.status == .done }) {
                    let sections = finalJobs.enumerated().map { idx, job -> String in
                        let footer = JobStore.formatFooter(
                            model: job.model,
                            level: job.level,
                            elapsedSeconds: job.elapsedSeconds,
                            isTemporary: job.conversation.isTemporary,
                            mode: job.mode
                        )
                        return "## Task \(idx + 1)\n\n\(job.markdown ?? "")\n\n\(footer)"
                    }
                    writtenOutputPath = try Security.writeExplicitOutput(
                        to: outputFileRaw,
                        content: sections.joined(separator: "\n\n---\n\n") + "\n"
                    )
                }
                let items = finalJobs.map { jobToJSON($0) }
                var obj: [String: JSONValue] = [
                    "ok": .bool(!finalJobs.contains { $0.status == .failed }),
                    "parallel": .bool(true),
                    "results": .array(items),
                ]
                if let writtenOutputPath {
                    obj["output_file"] = .string(writtenOutputPath)
                }
                return ToolCallOutcome(payload: .object(obj), isError: false)
            }
        } catch {
            return .error(error.localizedDescription)
        }
    }

    // MARK: - wait

    private func handleWait(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            guard let rawJobId = args["job_id"]?.stringValue else {
                return .error("Tool 'wait' requires 'job_id'.")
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
            return formatJobOutcome(updated, outputFile: nil)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    // MARK: - reply

    private func handleReply(args: [String: JSONValue]) async -> ToolCallOutcome {
        do {
            let jobIdRaw = args["job_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let convIdRaw = args["conversation_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptRaw = args["prompt"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let approveButton = args["approve_button"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

            if (jobIdRaw == nil || jobIdRaw?.isEmpty == true) && (convIdRaw == nil || convIdRaw?.isEmpty == true) {
                return .error("Tool 'reply' requires 'job_id' or 'conversation_id'.")
            }
            if (promptRaw == nil || promptRaw?.isEmpty == true) && (approveButton == nil || approveButton?.isEmpty == true) {
                return .error("Tool 'reply' requires 'prompt' or 'approve_button'.")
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

            if let explicitModel = args["model"]?.stringValue {
                guard let norm = Presets.normalizeModel(explicitModel) else {
                    throw PresetError.unknownModel(explicitModel)
                }
                model = norm
                strictModel = true
            }
            if let explicitLevel = args["level"]?.stringValue {
                guard let norm = Presets.normalizeLevel(explicitLevel) else {
                    throw PresetError.unknownLevel(explicitLevel)
                }
                level = norm
                strictLevel = true
            }

            let outputFileRaw = args["output_file"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let outputFileRaw, !outputFileRaw.isEmpty {
                _ = try Security.validateOutputPath(outputFileRaw)
            }

            if strictModel || strictLevel {
                let doc = await driver.doctor(includeModels: true)
                if strictModel && !doc.availableModels.isEmpty {
                    model = try Presets.resolveModel(requested: model, available: doc.availableModels, strict: true).chosen
                }
                if strictLevel, let reqLevel = level {
                    let avail = doc.availableLevelsByModel[model] ?? []
                    level = try Presets.resolveLevel(requested: reqLevel, available: avail, strict: true).chosen
                }
            }

            let files = try parseFilesArg(args["files"])
            let repoDir = args["repo"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let globs = try parseGlobsArg(args["globs"])
            let diffSpec = try parseDiffArg(args["diff"])

            let finalPrompt: String
            if let promptRaw, !promptRaw.isEmpty {
                finalPrompt = try ContextPacker.pack(
                    basePrompt: promptRaw,
                    files: files,
                    repoDir: repoDir,
                    repoGlobs: globs,
                    diff: diffSpec
                ).prompt
            } else {
                finalPrompt = ""
            }

            let replyMode = existingJob?.mode ?? IntentPreset.default.mode
            let req = SubmitRequest(
                prompt: finalPrompt,
                mode: replyMode,
                model: model,
                level: level,
                keepHistory: existingJob?.keepHistory ?? !convRef.isTemporary,
                folder: nil,
                conversation: convRef,
                approvalButton: approveButton
            )
            let submitRes = try await uiLock.withLock {
                try await driver.submit(req)
            }

            let targetJob: JobState
            if let existingJob {
                targetJob = try await jobStore.reopenJob(
                    existingJob.jobId,
                    model: submitRes.appliedModel,
                    level: submitRes.appliedLevel,
                    note: submitRes.note
                )
            } else {
                targetJob = await jobStore.createJob(
                    conversation: submitRes.conversation,
                    model: submitRes.appliedModel,
                    level: submitRes.appliedLevel,
                    mode: replyMode,
                    keepHistory: !submitRes.conversation.isTemporary,
                    note: submitRes.note
                )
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

            var writtenOutputPath: String? = nil
            if let outputFileRaw, !outputFileRaw.isEmpty, updated.status == .done, let md = updated.markdown {
                let footer = JobStore.formatFooter(
                    model: updated.model,
                    level: updated.level,
                    elapsedSeconds: updated.elapsedSeconds,
                    isTemporary: updated.conversation.isTemporary,
                    mode: updated.mode
                )
                writtenOutputPath = try Security.writeExplicitOutput(to: outputFileRaw, content: "\(md)\n\n\(footer)\n")
            }
            return formatJobOutcome(updated, outputFile: writtenOutputPath)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    // MARK: - status

    private func handleStatus(args: [String: JSONValue]) async -> ToolCallOutcome {
        let includeModels = args["include_models"]?.boolValue ?? false
        let doc = await driver.doctor(includeModels: includeModels)
        let summary = await jobStore.summary()
        do {
            let summaryJSON = try JSONValue.fromEncodable(summary)
            let levelsJSON: [String: JSONValue] = doc.availableLevelsByModel.mapValues {
                .array($0.map(JSONValue.string))
            }
            let obj: [String: JSONValue] = [
                "ok": .bool(doc.ok),
                "app_installed": .bool(doc.appInstalled),
                "app_running": .bool(doc.appRunning),
                "ax_trusted": .bool(doc.axTrusted),
                "available_models": .array(doc.availableModels.map(JSONValue.string)),
                "available_levels_by_model": .object(levelsJSON),
                "notes": .array(doc.notes.map { .string(Security.scrubSecrets($0)) }),
                "session_metrics": summaryJSON,
            ]
            return ToolCallOutcome(payload: .object(obj), isError: false)
        } catch {
            return .error("Failed to encode status payload: \(error.localizedDescription)")
        }
    }

    // MARK: - Argument & Result Helpers

    private func parseTasksArg(_ value: JSONValue?) throws -> [String]? {
        guard let value, value != .null else { return nil }
        guard let arr = value.arrayValue else {
            throw CommandParseError.invalidInput("Parameter 'tasks' must be an array of 1-4 strings.")
        }
        guard !arr.isEmpty else {
            throw CommandParseError.invalidInput("Parameter 'tasks' cannot be empty.")
        }
        guard arr.count <= CommandParser.maxCompareTasks else {
            throw CommandParseError.tooManyCompareTasks(arr.count)
        }
        var tasks: [String] = []
        for item in arr {
            guard let text = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                throw CommandParseError.invalidInput("Each item in 'tasks' must be a non-empty string.")
            }
            tasks.append(text)
        }
        return tasks
    }

    private func parseFilesArg(_ value: JSONValue?) throws -> [ContextFileInput] {
        guard let value, value != .null else { return [] }
        guard let arr = value.arrayValue else {
            throw CommandParseError.invalidInput("Parameter 'files' must be an array.")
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
            throw CommandParseError.invalidInput("Parameter 'globs' must be an array of strings.")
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
        throw CommandParseError.invalidInput("Parameter 'diff' must be a boolean or string git ref.")
    }

    private func formatJobOutcome(_ job: JobState, outputFile: String?) -> ToolCallOutcome {
        var obj = jobToJSONObj(job)
        if let outputFile {
            obj["output_file"] = .string(outputFile)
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
            "job_id": .string(job.jobId),
            "conversation_id": .string(job.conversation.id),
            "status": .string(job.status.rawValue),
            "mode": .string(job.mode.rawValue),
            "model": .string(job.model),
            "level": job.level.map(JSONValue.string) ?? .null,
            "elapsed_seconds": .double((job.elapsedSeconds * 10).rounded() / 10),
            "temporary_chat": .bool(job.conversation.isTemporary),
            "footer": .string(footer),
        ]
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
        if let errorReason = job.errorReason {
            obj["error"] = .string(errorReason)
        }
        if let note = job.note {
            obj["note"] = .string(note)
        }
        return obj
    }
}
