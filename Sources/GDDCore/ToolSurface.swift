import Darwin
import Foundation

public struct ToolCallOutcome: Sendable, Equatable {
    public var payload: JSONValue
    public var isError: Bool

    public init(payload: JSONValue, isError: Bool = false) {
        self.payload = payload
        self.isError = isError
    }

    public static func error(_ message: String, errorCode: String? = nil, recoverable: Bool = false) -> ToolCallOutcome
    {
        var obj: [String: JSONValue] = [
            "ok": .bool(false), "version": .string(Tools.version), "error": .string(Security.scrubSecrets(message)),
        ]
        if let errorCode, !errorCode.isEmpty { obj["error_code"] = .string(errorCode) }
        if recoverable { obj["recoverable"] = .bool(true) }
        return ToolCallOutcome(payload: .object(obj), isError: true)
    }

    public static func fromError(_ err: Error) -> ToolCallOutcome {
        if err is CancellationError { return .error("Operation cancelled.", errorCode: "cancelled", recoverable: true) }
        if err is CommandParseError { return .error(err.localizedDescription, errorCode: "validation_error") }
        guard let d = err as? DriverError else { return .error(err.localizedDescription) }
        var msg = d.localizedDescription
        if case .unauthorizedFolder = d, !msg.contains("slot_mode") {
            msg +=
                "\nRemediation: Omit 'folder' and pass slot_mode='git' with source_repo='<repo>' "
                + "(or slot_mode='pack' with files/repo) to run inside pre-authorized isolated slots."
        }
        return .error(
            msg,
            errorCode: d.errorCode,
            recoverable: d.isRecoverableTransient || d.isRecoverableSessionPause)
    }
}

public enum Tools {
    public static let version = "5.8.2"
}

public struct ToolExecutor: Sendable {
    public let pipeline: ExecutionPipeline
    public let profileStateDir: URL?
    public let defaultIdentity: DaemonClientIdentity?
    public let environmentProvider: @Sendable () -> [String: String]
    public let isProcessAlive: @Sendable (Int32) -> Bool

    public static func defaultIsProcessAlive(_ pid: Int32) -> Bool {
        pid > 0 && (Darwin.kill(pid, 0) == 0 || Darwin.errno == EPERM)
    }

    public init(
        driver: any GeminiDriving, uiActor: UIActor = UIActor(), ledger: LedgerStore? = nil,
        workspace: WorkspaceEngine? = nil,
        automationState: StageAutomationState = .shared,
        pollIntervalNanoseconds: UInt64 = 400_000_000, deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil,
        profileStateDir: URL? = nil, slotsRoot: URL? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        defaultIdentity: DaemonClientIdentity? = nil,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool = ToolExecutor.defaultIsProcessAlive,
        nowProvider: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
    ) throws {
        let resolvedLedger = try ledger ?? LedgerStore.persistent(stateDir: profileStateDir)
        let resolvedWS =
            workspace
            ?? WorkspaceEngine(
                ledger: resolvedLedger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL,
                runsRoot: (profileStateDir?.appendingPathComponent("runs", isDirectory: true))
                    ?? GDDPaths.defaultRunsDirectoryURL)
        self.pipeline = ExecutionPipeline(
            driver: driver, uiActor: uiActor, ledger: resolvedLedger, workspace: resolvedWS,
            automationState: automationState,
            pollIntervalNanoseconds: pollIntervalNanoseconds, deadlineOverrideSeconds: deadlineOverrideSeconds,
            progressHeartbeatSeconds: progressHeartbeatSeconds, environmentProvider: environmentProvider,
            nowProvider: nowProvider)
        self.profileStateDir = profileStateDir
        self.environmentProvider = environmentProvider
        self.defaultIdentity = defaultIdentity
        self.isProcessAlive = isProcessAlive
    }

    public func execute(name: String, arguments: JSONValue, boundIdentity: DaemonClientIdentity? = nil) async
        -> ToolCallOutcome
    {
        if arguments.containsNulDeep { return .error("Security error: arguments contain an illegal NUL byte.") }
        guard case .object(let args) = arguments else { return .error("Tool arguments must be a JSON object.") }
        let id = boundIdentity ?? defaultIdentity
        return switch name {
        case "dispatch": await handleDispatch(args: args, boundIdentity: id)
        case "continue": await handleContinue(args: args, boundIdentity: id)
        case "inspect": await handleInspect(args: args, boundIdentity: id)
        default: .error("Unknown tool '\(name)'. Available tools: dispatch, continue, inspect.")
        }
    }

    internal func resolveScopedSessionId(for identity: DaemonClientIdentity?) -> String? {
        guard let identity, !identity.isGlobalAdminScope else { return nil }
        let clean = identity.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return (identity.isSyntheticSession && identity.clientKind == .antigravity)
            ? (pipeline.ledger.latestActiveHumanConversationId(withinSeconds: 1800) ?? clean) : clean
    }

    internal func canAccessRun(
        _ run: RunRecord, scopedSessionId: String?, callerIdentity: DaemonClientIdentity?, allowTakeover: Bool,
        allowExplicitCrossWindow: Bool = false
    ) -> Bool {
        guard let scopedSessionId else { return true }
        if run.sessionId == scopedSessionId { return true }
        if allowExplicitCrossWindow, let cid = callerIdentity,
            cid.clientKind == .antigravity,
            run.ownerClientKind == DaemonClientKind.antigravity.rawValue
        {
            return true
        }
        if let cid = callerIdentity, cid.isSyntheticSession {
            let raw = cid.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            if (!raw.isEmpty && run.sessionId == raw)
                || ((cid.clientPID ?? 0) > 0 && run.ownerClientPID == cid.clientPID
                    && run.ownerClientKind == cid.clientKind.rawValue)
            {
                return true
            }
        }
        guard allowTakeover,
            callerIdentity?.clientKind != .cli,
            run.ownerClientKind == callerIdentity?.clientKind.rawValue,
            let ownerPID = run.ownerClientPID,
            ownerPID > 0
        else {
            return false
        }
        return !isProcessAlive(ownerPID)
            && (!run.status.isTerminal || run.deliveryState == .pendingDelivery)
    }

    private func handleDispatch(args: [String: JSONValue], boundIdentity: DaemonClientIdentity?) async
        -> ToolCallOutcome
    {
        do {
            var requestedIntent: DispatchIntent = .auto
            if let s = trim(args["intent"]) {
                guard let parsed = DispatchIntent.parse(s) else {
                    return .error("Invalid intent '\(s)'. Expected: auto, quick, deep, brainstorm, review, or build.")
                }
                requestedIntent = parsed
            }
            let explicitMode = try parseMode(args["mode"])
            let folder = try trim(args["folder"]).map(Security.validateMountFolderPath)
            if explicitMode == .ask && folder != nil {
                return .error("Parameter 'folder' can only be used in 'task' mode.")
            }
            let sourceRepo = try trim(args["source_repo"]).map(Security.validateMountFolderPath)
            let repoDir = try trim(args["repo"]).map(Security.validateMountFolderPath)
            let slotMode = trim(args["slot_mode"])?.lowercased()
            if let slotMode, !["git", "pack", "none"].contains(slotMode) {
                return .error("Invalid slot_mode '\(slotMode)'.")
            }
            if args["no_wait"] != nil && args["no_wait"] != .null {
                return .error(
                    "Parameter 'no_wait' was removed in v5.7.0; use 'detach' instead.",
                    errorCode: "validation_error")
            }
            let verifyProfile = try VerifyProfile.parse(args["verify"])
            let reviewGate = args["review_gate"]?.boolValue ?? false
            let detach = args["detach"]?.boolValue ?? false
            let desktopCommand = trim(args["command"])?.lowercased()
            if let desktopCommand, desktopCommand != "image" {
                return .error(
                    "Unsupported dispatch command '\(desktopCommand)'. Only desktop 'image' is supported.",
                    errorCode: "validation_error")
            }
            let isDesktopImageCmd = (desktopCommand == "image")
            let topConnectedApp = try trim(args["connected_app"]).map(Security.validateConnectedAppName)
            let hasAnyTaskConnectedApp =
                args["tasks"]?.arrayValue?.contains(where: { item in
                    item.objectValue?["connected_app"].flatMap(trim) != nil
                }) ?? false
            let hasConnectedApp = (topConnectedApp != nil) || hasAnyTaskConnectedApp
            let aspectRatio = trim(args["aspect_ratio"])
            let isExplicitTaskOrSlot =
                explicitMode == .task || folder != nil || sourceRepo != nil
                || slotMode == "git" || slotMode == "pack"
            try RouteCompiler.validateConnectedAppCompatibility(
                hasConnectedApp: hasConnectedApp, command: desktopCommand,
                hasAspectRatio: aspectRatio != nil, mode: explicitMode,
                slotMode: slotMode, usesTaskOrSlot: isExplicitTaskOrSlot)
            if aspectRatio != nil && !isDesktopImageCmd {
                return .error(
                    "Parameter 'aspect_ratio' is only supported for image generation (command: 'image').",
                    errorCode: "validation_error")
            }
            let outputFile = try resolveDispatchOutputPath(
                trim(args["output_file"]), isImageCommand: isDesktopImageCmd, hasConnectedApp: hasConnectedApp)
            let outputDir = try validateDispatchOutputDir(
                trim(args["output_dir"]), isImageCommand: isDesktopImageCmd)
            let topInputFiles: [String]
            if isDesktopImageCmd {
                topInputFiles = try parseReferenceImageFiles(args["input_files"])
            } else if let rawIn = args["input_files"], rawIn != .null,
                !(rawIn.arrayValue?.isEmpty ?? false)
            {
                if isExplicitTaskOrSlot {
                    return .error(
                        "Parameter 'input_files' is only supported for desktop Ask or image generation; "
                            + "use 'files' for Task/slot runs.",
                        errorCode: "validation_error")
                }
                topInputFiles = try parseReferenceImageFiles(rawIn)
            } else {
                topInputFiles = []
            }
            let files = try parseFiles(args["files"])
            if (isDesktopImageCmd || hasConnectedApp)
                && files.contains(where: { WorkspaceEngine.isBinaryFile(atPath: $0.path) })
            {
                let targetLabel = isDesktopImageCmd ? "desktop image generation" : "connected_app"
                return .error(
                    "Binary attachments for \(targetLabel) must be passed via 'input_files' "
                        + "(reference images), not 'files'.",
                    errorCode: "validation_error")
            }
            let diff = try parseDiff(args["diff"])

            let isSynth = boundIdentity?.isSyntheticSession == true
            let explicitScope = isSynth ? nil : resolveScopedSessionId(for: boundIdentity)
            let reqSession = trim(args["session_id"]) ?? trim(args["conversation_id"])
            if let explicitScope, let reqSession, reqSession != explicitScope {
                return .error(
                    "Session namespace mismatch: client bound to session '\(explicitScope)' "
                        + "cannot dispatch into '\(reqSession)'.",
                    errorCode: GDDEngine.sessionMismatchErrorCode)
            }
            let synthSid = isSynth ? boundIdentity?.sessionId.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let humanConv =
                (boundIdentity == nil || (isSynth && boundIdentity?.clientKind == .antigravity))
                ? pipeline.ledger.latestActiveHumanConversationId(withinSeconds: 1800) : nil
            let sessionId = explicitScope ?? reqSession ?? humanConv ?? ((synthSid?.isEmpty == false) ? synthSid : nil)

            var cleanedPrompt = trim(args["prompt"]) ?? ""
            var effIntent = requestedIntent
            var effModel = trim(args["model"])
            var effLevel = trim(args["level"])
            var fromBracket = false
            var bModel: String?
            var bLevel: String?
            var effDiff = diff
            var stringTasks: [String]?
            var explicitTrackInputs: [ExplicitTrackInput]?
            if let rawTasks = args["tasks"]?.arrayValue, !rawTasks.isEmpty {
                guard rawTasks.count <= 12 else { return .error("Maximum 12 parallel tasks allowed.") }
                explicitTrackInputs = try rawTasks.enumerated().map { idx, item in
                    let autoOut =
                        isDesktopImageCmd
                        ? Self.defaultBatchImageOutputPath(outputDir: outputDir, ordinal: idx + 1) : nil
                    if let s = trim(item) {
                        return ExplicitTrackInput(prompt: s, outputFile: autoOut)
                    }
                    guard let o = item.objectValue, let p = trim(o["prompt"]) else {
                        throw CommandParseError.invalidInput(
                            "Each task must be a non-empty string or object with 'prompt'.")
                    }
                    let taskApp = try trim(o["connected_app"]).map(Security.validateConnectedAppName)
                    let effectiveTaskApp = taskApp ?? topConnectedApp
                    let taskOut = try resolveDispatchOutputPath(
                        trim(o["output_file"]), isImageCommand: isDesktopImageCmd,
                        hasConnectedApp: effectiveTaskApp != nil, fallback: autoOut)
                    let taskRatio = trim(o["aspect_ratio"])
                    try RouteCompiler.validateConnectedAppCompatibility(
                        hasConnectedApp: effectiveTaskApp != nil, command: desktopCommand,
                        hasAspectRatio: taskRatio != nil, mode: explicitMode,
                        slotMode: slotMode, usesTaskOrSlot: isExplicitTaskOrSlot)
                    if taskRatio != nil && !isDesktopImageCmd {
                        throw CommandParseError.invalidInput(
                            "Per-task 'aspect_ratio' is only supported for image generation (command: 'image').")
                    }
                    let taskImgs: [String]?
                    if let rawVal = o["input_files"], rawVal != .null {
                        if !isDesktopImageCmd && isExplicitTaskOrSlot {
                            throw CommandParseError.invalidInput(
                                "Per-task 'input_files' is not supported for Task/slot runs; use 'files'.")
                        }
                        taskImgs = try parseReferenceImageFiles(rawVal)
                    } else {
                        taskImgs = nil
                    }
                    return ExplicitTrackInput(
                        prompt: p,
                        roleLabel: trim(o["role"]),
                        outputFile: taskOut,
                        aspectRatio: taskRatio,
                        inputFiles: taskImgs,
                        connectedApp: taskApp)
                }
                stringTasks = explicitTrackInputs?.map(\.prompt)
            } else if let rawPrompt = trim(args["prompt"]) {
                let parsed = try CommandParser.parse(rawPrompt)
                if parsed.isStatusCommand {
                    return await handleInspect(
                        args: ["scope": .string("doctor"), "include_models": .bool(parsed.includeModels)],
                        boundIdentity: boundIdentity)
                }
                cleanedPrompt = parsed.cleanedPrompt
                if effIntent == .auto, let ei = parsed.explicitIntent { effIntent = ei }
                if parsed.fromBracketOverride {
                    fromBracket = true
                    bModel = parsed.bracketModel
                    bLevel = parsed.bracketLevel
                    effModel = parsed.bracketModel ?? effModel
                    effLevel = parsed.bracketLevel ?? effLevel
                }
                effDiff = effDiff ?? parsed.diffSpec
                stringTasks = parsed.compareTasks
            } else {
                return .error("Tool 'dispatch' requires a non-empty 'prompt' or 'tasks' array (1-12 items).")
            }

            let effectiveSingleOut =
                outputFile
                ?? (isDesktopImageCmd ? Self.defaultBatchImageOutputPath(outputDir: outputDir, ordinal: 1) : nil)
            let hasBinaryFiles = files.contains { WorkspaceEngine.isBinaryFile(atPath: $0.path) }
            let est = WorkspaceEngine.estimateContext(files: files, repoDir: repoDir ?? sourceRepo)
            let authFolders = await pipeline.currentAuthorizedFolders()
            let idleSlots = pipeline.workspace.idleSlotCount(authorizedFolders: authFolders)
            let activeCooldowns = Dictionary(
                uniqueKeysWithValues: pipeline.ledger.activeCooldowns().map { ($0.key.lowercased(), $0.value) })
            let textModels = ["carbon", "neon", "hydrogen", "auto"]
            let textCools = Set(activeCooldowns.keys.filter { textModels.contains($0) })
            let intentConvId =
                explicitScope ?? sessionId ?? (boundIdentity?.isGlobalAdminScope == true ? "global" : nil)
            let plan = try RouteCompiler.compile(
                RouteCompileRequest(
                    prompt: cleanedPrompt, requestedIntent: effIntent,
                    profile: GDDConfigStore.load(stateDir: profileStateDir).profile,
                    explicitMode: explicitMode, explicitModel: effModel, explicitLevel: effLevel,
                    fromBracketOverride: fromBracket, bracketModel: bModel, bracketLevel: bLevel,
                    humanTurnIntent: pipeline.ledger.latestActiveTurnIntent(conversationId: intentConvId),
                    parallel: args["parallel"]?.boolValue, explicitFolder: folder, sourceRepo: sourceRepo,
                    repoDir: repoDir, slotMode: slotMode, hasDiff: effDiff != nil, hasFiles: !files.isEmpty,
                    hasBinaryFiles: hasBinaryFiles, estimatedContextBytes: est.bytes,
                    hasIdleSlot: idleSlots > 0, idleSlotCount: idleSlots, isGitRepoDir: est.isGitRepo,
                    command: desktopCommand, explicitTasks: stringTasks,
                    explicitTrackInputs: explicitTrackInputs, aspectRatio: aspectRatio,
                    imageInputFiles: topInputFiles, connectedApp: topConnectedApp,
                    availableModels: textCools.isEmpty ? [] : textModels.filter { !textCools.contains($0) }))
            if plan.tracks.contains(where: { $0.strategy == .askImage }),
                let imgCoolReason = activeCooldowns["ask_image"]
            {
                return .error(
                    "Desktop image generation is in quota cooldown (\(imgCoolReason)). Retry after cooldown expires.",
                    errorCode: "image_quota_cooldown")
            }
            var tracksToLaunch = plan.tracks
            if let outputDir {
                for i in tracksToLaunch.indices where tracksToLaunch[i].strategy == .askImage {
                    tracksToLaunch[i].batchOutputDir = outputDir
                    if tracksToLaunch[i].outputFile == nil {
                        tracksToLaunch[i].outputFile = Self.defaultBatchImageOutputPath(
                            outputDir: outputDir, ordinal: tracksToLaunch[i].trackIndex ?? (i + 1))
                    }
                }
            }
            var (launched, warnings) = try await pipeline.launchPlan(
                tracks: tracksToLaunch, files: files, repoDir: repoDir, diff: effDiff, verifyProfile: verifyProfile,
                reviewGate: reviewGate, outputFile: effectiveSingleOut, sessionId: sessionId, detach: detach,
                authorizedFolders: authFolders)
            if let boundIdentity {
                for i in launched.indices {
                    if let s = try? pipeline.ledger.mutateRun(
                        launched[i].runId,
                        {
                            $0.ownerClientKind = boundIdentity.clientKind.rawValue
                            $0.ownerClientPID = boundIdentity.clientPID
                        })
                    {
                        launched[i] = s
                    }
                }
            }
            let routing = routingJSON(plan: plan, warnings: warnings)
            if detach {
                return formatRunsOutcome(
                    launched, routing: routing, outputFile: outputFile, outputDir: outputDir, sessionId: sessionId)
            }
            let isMultiWaveBatch =
                (plan.tracks.contains(where: { $0.strategy == .askImage })
                    && plan.tracks.count > ExecutionPipeline.maxConcurrentDesktopImageRuns)
                || (plan.tracks.contains(where: { $0.strategy == .ask })
                    && plan.tracks.count > ExecutionPipeline.maxConcurrentDesktopAskRuns)
            let defWait =
                (plan.tracks.contains(where: \.strategy.usesSlot) || reviewGate)
                ? 1_800 : (isMultiWaveBatch ? 600 : 100)
            let waited = try await pipeline.awaitRuns(
                runIds: launched.map(\.runId), waitMode: "all",
                waitSeconds: min(
                    1_800, max(15, DaemonClient.parseRequestedWaitSeconds(from: .object(args)) ?? defWait)),
                verifyProfile: verifyProfile)
            return formatRunsOutcome(
                waited.runs, routing: routing, outputFile: outputFile, outputDir: outputDir, sessionId: sessionId)
        } catch { return .fromError(error) }
    }

    private func handleContinue(args: [String: JSONValue], boundIdentity: DaemonClientIdentity?) async
        -> ToolCallOutcome
    {
        do {
            let scopedSid = resolveScopedSessionId(for: boundIdentity)
            let jobId = trim(args["job_id"])
            let jobIds = (args["job_ids"]?.arrayValue ?? []).compactMap(trim)
            let convId = trim(args["conversation_id"])
            let prompt = trim(args["prompt"])
            let approveBtn = trim(args["approve_button"])
            let waitMode = (trim(args["wait_mode"]) ?? "all").lowercased()
            let waitSec = min(1_800, max(15, DaemonClient.parseRequestedWaitSeconds(from: .object(args)) ?? 100))
            let outputFile = try trim(args["output_file"]).map(Security.validateOutputPath)
            if args["no_wait"] != nil && args["no_wait"] != .null {
                return .error(
                    "Parameter 'no_wait' was removed in v5.7.0; use 'detach' instead.",
                    errorCode: "validation_error")
            }
            let noWait = args["detach"]?.boolValue ?? false

            if let scopedSid {
                for existing in ([jobId].compactMap { $0 } + jobIds).compactMap(pipeline.ledger.getRun)
                    + (convId.flatMap(pipeline.ledger.findRun(byConversationId:)).map { [$0] } ?? [])
                {
                    if !canAccessRun(
                        existing, scopedSessionId: scopedSid, callerIdentity: boundIdentity,
                        allowTakeover: true, allowExplicitCrossWindow: true)
                    {
                        return .error(
                            "Session namespace isolation: job '\(existing.runId)' belongs to another client session.",
                            errorCode: GDDEngine.sessionMismatchErrorCode)
                    }
                    let curSid =
                        existing.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let deadTakeover: Bool =
                        if let ownerPID = existing.ownerClientPID, ownerPID > 0 {
                            !isProcessAlive(ownerPID)
                        } else {
                            false
                        }
                    if curSid.isEmpty || (curSid != scopedSid && deadTakeover) {
                        _ = try? pipeline.ledger.mutateRun(existing.runId) {
                            $0.sessionId = scopedSid
                            $0.ownerClientKind = boundIdentity?.clientKind.rawValue ?? $0.ownerClientKind
                            $0.ownerClientPID = boundIdentity?.clientPID ?? $0.ownerClientPID
                        }
                    }
                }
            }
            let action =
                trim(args["action"])?.lowercased()
                ?? (approveBtn != nil
                    ? "approve"
                    : (prompt != nil ? "reply" : ((jobId == nil && jobIds.isEmpty && convId == nil) ? "tick" : "wait")))
            var singleId = jobId ?? jobIds.first
            if ["reply", "approve", "cancel"].contains(action), singleId == nil, convId == nil, let scopedSid {
                let runs = pipeline.ledger.listRuns(limit: 20, activeOnly: false, sessionId: scopedSid)
                singleId =
                    action == "approve"
                    ? runs.first(where: { $0.status == .needsApproval })?.runId
                    : (action == "cancel"
                        ? runs.first(where: { [.running, .queued, .needsApproval].contains($0.status) })?.runId
                        : (runs.first(where: {
                            !$0.conversationId.isEmpty && !$0.conversationId.hasPrefix("pending-")
                        })?.runId ?? runs.first?.runId))
                guard singleId != nil else {
                    return .error(
                        "Session namespace isolation: no matching target job found in session "
                            + "'\(scopedSid)' for '\(action)'. Pass explicit 'job_id'.",
                        errorCode: GDDEngine.sessionMismatchErrorCode)
                }
            }
            switch action {
            case "wait", "tick", "harvest":
                if action == "tick" {
                    if (await pipeline.driver.sessionExecutionCapability()).allowsStaleReap {
                        _ = pipeline.reapStaleRuns(now: pipeline.nowProvider())
                    }
                    _ = await pipeline.drainQueueIfPossible()
                }
                var ids = jobIds.isEmpty ? ([jobId].compactMap { $0 }) : jobIds
                if ids.isEmpty, let convId, let found = pipeline.ledger.findRun(byConversationId: convId) {
                    ids = [found.runId]
                }
                let preferPending = action == "harvest" || trim(args["action"]) == nil
                let since = Date().timeIntervalSince1970 - 86_400
                if ids.isEmpty && preferPending {
                    ids = pipeline.ledger.listPendingDeliveryRuns(sessionId: scopedSid, sinceEpoch: since, limit: 12)
                        .map(\.runId)
                }
                if ids.isEmpty {
                    ids = pipeline.ledger.listRuns(limit: 12, activeOnly: true, sessionId: scopedSid).map(\.runId)
                }
                if ids.isEmpty && !preferPending {
                    ids = pipeline.ledger.listPendingDeliveryRuns(sessionId: scopedSid, sinceEpoch: since, limit: 12)
                        .map(\.runId)
                }
                guard !ids.isEmpty else {
                    return ToolCallOutcome(
                        payload: .object([
                            "ok": .bool(true), "version": .string(Tools.version), "action": .string(action),
                            "active_count": .int(0), "runs": .array([]),
                        ]))
                }
                return consumeDeliveredRuns(
                    try await pipeline.awaitRuns(runIds: ids, waitMode: waitMode, waitSeconds: waitSec).runs,
                    outputFile: outputFile)
            case "reply":
                guard let prompt else { return .error("Action 'reply' requires non-empty 'prompt'.") }
                if trim(args["output_dir"]) != nil {
                    return .error(
                        "Parameter 'output_dir' is not supported on continue(action: 'reply'); use 'output_file'.",
                        errorCode: "validation_error")
                }
                let replyInputFiles: [String]
                if let rawIn = args["input_files"], rawIn != .null {
                    replyInputFiles = try parseReferenceImageFiles(rawIn)
                } else {
                    replyInputFiles = []
                }
                let replyConnectedApp = try trim(args["connected_app"]).map(Security.validateConnectedAppName)
                let replyRatio = trim(args["aspect_ratio"])
                try RouteCompiler.validateConnectedAppCompatibility(
                    hasConnectedApp: replyConnectedApp != nil, hasAspectRatio: replyRatio != nil)
                if let out = outputFile {
                    let ext = URL(fileURLWithPath: out).pathExtension.lowercased()
                    let existingRun =
                        singleId.flatMap(pipeline.ledger.getRun)
                        ?? convId.flatMap(pipeline.ledger.findRun(byConversationId:))
                    let isExistingImgRun = existingRun?.strategy == .askImage
                    let isUnrecordedConv = existingRun == nil && singleId == nil && convId != nil
                    if existingRun?.strategy == .ask && replyRatio == nil && replyConnectedApp == nil
                        && WorkspaceEngine.isKnownBinaryExtension(out)
                    {
                        return .error(
                            "Plain Ask reply cannot write text to binary output_file '.\(ext)'; "
                                + "use a text path (.md/.txt) or pass 'aspect_ratio'/'connected_app' for image output.",
                            errorCode: "validation_error")
                    }
                    let wantsImageOut =
                        replyRatio != nil
                        || (replyConnectedApp != nil && WorkspaceEngine.isKnownBinaryExtension(out))
                        || (isExistingImgRun && WorkspaceEngine.isKnownBinaryExtension(out))
                        || (isUnrecordedConv && WorkspaceEngine.isKnownBinaryExtension(out))
                    if wantsImageOut, !ext.isEmpty, !Security.isSupportedDesktopImageOutputExtension(out) {
                        return .error(
                            "Unsupported image output format '.\(ext)'; use '.png', '.jpg', '.jpeg', or '.tiff'.",
                            errorCode: "validation_error")
                    }
                }
                var rec = try await pipeline.followup(
                    runId: singleId, conversationId: convId, prompt: prompt, approveButton: nil,
                    files: try parseFiles(args["files"]),
                    repoDir: try trim(args["repo"]).map(Security.validateMountFolderPath),
                    diff: try parseDiff(args["diff"]), outputFile: outputFile, waitSeconds: waitSec, noWait: noWait,
                    inputFiles: replyInputFiles, aspectRatio: replyRatio, connectedApp: replyConnectedApp)
                if let scopedSid, rec.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    rec = (try? pipeline.ledger.mutateRun(rec.runId) { $0.sessionId = scopedSid }) ?? rec
                }
                return consumeDeliveredRuns([rec], outputFile: outputFile)
            case "approve":
                guard let approveBtn else {
                    return .error("Action 'approve' requires explicit 'approve_button' label.")
                }
                return consumeDeliveredRuns(
                    [
                        try await pipeline.followup(
                            runId: singleId, conversationId: convId, prompt: nil, approveButton: approveBtn,
                            outputFile: outputFile, waitSeconds: waitSec, noWait: noWait)
                    ], outputFile: outputFile)
            case "resume":
                guard let id = singleId else { return .error("Action 'resume' requires 'job_id'.") }
                return consumeDeliveredRuns(
                    [
                        try await pipeline.resumeRun(
                            runId: id, prompt: prompt, outputFile: outputFile, waitSeconds: waitSec, noWait: noWait)
                    ], outputFile: outputFile)
            case "cancel":
                guard let id = singleId else { return .error("Action 'cancel' requires 'job_id'.") }
                return formatRunsOutcome([try await pipeline.cancelRunAndDrain(id)], routing: nil, outputFile: nil)
            default: return .error("Unsupported continue action '\(action)'.")
            }
        } catch { return .fromError(error) }
    }

    private static func defaultBatchImageOutputPath(outputDir: String?, ordinal: Int) -> String? {
        outputDir.map {
            URL(fileURLWithPath: $0, isDirectory: true)
                .appendingPathComponent(String(format: "cand-%02d.png", ordinal)).path
        }
    }

    internal func trim(_ val: JSONValue?) -> String? {
        (val?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func parseMode(_ val: JSONValue?) throws -> GeminiMode? {
        guard let s = trim(val)?.lowercased() else { return nil }
        guard let m = GeminiMode(rawValue: s) else { throw CommandParseError.invalidInput("Invalid mode '\(s)'.") }
        return m
    }

    private func resolveDispatchOutputPath(
        _ raw: String?, isImageCommand: Bool, hasConnectedApp: Bool, fallback: String? = nil
    ) throws -> String? {
        if isImageCommand {
            return (try validateDesktopImageOutputPath(raw)) ?? fallback
        }
        if hasConnectedApp, let raw, WorkspaceEngine.isKnownBinaryExtension(raw) {
            return try validateDesktopImageOutputPath(raw)
        }
        return (try raw.map(Security.validateOutputPath)) ?? fallback
    }

    private func validateDispatchOutputDir(_ raw: String?, isImageCommand: Bool) throws -> String? {
        guard let raw else { return nil }
        guard isImageCommand else {
            throw CommandParseError.invalidInput(
                "Parameter 'output_dir' is only supported for desktop image generation (command: 'image').")
        }
        return try Security.validateOutputDirectoryPath(raw)
    }

    private func validateDesktopImageOutputPath(_ raw: String?) throws -> String? {
        guard let valid = try raw.map(Security.validateOutputPath) else { return nil }
        let ext = URL(fileURLWithPath: valid).pathExtension.lowercased()
        if !ext.isEmpty && !Security.isSupportedDesktopImageOutputExtension(valid) {
            throw CommandParseError.invalidInput(
                "Unsupported image output format '.\(ext)'; use '.png', '.jpg', '.jpeg', or '.tiff'.")
        }
        return valid
    }

    private func parseReferenceImageFiles(_ val: JSONValue?) throws -> [String] {
        guard let val, val != .null else { return [] }
        guard let arr = val.arrayValue else {
            throw CommandParseError.invalidInput("'input_files' must be an array of image file paths.")
        }
        let rawPaths = try arr.map { item -> String in
            guard let raw = trim(item) else {
                throw CommandParseError.invalidInput(
                    "Each 'input_files' entry must be a non-empty file path string.")
            }
            return raw
        }
        return try Security.validateReferenceImageFiles(rawPaths)
    }

    private func parseFiles(_ val: JSONValue?) throws -> [ContextFileSpec] {
        guard let val, val != .null else { return [] }
        guard let arr = val.arrayValue else { throw CommandParseError.invalidInput("'files' must be an array.") }
        return try arr.map { item in
            if let s = trim(item) { return ContextFileSpec(path: s) }
            if let o = item.objectValue, let p = trim(o["path"]) {
                let safeAlias = try trim(o["as_name"]).map(WorkspaceEngine.validateSafeInputAlias)
                return ContextFileSpec(
                    path: p, startLine: o["start_line"]?.intValue, endLine: o["end_line"]?.intValue,
                    asName: safeAlias)
            }
            throw CommandParseError.invalidInput(
                "Each 'files' entry must be a path string or {path, start_line?, end_line?, as_name?}.")
        }
    }

    private func parseDiff(_ val: JSONValue?) throws -> String? {
        guard let val, val != .null else { return nil }
        if let b = val.boolValue { return b ? "working" : nil }
        return try trim(val).map(Security.validateDiffSpec)
    }
}
