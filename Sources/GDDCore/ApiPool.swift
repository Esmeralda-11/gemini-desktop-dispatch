import Darwin
import Foundation

/// Pure-Swift dual-engine official Gemini API pool (`status`, `route`, `run`, `usage`).
public struct ApiPool: NativeToolModule, Sendable {
    public static let defaultModel = "gemini-4-hydrogen"
    public static let defaultImageModel = "gemini-nano-banana-2.1"
    public static let defaultDeepResearchAgent = "deep-research-preview-04-2026"

    private static let allowedCommands: Set<String> = ["generate", "analyze", "image", "deep_research", "agent"]
    private static let localWriteSlotModes: Set<String> = ["git", "pack"]
    private static let apiPreferredKinds: Set<String> = [
        "api_batch", "multimodal", "deep_research", "quick_draft", "image_gen", "media_analyze", "transcribe",
    ]
    private static let apiPreferredCommands: Set<String> = ["analyze", "image", "deep_research", "agent"]
    private static let youtubeHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "music.youtube.com",
    ]
    private static let configFiles = [
        "config.yaml", "config.yml", "config.json", "config.toml",
        "credentials.json", "credentials.yaml", "credentials.yml", "auth.json",
    ]
    private static let credKeys: Set<String> = [
        "api_key", "api-key", "gemini_api_key", "google_api_key", "access_token", "access-token", "oauth_token", "token",
    ]
    private static let filesAPIRegex = try! NSRegularExpression(pattern: #"^files/[A-Za-z0-9._-]{1,128}$"#)
    private static let kvCredRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:api[_-]?key|gemini[_-]?api[_-]?key|google[_-]?api[_-]?key|access[_-]?token|oauth[_-]?token)\s*[:=]\s*(.+?)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let authHint =
        "Set GEMINI_API_KEY (or GOOGLE_API_KEY) or run 'gemini-api configure' manually; gdd never runs interactive configure."
    private static let missingBinHint =
        "Install 'gemini-api' CLI (or set GEMINI_API_BIN) and configure GEMINI_API_KEY before using the API pool."

    public let binaryOverride: String?
    public let stateDirOverride: URL?
    public let envOverride: [String: String]?

    public init(binaryOverride: String? = nil, stateDirOverride: URL? = nil, envOverride: [String: String]? = nil) {
        self.binaryOverride = binaryOverride
        self.stateDirOverride = stateDirOverride
        self.envOverride = envOverride
    }

    public func execute(args: [String: JSONValue]) async -> ToolCallOutcome {
        if JSONValue.object(args).containsNulDeep {
            return .error("Security error: arguments contain an illegal NUL byte.", errorCode: "validation_error")
        }
        let action = (args["action"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch action {
        case "status": return handleStatus(args: args)
        case "route": return handleRoute(args: args)
        case "run": return await handleRun(args: args)
        case "usage": return handleUsage(args: args)
        default: return .error("Unsupported action '\(action)'. Expected: status, route, run, or usage.", errorCode: "validation_error")
        }
    }

    // MARK: - Status & Auth Discovery

    private func envMap() -> [String: String] { envOverride ?? ProcessInfo.processInfo.environment }

    private func homeDir(in env: [String: String]) -> String? {
        if let h = env["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty { return h }
        return envOverride != nil ? nil : FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func isExecFile(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        return fm.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue && fm.isExecutableFile(atPath: path)
    }

    private func resolveBinary(binArg: String?, env: [String: String]) -> String? {
        let home = homeDir(in: env)
        func checkSpec(_ raw: String) -> String? {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { return nil }
            if s.contains("/") || s.hasPrefix("~") {
                let p = s == "~" ? (home ?? NSString(string: s).expandingTildeInPath)
                    : (s.hasPrefix("~/") && home != nil ? (home! as NSString).appendingPathComponent(String(s.dropFirst(2)))
                        : NSString(string: s).expandingTildeInPath)
                return isExecFile(p) ? p : nil
            }
            for dir in (env["PATH"] ?? "").split(separator: ":") where !dir.isEmpty {
                let c = (String(dir) as NSString).appendingPathComponent(s)
                if isExecFile(c) { return c }
            }
            return nil
        }
        if let explicit = binArg ?? binaryOverride { return checkSpec(explicit) }
        if let envBin = env["GEMINI_API_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envBin.isEmpty { return checkSpec(envBin) }
        var candidates: [String] = home.map { [($0 as NSString).appendingPathComponent(".local/bin/gemini-api")] } ?? []
        candidates += ["/opt/homebrew/bin/gemini-api", "/usr/local/bin/gemini-api"]
        return candidates.first(where: isExecFile) ?? checkSpec("gemini-api")
    }

    private func detectAuth(env: [String: String]) -> (authenticated: Bool, source: String) {
        for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GEMINI_ACCESS_TOKEN"] {
            if let v = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return (true, "env:\(key)") }
        }
        var dirs: [String] = []
        if let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            dirs.append((xdg as NSString).appendingPathComponent("gemini-api"))
        }
        if let home = homeDir(in: env) { dirs.append((home as NSString).appendingPathComponent(".config/gemini-api")) }
        for dir in dirs {
            for name in Self.configFiles where configHasCred((dir as NSString).appendingPathComponent(name)) {
                return (true, "config:\(name)")
            }
        }
        return (false, "unset")
    }

    private func configHasCred(_ path: String) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              let sz = (try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber, sz.intValue > 0 && sz.intValue <= 256 * 1024,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
        func validCred(_ s: String) -> Bool {
            let c = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !c.isEmpty && !["null", "~", "none", "unset", "false"].contains(c)
        }
        func scanJSON(_ v: JSONValue) -> Bool {
            guard case .object(let o) = v else { return false }
            return o.contains { k, val in
                (Self.credKeys.contains(k.lowercased()) && val.stringValue.map(validCred) == true) || scanJSON(val)
            }
        }
        if path.lowercased().hasSuffix(".json") {
            return (try? JSONDecoder().decode(JSONValue.self, from: data)).map(scanJSON) ?? false
        }
        for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") { continue }
            guard let m = Self.kvCredRegex.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)),
                  m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: line) else { continue }
            var val = String(line[r])
            if let idx = val.firstIndex(of: "#") { val = String(val[..<idx]) }
            val = val.trimmingCharacters(in: .whitespacesAndNewlines)
            if val.count >= 2 && ((val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'"))) {
                val = String(val.dropFirst().dropLast())
            }
            if validCred(val) { return true }
        }
        return false
    }

    private func scrub(_ text: String, env: [String: String]) -> String {
        var out = Security.scrubSecrets(text)
        for k in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GEMINI_ACCESS_TOKEN"] {
            if let s = env[k]?.trimmingCharacters(in: .whitespacesAndNewlines), s.count >= 8 {
                out = out.replacingOccurrences(of: s, with: "[REDACTED]")
            }
        }
        return out
    }

    private func handleStatus(args: [String: JSONValue]) -> ToolCallOutcome {
        let env = envMap()
        let bin = resolveBinary(binArg: args["bin_path"]?.stringValue, env: env)
        let installed = bin != nil
        let auth: (authenticated: Bool, source: String) = installed ? detectAuth(env: env) : (false, "missing_binary")
        var obj: [String: JSONValue] = [
            "ok": .bool(true), "installed": .bool(installed),
            "bin_path": bin.map { .string(scrub($0, env: env)) } ?? .null,
            "authenticated": .bool(auth.authenticated), "auth_required": .bool(!auth.authenticated),
            "auth_source": .string(auth.source), "default_model": .string(Self.defaultModel),
        ]
        if !installed { obj["setup_hint"] = .string(Self.missingBinHint) }
        else if !auth.authenticated { obj["setup_hint"] = .string(Self.authHint) }
        return ToolCallOutcome(payload: .object(obj), isError: false)
    }

    // MARK: - Dual-Engine Router

    private func handleRoute(args: [String: JSONValue]) -> ToolCallOutcome {
        let env = envMap()
        let slotMode = (trim(args["slot_mode"]) ?? trim(args["mode"]) ?? "").lowercased()
        let isLocalWrite = trim(args["folder"]) != nil || trim(args["workspace_dir"]) != nil
            || trim(args["source_repo"]) != nil || Self.localWriteSlotModes.contains(slotMode)
            || (args["local_write"]?.boolValue ?? false)
        let authed = args["api_authenticated"]?.boolValue ?? (
            resolveBinary(binArg: args["bin_path"]?.stringValue, env: env) != nil && detectAuth(env: env).authenticated
        )
        let freeSlots: Int?
        do { freeSlots = try nonNegInt(args["free_slots"] ?? args["free_desktop_slots"], name: "free_slots") }
        catch { return .error(error.localizedDescription, errorCode: "validation_error") }

        let req = (trim(args["engine"]) ?? "auto").lowercased()
        let kind = (trim(args["kind"]) ?? trim(args["task_kind"]) ?? "").lowercased()
        let cmd = (trim(args["command"]) ?? "").lowercased()

        let (engine, ready, reason): (String, Bool, String)
        if isLocalWrite {
            (engine, ready, reason) = ("desktop", true, "Local folder/repo/slot write requires desktop Gemini.app engine.")
        } else if req == "desktop" {
            (engine, ready, reason) = ("desktop", true, "Explicitly routed to desktop Gemini.app engine.")
        } else if req == "api" {
            (engine, ready, reason) = ("api", authed, authed
                ? "Explicitly routed to official Gemini API pool (authenticated)."
                : "Explicitly routed to official Gemini API pool, but authentication is required.")
        } else if req.isEmpty || req == "auto" {
            if authed {
                let preferred = Self.apiPreferredKinds.contains(kind) || Self.apiPreferredCommands.contains(cmd)
                let tag = preferred ? "'\(!kind.isEmpty ? kind : cmd)' task" : "text task"
                (engine, ready, reason) = ("api", true, "Auto-routed \(tag) to official Gemini API pool (authenticated).")
            } else {
                (engine, ready, reason) = ("desktop", true, "Auto-route fallback to desktop Gemini.app: official Gemini API pool is unauthenticated.")
            }
        } else {
            return .error("Invalid engine '\(req)'. Expected: auto, desktop, or api.", errorCode: "validation_error")
        }

        var obj: [String: JSONValue] = [
            "ok": .bool(true), "engine": .string(engine), "ready": .bool(ready),
            "reason": .string(scrub(reason, env: env)),
            "api_authenticated": .bool(authed), "auth_required": .bool(!authed),
        ]
        if let freeSlots { obj["free_desktop_slots"] = .int(freeSlots) }
        return ToolCallOutcome(payload: .object(obj), isError: false)
    }

    // MARK: - Run Action

    private struct TokenUsage: Sendable {
        var input = 0, output = 0, thought = 0, total = 0
        var json: JSONValue {
            .object(["input_tokens": .int(input), "output_tokens": .int(output), "thought_tokens": .int(thought), "total_tokens": .int(total)])
        }
    }

    private func handleRun(args: [String: JSONValue]) async -> ToolCallOutcome {
        let env = envMap()
        let command = (trim(args["command"]) ?? "generate").lowercased()
        guard Self.allowedCommands.contains(command) else {
            return .error("Unsupported command '\(command)'. Expected: generate, analyze, image, deep_research, or agent.", errorCode: "validation_error")
        }
        let prompt: String
        if let p = args["prompt"], p != .null {
            guard let s = p.stringValue else { return .error("Parameter 'prompt' must be a string.", errorCode: "validation_error") }
            prompt = s
        } else { prompt = "" }

        let inputs: [String]
        let outputPath: String?
        let timeoutSec: Double
        do {
            inputs = try validateInputs(args["input_files"])
            if let outVal = args["output_file"], outVal != .null {
                guard let s = outVal.stringValue else { throw SecurityError.invalidPath("Parameter 'output_file' must be a string.") }
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                outputPath = t.isEmpty ? nil : try Security.validateOutputPath(t)
            } else { outputPath = nil }
            timeoutSec = try parseTimeout(args["timeout_sec"] ?? args["timeout"])
        } catch {
            return .error(scrub(error.localizedDescription, env: env), errorCode: "validation_error")
        }

        if command == "analyze" && inputs.isEmpty {
            return .error("Command 'analyze' requires at least one entry in 'input_files'.", errorCode: "validation_error")
        }
        if command != "analyze" && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .error("Parameter 'prompt' cannot be empty for command '\(command)'.", errorCode: "validation_error")
        }

        let taskId = trim(args["task_id"]).map { scrub($0, env: env) }
        let agentName = trim(args["agent"])
        let reqModel = trim(args["model"])
        let model = command == "image" ? (reqModel ?? Self.defaultImageModel)
            : (command == "deep_research" ? (agentName ?? reqModel ?? Self.defaultDeepResearchAgent) : (reqModel ?? Self.defaultModel))
        let resolvedBin = resolveBinary(binArg: args["bin_path"]?.stringValue, env: env)
        let (cliArgs, stdinText) = buildCLIArgs(
            command: command, model: model, prompt: prompt, system: trim(args["system"]),
            inputs: inputs, prevId: trim(args["previous_interaction_id"]), outputPath: outputPath, agent: agentName
        )

        if args["dry_run"]?.boolValue == true {
            let preview = ([resolvedBin ?? "gemini-api"] + cliArgs).map { scrub($0, env: env) }
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "engine": .string("api"), "command": .string(command), "model": .string(model),
                "dry_run": .bool(true), "task_id": taskId.map(JSONValue.string) ?? .null,
                "bin_path": resolvedBin.map { .string(scrub($0, env: env)) } ?? .null,
                "argv": .array(preview.map(JSONValue.string)), "uses_stdin": .bool(stdinText != nil),
                "input_files": .array(inputs.map(JSONValue.string)), "output_file": outputPath.map(JSONValue.string) ?? .null,
                "auth_required": .bool(false),
            ]), isError: false)
        }

        let start = Date()
        let stateDir = resolveStateDir(args: args)
        func finish(ok: Bool, text: String = "", usage: TokenUsage = TokenUsage(), id: String? = nil,
                    savedTo: String? = nil, authReq: Bool = false, errCode: String? = nil, err: String? = nil) async -> ToolCallOutcome {
            let ms = max(0, Int((Date().timeIntervalSince(start) * 1000.0).rounded()))
            await appendUsage(stateDir: stateDir, record: UsageRecord(
                timestamp: isoNow(), task_id: taskId, command: command, model: model, ok: ok, elapsed_ms: ms,
                input_tokens: usage.input, output_tokens: usage.output, thought_tokens: usage.thought,
                total_tokens: usage.total, interaction_id: id, error_code: errCode
            ))
            var obj: [String: JSONValue] = [
                "ok": .bool(ok), "engine": .string("api"), "command": .string(command), "model": .string(model),
                "dry_run": .bool(false), "task_id": taskId.map(JSONValue.string) ?? .null,
                "interaction_id": id.map(JSONValue.string) ?? .null, "text": .string(text), "usage": usage.json,
                "elapsed_ms": .int(ms), "saved_to": savedTo.map(JSONValue.string) ?? .null,
                "auth_required": .bool(authReq), "error_code": errCode.map(JSONValue.string) ?? .null,
            ]
            if let err { obj["error"] = .string(err) }
            if authReq { obj["setup_hint"] = .string(Self.authHint) }
            return ToolCallOutcome(payload: .object(obj), isError: !ok)
        }

        guard let executable = resolvedBin else {
            return await finish(ok: false, errCode: "binary_missing", err: "Executable 'gemini-api' not found. \(Self.missingBinHint)")
        }
        if command == "image", let outPath = outputPath {
            try? FileManager.default.createDirectory(at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        let childEnv: [String: String]? = envOverride.map { var e = $0; if e["PATH"] == nil { e["PATH"] = "/usr/bin:/bin" }; return e }
        let proc: SubprocessResult
        do {
            proc = try await SubprocessRunner.run(
                executable: executable, arguments: cliArgs, environment: childEnv,
                stdinData: stdinText.flatMap { $0.data(using: .utf8) }, timeoutSeconds: timeoutSec
            )
        } catch {
            return await finish(ok: false, errCode: "exec_error", err: scrub("Failed to launch gemini-api: \(error.localizedDescription)", env: env))
        }
        if proc.timedOut {
            return await finish(ok: false, errCode: "timeout", err: "gemini-api timed out after \(timeoutSec)s.")
        }

        let (parsed, events) = parseJSONOutput(proc.stdoutString)
        let usage = extractUsage(parsed)
        let interactionId = ["id", "interaction_id", "response_id"].compactMap { trim(parsed?[$0]) }.first.map { scrub($0, env: env) }

        if proc.exitCode != 0 {
            let lower = (proc.stdoutString + "\n" + proc.stderrString).lowercased()
            let authReq = proc.exitCode == 3 || parsed?["error_type"]?.stringValue?.lowercased() == "authentication_error"
                || lower.contains("no api key found") || lower.contains("authentication_error")
            let code = authReq ? "auth_required" : (proc.exitCode == 2 ? "usage_error" : "exit_\(proc.exitCode)")
            let rawErr = trim(parsed?["error"]?.objectValue?["message"]) ?? trim(parsed?["error"]) ?? trim(parsed?["message"])
                ?? (!proc.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? proc.stderrString : proc.stdoutString)
            let msg = rawErr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "gemini-api exited with code \(proc.exitCode)." : rawErr
            return await finish(ok: false, usage: usage, id: interactionId, authReq: authReq, errCode: code, err: truncate(scrub(msg, env: env)))
        }
        guard let payload = parsed else {
            let msg = proc.stderrString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "gemini-api returned empty or invalid JSON; output file not written." : proc.stderrString
            return await finish(ok: false, usage: usage, errCode: "invalid_json", err: truncate(scrub(msg, env: env)))
        }

        let safeText = scrub(extractModelText(payload, events: events), env: env)
        var savedTo: String? = nil
        if command == "image" {
            savedTo = trim(payload["path"]).map { scrub($0, env: env) }
                ?? (outputPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil })
        } else if let outPath = outputPath {
            do { try atomicWritePrivateOutput(safeText, to: outPath); savedTo = outPath }
            catch { return await finish(ok: false, usage: usage, id: interactionId, errCode: "output_write_error",
                                        err: scrub("Failed to write output_file: \(error.localizedDescription)", env: env)) }
        }
        return await finish(ok: true, text: safeText, usage: usage, id: interactionId, savedTo: savedTo)
    }

    private func buildCLIArgs(
        command: String, model: String, prompt: String, system: String?, inputs: [String],
        prevId: String?, outputPath: String?, agent: String?
    ) -> ([String], String?) {
        // Deliberately never pass `--usage` (dumps KDL usage spec in gemini-api 0.5.0).
        var argv: [String]
        switch command {
        case "generate":
            argv = ["generate", "--no-interactive", "--stream=false", "-o", "json", "-m", model]
            if let system { argv += ["--system", system] }
            if let prevId { argv += ["--previous-interaction-id", prevId] }
            for f in inputs { argv += ["-i", f] }
            return (argv + ["--stdin"], prompt)
        case "analyze":
            argv = ["analyze", "--no-interactive", "-o", "json", "-m", model]
            if let system { argv += ["--system", system] }
            for f in inputs { argv += ["-i", f] }
            if !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { argv += ["--", prompt] }
            return (argv, nil)
        case "image":
            argv = ["image", "--no-interactive", "-o", "json", "-m", model]
            if let prevId { argv += ["--previous-interaction-id", prevId] }
            for f in inputs { argv += ["-i", f] }
            if let outputPath { argv += ["--out", outputPath] }
            return (argv + ["--stdin"], prompt)
        case "deep_research":
            argv = ["agent", "run", "--no-interactive", "-o", "json", "--agent", agent ?? Self.defaultDeepResearchAgent, "--background"]
            if let prevId { argv += ["--previous-interaction-id", prevId] }
            for f in inputs { argv += ["-i", f] }
            return (argv + ["--", prompt], nil)
        default:
            argv = ["agent", "run", "--no-interactive", "-o", "json"]
                + (agent.map { ["--agent", $0, "--stream=false"] } ?? ["--stream=false", "-m", model])
            if let prevId { argv += ["--previous-interaction-id", prevId] }
            for f in inputs { argv += ["-i", f] }
            return (argv + ["--", prompt], nil)
        }
    }

    private func validateInputs(_ value: JSONValue?) throws -> [String] {
        guard let value, value != .null else { return [] }
        guard let arr = value.arrayValue else { throw SecurityError.invalidPath("Parameter 'input_files' must be an array of strings.") }
        return try arr.compactMap { item in
            guard let rawStr = item.stringValue else { throw SecurityError.invalidPath("Each entry in 'input_files' must be a string.") }
            let raw = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { return nil }
            if raw.contains("\0") { throw SecurityError.nulByteDetected("input_files") }
            if raw.contains("\n") || raw.contains("\r") { throw SecurityError.invalidControlCharacter("input_files") }
            if raw.hasPrefix("files/") {
                guard Self.filesAPIRegex.firstMatch(in: raw, range: NSRange(raw.startIndex..<raw.endIndex, in: raw)) != nil else {
                    throw SecurityError.invalidPath("Invalid Gemini Files API URI: '\(raw)'.")
                }
                return raw
            }
            if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
                guard let host = URL(string: raw)?.host?.lowercased(), Self.youtubeHosts.contains(host) else {
                    throw SecurityError.invalidPath("Security redline: only YouTube URLs are allowed in input_files.")
                }
                return raw
            }
            return try Security.validateInputFile(raw)
        }
    }

    private func atomicWritePrivateOutput(_ content: String, to path: String) throws {
        let outURL = URL(fileURLWithPath: path)
        let parent = outURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent(".\(outURL.lastPathComponent).tmp.\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: Data(content.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw SecurityError.invalidPath("Failed to create temp output file at \(tmp.path).")
        }
        _ = Darwin.chmod(tmp.path, 0o600)
        if Darwin.rename(tmp.path, outURL.path) != 0 {
            let code = errno; try? FileManager.default.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "Atomic rename failed (errno \(code))."])
        }
    }

    // MARK: - JSON Extraction

    private func parseJSONOutput(_ raw: String) -> ([String: JSONValue]?, [[String: JSONValue]]) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return (nil, []) }
        let dec = JSONDecoder()
        if let d = s.data(using: .utf8), case .object(let o) = try? dec.decode(JSONValue.self, from: d) { return (o, [o]) }
        let evs: [[String: JSONValue]] = s.split(whereSeparator: \.isNewline).compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, let d = t.data(using: .utf8), case .object(let o) = try? dec.decode(JSONValue.self, from: d) else { return nil }
            return o
        }
        return (evs.last, evs)
    }

    private func extractModelText(_ payload: [String: JSONValue], events: [[String: JSONValue]]) -> String {
        if let steps = payload["steps"]?.arrayValue {
            var chunks: [String] = []
            for step in steps {
                guard let o = step.objectValue, o["type"]?.stringValue?.lowercased() == "model_output" else { continue }
                if let parts = o["content"]?.arrayValue {
                    for p in parts {
                        if let s = p.stringValue { chunks.append(s) }
                        else if let po = p.objectValue, ["", "text", "output_text"].contains((po["type"]?.stringValue ?? "text").lowercased()),
                                let t = po["text"]?.stringValue { chunks.append(t) }
                    }
                } else if let s = o["content"]?.stringValue ?? o["text"]?.stringValue, !s.isEmpty { chunks.append(s) }
            }
            if !chunks.isEmpty { return chunks.joined() }
        }
        if let outputs = payload["outputs"]?.arrayValue {
            let chunks: [String] = outputs.compactMap { item in
                guard let o = item.objectValue else { return nil }
                return ["", "text", "output_text"].contains((o["type"]?.stringValue ?? "text").lowercased())
                    ? (o["text"]?.stringValue ?? o["content"]?.stringValue) : o["content"]?.stringValue
            }
            if !chunks.isEmpty { return chunks.joined() }
        }
        for key in ["text", "output", "output_text", "markdown", "response", "answer"] {
            if let s = payload[key]?.stringValue, !s.isEmpty { return s }
        }
        if let parts = payload["candidates"]?.arrayValue?.first?.objectValue?["content"]?.objectValue?["parts"]?.arrayValue {
            let chunks = parts.compactMap { $0.objectValue?["text"]?.stringValue }
            if !chunks.isEmpty { return chunks.joined() }
        }
        return events.compactMap { ev in
            let d = ev["data"]?.objectValue ?? ev
            return d["delta"]?.objectValue?["text"]?.stringValue ?? d["text"]?.stringValue
        }.joined()
    }

    private func extractUsage(_ payload: [String: JSONValue]?) -> TokenUsage {
        guard let raw = payload?["usage"]?.objectValue ?? payload?["usageMetadata"]?.objectValue ?? payload?["usage_metadata"]?.objectValue else {
            return TokenUsage()
        }
        func pick(_ keys: [String]) -> Int { keys.compactMap { raw[$0]?.intValue }.first.map { max(0, $0) } ?? 0 }
        let inp = pick(["total_input_tokens", "input_tokens", "prompt_tokens", "promptTokenCount"])
        let out = pick(["total_output_tokens", "output_tokens", "candidates_tokens", "candidatesTokenCount"])
        let thought = pick(["total_thought_tokens", "thought_tokens", "thoughtsTokenCount"])
        let tot = pick(["total_tokens", "totalTokenCount"])
        return TokenUsage(input: inp, output: out, thought: thought, total: tot > 0 ? tot : inp + out + thought)
    }

    // MARK: - Usage Ledger (`api_usage.jsonl`)

    private struct UsageRecord: Codable, Sendable {
        var timestamp: String
        var task_id: String?
        var command: String
        var model: String
        var ok: Bool
        var elapsed_ms: Int
        var input_tokens: Int
        var output_tokens: Int
        var thought_tokens: Int
        var total_tokens: Int
        var interaction_id: String?
        var error_code: String?
    }

    private func resolveStateDir(args: [String: JSONValue]) -> URL {
        if let stateDirOverride { return stateDirOverride }
        if let custom = trim(args["state_root"]) ?? trim(args["state_dir"]) {
            return URL(fileURLWithPath: NSString(string: custom).expandingTildeInPath, isDirectory: true)
        }
        return GDDPaths.stateDirectoryURL
    }

    private func appendUsage(stateDir: URL, record: UsageRecord) async {
        let fileURL = stateDir.appendingPathComponent("api_usage.jsonl")
        let lockURL = stateDir.appendingPathComponent("api_usage.lock")
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        guard var data = try? enc.encode(record) else { return }
        data.append(0x0A)
        let bytes = data
        _ = try? await GDDPaths.withAdvisoryFileLock(at: lockURL, timeoutSeconds: 10.0) {
            try GDDPaths.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            let fd = Darwin.open(fileURL.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            defer { _ = Darwin.close(fd) }
            _ = Darwin.fchmod(fd, 0o600)
            bytes.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                var off = 0
                while off < buf.count {
                    let n = Darwin.write(fd, base.advanced(by: off), buf.count - off)
                    if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { break }
                }
            }
        }
    }

    private func handleUsage(args: [String: JSONValue]) -> ToolCallOutcome {
        let days: Int
        let recentLimit: Int
        do {
            days = try nonNegInt(args["days"], name: "days") ?? 7
            recentLimit = try nonNegInt(args["recent"] ?? args["recent_limit"], name: "recent") ?? 10
        } catch {
            return .error(error.localizedDescription, errorCode: "validation_error")
        }

        let fileURL = resolveStateDir(args: args).appendingPathComponent("api_usage.jsonl")
        let cutoff = days > 0 ? Date().addingTimeInterval(-Double(days) * 86_400.0) : nil
        let isoFrac = ISO8601DateFormatter(); isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStd = ISO8601DateFormatter(); isoStd.formatOptions = [.withInternetDateTime]

        var rows: [UsageRecord] = []
        if let data = try? Data(contentsOf: fileURL) {
            let dec = JSONDecoder()
            for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let s = raw.trimmingCharacters(in: .whitespaces)
                guard !s.isEmpty, let ld = s.data(using: .utf8), let rec = decodeUsageLine(ld, decoder: dec) else { continue }
                if let cutoff, let ts = isoFrac.date(from: rec.timestamp) ?? isoStd.date(from: rec.timestamp), ts < cutoff { continue }
                rows.append(rec)
            }
        }

        var okCnt = 0, failCnt = 0, inpSum = 0, outSum = 0, thoughtSum = 0, totSum = 0, msSum = 0
        var byModel: [String: (calls: Int, ok: Int, failed: Int, inp: Int, out: Int, tot: Int)] = [:]
        var byError: [String: Int] = [:]

        for r in rows {
            if r.ok { okCnt += 1 } else { failCnt += 1; byError[r.error_code ?? "unknown", default: 0] += 1 }
            let tot = r.total_tokens > 0 ? r.total_tokens : (r.input_tokens + r.output_tokens + r.thought_tokens)
            inpSum += r.input_tokens; outSum += r.output_tokens; thoughtSum += r.thought_tokens; totSum += tot
            msSum += max(0, r.elapsed_ms)
            let mdl = r.model.isEmpty ? "unknown" : r.model
            var m = byModel[mdl] ?? (0, 0, 0, 0, 0, 0)
            m.calls += 1; if r.ok { m.ok += 1 } else { m.failed += 1 }
            m.inp += r.input_tokens; m.out += r.output_tokens; m.tot += tot
            byModel[mdl] = m
        }

        let total = rows.count
        let rate = total > 0 ? ((Double(okCnt) / Double(total)) * 10_000).rounded() / 10_000 : 0.0
        let recent: [JSONValue] = recentLimit > 0 ? rows.suffix(recentLimit).reversed().map { r in
            .object([
                "timestamp": .string(r.timestamp), "task_id": r.task_id.map(JSONValue.string) ?? .null,
                "command": .string(r.command), "model": .string(r.model), "ok": .bool(r.ok),
                "elapsed_ms": .int(r.elapsed_ms), "input_tokens": .int(r.input_tokens),
                "output_tokens": .int(r.output_tokens), "total_tokens": .int(r.total_tokens),
                "error_code": r.error_code.map(JSONValue.string) ?? .null,
            ])
        } : []

        return ToolCallOutcome(payload: .object([
            "ok": .bool(true), "days": .int(days), "ledger_path": .string(fileURL.path),
            "total_calls": .int(total), "success_calls": .int(okCnt), "failed_calls": .int(failCnt),
            "success_rate": .double(rate), "success_rate_pct": .double(((rate * 100.0) * 10).rounded() / 10),
            "input_tokens": .int(inpSum), "output_tokens": .int(outSum), "thought_tokens": .int(thoughtSum),
            "total_tokens": .int(totSum), "avg_elapsed_ms": .int(total > 0 ? msSum / total : 0),
            "by_model": .object(byModel.mapValues {
                .object(["calls": .int($0.calls), "ok": .int($0.ok), "failed": .int($0.failed),
                         "input_tokens": .int($0.inp), "output_tokens": .int($0.out), "total_tokens": .int($0.tot)])
            }),
            "by_error_code": .object(byError.mapValues(JSONValue.int)),
            "recent": .array(recent),
        ]), isError: false)
    }

    private func decodeUsageLine(_ data: Data, decoder: JSONDecoder) -> UsageRecord? {
        if let rec = try? decoder.decode(UsageRecord.self, from: data) { return rec }
        guard let obj = (try? decoder.decode(JSONValue.self, from: data))?.objectValue else { return nil }
        let u = obj["usage"]?.objectValue
        let inp = max(0, obj["input_tokens"]?.intValue ?? u?["input_tokens"]?.intValue ?? 0)
        let out = max(0, obj["output_tokens"]?.intValue ?? u?["output_tokens"]?.intValue ?? 0)
        let thought = max(0, obj["thought_tokens"]?.intValue ?? u?["thought_tokens"]?.intValue ?? 0)
        let tot = max(0, obj["total_tokens"]?.intValue ?? u?["total_tokens"]?.intValue ?? (inp + out + thought))
        let sec: Double? = { switch obj["duration_sec"] { case .int(let i): return Double(i); case .double(let d): return d; default: return nil } }()
        return UsageRecord(
            timestamp: obj["timestamp"]?.stringValue ?? "", task_id: obj["task_id"]?.stringValue,
            command: obj["command"]?.stringValue ?? "generate", model: obj["model"]?.stringValue ?? Self.defaultModel,
            ok: obj["ok"]?.boolValue ?? false, elapsed_ms: max(0, obj["elapsed_ms"]?.intValue ?? sec.map { Int(($0 * 1000.0).rounded()) } ?? 0),
            input_tokens: inp, output_tokens: out, thought_tokens: thought, total_tokens: tot,
            interaction_id: obj["interaction_id"]?.stringValue, error_code: obj["error_code"]?.stringValue
        )
    }

    // MARK: - Small Utilities

    private func trim(_ v: JSONValue?) -> String? {
        guard let s = v?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private func nonNegInt(_ v: JSONValue?, name: String) throws -> Int? {
        guard let v, v != .null else { return nil }
        guard let n = v.intValue, n >= 0 else { throw SecurityError.invalidPath("Parameter '\(name)' must be a non-negative integer.") }
        return n
    }

    private func parseTimeout(_ v: JSONValue?) throws -> Double {
        guard let v, v != .null else { return 180.0 }
        let d: Double? = { switch v { case .int(let i): return Double(i); case .double(let f): return f; default: return nil } }()
        guard let d, d.isFinite, d > 0 else { throw SecurityError.invalidPath("Parameter 'timeout_sec' must be a positive finite number.") }
        return min(3600.0, d)
    }

    private func isoNow() -> String {
        let fmt = ISO8601DateFormatter(); fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: Date())
    }

    private func truncate(_ s: String, maxLen: Int = 400) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > maxLen && maxLen > 3 ? String(t.prefix(maxLen - 3)) + "..." : t
    }
}
