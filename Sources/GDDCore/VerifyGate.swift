import Foundation

/// Closed-set local verification profiles (ZERO arbitrary shell command or binary path injection).
public enum VerifyProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case none
    case auto
    case build
    case test
    case htmlCheck = "html_check"
    case aiTone = "ai_tone"

    public static func parse(_ raw: JSONValue?) throws -> VerifyProfile {
        guard let raw, raw != .null else { return .none }
        if let s = raw.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if s.isEmpty || s == "none" { return .none }
            if s == "code_test" { return .test }
            if let p = VerifyProfile(rawValue: s) { return p }
            throw SecurityError.invalidPath("Unsupported verify profile '\(s)'. Allowed: none, auto, build, test, html_check, ai_tone.")
        }
        if let obj = raw.objectValue {
            // Security invariant: reject arbitrary shell_command, command, cmd, or detect_py overrides.
            for forbidden in ["shell_command", "command", "cmd", "detect_py", "bin_path"] {
                if obj[forbidden] != nil && obj[forbidden] != .null {
                    throw SecurityError.invalidPath(
                        "Security redline: custom '\(forbidden)' is forbidden. Use closed-set verify profile: none, auto, build, test, html_check, or ai_tone."
                    )
                }
            }
            let rawType = (obj["type"]?.stringValue ?? "none").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if rawType == "code_test" { return .test }
            if let p = VerifyProfile(rawValue: rawType) { return p }
            throw SecurityError.invalidPath("Unsupported verify type '\(rawType)'.")
        }
        throw SecurityError.invalidPath("Parameter 'verify'/'qc' must be a closed-set string profile.")
    }
}

public struct VerifyOutcome: Codable, Sendable, Equatable {
    public var profile: String
    public var passed: Bool
    public var summary: String
    public var command: String?
    public var exitCode: Int?
    public var outputTail: String?
    public var issues: [String]
    public var nonReworkable: Bool
    public var durationSec: Double

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "profile": .string(profile),
            "passed": .bool(passed),
            "summary": .string(summary),
            "non_reworkable": .bool(nonReworkable),
            "duration_sec": .double((durationSec * 1000).rounded() / 1000),
        ]
        if let command { obj["command"] = .string(command) }
        if let exitCode { obj["exit_code"] = .int(exitCode) }
        if let outputTail, !outputTail.isEmpty { obj["output_tail"] = .string(outputTail) }
        if !issues.isEmpty { obj["issues"] = .array(issues.map(JSONValue.string)) }
        return .object(obj)
    }
}

/// Pure-Swift closed-set host verification gate (`VerifyGate`).
/// Never executes arbitrary user/LLM shell strings.
public enum VerifyGate {
    /// Optional local preview server URL override via `GDD_PREVIEW_URL` (no private default port hardcoded).
    public static var previewBaseURL: String? {
        if let raw = ProcessInfo.processInfo.environment["GDD_PREVIEW_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        return nil
    }

    /// Build/test manifest files that could execute arbitrary code on the host if modified by an untrusted slot run.
    private static let manifestFileNames: Set<String> = [
        "package.json", "package.swift", "cargo.toml", "makefile", "pyproject.toml", "setup.py",
    ]

    public static func run(
        profile: VerifyProfile,
        workDir: String?,
        outputFile: String? = nil,
        inlineMarkdown: String? = nil,
        changedFiles: [String] = [],
        timeoutSec: Double = 120.0
    ) async -> VerifyOutcome {
        let start = Date()
        switch profile {
        case .none:
            return VerifyOutcome(profile: "none", passed: true, summary: "Verification skipped (none).", command: nil, exitCode: nil, outputTail: nil, issues: [], nonReworkable: false, durationSec: 0)
        case .auto:
            guard let wd = workDir, isDir(wd) else {
                return runHTMLCheck(workDir: workDir, outputFile: outputFile, inlineMarkdown: inlineMarkdown, start: start)
            }
            if detectSafeCommand(in: URL(fileURLWithPath: wd), buildOnly: false) != nil {
                return await runSafeSubprocess(profile: .test, workDir: wd, buildOnly: false, changedFiles: changedFiles, timeoutSec: timeoutSec, start: start)
            }
            return runHTMLCheck(workDir: wd, outputFile: outputFile, inlineMarkdown: inlineMarkdown, start: start)
        case .build:
            guard let wd = workDir, isDir(wd) else {
                return fail("build", "Missing working directory for build verification.", nonReworkable: true, start: start)
            }
            return await runSafeSubprocess(profile: .build, workDir: wd, buildOnly: true, changedFiles: changedFiles, timeoutSec: timeoutSec, start: start)
        case .test:
            guard let wd = workDir, isDir(wd) else {
                return fail("test", "Missing working directory for test verification.", nonReworkable: true, start: start)
            }
            return await runSafeSubprocess(profile: .test, workDir: wd, buildOnly: false, changedFiles: changedFiles, timeoutSec: timeoutSec, start: start)
        case .htmlCheck:
            return runHTMLCheck(workDir: workDir, outputFile: outputFile, inlineMarkdown: inlineMarkdown, explicitRequired: true, start: start)
        case .aiTone:
            return await runAIToneCheck(workDir: workDir, outputFile: outputFile, inlineMarkdown: inlineMarkdown, timeoutSec: timeoutSec, start: start)
        }
    }

    /// Minimal sanitized environment stripping secret/token/key variables before running host build/test tools.
    internal static func sanitizedHostEnvironment(from source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let allowedExact: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
            "TERM", "DEVELOPER_DIR", "SDKROOT", "CARGO_HOME", "RUSTUP_HOME",
        ]
        var out: [String: String] = [:]
        for (k, v) in source {
            if allowedExact.contains(k) { out[k] = v }
        }
        if out["PATH"] == nil {
            out["PATH"] = "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
        }
        return out
    }

    private static func runSafeSubprocess(
        profile: VerifyProfile,
        workDir: String,
        buildOnly: Bool,
        changedFiles: [String],
        timeoutSec: Double,
        start: Date
    ) async -> VerifyOutcome {
        let touchedManifests = changedFiles.filter {
            manifestFileNames.contains(URL(fileURLWithPath: $0).lastPathComponent.lowercased())
        }
        if !touchedManifests.isEmpty {
            return fail(
                profile.rawValue,
                "Security redline: build/test manifest modified by slot (\(touchedManifests.joined(separator: ", "))); skipped host execution pending human review.",
                nonReworkable: true,
                start: start
            )
        }
        let wdURL = URL(fileURLWithPath: workDir, isDirectory: true)
        guard let cmd = detectSafeCommand(in: wdURL, buildOnly: buildOnly) else {
            return fail(profile.rawValue, "No recognized manifest (Package.swift / package.json / tests/) detected.", nonReworkable: true, start: start)
        }
        let display = cmd.joined(separator: " ")
        do {
            let res = try await SubprocessRunner.run(
                executable: "/usr/bin/env",
                arguments: cmd,
                currentDirectory: wdURL,
                environment: sanitizedHostEnvironment(),
                timeoutSeconds: min(300, max(10, timeoutSec))
            )
            let combined = [res.stdoutString, res.stderrString]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
            let tail = Security.scrubSecrets(String(combined.suffix(3000)))
            let dur = Date().timeIntervalSince(start)
            if res.timedOut {
                return VerifyOutcome(profile: profile.rawValue, passed: false, summary: "Timed out after \(Int(timeoutSec))s.", command: display, exitCode: -1, outputTail: tail, issues: ["Command timed out."], nonReworkable: true, durationSec: dur)
            }
            let ok = res.exitCode == 0
            return VerifyOutcome(
                profile: profile.rawValue,
                passed: ok,
                summary: ok ? "\(profile.rawValue) passed (exit 0)." : "\(profile.rawValue) failed (exit \(res.exitCode)).",
                command: display,
                exitCode: Int(res.exitCode),
                outputTail: tail,
                issues: ok ? [] : ["\(display) exited with \(res.exitCode)."],
                nonReworkable: false,
                durationSec: dur
            )
        } catch {
            return fail(profile.rawValue, "Execution error: \(Security.scrubSecrets(error.localizedDescription))", nonReworkable: true, start: start)
        }
    }

    public static func detectSafeCommand(in dir: URL, buildOnly: Bool) -> [String]? {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            return buildOnly ? ["swift", "build"] : ["swift", "test"]
        }
        if fm.fileExists(atPath: dir.appendingPathComponent("Cargo.toml").path) {
            return buildOnly ? ["cargo", "check"] : ["cargo", "test"]
        }
        if !buildOnly, isDir(dir.appendingPathComponent("tests").path) {
            return ["python3", "-B", "-m", "unittest", "discover", "-s", "tests", "-v"]
        }
        if let data = try? Data(contentsOf: dir.appendingPathComponent("package.json")),
           let pkg = try? JSONDecoder().decode(JSONValue.self, from: data),
           let scripts = pkg["scripts"]?.objectValue {
            if buildOnly, scripts["build"]?.stringValue != nil { return ["npm", "run", "build"] }
            if scripts["test"]?.stringValue != nil { return ["npm", "test"] }
        }
        return nil
    }

    private static let fileURLAttrRegex = try! NSRegularExpression(
        pattern: #"(?:href|src|action|data)\s*=\s*['"]?\s*file://|url\(\s*['"]?\s*file://"#,
        options: [.caseInsensitive]
    )

    public static func validateHTML(_ html: String, label: String) -> [String] {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ["\(label): empty HTML."] }
        var issues: [String] = []
        let lower = stripComments(html).lowercased()
        if !lower.contains("<!doctype") { issues.append("\(label): missing <!DOCTYPE html>.") }
        if !lower.contains("<html") || !lower.contains("</html>") { issues.append("\(label): missing <html>...</html>.") }
        for tag in ["script", "style"] {
            let (o, c) = countTags(in: lower, tag: tag)
            if o != c { issues.append("\(label): unbalanced <\(tag)> (open=\(o), close=\(c)).") }
        }
        // Check `file://` strictly inside HTML URL attributes or CSS `url(...)`, avoiding false positives in prose.
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        if fileURLAttrRegex.firstMatch(in: html, range: nsRange) != nil {
            let hint = previewBaseURL.map { "\($0) or relative paths" } ?? "relative paths or a local HTTP preview server"
            issues.append("\(label): contains raw file:// URL; use \(hint).")
        }
        return issues
    }

    private static func runHTMLCheck(workDir: String?, outputFile: String?, inlineMarkdown: String?, explicitRequired: Bool = false, start: Date) -> VerifyOutcome {
        var files: [URL] = []
        if let out = outputFile, (out.lowercased().hasSuffix(".html") || out.lowercased().hasSuffix(".htm")),
           !Security.isSymlink(out), !Security.isSensitivePath(out), FileManager.default.fileExists(atPath: out) {
            files.append(URL(fileURLWithPath: out))
        }
        if files.isEmpty, let wd = workDir {
            let outSub = URL(fileURLWithPath: wd).appendingPathComponent("outputs", isDirectory: true)
            let scanRoot = isDir(outSub.path) ? outSub : URL(fileURLWithPath: wd)
            if let en = FileManager.default.enumerator(at: scanRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                while let u = en.nextObject() as? URL {
                    if Security.isSymlink(u.path) { en.skipDescendants(); continue }
                    let n = u.lastPathComponent.lowercased()
                    if n.hasSuffix(".html") || n.hasSuffix(".htm") { files.append(u) }
                }
            }
            files.sort { $0.path < $1.path }
        }
        var issues: [String] = []
        if files.isEmpty {
            if let md = inlineMarkdown, md.lowercased().contains("<html") || md.lowercased().contains("<!doctype") {
                issues = validateHTML(md, label: "(inline)")
            } else if explicitRequired {
                // Explicit `verify: "html_check"` must fail (reworkable) when no HTML output was produced.
                return VerifyOutcome(
                    profile: "html_check", passed: false,
                    summary: "html_check failed: no .html/.htm output file found.",
                    command: nil, exitCode: nil, outputTail: nil,
                    issues: ["No .html or .htm file generated in outputs/."],
                    nonReworkable: false, durationSec: Date().timeIntervalSince(start)
                )
            } else {
                return VerifyOutcome(profile: "html_check", passed: true, summary: "No HTML files to inspect.", command: nil, exitCode: nil, outputTail: nil, issues: [], nonReworkable: false, durationSec: Date().timeIntervalSince(start))
            }
        } else {
            for f in files {
                if let text = try? String(contentsOf: f, encoding: .utf8) {
                    issues.append(contentsOf: validateHTML(text, label: f.lastPathComponent))
                } else {
                    issues.append("\(f.lastPathComponent): invalid UTF-8.")
                }
            }
        }
        let ok = issues.isEmpty
        return VerifyOutcome(
            profile: "html_check",
            passed: ok,
            summary: ok ? "html_check passed (\(max(1, files.count)) file(s))." : "html_check failed (\(issues.count) issue(s)).",
            command: nil, exitCode: nil, outputTail: nil, issues: issues,
            nonReworkable: false, durationSec: Date().timeIntervalSince(start)
        )
    }

    private static func runAIToneCheck(workDir: String?, outputFile: String?, inlineMarkdown: String?, timeoutSec: Double, start: Date) async -> VerifyOutcome {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fixedCandidates = [
            home.appendingPathComponent(".gemini/config/skills/lieflat-less-ai-tone/scripts/detect.py").path,
            home.appendingPathComponent(".agents/skills/lieflat-less-ai-tone/scripts/detect.py").path,
        ]
        guard let script = fixedCandidates.first(where: { FileManager.default.fileExists(atPath: $0) && !Security.isSymlink($0) }) else {
            return fail("ai_tone", "Trusted lieflat-less-ai-tone script not installed; skipped.", nonReworkable: true, start: start)
        }
        var target: String? = nil
        var tmpURL: URL? = nil
        defer { if let tmpURL { try? FileManager.default.removeItem(at: tmpURL) } }

        if let out = outputFile, !Security.isSymlink(out), !Security.isSensitivePath(out), FileManager.default.fileExists(atPath: out) {
            target = out
        } else if let wd = workDir {
            let outDir = URL(fileURLWithPath: wd).appendingPathComponent("outputs", isDirectory: true)
            if let files = try? FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil) {
                target = files
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .first {
                        let ext = $0.pathExtension.lowercased()
                        return (ext == "md" || ext == "txt") && !Security.isSymlink($0.path) && !Security.isSensitivePath($0.lastPathComponent)
                    }?.path
            }
        }
        if target == nil, let md = inlineMarkdown, !md.isEmpty {
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-aitone-\(UUID().uuidString).md")
            try? md.write(to: u, atomically: true, encoding: .utf8)
            tmpURL = u; target = u.path
        }
        guard let target else {
            return VerifyOutcome(profile: "ai_tone", passed: true, summary: "No prose output to check.", command: nil, exitCode: 0, outputTail: nil, issues: [], nonReworkable: false, durationSec: Date().timeIntervalSince(start))
        }
        do {
            let res = try await SubprocessRunner.run(executable: "/usr/bin/env", arguments: ["python3", script, target, "--json"], timeoutSeconds: min(60, timeoutSec))
            if res.exitCode == 1 && (res.stderrString.contains("<500") || res.stderrString.contains("汉字过少")) {
                return VerifyOutcome(profile: "ai_tone", passed: true, summary: "ai_tone skipped (<500 Hanzi).", command: nil, exitCode: 0, outputTail: nil, issues: [], nonReworkable: false, durationSec: Date().timeIntervalSince(start))
            }
            guard res.exitCode == 0, let rep = try? JSONDecoder().decode(JSONValue.self, from: res.stdout), let hits = rep["hits"]?.objectValue else {
                return fail("ai_tone", "ai_tone check returned non-zero (\(res.exitCode)).", nonReworkable: true, start: start)
            }
            let aHits = ["翻案腔", "提示语冒号", "起手式", "当…时从句", "前置话题壳", "句首连接词"].reduce(0) { $0 + (hits[$1]?.arrayValue?.count ?? 0) }
            let bHits = ["顿号并列≥3", "过长前置定语"].reduce(0) { $0 + (hits[$1]?.arrayValue?.count ?? 0) }
            let ok = aHits <= 3 && bHits <= 5
            var issues: [String] = []
            if aHits > 3 { issues.append("A-level hits \(aHits) > 3") }
            if bHits > 5 { issues.append("B-level hits \(bHits) > 5") }
            return VerifyOutcome(profile: "ai_tone", passed: ok, summary: ok ? "ai_tone passed (A=\(aHits), B=\(bHits))." : "ai_tone exceeded (A=\(aHits), B=\(bHits)).", command: nil, exitCode: 0, outputTail: nil, issues: issues, nonReworkable: false, durationSec: Date().timeIntervalSince(start))
        } catch {
            return fail("ai_tone", "ai_tone error: \(Security.scrubSecrets(error.localizedDescription))", nonReworkable: true, start: start)
        }
    }

    private static func isDir(_ path: String) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
    }

    private static func fail(_ profile: String, _ msg: String, nonReworkable: Bool, start: Date) -> VerifyOutcome {
        VerifyOutcome(profile: profile, passed: false, summary: msg, command: nil, exitCode: nil, outputTail: nil, issues: [msg], nonReworkable: nonReworkable, durationSec: Date().timeIntervalSince(start))
    }

    private static func stripComments(_ s: String) -> String {
        var out = "", idx = s.startIndex
        while let o = s.range(of: "<!--", range: idx..<s.endIndex) {
            out.append(contentsOf: s[idx..<o.lowerBound])
            idx = s.range(of: "-->", range: o.upperBound..<s.endIndex)?.upperBound ?? s.endIndex
        }
        if idx < s.endIndex { out.append(contentsOf: s[idx..<s.endIndex]) }
        return out
    }

    private static func countTags(in lower: String, tag: String) -> (Int, Int) {
        var opens = 0, closes = 0, cur = lower.startIndex
        let isBound: (Character) -> Bool = { $0 == ">" || $0 == "/" || $0.isWhitespace }
        while let r = lower.range(of: "<\(tag)", range: cur..<lower.endIndex) {
            if r.upperBound < lower.endIndex, isBound(lower[r.upperBound]), let e = lower[r.upperBound...].firstIndex(of: ">") {
                if !lower[r.lowerBound...e].hasSuffix("/>") { opens += 1 }
                cur = lower.index(after: e)
            } else { cur = r.upperBound }
        }
        cur = lower.startIndex
        while let r = lower.range(of: "</\(tag)", range: cur..<lower.endIndex) {
            if r.upperBound < lower.endIndex, isBound(lower[r.upperBound]), let e = lower[r.upperBound...].firstIndex(of: ">") {
                closes += 1; cur = lower.index(after: e)
            } else { cur = r.upperBound }
        }
        return (opens, closes)
    }
}
