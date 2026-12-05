import Darwin
import Foundation

/// Hardened official `gemini-api` media & overflow client (P0 fix: ZERO arbitrary `bin_path` MCP injection).
public struct ApiMediaClient: Sendable {
    public static let defaultModel = "gemini-4-hydrogen"
    public static let defaultImageModel = "gemini-nano-banana-2.1"
    public static let defaultDeepResearchAgent = "deep-research-preview-04-2026"
    private static let allowedCommands: Set<String> = ["generate", "analyze", "image", "deep_research", "agent"]
    private static let youtubeHosts: Set<String> = ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "music.youtube.com"]
    private static let configFiles = ["config.yaml", "config.yml", "config.json", "config.toml", "credentials.json", "auth.json"]

    public let envOverride: [String: String]?
    public let binaryOverride: String?
    public let stateDirOverride: URL?

    public init(binaryOverride: String? = nil, stateDirOverride: URL? = nil, envOverride: [String: String]? = nil) {
        self.binaryOverride = binaryOverride
        self.stateDirOverride = stateDirOverride
        self.envOverride = envOverride
    }

    private func envMap() -> [String: String] { envOverride ?? ProcessInfo.processInfo.environment }

    /// Resolves `gemini-api` strictly from trusted code override, `GEMINI_API_BIN` env, or fixed standard paths.
    public func resolveTrustedBinary() -> String? {
        let env = envMap()
        func isExec(_ p: String) -> Bool {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue && FileManager.default.isExecutableFile(atPath: p)
        }
        if let ov = binaryOverride, isExec(ov) { return ov }
        if let envBin = env["GEMINI_API_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envBin.isEmpty, isExec(envBin) { return envBin }
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let fixed = ["\(home)/.local/bin/gemini-api", "/opt/homebrew/bin/gemini-api", "/usr/local/bin/gemini-api"]
        return fixed.first(where: isExec)
    }

    public func detectAuth() -> (authenticated: Bool, source: String) {
        let env = envMap()
        for k in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GEMINI_ACCESS_TOKEN"] {
            if let v = env[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return (true, "env:\(k)") }
        }
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        let dir = "\(home)/.config/gemini-api"
        for name in Self.configFiles {
            let p = "\(dir)/\(name)"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: p)), !data.isEmpty,
               let txt = String(data: data, encoding: .utf8),
               txt.lowercased().contains("key") || txt.lowercased().contains("token") {
                return (true, "config:\(name)")
            }
        }
        return (false, "unset")
    }

    public func statusJSON() -> JSONValue {
        let bin = resolveTrustedBinary()
        let auth: (authenticated: Bool, source: String) = bin != nil ? detectAuth() : (false, "missing_binary")
        var obj: [String: JSONValue] = [
            "ok": .bool(true),
            "installed": .bool(bin != nil),
            "bin_path": bin.map(JSONValue.string) ?? .null,
            "authenticated": .bool(auth.authenticated),
            "auth_required": .bool(!auth.authenticated),
            "auth_source": .string(auth.source),
            "default_model": .string(Self.defaultModel),
            "quota_policy": .string("desktop_first"),
        ]
        if bin == nil {
            obj["setup_hint"] = .string("Install gemini-api CLI into ~/.local/bin/gemini-api.")
        } else if !auth.authenticated {
            obj["setup_hint"] = .string("Set GEMINI_API_KEY (or run 'gemini-api configure' manually). Desktop Gemini.app remains primary under desktop_first.")
        }
        return .object(obj)
    }

    public func run(
        command rawCommand: String = "generate",
        prompt: String,
        model rawModel: String? = nil,
        system: String? = nil,
        inputFiles: [String] = [],
        outputFile: String? = nil,
        dryRun: Bool = false,
        timeoutSec: Double = 180.0
    ) async -> ToolCallOutcome {
        let cmd = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.allowedCommands.contains(cmd) else {
            return .error("Unsupported API command '\(cmd)'.", errorCode: "validation_error")
        }
        var validInputs: [String] = []
        do {
            for raw in inputFiles {
                let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.isEmpty { continue }
                if s.hasPrefix("http://") || s.hasPrefix("https://") {
                    guard let host = URL(string: s)?.host?.lowercased(), Self.youtubeHosts.contains(host) else {
                        throw SecurityError.invalidPath("Only YouTube URLs allowed in input_files.")
                    }
                    validInputs.append(s)
                } else {
                    validInputs.append(try Security.validateInputFile(s))
                }
            }
        } catch {
            return .fromError(error)
        }

        let validatedOut: String?
        do { validatedOut = try outputFile.map { try Security.validateOutputPath($0) } }
        catch { return .fromError(error) }

        let model = mapApiModel(rawModel) ?? (cmd == "image" ? Self.defaultImageModel : (cmd == "deep_research" ? Self.defaultDeepResearchAgent : Self.defaultModel))
        let bin = resolveTrustedBinary()
        var argv: [String]
        var stdinData: Data? = nil
        switch cmd {
        case "image":
            argv = ["image", "--no-interactive", "-o", "json", "-m", model]
            for f in validInputs { argv += ["-i", f] }
            if let validatedOut { argv += ["--out", validatedOut] }
            argv += ["--stdin"]; stdinData = prompt.data(using: .utf8)
        case "analyze":
            argv = ["analyze", "--no-interactive", "-o", "json", "-m", model]
            if let system { argv += ["--system", system] }
            for f in validInputs { argv += ["-i", f] }
            if !prompt.isEmpty { argv += ["--", prompt] }
        case "deep_research":
            argv = ["agent", "run", "--no-interactive", "-o", "json", "--agent", model, "--background"]
            for f in validInputs { argv += ["-i", f] }
            argv += ["--", prompt]
        default:
            argv = ["generate", "--no-interactive", "--stream=false", "-o", "json", "-m", model]
            if let system { argv += ["--system", system] }
            for f in validInputs { argv += ["-i", f] }
            argv += ["--stdin"]; stdinData = prompt.data(using: .utf8)
        }

        if dryRun {
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "engine": .string("api"), "command": .string(cmd), "model": .string(model),
                "dry_run": .bool(true), "argv": .array(([bin ?? "gemini-api"] + argv).map(JSONValue.string)),
            ]))
        }
        guard let executable = bin else {
            return .error("Executable 'gemini-api' not found in trusted system paths.", errorCode: "binary_missing")
        }
        do {
            let res = try await SubprocessRunner.run(executable: executable, arguments: argv, environment: envOverride, stdinData: stdinData, timeoutSeconds: min(600, max(10, timeoutSec)))
            if res.timedOut { return .error("gemini-api timed out after \(Int(timeoutSec))s.", errorCode: "timeout") }
            if res.exitCode != 0 {
                let msg = Security.scrubSecrets(res.stderrString.isEmpty ? res.stdoutString : res.stderrString)
                return .error(String(msg.prefix(400)), errorCode: res.exitCode == 3 ? "auth_required" : "exit_\(res.exitCode)")
            }
            let text = Security.scrubSecrets(extractText(from: res.stdoutString))
            if cmd != "image", let validatedOut {
                _ = try Security.writeExplicitOutput(to: validatedOut, content: text)
            }
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true), "engine": .string("api"), "command": .string(cmd), "model": .string(model),
                "text": .string(text), "markdown": .string(text), "saved_to": validatedOut.map(JSONValue.string) ?? .null,
            ]))
        } catch {
            return .error(Security.scrubSecrets(error.localizedDescription), errorCode: "exec_error")
        }
    }

    private func mapApiModel(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        switch s.lowercased() {
        case "hydrogen", "fast": return "gemini-4-hydrogen"
        case "neon", "deep": return "gemini-4-neon"
        case "carbon", "code": return "gemini-4-carbon"
        case "auto": return nil
        default: return s
        }
    }

    private func extractText(from raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let val = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = val.objectValue else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        for k in ["text", "output", "output_text", "markdown", "response", "answer"] {
            if let s = obj[k]?.stringValue, !s.isEmpty { return s }
        }
        if let outputs = obj["outputs"]?.arrayValue {
            let joined = outputs.compactMap { $0.objectValue?["text"]?.stringValue ?? $0.objectValue?["content"]?.stringValue }.joined()
            if !joined.isEmpty { return joined }
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
