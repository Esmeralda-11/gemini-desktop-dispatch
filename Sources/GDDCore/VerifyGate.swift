import Darwin
import Foundation

internal func isDirectoryPath(_ path: String) -> Bool {
    var flag: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
}

public enum VerifyProfile: String, Codable, Sendable, CaseIterable, Equatable {
    case none, auto, build, test
    case htmlCheck = "html_check"

    public static func parse(_ raw: JSONValue?) throws -> VerifyProfile {
        guard let raw, raw != .null else { return .none }
        guard let s = raw.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else {
            throw SecurityError.invalidPath("Parameter 'verify' must be a closed-set string profile.")
        }
        if s.isEmpty || s == "none" { return .none }
        guard let p = VerifyProfile(rawValue: s) else {
            throw SecurityError.invalidPath(
                "Unsupported verify profile '\(s)'. Allowed: none, auto, build, test, html_check.")
        }
        return p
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
        let opt: [String: JSONValue?] = [
            "command": command.map(JSONValue.string), "exit_code": exitCode.map(JSONValue.int),
            "output_tail": outputTail.flatMap { $0.isEmpty ? nil : .string($0) },
            "issues": issues.isEmpty ? nil : .array(issues.map(JSONValue.string)),
        ]
        return .object(
            [
                "profile": .string(profile), "passed": .bool(passed), "summary": .string(summary),
                "non_reworkable": .bool(nonReworkable),
                "duration_sec": .double((durationSec * 1000).rounded() / 1000),
            ].merging(opt.compactMapValues { $0 }) { _, new in new })
    }

    internal static func fromJSONString(_ raw: String?) -> VerifyOutcome? {
        guard let data = raw?.data(using: .utf8),
            let obj = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue,
            let profile = obj["profile"]?.stringValue,
            let passed = obj["passed"]?.boolValue,
            let summary = obj["summary"]?.stringValue
        else { return nil }
        let issues = obj["issues"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let duration: Double =
            if case .double(let d) = obj["duration_sec"] { d }
            else if case .int(let i) = obj["duration_sec"] { Double(i) }
            else { 0 }
        return VerifyOutcome(
            profile: profile, passed: passed, summary: summary,
            command: obj["command"]?.stringValue, exitCode: obj["exit_code"]?.intValue,
            outputTail: obj["output_tail"]?.stringValue, issues: issues,
            nonReworkable: obj["non_reworkable"]?.boolValue ?? false,
            durationSec: duration)
    }
}

/// Closed-set host verification gate (`none`, `auto`, `build`, `test`, `html_check`).
///
/// Security redline: rejects arbitrary shell commands, restricts host build/test subprocesses strictly
/// to isolated `.slotGit` runs, and blocks execution whenever protected build/toolchain manifests were modified.
public enum VerifyGate {
    public static var previewBaseURL: String? {
        GDDConfigStore.load().previewURL
    }
    private static let manifestFileNames: Set<String> = [
        "package.json", "package.swift", "cargo.toml", "makefile", "pyproject.toml", "setup.py",
        "setup.cfg",
        "build.rs", "rust-toolchain", "rust-toolchain.toml", "pnpm-workspace.yaml", ".npmrc",
        "conftest.py", "pytest.ini", "tox.ini",
    ]
    private static let fileURLAttrRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:href|src|action|data)\s*=\s*['"]?\s*file://|url\(\s*['"]?\s*file://"#,
        options: [.caseInsensitive]
    )
    private static let htmlCommentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<!--[\s\S]*?-->"#
    )

    internal static func isProtectedManifestPath(_ rawPath: String) -> Bool {
        let lower = rawPath.replacingOccurrences(of: "\\", with: "/").lowercased()
        let base = URL(fileURLWithPath: lower).lastPathComponent
        if manifestFileNames.contains(base) { return true }
        if base.hasPrefix("package@") && base.hasSuffix(".swift") { return true }
        if base.hasSuffix("makefile") || base.hasSuffix(".podspec") || base.hasPrefix(".yarnrc") {
            return true
        }
        if lower == ".cargo/config" || lower == ".cargo/config.toml"
            || lower.hasSuffix("/.cargo/config") || lower.hasSuffix("/.cargo/config.toml")
        {
            return true
        }
        return lower.hasPrefix("plugins/") || lower.hasPrefix(".gemini/config/plugins/")
            || lower.contains("/.gemini/config/plugins/")
    }

    public static func run(
        profile: VerifyProfile, workDir: String?, outputFile: String? = nil,
        inlineMarkdown: String? = nil,
        changedFiles: [String] = [], timeoutSec: Double = 120.0, allowHostBuildExecution: Bool = true
    ) async -> VerifyOutcome {
        let start = Date()
        switch profile {
        case .none:
            return VerifyOutcome(
                profile: "none", passed: true, summary: "Verification skipped (none).", command: nil,
                exitCode: nil,
                outputTail: nil, issues: [], nonReworkable: false, durationSec: 0)
        case .auto:
            if allowHostBuildExecution, let wd = workDir, isDirectoryPath(wd),
                detectSafeCommand(in: URL(fileURLWithPath: wd), buildOnly: false) != nil
            {
                return await runSafeSubprocess(
                    profile: .test, workDir: wd, buildOnly: false, changedFiles: changedFiles,
                    timeoutSec: timeoutSec,
                    start: start)
            }
            return runHTMLCheck(
                workDir: workDir, outputFile: outputFile, inlineMarkdown: inlineMarkdown, start: start)
        case .build, .test:
            guard allowHostBuildExecution else {
                return fail(
                    profile.rawValue,
                    "Security redline: host '\(profile.rawValue)' execution is restricted to "
                        + "'slot_git' runs (refused for non-git slot).",
                    nonReworkable: true, start: start)
            }
            guard let wd = workDir, isDirectoryPath(wd) else {
                return fail(
                    profile.rawValue, "Missing working directory for \(profile.rawValue) verification.",
                    nonReworkable: true, start: start)
            }
            return await runSafeSubprocess(
                profile: profile, workDir: wd, buildOnly: profile == .build, changedFiles: changedFiles,
                timeoutSec: timeoutSec, start: start)
        case .htmlCheck:
            return runHTMLCheck(
                workDir: workDir, outputFile: outputFile, inlineMarkdown: inlineMarkdown,
                explicitRequired: true,
                start: start)
        }
    }

    internal static func sanitizedHostEnvironment(
        from source: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        let allowed: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TERM",
            "DEVELOPER_DIR",
            "SDKROOT", "CARGO_HOME", "RUSTUP_HOME",
        ]
        var out = source.filter { allowed.contains($0.key) }
        if out["PATH"] == nil { out["PATH"] = "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }
        return out
    }

    private static func runSafeSubprocess(
        profile: VerifyProfile, workDir: String, buildOnly: Bool, changedFiles: [String],
        timeoutSec: Double,
        start: Date
    ) async -> VerifyOutcome {
        let touched = changedFiles.filter(isProtectedManifestPath)
        if !touched.isEmpty {
            return fail(
                profile.rawValue,
                "Security redline: build/test manifest modified by slot "
                    + "(\(touched.joined(separator: ", "))); skipped host execution pending human review.",
                nonReworkable: true, start: start)
        }
        let wdURL = URL(fileURLWithPath: workDir, isDirectory: true)
        guard let cmd = detectSafeCommand(in: wdURL, buildOnly: buildOnly) else {
            return fail(
                profile.rawValue,
                "No recognized manifest (Package.swift / package.json / tests/) detected.",
                nonReworkable: true, start: start)
        }
        let display = cmd.joined(separator: " ")
        do {
            let res = try await SubprocessRunner.run(
                executable: "/usr/bin/env", arguments: cmd, currentDirectory: wdURL,
                environment: sanitizedHostEnvironment(), timeoutSeconds: min(300, max(10, timeoutSec)))
            let combined = [res.stdoutString, res.stderrString].filter {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.joined(separator: "\n")
            let tail = Security.scrubSecrets(String(combined.suffix(3000)))
            let dur = Date().timeIntervalSince(start)
            let ok = res.exitCode == 0
            if res.timedOut {
                return VerifyOutcome(
                    profile: profile.rawValue, passed: false, summary: "Timed out after \(Int(timeoutSec))s.",
                    command: display, exitCode: -1, outputTail: tail, issues: ["Command timed out."],
                    nonReworkable: true, durationSec: dur)
            }
            return VerifyOutcome(
                profile: profile.rawValue, passed: ok,
                summary: ok
                    ? "\(profile.rawValue) passed (exit 0)."
                    : "\(profile.rawValue) failed (exit \(res.exitCode)).",
                command: display, exitCode: Int(res.exitCode), outputTail: tail,
                issues: ok ? [] : ["\(display) exited with \(res.exitCode)."], nonReworkable: false,
                durationSec: dur)
        } catch {
            return fail(
                profile.rawValue, "Execution error: \(Security.scrubSecrets(error.localizedDescription))",
                nonReworkable: true, start: start)
        }
    }

    public static func detectSafeCommand(in dir: URL, buildOnly: Bool) -> [String]? {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            return buildOnly
                ? ["swift", "build", "--disable-sandbox"] : ["swift", "test", "--disable-sandbox"]
        }
        if fm.fileExists(atPath: dir.appendingPathComponent("Cargo.toml").path) {
            return buildOnly ? ["cargo", "check"] : ["cargo", "test"]
        }
        if let data = try? Data(contentsOf: dir.appendingPathComponent("package.json")),
            let scripts = (try? JSONDecoder().decode(JSONValue.self, from: data))?["scripts"]?.objectValue
        {
            if buildOnly, scripts["build"]?.stringValue != nil { return ["npm", "run", "build"] }
            if scripts["test"]?.stringValue != nil { return ["npm", "test"] }
        }
        return (!buildOnly && isDirectoryPath(dir.appendingPathComponent("tests").path))
            ? ["python3", "-B", "-m", "unittest", "discover", "-s", "tests", "-v"] : nil
    }

    public static func validateHTML(_ html: String, label: String) -> [String] {
        guard !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ["\(label): empty HTML."]
        }
        var stripped =
            htmlCommentRegex?.stringByReplacingMatches(
                in: html,
                range: NSRange(html.startIndex..<html.endIndex, in: html),
                withTemplate: ""
            ) ?? html
        if let unclosed = stripped.range(of: "<!--") {
            stripped = String(stripped[..<unclosed.lowerBound])
        }
        let lower = stripped.lowercased()
        var issues: [String] = []
        if !lower.contains("<!doctype") { issues.append("\(label): missing <!DOCTYPE html>.") }
        if !lower.contains("<html") || !lower.contains("</html>") {
            issues.append("\(label): missing <html>...</html>.")
        }
        for tag in ["script", "style"] {
            let openCount = countTag(in: lower, prefix: "<\(tag)", allowSelfClose: true)
            let closeCount = countTag(in: lower, prefix: "</\(tag)", allowSelfClose: false)
            if openCount != closeCount {
                issues.append("\(label): unbalanced <\(tag)> (open=\(openCount), close=\(closeCount)).")
            }
        }
        if fileURLAttrRegex?.firstMatch(
            in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)) != nil
        {
            let hint = previewBaseURL.map { "\($0) or relative paths" }
                ?? "relative paths or a local HTTP preview server"
            issues.append("\(label): contains raw file:// URL; use \(hint).")
        }
        return issues
    }

    private static func isHTML(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".html") || name.lowercased().hasSuffix(".htm")
    }

    private static func htmlResult(_ issues: [String], count: Int, start: Date) -> VerifyOutcome {
        VerifyOutcome(
            profile: "html_check", passed: issues.isEmpty,
            summary: issues.isEmpty
                ? "html_check passed (\(max(1, count)) file(s))."
                : "html_check failed (\(issues.count) issue(s)).",
            command: nil, exitCode: nil, outputTail: nil, issues: issues, nonReworkable: false,
            durationSec: Date().timeIntervalSince(start))
    }

    private static func collectHTMLFiles(in root: URL) -> [URL] {
        guard isDirectoryPath(root.path),
            let en = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        var found: [URL] = []
        while let u = en.nextObject() as? URL {
            if Security.isSymlink(u.path) {
                en.skipDescendants()
            } else if isHTML(u.lastPathComponent) {
                found.append(u)
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    private static func runHTMLCheck(
        workDir: String?, outputFile: String?, inlineMarkdown: String?, explicitRequired: Bool = false,
        start: Date
    ) -> VerifyOutcome {
        var files: [URL] = []
        if let wd = workDir {
            let wdURL = URL(fileURLWithPath: wd, isDirectory: true)
            let outSub = wdURL.appendingPathComponent("outputs", isDirectory: true)
            let sibOut =
                wdURL.lastPathComponent == "workspace"
                ? wdURL.deletingLastPathComponent().appendingPathComponent("outputs", isDirectory: true)
                : nil
            files = collectHTMLFiles(in: outSub)
            if files.isEmpty, let sibOut { files = collectHTMLFiles(in: sibOut) }
            if files.isEmpty { files = collectHTMLFiles(in: wdURL) }
        }
        if files.isEmpty, let out = outputFile, isHTML(out), !Security.isSymlink(out),
            !Security.isSensitivePath(out),
            FileManager.default.fileExists(atPath: out)
        {
            files.append(URL(fileURLWithPath: out))
        }
        if files.isEmpty {
            if let md = inlineMarkdown,
                md.lowercased().contains("<html") || md.lowercased().contains("<!doctype")
            {
                return htmlResult(validateHTML(md, label: "(inline)"), count: 1, start: start)
            }
            return explicitRequired
                ? fail(
                    "html_check", "html_check failed: no .html/.htm output file found.", nonReworkable: false,
                    start: start, issues: ["No .html or .htm file generated in outputs/."])
                : VerifyOutcome(
                    profile: "html_check", passed: true, summary: "No HTML files to inspect.", command: nil,
                    exitCode: nil, outputTail: nil, issues: [], nonReworkable: false,
                    durationSec: Date().timeIntervalSince(start))
        }
        return htmlResult(
            files.flatMap { f in
                (try? String(contentsOf: f, encoding: .utf8)).map {
                    validateHTML($0, label: f.lastPathComponent)
                } ?? [
                    "\(f.lastPathComponent): invalid UTF-8."
                ]
            }, count: files.count, start: start)
    }

    private static func fail(
        _ profile: String, _ msg: String, nonReworkable: Bool, start: Date, issues: [String]? = nil
    ) -> VerifyOutcome {
        VerifyOutcome(
            profile: profile, passed: false, summary: msg, command: nil, exitCode: nil, outputTail: nil,
            issues: issues ?? [msg], nonReworkable: nonReworkable,
            durationSec: Date().timeIntervalSince(start))
    }

    private static func countTag(in lower: String, prefix: String, allowSelfClose: Bool) -> Int {
        var count = 0
        var cur = lower.startIndex
        while let r = lower.range(of: prefix, range: cur..<lower.endIndex) {
            if r.upperBound < lower.endIndex,
                lower[r.upperBound] == ">" || lower[r.upperBound] == "/"
                    || lower[r.upperBound].isWhitespace,
                let e = lower[r.upperBound...].firstIndex(of: ">")
            {
                if !allowSelfClose || !lower[r.lowerBound...e].hasSuffix("/>") { count += 1 }
                cur = lower.index(after: e)
            } else {
                cur = r.upperBound
            }
        }
        return count
    }
}
