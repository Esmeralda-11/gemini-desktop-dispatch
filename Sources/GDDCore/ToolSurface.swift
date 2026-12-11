import Darwin
import Foundation

public struct MCPToolDefinition: Codable, Sendable, Equatable {
    public var name, description: String, inputSchema: JSONValue
    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct ToolCallOutcome: Sendable, Equatable {
    public var payload: JSONValue, isError: Bool
    public init(payload: JSONValue, isError: Bool = false) { (self.payload, self.isError) = (payload, isError) }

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
        guard let d = err as? DriverError else { return .error(err.localizedDescription) }
        var msg = d.localizedDescription
        if case .unauthorizedFolder = d, !msg.contains("slot_mode") {
            msg +=
                "\nRemediation: Omit 'folder' and pass slot_mode='git' with source_repo='<repo>' (or slot_mode='pack' with files/repo) to run inside pre-authorized isolated slots."
        }
        return .error(msg, errorCode: d.errorCode, recoverable: d.isRecoverableTransient)
    }
}

public enum Tools {
    public static let version = "5.4.0"
    private static let strOrObjItems: JSONValue = .object([
        "anyOf": .array([.object(["type": .string("string")]), .object(["type": .string("object")])])
    ])
    private static let strOrBoolAnyOf: [JSONValue] = [
        .object(["type": .string("string")]), .object(["type": .string("boolean")]),
    ]
    private static func p(
        _ type: String? = nil, _ desc: String, values: [String]? = nil, min: Int? = nil, max: Int? = nil,
        items: String? = nil, itemsSchema: JSONValue? = nil, anyOf: [JSONValue]? = nil
    ) -> JSONValue {
        var d: [String: JSONValue] = ["description": .string(desc)]
        if let type { d["type"] = .string(type) }
        if let values { d["enum"] = .array(values.map(JSONValue.string)) }
        if let min { d[type == "array" ? "minItems" : "minimum"] = .int(min) }
        if let max { d[type == "array" ? "maxItems" : "maximum"] = .int(max) }
        if let itemsSchema {
            d["items"] = itemsSchema
        } else if let items {
            d["items"] = .object(["type": .string(items)])
        }
        if let anyOf { d["anyOf"] = .array(anyOf) }
        return .object(d)
    }

    private static func tool(_ name: String, _ desc: String, _ props: [String: JSONValue]) -> MCPToolDefinition {
        MCPToolDefinition(
            name: name, description: desc,
            inputSchema: .object(["type": .string("object"), "properties": .object(props)]))
    }
    public static let definitions: [MCPToolDefinition] = [
        tool(
            "dispatch",
            "Unified desktop-first dispatch across macOS Gemini.app (Ask/Task with anti-downgrade & anti-cross-talk guards, 6-slot File Bus git/pack builds, >16KB escalation, 2x auto-resume, and optional review_gate) or official Gemini API for multimedia.",
            [
                "prompt": p("string", "Prompt text or @g/@g2 command."),
                "tasks": p(
                    "array",
                    "1-12 parallel prompts or {prompt, output_file?, aspect_ratio?, input_files?, role?} objects.",
                    min: 1, max: 12, itemsSchema: strOrObjItems),
                "intent": p(
                    "string", "Semantic intent.", values: ["auto", "quick", "deep", "brainstorm", "review", "build"]),
                "parallel": p("boolean", "Force/disable parallel tracks."),
                "mode": p("string", "Gemini.app mode.", values: ["ask", "task"]),
                "model": p("string", "Model override."),
                "level": p("string", "Ask thinking level: low | medium | high."),
                "folder": p("string", "Authorized Task folder."),
                "source_repo": p("string", "Local git repo for isolated slot clone."),
                "slot_mode": p("string", "Isolated slot mode.", values: ["git", "pack", "none"]),
                "engine": p("string", "Engine (default auto).", values: ["auto", "desktop", "api"]),
                "command": p(
                    "string", "Media or image command (image defaults to desktop; set engine='api' for API).",
                    values: ["generate", "analyze", "image", "deep_research", "agent"]),
                "aspect_ratio": p("string", "Image generation aspect ratio (e.g. 1:1, 16:9, 9:16, 4:3, 3:4)."),
                "input_files": p(
                    "array", "Reference image paths (max 6, <=20MB each) or API media files/URLs.",
                    items: "string"),
                "output_dir": p("string", "Directory for batch image outputs and manifest.json."),
                "system": p("string", "API system instruction."), "dry_run": p("boolean", "Preview API argv only."),
                "verify": p(
                    "string", "Verification profile.", values: ["none", "auto", "build", "test", "html_check"]),
                "review_gate": p("boolean", "Run Neon High blind review after verify."),
                "detach": p("boolean", "Run detached without waiting."),
                "files": p(
                    "array", "Context file paths or {path, start_line?, end_line?, as_name?}.",
                    itemsSchema: strOrObjItems),
                "repo": p("string", "Local repo path."), "diff": p(nil, "Git diff selector.", anyOf: strOrBoolAnyOf),
                "output_file": p("string", "Explicit atomic output path."),
                "session_id": p("string", "Optional host session ID."),
                "wait_seconds": p("integer", "Wait timeout (15..1800s).", min: 15, max: 1800),
            ]),
        tool(
            "continue",
            "Continue active/queued/interrupted runs: single or batch wait (job_id / job_ids, wait_mode all|any, auto-drains FIFO queue), follow-up reply, exact human-approved button click, resume, harvest, or cancel.",
            [
                "action": p(
                    "string", "Inferred if omitted.",
                    values: ["wait", "reply", "approve", "tick", "harvest", "cancel", "resume"]),
                "job_id": p("string", "Single job ID."), "job_ids": p("array", "Batch job IDs.", items: "string"),
                "wait_mode": p("string", "Batch wait wakeup mode.", values: ["all", "any"]),
                "conversation_id": p("string", "Conversation ID."), "prompt": p("string", "Follow-up or resume text."),
                "approve_button": p("string", "Exact approval button label."),
                "files": p(
                    "array", "Context files or {path, start_line?, end_line?, as_name?}.",
                    itemsSchema: strOrObjItems),
                "input_files": p(
                    "array", "Reference image paths for Ask/image follow-up (max 6, <=20MB each).",
                    items: "string"),
                "aspect_ratio": p("string", "Aspect ratio override for image follow-up."),
                "repo": p("string", "Local repo path."), "diff": p(nil, "Git diff selector.", anyOf: strOrBoolAnyOf),
                "output_file": p("string", "Explicit output path."),
                "wait_seconds": p("integer", "Wait timeout (15..1800s).", min: 15, max: 1800),
            ]),
        tool(
            "inspect",
            "Fast SQLite WAL summary, Gemini.app doctor diagnostics, 6-slot pool actions, API status, and routing profile configuration (balanced | power | fast).",
            [
                "scope": p("string", "Inspection scope.", values: ["summary", "doctor", "slots", "api", "profile"]),
                "include_models": p("boolean", "Include discovered models/levels."),
                "list_folders": p("boolean", "Read authorized folders zero-UI."),
                "set_profile": p("string", "Update routing profile.", values: ["balanced", "power", "fast"]),
                "slot_action": p("string", "Slot pool action.", values: ["init", "status", "release"]),
                "slot": p("string", "Slot ID or lease_id."),
            ]),
    ]
}

public struct ApiMediaClient: Sendable {
    public static let defaultModel = "gemini-4-hydrogen", defaultImageModel = "gemini-nano-banana-2.1",
        defaultDeepResearchAgent = "deep-research-preview-04-2026"
    private static let allowedCommands: Set<String> = ["generate", "analyze", "image", "deep_research", "agent"],
        youtubeHosts: Set<String> = [
            "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "music.youtube.com",
        ]
    private static let configFiles = [
        "config.yaml", "config.yml", "config.json", "config.toml", "credentials.json", "auth.json",
    ]
    private static let allowedEnvKeys: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TERM",
        "XDG_CONFIG_HOME", "XDG_CACHE_HOME",
        "GEMINI_API_KEY", "GOOGLE_API_KEY", "GEMINI_ACCESS_TOKEN",
        "GOOGLE_GENAI_USE_VERTEXAI", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION", "GEMINI_API_BASE_URL",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "no_proxy",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
    ]
    public let envOverride: [String: String]?, binaryOverride: String?, stateDirOverride: URL?
    public init(binaryOverride: String? = nil, stateDirOverride: URL? = nil, envOverride: [String: String]? = nil) {
        self.binaryOverride = binaryOverride
        self.stateDirOverride = stateDirOverride
        self.envOverride = envOverride
    }

    private func envMap() -> [String: String] { envOverride ?? ProcessInfo.processInfo.environment }

    public static func sanitizedEnvironment(from base: [String: String]) -> [String: String] {
        var filtered: [String: String] = [:]
        for (key, value) in base where allowedEnvKeys.contains(key) {
            filtered[key] = value
        }
        if filtered["PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            filtered["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        }
        return filtered
    }

    public static func validateModelName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"),
            !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains($0) })
        else {
            throw SecurityError.invalidPath(
                "Invalid API model name '\(trimmed)': must not start with '-' or contain whitespace/control characters."
            )
        }
        return trimmed
    }

    public func resolveTrustedBinary() -> String? {
        let env = envMap()
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        func isExec(_ path: String) -> Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: path)
        }
        if let ov = binaryOverride, isExec(ov) { return ov }
        if let eb = env["GEMINI_API_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !eb.isEmpty, isExec(eb) {
            return eb
        }
        return ["\(home)/.local/bin/gemini-api", "/opt/homebrew/bin/gemini-api", "/usr/local/bin/gemini-api"].first(
            where: isExec)
    }

    public func detectAuth() -> (authenticated: Bool, source: String) {
        let env = envMap()
        let dir = "\(env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path)/.config/gemini-api"
        for k in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GEMINI_ACCESS_TOKEN"] {
            if let v = env[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return (true, "env:\(k)") }
        }
        for n in Self.configFiles {
            if let d = try? Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(n)")), !d.isEmpty,
                let t = String(data: d, encoding: .utf8)?.lowercased(), t.contains("key") || t.contains("token")
            {
                return (true, "config:\(n)")
            }
        }
        return (false, "unset")
    }

    public func statusJSON() -> JSONValue {
        let bin = resolveTrustedBinary()
        let auth = bin != nil ? detectAuth() : (authenticated: false, source: "missing_binary")
        var obj: [String: JSONValue] = [
            "ok": .bool(true), "installed": .bool(bin != nil), "bin_path": bin.map(JSONValue.string) ?? .null,
            "authenticated": .bool(auth.authenticated), "auth_required": .bool(!auth.authenticated),
            "auth_source": .string(auth.source), "default_model": .string(Self.defaultModel),
            "quota_policy": .string("desktop_first"),
        ]
        if bin == nil {
            obj["setup_hint"] = .string("Install gemini-api CLI into ~/.local/bin/gemini-api.")
        } else if !auth.authenticated {
            obj["setup_hint"] = .string(
                "Set GEMINI_API_KEY (or run 'gemini-api configure' manually). Desktop Gemini.app remains primary under desktop_first."
            )
        }
        return .object(obj)
    }

    public func run(
        command rawCommand: String = "generate", prompt: String, model rawModel: String? = nil, system: String? = nil,
        inputFiles: [String] = [], outputFile: String? = nil, dryRun: Bool = false, timeoutSec: Double = 180.0
    ) async -> ToolCallOutcome {
        let cmd = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.allowedCommands.contains(cmd) else {
            return .error("Unsupported API command '\(cmd)'.", errorCode: "validation_error")
        }
        let validInputs: [String]
        let validatedOut: String?
        do {
            validInputs = try inputFiles.compactMap { raw in
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty else { return nil }
                if s.hasPrefix("http://") || s.hasPrefix("https://") {
                    guard let host = URL(string: s)?.host?.lowercased(), Self.youtubeHosts.contains(host) else {
                        throw SecurityError.invalidPath("Only YouTube URLs allowed in input_files.")
                    }
                    return s
                }
                return try Security.validateInputFile(s)
            }
            validatedOut = try outputFile.map(Security.validateOutputPath)
        } catch { return .fromError(error) }
        let normM = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped: String?
        if let normM, !normM.isEmpty {
            let safeModel: String
            do {
                safeModel = try Self.validateModelName(normM)
            } catch {
                return .error(error.localizedDescription, errorCode: "validation_error")
            }
            mapped =
                [
                    "hydrogen": "gemini-4-hydrogen", "fast": "gemini-4-hydrogen", "neon": "gemini-4-neon",
                    "deep": "gemini-4-neon", "carbon": "gemini-4-carbon", "code": "gemini-4-carbon",
                ][safeModel.lowercased()] ?? (safeModel.lowercased() == "auto" ? nil : safeModel)
        } else {
            mapped = nil
        }
        let isAgentCmd = cmd == "deep_research" || cmd == "agent"
        let model =
            mapped
            ?? (cmd == "image"
                ? Self.defaultImageModel : (isAgentCmd ? Self.defaultDeepResearchAgent : Self.defaultModel))
        let bin = resolveTrustedBinary()
        let inFlags = validInputs.flatMap { ["-i", $0] }
        let (argv, stdinData): ([String], Data?) =
            switch cmd {
            case "image":
                (
                    ["image", "--no-interactive", "-o", "json", "-m", model] + inFlags
                        + (validatedOut.map { ["--out", $0] } ?? []) + ["--stdin"], prompt.data(using: .utf8)
                )
            case "analyze":
                (
                    ["analyze", "--no-interactive", "-o", "json", "-m", model]
                        + (system.map { ["--system", $0] } ?? []) + inFlags + (prompt.isEmpty ? [] : ["--", prompt]),
                    nil
                )
            case "deep_research", "agent":
                (
                    ["agent", "run", "--no-interactive", "-o", "json", "--agent", model, "--background"] + inFlags + [
                        "--", prompt,
                    ], nil
                )
            default:
                (
                    ["generate", "--no-interactive", "--stream=false", "-o", "json", "-m", model]
                        + (system.map { ["--system", $0] } ?? []) + inFlags + ["--stdin"], prompt.data(using: .utf8)
                )
            }
        if dryRun {
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(true), "engine": .string("api"), "command": .string(cmd), "model": .string(model),
                    "dry_run": .bool(true), "argv": .array(([bin ?? "gemini-api"] + argv).map(JSONValue.string)),
                ]))
        }
        guard let executable = bin else {
            return .error("Executable 'gemini-api' not found in trusted system paths.", errorCode: "binary_missing")
        }
        do {
            let childEnv = Self.sanitizedEnvironment(from: envMap())
            let res = try await SubprocessRunner.run(
                executable: executable, arguments: argv, environment: childEnv, stdinData: stdinData,
                timeoutSeconds: min(600, max(10, timeoutSec)))
            if res.timedOut { return .error("gemini-api timed out after \(Int(timeoutSec))s.", errorCode: "timeout") }
            if res.exitCode != 0 {
                return .error(
                    String(
                        Security.scrubSecrets(res.stderrString.isEmpty ? res.stdoutString : res.stderrString).prefix(
                            400)), errorCode: res.exitCode == 3 ? "auth_required" : "exit_\(res.exitCode)")
            }
            let text = Security.scrubSecrets(extractText(from: res.stdoutString))
            var savedPath: String? = (cmd == "image") ? validatedOut : nil
            if cmd != "image", let validatedOut {
                if WorkspaceEngine.isKnownBinaryExtension(validatedOut) {
                    return .error(
                        "Refusing to write plain-text API response to binary path '\(validatedOut)'.",
                        errorCode: "validation_error")
                }
                savedPath = try Security.writeExplicitOutput(to: validatedOut, content: text)
            }
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(true), "engine": .string("api"), "command": .string(cmd), "model": .string(model),
                    "text": .string(text), "markdown": .string(text),
                    "saved_to": savedPath.map(JSONValue.string) ?? .null,
                ]))
        } catch { return .error(Security.scrubSecrets(error.localizedDescription), errorCode: "exec_error") }
    }

    private func extractText(from raw: String) -> String {
        guard let data = raw.data(using: .utf8),
            let obj = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue
        else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        for k in ["text", "output", "output_text", "markdown", "response", "answer"] {
            if let s = obj[k]?.stringValue, !s.isEmpty { return s }
        }
        return
            (obj["outputs"]?.arrayValue?.compactMap {
                $0.objectValue?["text"]?.stringValue ?? $0.objectValue?["content"]?.stringValue
            }.joined()).flatMap { $0.isEmpty ? nil : $0 } ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct ToolExecutor: Sendable {
    public let pipeline: ExecutionPipeline, profileStateDir: URL?, defaultIdentity: DaemonClientIdentity?
    public let environmentProvider: @Sendable () -> [String: String], isProcessAlive: @Sendable (Int32) -> Bool
    public static func defaultIsProcessAlive(_ pid: Int32) -> Bool {
        pid > 0 && (Darwin.kill(pid, 0) == 0 || Darwin.errno == EPERM)
    }

    public init(
        driver: any GeminiDriving, uiActor: UIActor = UIActor(), ledger: LedgerStore? = nil,
        workspace: WorkspaceEngine? = nil, apiClient: ApiMediaClient = ApiMediaClient(),
        automationState: StageAutomationState = .shared,
        pollIntervalNanoseconds: UInt64 = 400_000_000, deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil, unreadVerifyDelayNanoseconds: UInt64 = 150_000_000,
        profileStateDir: URL? = nil, slotsRoot: URL? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        defaultIdentity: DaemonClientIdentity? = nil,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool = ToolExecutor.defaultIsProcessAlive
    ) throws {
        let resolvedLedger = try ledger ?? LedgerStore.persistent(stateDir: profileStateDir)
        let resolvedWS =
            workspace
            ?? WorkspaceEngine(
                ledger: resolvedLedger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL,
                runsRoot: (profileStateDir?.appendingPathComponent("runs", isDirectory: true))
                    ?? GDDPaths.defaultRunsDirectoryURL)
        self.pipeline = ExecutionPipeline(
            driver: driver, uiActor: uiActor, ledger: resolvedLedger, workspace: resolvedWS, apiClient: apiClient,
            automationState: automationState,
            pollIntervalNanoseconds: pollIntervalNanoseconds, deadlineOverrideSeconds: deadlineOverrideSeconds,
            progressHeartbeatSeconds: progressHeartbeatSeconds,
            unreadVerifyDelayNanoseconds: unreadVerifyDelayNanoseconds, environmentProvider: environmentProvider)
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
        for key in ["bin_path", "shell_command", "detect_py"]
        where (args[key] != nil && args[key] != .null)
            || (args["args"]?.objectValue?[key] != nil && args["args"]?.objectValue?[key] != .null)
        {
            return .error(
                "Security redline: parameter '\(key)' is forbidden on MCP surface.", errorCode: "security_blocked")
        }
        let id = boundIdentity ?? defaultIdentity
        return switch name {
        case "dispatch": await handleDispatch(args: args, boundIdentity: id)
        case "continue": await handleContinue(args: args, boundIdentity: id)
        case "inspect": await handleInspect(args: args, boundIdentity: id)
        default: .error("Unknown tool '\(name)'. Available tools: dispatch, continue, inspect.")
        }
    }

    private func resolveScopedSessionId(for identity: DaemonClientIdentity?) -> String? {
        guard let identity, !identity.isGlobalAdminScope else { return nil }
        let clean = identity.sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return (identity.isSyntheticSession && identity.clientKind == .antigravity)
            ? (pipeline.ledger.latestActiveHumanConversationId(withinSeconds: 1800) ?? clean) : clean
    }

    private func canAccessRun(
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
        return allowTakeover && callerIdentity?.clientKind != .cli
            && run.ownerClientKind == callerIdentity?.clientKind.rawValue && (run.ownerClientPID ?? 0) > 0
            && !isProcessAlive(run.ownerClientPID!) && (!run.status.isTerminal || run.deliveryState == .pendingDelivery)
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
            let engine = (trim(args["engine"]) ?? "auto").lowercased()
            if let slotMode, !["git", "pack", "none"].contains(slotMode) {
                return .error("Invalid slot_mode '\(slotMode)'.")
            }
            guard ["auto", "desktop", "api"].contains(engine) else { return .error("Invalid engine '\(engine)'.") }
            let verifyProfile = try VerifyProfile.parse(args["verify"])
            let reviewGate = args["review_gate"]?.boolValue ?? false
            let detach = (args["detach"]?.boolValue ?? false) || (args["no_wait"]?.boolValue ?? false)
            let apiCommand = trim(args["command"])
            let isDesktopImageCmd = (apiCommand?.lowercased() == "image" && engine != "api")
            let isApiMediaCmd = (engine == "api") || (apiCommand != nil && !isDesktopImageCmd)
            let outputFile = isDesktopImageCmd
                ? try validateDesktopImageOutputPath(trim(args["output_file"]))
                : try trim(args["output_file"]).map(Security.validateOutputPath)
            let rawOutputDir = trim(args["output_dir"])
            if rawOutputDir != nil && !isDesktopImageCmd {
                return .error(
                    "Parameter 'output_dir' is only supported for desktop image generation (command: 'image').",
                    errorCode: "validation_error")
            }
            let outputDir = try rawOutputDir.map(Security.validateOutputDirectoryPath)
            let aspectRatio = trim(args["aspect_ratio"])
            if aspectRatio != nil && !isDesktopImageCmd && !isApiMediaCmd {
                return .error(
                    "Parameter 'aspect_ratio' is only supported for image generation (command: 'image').",
                    errorCode: "validation_error")
            }
            let isExplicitTaskOrSlot =
                explicitMode == .task || folder != nil || sourceRepo != nil
                || slotMode == "git" || slotMode == "pack"
            let topInputFiles: [String]
            if isDesktopImageCmd {
                topInputFiles = try parseReferenceImageFiles(args["input_files"])
            } else if isApiMediaCmd {
                topInputFiles = (args["input_files"]?.arrayValue ?? []).compactMap(\.stringValue)
            } else if let rawIn = args["input_files"], rawIn != .null,
                !(rawIn.arrayValue?.isEmpty ?? false)
            {
                if isExplicitTaskOrSlot {
                    return .error(
                        "Parameter 'input_files' is only supported for desktop Ask, image generation, or API media; "
                            + "use 'files' for Task/slot runs.",
                        errorCode: "validation_error")
                }
                topInputFiles = try parseReferenceImageFiles(rawIn)
            } else {
                topInputFiles = []
            }
            let files = try parseFiles(args["files"])
            if isDesktopImageCmd && files.contains(where: { WorkspaceEngine.isBinaryFile(atPath: $0.path) }) {
                return .error(
                    "Binary attachments for desktop image generation must be passed via 'input_files' "
                        + "(reference images), not 'files'.",
                    errorCode: "validation_error")
            }
            let diff = try parseDiff(args["diff"])

            let isSynth = boundIdentity?.isSyntheticSession == true
            let explicitScope = isSynth ? nil : resolveScopedSessionId(for: boundIdentity)
            let reqSession = trim(args["session_id"]) ?? trim(args["conversation_id"])
            if let explicitScope, let reqSession, reqSession != explicitScope {
                return .error(
                    "Session namespace mismatch: client bound to session '\(explicitScope)' cannot dispatch into '\(reqSession)'.",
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
                if isApiMediaCmd {
                    return .error(
                        "Parameter 'tasks' is not supported for API media commands; pass a single 'prompt'.",
                        errorCode: "validation_error")
                }
                guard rawTasks.count <= 12 else { return .error("Maximum 12 parallel tasks allowed.") }
                explicitTrackInputs = try rawTasks.enumerated().map { idx, item in
                    if let s = trim(item) {
                        let autoOut = outputDir.map {
                            URL(fileURLWithPath: $0, isDirectory: true)
                                .appendingPathComponent(String(format: "cand-%02d.png", idx + 1)).path
                        }
                        return ExplicitTrackInput(prompt: s, outputFile: autoOut)
                    }
                    guard let o = item.objectValue, let p = trim(o["prompt"]) else {
                        throw CommandParseError.invalidInput(
                            "Each task must be a non-empty string or object with 'prompt'.")
                    }
                    let rawTaskOut = trim(o["output_file"])
                    let taskOut = (isDesktopImageCmd
                        ? try validateDesktopImageOutputPath(rawTaskOut)
                        : try rawTaskOut.map(Security.validateOutputPath))
                        ?? outputDir.map {
                            URL(fileURLWithPath: $0, isDirectory: true)
                                .appendingPathComponent(String(format: "cand-%02d.png", idx + 1)).path
                        }
                    let taskRatio = trim(o["aspect_ratio"])
                    if taskRatio != nil && !isDesktopImageCmd && !isApiMediaCmd {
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
                        inputFiles: taskImgs)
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

            let effectiveSingleOut = outputFile ?? outputDir.map {
                URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("cand-01.png").path
            }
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
                prompt: cleanedPrompt, requestedIntent: effIntent,
                profile: ProfileStore.load(stateDir: profileStateDir), quotaPolicy: .desktopFirst, engine: engine,
                explicitMode: explicitMode, explicitModel: effModel, explicitLevel: effLevel,
                fromBracketOverride: fromBracket, bracketModel: bModel, bracketLevel: bLevel,
                humanTurnIntent: pipeline.ledger.latestActiveTurnIntent(conversationId: intentConvId),
                parallel: args["parallel"]?.boolValue, explicitFolder: folder, sourceRepo: sourceRepo, repoDir: repoDir,
                slotMode: slotMode, hasDiff: effDiff != nil, hasFiles: !files.isEmpty,
                hasBinaryFiles: hasBinaryFiles, estimatedContextBytes: est.bytes,
                hasIdleSlot: idleSlots > 0, idleSlotCount: idleSlots, isGitRepoDir: est.isGitRepo,
                apiCommand: apiCommand, explicitTasks: stringTasks,
                explicitTrackInputs: explicitTrackInputs,
                aspectRatio: aspectRatio,
                imageInputFiles: topInputFiles,
                availableModels: textCools.isEmpty
                    ? [] : textModels.filter { !textCools.contains($0) })
            if plan.tracks.contains(where: { $0.strategy == .askImage }),
                let imgCoolReason = activeCooldowns["ask_image"]
            {
                return .error(
                    "Desktop image generation is in quota cooldown (\(imgCoolReason)). Retry after cooldown expires.",
                    errorCode: "image_quota_cooldown")
            }
            if plan.tracks.first?.strategy == .apiMedia {
                let packed = try await WorkspaceEngine.packSmallContext(
                    basePrompt: cleanedPrompt, files: files, repoDir: repoDir, diff: effDiff)
                return await pipeline.apiClient.run(
                    command: apiCommand ?? "generate", prompt: packed.prompt, model: effModel,
                    system: args["system"]?.stringValue,
                    inputFiles: topInputFiles,
                    outputFile: outputFile, dryRun: args["dry_run"]?.boolValue ?? false)
            }
            var tracksToLaunch = plan.tracks
            if let outputDir {
                for i in tracksToLaunch.indices {
                    tracksToLaunch[i].batchOutputDir = outputDir
                    if tracksToLaunch[i].strategy == .askImage, tracksToLaunch[i].outputFile == nil {
                        let ordinal = tracksToLaunch[i].trackIndex ?? (i + 1)
                        tracksToLaunch[i].outputFile = URL(fileURLWithPath: outputDir, isDirectory: true)
                            .appendingPathComponent(String(format: "cand-%02d.png", ordinal)).path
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
            let isMultiWaveImageBatch =
                plan.tracks.contains(where: { $0.strategy == .askImage })
                && plan.tracks.count > ExecutionPipeline.maxConcurrentDesktopImageRuns
            let defWait =
                (plan.tracks.contains(where: \.strategy.usesSlot) || reviewGate)
                ? 1_800 : (isMultiWaveImageBatch ? 600 : 100)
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
            let convId = trim(args["conversation_id"]) ?? trim(args["conv_id"])
            let prompt = trim(args["prompt"])
            let approveBtn = trim(args["approve_button"])
            let waitMode = (trim(args["wait_mode"]) ?? "all").lowercased()
            let waitSec = min(1_800, max(15, DaemonClient.parseRequestedWaitSeconds(from: .object(args)) ?? 100))
            let outputFile = try trim(args["output_file"]).map(Security.validateOutputPath)
            let noWait = (args["no_wait"]?.boolValue ?? false) || (args["detach"]?.boolValue ?? false)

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
                    let curSid = existing.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let deadTakeover = (existing.ownerClientPID ?? 0) > 0 && !isProcessAlive(existing.ownerClientPID!)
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
                        "Session namespace isolation: no matching target job found in session '\(scopedSid)' for '\(action)'. Pass explicit 'job_id'.",
                        errorCode: GDDEngine.sessionMismatchErrorCode)
                }
            }
            switch action {
            case "wait", "tick", "harvest":
                if action == "tick" {
                    _ = pipeline.reapStaleRuns()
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
                if let out = outputFile {
                    let ext = URL(fileURLWithPath: out).pathExtension.lowercased()
                    let existingRun = singleId.flatMap(pipeline.ledger.getRun)
                        ?? convId.flatMap(pipeline.ledger.findRun(byConversationId:))
                    let isExistingImgRun = existingRun?.strategy == .askImage
                    let isUnrecordedConv = existingRun == nil && singleId == nil && convId != nil
                    let replyRatio = trim(args["aspect_ratio"])
                    if existingRun?.strategy == .ask && replyRatio == nil
                        && WorkspaceEngine.isKnownBinaryExtension(out)
                    {
                        return .error(
                            "Plain Ask reply cannot write text to binary output_file '.\(ext)'; "
                                + "use a text path (.md/.txt) or pass 'aspect_ratio' for image generation.",
                            errorCode: "validation_error")
                    }
                    let wantsImageOut = replyRatio != nil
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
                    inputFiles: replyInputFiles, aspectRatio: trim(args["aspect_ratio"]))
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

    private func handleInspect(args: [String: JSONValue], boundIdentity: DaemonClientIdentity?) async -> ToolCallOutcome
    {
        let scope =
            trim(args["scope"])?.lowercased()
            ?? ((args["set_profile"] != nil && args["set_profile"] != .null)
                ? "profile" : ((args["slot_action"] != nil && args["slot_action"] != .null) ? "slots" : "summary"))
        let scopedSid = resolveScopedSessionId(for: boundIdentity)
        switch scope {
        case "summary":
            _ = pipeline.reapStaleRuns()
            let profile = ProfileStore.load(stateDir: profileStateDir)
            let sum = pipeline.ledger.summary(limit: 20, sessionId: scopedSid)
            var obj: [String: JSONValue] = [
                "ok": .bool(true), "version": .string(Tools.version), "scope": .string(scope),
                "execution_mode": .string("daemon"),
                "profile": .object([
                    "active": .string(profile.rawValue), "default_concurrency": .int(profile.defaultConcurrency),
                    "default_desktop_model": .string(profile.defaultDesktopModel),
                    "quota_policy": .string("desktop_first"),
                ]),
                "needs_approval_tasks": .array(sum.approvalRuns.map { runToJSON($0, summaryOnly: false) }),
                "queued_tasks": .array(
                    pipeline.ledger.listQueuedRuns(limit: 20, sessionId: scopedSid).map {
                        runToJSON($0, summaryOnly: true)
                    }),
                "counts": .object([
                    "total": .int(sum.totalRuns), "queued": .int(sum.queuedRuns), "running": .int(sum.runningRuns),
                    "needs_approval": .int(sum.needsApprovalRuns), "pending_delivery": .int(sum.pendingDeliveryRuns),
                ]),
                "slots": .object(slotSummaryDict(scopedSessionId: scopedSid)),
                "tier_cooldowns": .object(pipeline.ledger.activeCooldowns().mapValues(JSONValue.string)),
                "api": pipeline.apiClient.statusJSON(),
                "recent_runs": .array(sum.recentRuns.prefix(10).map { runToJSON($0, summaryOnly: true) }),
            ]
            if let boundIdentity {
                obj["client_session"] = .object([
                    "client_kind": .string(boundIdentity.clientKind.rawValue),
                    "session_id": .string(boundIdentity.sessionId),
                ])
            }
            return ToolCallOutcome(payload: .object(obj))
        case "doctor":
            _ = pipeline.reapStaleRuns()
            let incM = args["include_models"]?.boolValue ?? false
            let listF = args["list_folders"]?.boolValue ?? false
            let doc: DoctorReport
            if incM,
                let serialized = try? await pipeline.uiActor.withSerialUI({
                    await pipeline.driver.doctor(includeModels: true, includeFolders: listF)
                })
            {
                doc = serialized
            } else {
                doc = await pipeline.driver.doctor(includeModels: false, includeFolders: listF)
            }
            let slotFolders = doc.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
            let sum = pipeline.ledger.summary(limit: 10, sessionId: scopedSid)
            let cfgSnap = GDDConfigStore.loadSnapshot(stateDir: profileStateDir)
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(doc.ok), "version": .string(Tools.version), "scope": .string("doctor"),
                    "execution_mode": .string("daemon"),
                    "profile": .string(cfgSnap.config.profile.rawValue),
                    "config": cfgSnap.toJSON(),
                    "app_installed": .bool(doc.appInstalled), "app_running": .bool(doc.appRunning),
                    "ax_trusted": .bool(doc.axTrusted), "focus_preserved": .bool(doc.focusPreserved),
                    "available_models": .array(doc.availableModels.map(JSONValue.string)),
                    "available_levels_by_model": .object(
                        doc.availableLevelsByModel.mapValues { .array($0.map(JSONValue.string)) }),
                    "authorized_folders": .array(
                        slotFolders.map { .object(["name": .string($0.name), "path": .string($0.path)]) }),
                    "other_authorized_folder_count": .int(doc.authorizedFolders.count - slotFolders.count),
                    "notes": .array(doc.notes.map { .string(Security.scrubSecrets($0)) }),
                    "queued_runs": .int(sum.queuedRuns), "running_runs": .int(sum.runningRuns),
                    "needs_approval_runs": .int(sum.needsApprovalRuns),
                    "pending_delivery_runs": .int(sum.pendingDeliveryRuns),
                ]), isError: !doc.ok)
        case "slots":
            let act = (trim(args["slot_action"]) ?? "status").lowercased()
            guard ["init", "release", "status"].contains(act) else {
                return .error("Unsupported slot_action '\(act)'. Expected: init, status, or release.")
            }
            do {
                if act == "init" {
                    return ToolCallOutcome(
                        payload: .object([
                            "ok": .bool(true), "version": .string(Tools.version), "action": .string("init"),
                            "slots": .array(
                                try pipeline.workspace.initSlots(
                                    count: args["count"]?.intValue ?? WorkspaceEngine.defaultSlotCount
                                ).map { slotToJSON($0, scopedSessionId: scopedSid) }),
                        ]))
                }
                if act == "release" {
                    guard let s = trim(args["slot"]) else { return .error("slot_action='release' requires 'slot'.") }
                    if let scopedSid,
                        let m = pipeline.workspace.slotStatus().first(where: { $0.slotId == s || $0.leaseId == s }),
                        let rid = m.runId, let owner = pipeline.ledger.getRun(rid),
                        !canAccessRun(
                            owner, scopedSessionId: scopedSid, callerIdentity: boundIdentity, allowTakeover: true)
                    {
                        return .error(
                            "Session namespace isolation: slot '\(m.slotId)' is leased by another client session.",
                            errorCode: GDDEngine.sessionMismatchErrorCode)
                    }
                    let released = try pipeline.workspace.releaseSlot(s, force: args["force"]?.boolValue ?? true)
                    _ = await pipeline.drainQueueIfPossible()
                    return ToolCallOutcome(
                        payload: .object([
                            "ok": .bool(true), "version": .string(Tools.version), "action": .string("release"),
                            "slot": slotToJSON(released, scopedSessionId: scopedSid),
                        ]))
                }
                var out = slotSummaryDict(scopedSessionId: scopedSid)
                (out["ok"], out["version"], out["action"]) = (.bool(true), .string(Tools.version), .string("status"))
                return ToolCallOutcome(payload: .object(out))
            } catch { return .fromError(error) }
        case "api": return ToolCallOutcome(payload: pipeline.apiClient.statusJSON())
        case "profile":
            var updated = false
            var cur = ProfileStore.load(stateDir: profileStateDir)
            if let rawNew = trim(args["set_profile"]) {
                guard let p = RoutingProfile.parse(rawNew) else {
                    return .error("Invalid profile '\(rawNew)'. Expected: balanced, power, or fast.")
                }
                do { try ProfileStore.save(p, stateDir: profileStateDir) } catch { return .fromError(error) }
                cur = p
                updated = true
            }
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(true), "version": .string(Tools.version), "scope": .string("profile"),
                    "updated": .bool(updated), "profile": .string(cur.rawValue),
                    "default_concurrency": .int(cur.defaultConcurrency),
                    "default_desktop_model": .string(cur.defaultDesktopModel),
                ]))
        default: return .error("Unsupported inspect scope '\(scope)'.")
        }
    }

    private func slotSummaryDict(scopedSessionId: String?) -> [String: JSONValue] {
        let slots = pipeline.workspace.slotStatus()
        let now = Date().timeIntervalSince1970
        let idle = slots.filter { $0.effectiveState(at: now) == "idle" }.count
        let exp = slots.filter { $0.effectiveState(at: now) == "expired" }.count
        return [
            "total": .int(slots.count), "idle": .int(idle), "expired": .int(exp), "available": .int(idle + exp),
            "busy": .int(slots.filter { $0.effectiveState(at: now) == "busy" }.count),
            "slots": .array(slots.map { slotToJSON($0, scopedSessionId: scopedSessionId) }),
        ]
    }

    private func consumeDeliveredRuns(_ runs: [RunRecord], outputFile: String?) -> ToolCallOutcome {
        guard !Task.isCancelled else {
            return .error("Operation cancelled.", errorCode: "cancelled", recoverable: true)
        }
        var updated = runs
        for i in updated.indices where updated[i].status == .done && updated[i].deliveryState != .delivered {
            updated[i].deliveryState = .delivered
            _ = try? pipeline.ledger.mutateRun(updated[i].runId) {
                if $0.status == .done { $0.deliveryState = .delivered }
            }
        }
        return formatRunsOutcome(updated, routing: nil, outputFile: outputFile)
    }

    private func buildImageArtifactJSON(_ r: RunRecord, index: Int) -> JSONValue {
        ExecutionPipeline.buildImageArtifactJSON(r, index: index)
    }

    private func writeImageBatchManifestIfReady(
        runs: [RunRecord], outputDir: String?
    ) -> String? {
        pipeline.writeImageBatchManifestIfReady(runs: runs, outputDir: outputDir)
    }

    private func formatRunsOutcome(
        _ runs: [RunRecord], routing: JSONValue?, outputFile: String?,
        outputDir: String? = nil, sessionId: String? = nil
    ) -> ToolCallOutcome {
        let isImageBatch = !runs.isEmpty && runs.allSatisfy { $0.strategy == .askImage }
        let effectiveOutputDir = outputDir ?? runs.compactMap(\.batchOutputDir).first
        if runs.count == 1, var r = runs.first {
            if (!isImageBatch || r.imageGenerated == false),
                let outPath = outputFile ?? r.outputFile, !outPath.isEmpty,
                !WorkspaceEngine.isKnownBinaryExtension(outPath),
                r.status == .done, r.savedTo == nil, let md = r.markdown, !md.isEmpty,
                let saved = try? Security.writeExplicitOutput(to: outPath, content: md)
            {
                r.savedTo = saved
                _ = try? pipeline.ledger.mutateRun(r.runId) { $0.savedTo = saved }
            }
            var obj = runToDict(r, summaryOnly: false)
            if let sid = sessionId ?? r.sessionId { obj["session_id"] = .string(sid) }
            if isImageBatch {
                let artifacts = [buildImageArtifactJSON(r, index: 0)]
                obj["artifacts"] = .array(artifacts)
                if let manifestPath = writeImageBatchManifestIfReady(
                    runs: [r], outputDir: effectiveOutputDir)
                {
                    obj["manifest_path"] = .string(manifestPath)
                }
            }
            if let routing { obj["routing"] = routing }
            return ToolCallOutcome(payload: .object(obj), isError: r.status == .failed)
        }
        var combinedPath: String?
        if !isImageBatch, let batchOut = outputFile ?? runs.compactMap(\.batchOutputFile).first, !batchOut.isEmpty,
            !WorkspaceEngine.isKnownBinaryExtension(batchOut),
            runs.allSatisfy({ $0.status == .done })
        {
            let body =
                runs.enumerated().map {
                    "## \($1.title ?? "Track \($0 + 1)")\n\n\($1.markdown ?? "")\n\n\(Presets.formatFooter(model: $1.model, level: $1.level, elapsedSeconds: $1.elapsedSeconds, mode: $1.mode))"
                }.joined(separator: "\n\n---\n\n") + "\n"
            combinedPath = try? Security.writeExplicitOutput(to: batchOut, content: body)
            if let combinedPath {
                for r in runs where r.savedTo == nil {
                    _ = try? pipeline.ledger.mutateRun(r.runId) { $0.savedTo = combinedPath }
                }
            }
        }
        let pendingIds = runs.filter { $0.status == .running || $0.status == .queued }.map(\.runId)
        let approvals = runs.filter { $0.status == .needsApproval }.map { runToJSON($0, summaryOnly: false) }
        let anyFailed = runs.contains { $0.status == .failed }
        let allTerminal = runs.allSatisfy(\.status.isTerminal)
        let succeededCount = runs.filter { $0.status == .done }.count
        let generatedCount = runs.filter { $0.status == .done && $0.imageGenerated == true }.count
        let refusedCount = runs.filter { $0.status == .done && $0.imageGenerated == false }.count
        let batchOK: Bool
        let batchIsError: Bool
        if isImageBatch {
            let allFailed = allTerminal && (succeededCount == 0 || generatedCount == 0)
            batchOK = !allFailed
            batchIsError = allFailed
        } else {
            batchOK = !anyFailed
            batchIsError = anyFailed && allTerminal
        }
        var obj: [String: JSONValue] = [
            "ok": .bool(batchOK), "version": .string(Tools.version), "parallel": .bool(true),
            "all_terminal": .bool(allTerminal), "job_ids": .array(runs.map { .string($0.runId) }),
            "results": .array(runs.map { runToJSON($0, summaryOnly: false) }),
        ]
        if let sid = sessionId ?? runs.compactMap(\.sessionId).first { obj["session_id"] = .string(sid) }
        if isImageBatch {
            let artifacts = runs.enumerated().map { buildImageArtifactJSON($1, index: $0) }
            obj["artifacts"] = .array(artifacts)
            obj["succeeded_count"] = .int(succeededCount)
            obj["generated_count"] = .int(generatedCount)
            obj["refused_count"] = .int(refusedCount)
            if anyFailed && succeededCount > 0 { obj["partial_failure"] = .bool(true) }
            if let manifestPath = writeImageBatchManifestIfReady(
                runs: runs, outputDir: effectiveOutputDir)
            {
                obj["manifest_path"] = .string(manifestPath)
            }
        }
        if !pendingIds.isEmpty { obj["pending_job_ids"] = .array(pendingIds.map(JSONValue.string)) }
        if let routing { obj["routing"] = routing }
        if !approvals.isEmpty { obj["approval_required"] = .array(approvals) }
        if let combinedPath { (obj["output_file"], obj["saved_to"]) = (.string(combinedPath), .string(combinedPath)) }
        return ToolCallOutcome(payload: .object(obj), isError: batchIsError)
    }

    private func routingJSON(plan: CompiledPlan, warnings: [String]) -> JSONValue {
        var obj: [String: JSONValue] = [
            "intent": .string(plan.resolvedIntent.rawValue), "profile": .string(plan.profile.rawValue),
            "quota_policy": .string(plan.quotaPolicy.rawValue),
            "mode": .string(plan.tracks.first?.mode.rawValue ?? "ask"),
            "strategy": .string(plan.tracks.first?.strategy.rawValue ?? "ask"), "track_count": .int(plan.tracks.count),
            "roles": .array(plan.tracks.compactMap { $0.roleLabel.map(JSONValue.string) }),
            "escalated_to_slot": .bool(plan.escalatedToSlot),
            "downgrade_blocked": .bool(plan.tracks.contains(where: \.downgradeBlocked)),
        ]
        if let er = plan.escalationReason { obj["escalation_reason"] = .string(er) }
        if !warnings.isEmpty { obj["warnings"] = .array(warnings.map(JSONValue.string)) }
        return .object(obj)
    }

    private func runToJSON(_ r: RunRecord, summaryOnly: Bool) -> JSONValue {
        .object(runToDict(r, summaryOnly: summaryOnly))
    }

    private func runToDict(_ r: RunRecord, summaryOnly: Bool) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "ok": .bool(r.status != .failed), "version": .string(Tools.version), "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId), "conv_id": .string(r.conversationId),
            "status": .string(r.status.rawValue), "delivery_state": .string(r.deliveryState.rawValue),
            "strategy": .string(r.strategy.rawValue), "stage": .string(r.stage), "mode": .string(r.mode.rawValue),
            "model": .string(r.model), "elapsed_seconds": .double((r.elapsedSeconds * 10).rounded() / 10),
            "footer": .string(
                Presets.formatFooter(
                    model: r.model, level: r.level, elapsedSeconds: r.elapsedSeconds, mode: r.mode)),
        ]
        if summaryOnly {
            obj["has_markdown"] = .bool(!(r.markdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
        } else {
            if let md = r.markdown { obj["markdown"] = .string(md) }
            if let ap = r.approvalPrompt { obj["approval_prompt"] = .string(ap) }
            if !r.approvalButtons.isEmpty { obj["approval_buttons"] = .array(r.approvalButtons.map(JSONValue.string)) }
            for (k, raw) in [("verify", r.verifyJSON), ("harvest", r.harvestJSON), ("blind_review", r.reviewJSON)] {
                if let d = raw?.data(using: .utf8), let j = try? JSONDecoder().decode(JSONValue.self, from: d) {
                    obj[k] = j
                }
            }
        }
        for (k, val) in [
            ("level", r.level), ("title", r.title), ("role", r.roleLabel), ("branch", r.branch), ("folder", r.folder),
            ("error", r.errorReason), ("note", r.note),
        ] { if let v = val { obj[k] = .string(v) } }
        if let s = r.slotId, s != "claiming" { obj["slot_id"] = .string(s) }
        if let sid = r.sessionId, !sid.isEmpty { obj["session_id"] = .string(sid) }
        if let st = r.savedTo { (obj["saved_to"], obj["output_file"]) = (.string(st), .string(st)) }
        if let ig = r.imageGenerated { obj["image_generated"] = .bool(ig) }
        if let w = r.imageWidth { obj["width"] = .int(w) }
        if let h = r.imageHeight { obj["height"] = .int(h) }
        if let ar = r.aspectRatio { obj["aspect_ratio"] = .string(ar) }
        if r.autoResumeCount > 0 { obj["auto_resume_count"] = .int(r.autoResumeCount) }
        if let psp = r.partialSnapshotPath {
            obj["partial_snapshot_path"] = .string(psp)
            if r.status == .failed {
                obj["resume_hint"] = .string(
                    "Call continue(action: \"resume\", job_id: \"\(r.runId)\") to restore partial snapshot into an idle slot and continue."
                )
            }
        }
        return obj
    }

    private func slotToJSON(_ s: SlotLeaseRecord, scopedSessionId: String? = nil) -> JSONValue {
        let foreign =
            scopedSessionId != nil
            && s.runId.flatMap(pipeline.ledger.getRun).map { $0.sessionId != scopedSessionId } == true
        return .object([
            "slot_id": .string(s.slotId), "path": .string(s.path), "state": .string(s.effectiveState()),
            "status": .string(s.status), "inode": s.inode.map { .int(Int(clamping: $0)) } ?? .null,
            "mode": s.mode.map(JSONValue.string) ?? .null,
            "lease_id": foreign ? .null : (s.leaseId.map(JSONValue.string) ?? .null),
            "branch": foreign ? .null : (s.branch.map(JSONValue.string) ?? .null),
            "run_id": foreign ? .null : (s.runId.map(JSONValue.string) ?? .null),
        ])
    }

    private func trim(_ val: JSONValue?) -> String? {
        (val?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func parseMode(_ val: JSONValue?) throws -> GeminiMode? {
        guard let s = trim(val)?.lowercased() else { return nil }
        guard let m = GeminiMode(rawValue: s) else { throw CommandParseError.invalidInput("Invalid mode '\(s)'.") }
        return m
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
