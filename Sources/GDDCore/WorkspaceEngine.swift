import Darwin
import Foundation
import os

@_silgen_name("clonefile")
private func posixClonefile(
    _ src: UnsafePointer<CChar>, _ dst: UnsafePointer<CChar>, _ flags: UInt32
) -> Int32
private let posixCloneNoFollow: UInt32 = 0x0001

private func isDirectoryPath(_ path: String) -> Bool {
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
    public var profile: String, passed: Bool, summary: String, command: String?, exitCode: Int?,
        outputTail: String?, issues: [String], nonReworkable: Bool, durationSec: Double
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
                    "Security redline: host '\(profile.rawValue)' execution is restricted to 'slot_git' runs (refused for non-git slot).",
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
    )
        -> [String: String]
    {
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
                "Security redline: build/test manifest modified by slot (\(touched.joined(separator: ", "))); skipped host execution pending human review.",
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
            let (o, c) = (
                countTag(in: lower, prefix: "<\(tag)", allowSelfClose: true),
                countTag(in: lower, prefix: "</\(tag)", allowSelfClose: false)
            )
            if o != c { issues.append("\(label): unbalanced <\(tag)> (open=\(o), close=\(c)).") }
        }
        if fileURLAttrRegex?.firstMatch(
            in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)) != nil
        {
            issues.append(
                "\(label): contains raw file:// URL; use \(previewBaseURL.map { "\($0) or relative paths" } ?? "relative paths or a local HTTP preview server")."
            )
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

public struct ContextFileSpec: Codable, Sendable, Equatable {
    public var path: String
    public var startLine: Int?
    public var endLine: Int?
    public var asName: String?

    public init(path: String, startLine: Int? = nil, endLine: Int? = nil, asName: String? = nil) {
        self.path = path
        self.startLine = startLine
        self.endLine = endLine
        self.asName = asName
    }
}

public struct PackedContext: Sendable, Equatable {
    public var prompt: String, attachedPaths: [String], truncated: Bool, omittedFiles: [String],
        totalChars: Int,
        warning: String?
}

public struct AcquiredWorkspace: Sendable, Equatable {
    public var slotId, leaseId, slotPath, workDir, mode: String, sourceRepo, baseCommit,
        branch: String?,
        runNonce: String, warnings: [String] = []
}

public struct StatusBeacon: Codable, Sendable, Equatable {
    public var schema, runNonce, status, summary: String?, outputs, blockingIssues: [String]?

    enum CodingKeys: String, CodingKey {
        case schema, status, summary, outputs
        case runNonce = "run_nonce"
        case blockingIssues = "blocking_issues"
    }

    public init(
        schema: String? = nil, runNonce: String? = nil, status: String? = nil, summary: String? = nil,
        outputs: [String]? = nil, blockingIssues: [String]? = nil
    ) {
        self.schema = schema
        self.runNonce = runNonce
        self.status = status
        self.summary = summary
        self.outputs = outputs
        self.blockingIssues = blockingIssues
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(String.self, forKey: .schema)
        runNonce = try c.decodeIfPresent(String.self, forKey: .runNonce)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        let rawStatus = (try c.decodeIfPresent(String.self, forKey: .status))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        status = (rawStatus == "completed") ? "done" : rawStatus
        outputs = try c.decodeIfPresent([String].self, forKey: .outputs)
        blockingIssues = try c.decodeIfPresent([String].self, forKey: .blockingIssues)
    }

    public static func normalizeNonce(_ raw: String?) -> String {
        raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    public static func matchesNormalizedNonce(_ expected: String?, candidate: String?) -> Bool {
        let lhs = normalizeNonce(expected)
        let rhs = normalizeNonce(candidate)
        return !lhs.isEmpty && !rhs.isEmpty && lhs == rhs
    }
}

public struct HarvestReport: Codable, Sendable, Equatable {
    public var slotId, mode: String, branch: String?, aheadCommits: Int, changedFiles: [String],
        patchPath: String?,
        cleanMergeable: Bool?, outputFiles: [String], beacon: StatusBeacon?, primaryMarkdown: String?,
        warnings: [String]
    public func toJSON() -> JSONValue {
        let opt: [String: JSONValue?] = [
            "branch": branch.map(JSONValue.string), "patch_path": patchPath.map(JSONValue.string),
            "clean_mergeable": cleanMergeable.map(JSONValue.bool),
            "beacon_summary": beacon?.summary.map(JSONValue.string),
        ]
        return .object(
            [
                "slot_id": .string(slotId), "mode": .string(mode), "ahead_commits": .int(aheadCommits),
                "changed_files": .array(changedFiles.map(JSONValue.string)),
                "output_files": .array(outputFiles.map(JSONValue.string)),
                "warnings": .array(warnings.map(JSONValue.string)),
            ].merging(opt.compactMapValues { $0 }) { _, new in new })
    }
}

/// Manages the 6 persistent isolated slot directories (`~/gemini-slots/slot-1..6`), preserving root inodes
/// across cleanup so `Gemini.app` macOS security-scoped bookmarks remain valid, along with APFS CoW snapshots,
/// `kqueue` `STATUS.json` beacon watching, and safe git harvesting.
public struct WorkspaceEngine: Sendable {
    public static let defaultSlotCount = 6, defaultTTLSeconds: Double = 1800,
        smallPackBudgetChars = 90_000
    public static let quarantineRetrySeconds: Double = 180
    public static let maxQuarantineDurationSeconds: Double = 600
    private static let standardSlotIds: Set<String> = Set((1...defaultSlotCount).map { "slot-\($0)" })
    public static let ignoredDirs: Set<String> = [
        ".git", "node_modules", ".build", ".swiftpm", "dist", "build", "target", ".venv", "venv",
        "__pycache__",
        ".next", "DerivedData", "Pods", ".gradle",
    ]
    private static let ignoredExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "ico", "pdf", "zip", "tar", "gz", "bin", "dylib", "so",
        "wasm", "mp4",
        "mov", "sqlite", "sqlite3", "db", "psd", "ai", "fig",
    ]

    private struct ReservedSlot {
        let slotId, leaseId: String
        let slotDir: URL
        let branch: String?
        let acquiredAt: Double
        let acquiredUptime: Double
    }

    private struct MonotonicLeaseEntry: Sendable {
        var leaseId: String
        var runId: String?
        var recordedWallAcquiredAt, recordedWallExpiresAt: Double
        var acquiredUptime, lastSampledUptime, accumulatedActiveSeconds, expiresAtUptime: Double
    }

    private static let monotonicLeaseTable =
        OSAllocatedUnfairLock<[String: MonotonicLeaseEntry]>(initialState: [:])

    private final class WatchSettleBox: Sendable {
        struct State: @unchecked Sendable {
            var settled = false, sources: [DispatchSourceFileSystemObject] = [],
                onCancel: (@Sendable () -> Void)?
        }
        let state = OSAllocatedUnfairLock(initialState: State())
        func settle(_ timer: DispatchSourceTimer, _ resume: () -> Void) {
            guard
                let srcs = state.withLock({ s -> [DispatchSourceFileSystemObject]? in
                    guard !s.settled else { return nil }
                    defer { (s.settled, s.sources, s.onCancel) = (true, [], nil) }
                    return s.sources
                })
            else { return }
            timer.cancel()
            srcs.forEach { $0.cancel() }
            resume()
        }
    }
    public let ledger: LedgerStore, slotsRoot: URL, runsRoot: URL
    public let wallNowProvider: @Sendable () -> Double
    public let uptimeProvider: @Sendable () -> Double

    public init(
        ledger: LedgerStore, slotsRoot: URL = GDDPaths.defaultSlotsRootURL,
        runsRoot: URL = GDDPaths.defaultRunsDirectoryURL,
        wallNowProvider: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        uptimeProvider: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.ledger = ledger
        self.slotsRoot = slotsRoot
        self.runsRoot = runsRoot
        self.wallNowProvider = wallNowProvider
        self.uptimeProvider = uptimeProvider
    }

    private func monotonicLeaseKey(for slotId: String) -> String {
        "\(Self.normalizePathForAuthMatch(slotsRoot.path))::\(slotId)"
    }

    internal func effectiveUptime(at _: Double = 0) -> Double { uptimeProvider() }

    private func recordMonotonicLease(
        slotId: String, leaseId: String, runId: String?, wallAcquiredAt: Double, wallExpiresAt: Double,
        acquiredUptime: Double, lastSampledUptime: Double? = nil,
        accumulatedActiveSeconds: Double = 0, expiresAtUptime: Double
    ) {
        let key = monotonicLeaseKey(for: slotId)
        Self.monotonicLeaseTable.withLock { table in
            table[key] = MonotonicLeaseEntry(
                leaseId: leaseId, runId: runId, recordedWallAcquiredAt: wallAcquiredAt,
                recordedWallExpiresAt: wallExpiresAt, acquiredUptime: acquiredUptime,
                lastSampledUptime: lastSampledUptime ?? acquiredUptime,
                accumulatedActiveSeconds: max(0, accumulatedActiveSeconds),
                expiresAtUptime: expiresAtUptime)
        }
    }

    private func clearMonotonicLease(slotId: String, expectedLeaseId: String? = nil) {
        let key = monotonicLeaseKey(for: slotId)
        Self.monotonicLeaseTable.withLock { table in
            guard let existing = table[key],
                expectedLeaseId == nil || existing.leaseId == expectedLeaseId
            else { return }
            table.removeValue(forKey: key)
        }
    }

    private func validMonotonicEntry(for slot: SlotLeaseRecord) -> MonotonicLeaseEntry? {
        guard slot.status == "leased" || slot.status == "acquiring", let leaseId = slot.leaseId,
            let entry = Self.monotonicLeaseTable.withLock({ $0[monotonicLeaseKey(for: slot.slotId)] }),
            entry.leaseId == leaseId
        else { return nil }
        if let wallExp = slot.expiresAt, abs(wallExp - entry.recordedWallExpiresAt) > 1.0 {
            return nil
        }
        return entry
    }

    public func remainingMonotonicLeaseSeconds(for slot: SlotLeaseRecord, at wallNow: Double? = nil)
        -> Double?
    {
        guard let entry = validMonotonicEntry(for: slot) else { return nil }
        return entry.expiresAtUptime - effectiveUptime(at: wallNow ?? wallNowProvider())
    }

    public func isMonotonicLeaseActive(for slot: SlotLeaseRecord, at wallNow: Double? = nil) -> Bool {
        (remainingMonotonicLeaseSeconds(for: slot, at: wallNow) ?? 0) > 0
    }

    internal static func matchesPendingApprovalOwner(
        slot: SlotLeaseRecord, run: RunRecord?
    ) -> Bool {
        guard slot.status == "leased", let run else { return false }
        return run.status == .needsApproval && run.slotId == slot.slotId
            && ExecutionPipeline.slotOwnsRun(slot, run)
    }

    public func isSlotOwnedByPendingApproval(_ slot: SlotLeaseRecord) -> Bool {
        guard slot.status == "leased", let rid = slot.runId else { return false }
        return Self.matchesPendingApprovalOwner(slot: slot, run: ledger.getRun(rid))
    }

    public func isSlotClaimable(_ slot: SlotLeaseRecord, at wallNow: Double? = nil) -> Bool {
        if slot.status == "idle" { return true }
        if isSlotOwnedByPendingApproval(slot) { return false }
        let refWall = wallNow ?? wallNowProvider()
        return !isMonotonicLeaseActive(for: slot, at: refWall) && slot.isClaimable(at: refWall)
    }

    public func activeLeaseElapsedSeconds(
        for slot: SlotLeaseRecord, wallNow: Double, fallbackCreatedAt: Double
    ) -> Double {
        let persisted = slot.accumulatedActiveSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
        if let leaseId = slot.leaseId,
            let entry = Self.monotonicLeaseTable.withLock({ $0[monotonicLeaseKey(for: slot.slotId)] }),
            entry.leaseId == leaseId
        {
            let liveTail = max(0, effectiveUptime(at: wallNow) - entry.lastSampledUptime)
            return max(persisted ?? 0, entry.accumulatedActiveSeconds + liveTail)
        }
        return persisted ?? max(0, wallNow - fallbackCreatedAt)
    }

    @discardableResult
    public func healWallClockLeaseIfNeeded(for slot: SlotLeaseRecord, wallNow: Double)
        -> SlotLeaseRecord
    {
        guard slot.status == "leased", let wallExp = slot.expiresAt, wallExp <= wallNow,
            let remaining = remainingMonotonicLeaseSeconds(for: slot, at: wallNow), remaining > 0
        else { return slot }
        let extensionSec = max(300.0, remaining)
        let healedWallExp = wallNow + extensionSec
        let curUptime = effectiveUptime(at: wallNow)
        let key = monotonicLeaseKey(for: slot.slotId)
        let healedAccumulated = Self.monotonicLeaseTable.withLock { table -> Double? in
            guard var entry = table[key], entry.leaseId == slot.leaseId else { return nil }
            let delta = max(0, curUptime - entry.lastSampledUptime)
            let base = max(slot.accumulatedActiveSeconds ?? 0, entry.accumulatedActiveSeconds)
            entry.accumulatedActiveSeconds = base + delta
            entry.lastSampledUptime = curUptime
            entry.recordedWallExpiresAt = healedWallExp
            entry.expiresAtUptime = max(entry.expiresAtUptime, curUptime + extensionSec)
            table[key] = entry
            return entry.accumulatedActiveSeconds
        }
        var updated = slot
        mutateSlot(slot.slotId, expectedLeaseId: slot.leaseId) { rec in
            guard rec.status == "leased" else { return }
            rec.expiresAt = healedWallExp
            if let healedAccumulated {
                rec.accumulatedActiveSeconds = max(rec.accumulatedActiveSeconds ?? 0, healedAccumulated)
            }
            updated = rec
        }
        return updated
    }

    /// Seeds an in-memory monotonic safety window (`graceSeconds`, default `300s`) on daemon startup
    /// for in-flight `"leased"` slots owned by `.running` or `.needsApproval` runs.
    @discardableResult
    public func seedStartupLeaseProtection(
        now: Double? = nil, graceSeconds: Double = 300.0
    ) -> Int {
        let refNow = now ?? wallNowProvider()
        let nowUptime = effectiveUptime(at: refNow)
        let boundedGrace = max(60.0, graceSeconds)
        var seededCount = 0
        for slot in ledger.loadAllSlots() where slot.status == "leased" {
            guard let leaseId = slot.leaseId, let rid = slot.runId, let run = ledger.getRun(rid),
                run.status == .running || run.status == .needsApproval,
                ExecutionPipeline.slotOwnsRun(slot, run), validMonotonicEntry(for: slot) == nil
            else { continue }
            let fallbackWall = max(0, min(refNow, slot.expiresAt ?? refNow) - (slot.acquiredAt ?? refNow))
            let priorElapsed = slot.accumulatedActiveSeconds.flatMap {
                $0.isFinite ? max(0, $0) : nil
            } ?? fallbackWall
            let acqWall = slot.acquiredAt ?? refNow
            let rem = (slot.expiresAt.flatMap {
                $0 > refNow ? min(max(0, $0 - refNow), Self.defaultTTLSeconds) : nil
            }) ?? boundedGrace
            let targetWallExp = refNow + rem
            var applied = false
            mutateSlot(slot.slotId, expectedLeaseId: leaseId) { rec in
                guard rec.status == "leased" else { return }
                rec.expiresAt = targetWallExp
                rec.accumulatedActiveSeconds = max(rec.accumulatedActiveSeconds ?? 0, priorElapsed)
                applied = true
            }
            guard applied else { continue }
            recordMonotonicLease(
                slotId: slot.slotId, leaseId: leaseId, runId: rid, wallAcquiredAt: acqWall,
                wallExpiresAt: targetWallExp, acquiredUptime: nowUptime - priorElapsed,
                lastSampledUptime: nowUptime, accumulatedActiveSeconds: priorElapsed,
                expiresAtUptime: nowUptime + rem)
            seededCount += 1
        }
        return seededCount
    }

    public static func isFolderAuthorized(
        _ folderPath: String, in authorizedFolders: [AuthorizedFolderEntry]
    ) -> Bool {
        let normTarget = normalizePathForAuthMatch(folderPath)
        return !normTarget.isEmpty
            && authorizedFolders.contains { normalizePathForAuthMatch($0.path) == normTarget }
    }

    private static func normalizePathForAuthMatch(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("./")
                || trimmed.hasPrefix("../")
                || trimmed == "."
        else { return "" }
        var canon = Security.canonicalizePath(trimmed)
        while canon.count > 1 && canon.hasSuffix("/") { canon.removeLast() }
        return canon.lowercased()
    }

    public static func filterEligibleSlots(
        _ slots: [SlotLeaseRecord], authorizedFolders: [AuthorizedFolderEntry]?
    )
        -> [SlotLeaseRecord]
    {
        guard let auth = authorizedFolders, !auth.isEmpty else { return slots }
        let matched = slots.filter { isFolderAuthorized($0.path, in: auth) }
        return matched.isEmpty ? slots : matched
    }

    public func slotId(matchingFolderHint hint: String?, authorizedFolders: [AuthorizedFolderEntry]?)
        -> String?
    {
        guard let rawHint = hint?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHint.isEmpty,
            !Security.isSymlink(
                URL(fileURLWithPath: NSString(string: rawHint).expandingTildeInPath).standardizedFileURL
                    .path)
        else { return nil }
        let normHint = Self.normalizePathForAuthMatch(rawHint)
        let loaded = ledger.loadAllSlots().filter { Self.standardSlotIds.contains($0.slotId) }
        guard !normHint.isEmpty else { return nil }
        let candidates: [(slotId: String, path: String)] =
            loaded.isEmpty
            ? (1...Self.defaultSlotCount).map {
                ("slot-\($0)", slotsRoot.appendingPathComponent("slot-\($0)", isDirectory: true).path)
            } : loaded.map { ($0.slotId, $0.path) }
        guard
            let matched = candidates.first(where: { Self.normalizePathForAuthMatch($0.path) == normHint })
        else {
            return nil
        }
        if let authorizedFolders, !Self.isFolderAuthorized(matched.path, in: authorizedFolders) {
            return nil
        }
        return matched.slotId
    }

    public static func isAllSlotsBusyError(_ error: Error) -> Bool {
        guard case SecurityError.invalidPath(let msg) = error else { return false }
        return msg.hasPrefix("All ") && msg.contains("slots are busy")
    }

    public func initSlots(count: Int = defaultSlotCount) throws -> [SlotLeaseRecord] {
        let clamped = min(8, max(1, count))
        try GDDPaths.ensurePrivateDirectory(slotsRoot)
        return try ledger.withSlotTransaction { map in
            for (sid, rec) in map
            where rec.status == "idle"
                && (Int(sid.replacingOccurrences(of: "slot-", with: "")) ?? 0) > clamped
            {
                map.removeValue(forKey: sid)
            }
            return try (1...clamped).map { idx in
                let sid = "slot-\(idx)"
                let dir = slotsRoot.appendingPathComponent(sid, isDirectory: true)
                try GDDPaths.ensurePrivateDirectory(dir)
                var rec =
                    map[sid] ?? SlotLeaseRecord(slotId: sid, path: dir.path, inode: nil, status: "idle")
                if rec.status == "idle" { rec.path = dir.path }
                rec.inode = Self.inode(of: dir.path)
                map[sid] = rec
                return rec
            }
        }
    }

    public func slotStatus(authorizedFolders: [AuthorizedFolderEntry]? = nil) -> [SlotLeaseRecord] {
        let existing = ledger.loadAllSlots()
        return Self.filterEligibleSlots(
            existing.isEmpty ? ((try? initSlots()) ?? []) : existing, authorizedFolders: authorizedFolders
        )
    }

    public func idleSlotCount(authorizedFolders: [AuthorizedFolderEntry]? = nil) -> Int {
        let now = wallNowProvider()
        return slotStatus(authorizedFolders: authorizedFolders).filter { isSlotClaimable($0, at: now) }
            .count
    }

    private func mutateSlot(
        _ slotId: String, expectedLeaseId: String? = nil, _ body: (inout SlotLeaseRecord) -> Void
    ) {
        try? ledger.withSlotTransaction { map in
            guard var rec = map[slotId], expectedLeaseId == nil || rec.leaseId == expectedLeaseId else {
                return
            }
            body(&rec)
            map[slotId] = rec
        }
    }

    private func reserveEligibleSlot(
        mode: String, runId: String, sourceRepo: String?, baseRef: String, preferredSlot: String?,
        overrideBranch: String? = nil, ttlSec: Double, authorizedFolders: [AuthorizedFolderEntry]?
    ) throws -> ReservedSlot {
        let existing = ledger.loadAllSlots()
        if existing.isEmpty {
            _ = try initSlots()
        } else {
            try GDDPaths.ensurePrivateDirectory(slotsRoot)
            try existing.forEach {
                try GDDPaths.ensurePrivateDirectory(URL(fileURLWithPath: $0.path, isDirectory: true))
            }
        }
        let now = wallNowProvider()
        let nowUptime = effectiveUptime(at: now)
        let reserveTTL = max(300, ttlSec)
        let leaseId = "lease-\(UUID().uuidString.prefix(10).lowercased())"
        var pendingRunsById = Dictionary(
            uniqueKeysWithValues: ledger.listPendingApprovalRuns(limit: 256).map { ($0.runId, $0) }
        )
        for rid in existing.compactMap(\.runId) where pendingRunsById[rid] == nil {
            if let run = ledger.getRun(rid), run.status == .needsApproval {
                pendingRunsById[rid] = run
            }
        }
        var otherExpired: [(slotId: String, reclaimLeaseId: String, dir: URL)] = []
        var expiredRuns: [String] = []
        let (slotId, slotDir, branch) = try ledger.withSlotTransaction {
            map -> (String, URL, String?) in
            let matchedAuth = authorizedFolders.flatMap { auth in
                auth.isEmpty
                    ? nil
                    : Set(map.values.filter { Self.isFolderAuthorized($0.path, in: auth) }.map(\.slotId))
            }
            let eligible: Set<String> =
                if let matchedAuth, !matchedAuth.isEmpty { matchedAuth } else { Set(map.keys) }
            func isClaimableInTx(_ sid: String) -> Bool {
                guard eligible.contains(sid), let rec = map[sid] else { return false }
                if rec.status == "idle" { return true }
                if let rid = rec.runId,
                    Self.matchesPendingApprovalOwner(slot: rec, run: pendingRunsById[rid])
                {
                    return false
                }
                if isMonotonicLeaseActive(for: rec, at: now) { return false }
                return rec.isClaimable(at: now)
            }
            guard
                let targetId = (preferredSlot.flatMap { isClaimableInTx($0) ? $0 : nil }) ?? map.keys
                    .sorted().first(
                        where: { eligible.contains($0) && map[$0]?.status == "idle" })
                    ?? map.keys.sorted().first(where: { isClaimableInTx($0) })
            else {
                throw SecurityError.invalidPath(
                    "All \(eligible.count) slots are busy; wait for a slot or release one.")
            }
            if let prev = map[targetId], prev.status != "idle", isClaimableInTx(targetId),
                let rid = prev.runId
            {
                expiredRuns.append(rid)
            }
            for (k, rec) in map where k != targetId && rec.status != "idle" && isClaimableInTx(k) {
                let rLease = "reclaim-\(UUID().uuidString.prefix(8).lowercased())"
                otherExpired.append((k, rLease, URL(fileURLWithPath: rec.path, isDirectory: true)))
                if let rid = rec.runId { expiredRuns.append(rid) }
                map[k] = SlotLeaseRecord(
                    slotId: k, path: rec.path, inode: Self.inode(of: rec.path), status: "releasing",
                    leaseId: rLease,
                    acquiredAt: now, expiresAt: now + 120)
            }
            let targetPath =
                map[targetId]?.path
                ?? slotsRoot.appendingPathComponent(targetId, isDirectory: true).path
            let dir = URL(fileURLWithPath: targetPath, isDirectory: true)
            let slug = String(runId.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(24))
            let br =
                overrideBranch
                ?? ((mode == "git" || mode == "readonly") ? "gemini/\(targetId)-\(slug)" : nil)
            map[targetId] = SlotLeaseRecord(
                slotId: targetId, path: dir.path, inode: Self.inode(of: dir.path), status: "acquiring",
                leaseId: leaseId, mode: mode, owner: "gdd-v5", runId: runId, convId: nil,
                sourceRepo: sourceRepo,
                baseRef: baseRef, baseCommit: nil, branch: br, workDir: dir.path, acquiredAt: now,
                expiresAt: now + reserveTTL)
            return (targetId, dir, br)
        }
        recordMonotonicLease(
            slotId: slotId, leaseId: leaseId, runId: runId,
            wallAcquiredAt: now, wallExpiresAt: now + reserveTTL,
            acquiredUptime: nowUptime, expiresAtUptime: nowUptime + reserveTTL)
        for item in otherExpired {
            clearMonotonicLease(slotId: item.slotId)
            if (try? Self.cleanChildrenPreservingRoot(item.dir)) != nil {
                try? ledger.withSlotTransaction { map in
                    if map[item.slotId]?.status == "releasing"
                        && map[item.slotId]?.leaseId == item.reclaimLeaseId
                    {
                        map[item.slotId] = SlotLeaseRecord(
                            slotId: item.slotId, path: item.dir.path,
                            inode: Self.inode(of: item.dir.path), status: "idle")
                    }
                }
            }
        }
        for rid in expiredRuns {
            _ = try? ledger.mutateRun(rid) {
                if !$0.status.isTerminal {
                    $0.status = .cancelled
                    $0.errorReason = "Slot lease expired and reclaimed."
                }
            }
        }
        return ReservedSlot(
            slotId: slotId, leaseId: leaseId, slotDir: slotDir, branch: branch,
            acquiredAt: now, acquiredUptime: nowUptime)
    }

    private func materializeSlot(
        mode: String, runId: String, runNonce: String, sourceRepo: String?, baseRef: String,
        preferredSlot: String?,
        overrideBranch: String? = nil, ttlSec: Double, authorizedFolders: [AuthorizedFolderEntry]?,
        populate: (ReservedSlot) async throws -> (
            repo: String?, commit: String?, workDir: URL, warnings: [String]
        )
    ) async throws -> AcquiredWorkspace {
        let res = try reserveEligibleSlot(
            mode: mode, runId: runId, sourceRepo: sourceRepo, baseRef: baseRef,
            preferredSlot: preferredSlot,
            overrideBranch: overrideBranch, ttlSec: ttlSec, authorizedFolders: authorizedFolders)
        do {
            _ = try Self.cleanChildrenPreservingRoot(res.slotDir)
            let mat = try await populate(res)
            let leasedWallExp = res.acquiredAt + ttlSec
            try ledger.withSlotTransaction { map in
                map[res.slotId] = SlotLeaseRecord(
                    slotId: res.slotId, path: res.slotDir.path, inode: Self.inode(of: res.slotDir.path),
                    status: "leased", leaseId: res.leaseId, mode: mode, owner: "gdd-v5", runId: runId,
                    convId: nil,
                    sourceRepo: mat.repo, baseRef: baseRef, baseCommit: mat.commit, branch: res.branch,
                    workDir: mat.workDir.path, acquiredAt: res.acquiredAt, expiresAt: leasedWallExp)
            }
            recordMonotonicLease(
                slotId: res.slotId, leaseId: res.leaseId, runId: runId,
                wallAcquiredAt: res.acquiredAt, wallExpiresAt: leasedWallExp,
                acquiredUptime: res.acquiredUptime, expiresAtUptime: res.acquiredUptime + ttlSec)
            return AcquiredWorkspace(
                slotId: res.slotId, leaseId: res.leaseId, slotPath: res.slotDir.path,
                workDir: mat.workDir.path,
                mode: mode, sourceRepo: mat.repo, baseCommit: mat.commit, branch: res.branch,
                runNonce: runNonce,
                warnings: mat.warnings)
        } catch {
            clearMonotonicLease(slotId: res.slotId, expectedLeaseId: res.leaseId)
            _ = try? Self.cleanChildrenPreservingRoot(res.slotDir)
            try? ledger.withSlotTransaction { map in
                if map[res.slotId]?.leaseId == res.leaseId {
                    map[res.slotId] = SlotLeaseRecord(
                        slotId: res.slotId, path: res.slotDir.path, inode: Self.inode(of: res.slotDir.path),
                        status: "idle")
                }
            }
            throw error
        }
    }

    public func acquireSlot(
        mode: String, runId: String, runNonce: String, brief: String, sourceRepo: String? = nil,
        inputFiles: [ContextFileSpec] = [], diff: String? = nil, preferredSlot: String? = nil,
        baseRef: String = "HEAD",
        ttlSec: Double = defaultTTLSeconds, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> AcquiredWorkspace {
        try await materializeSlot(
            mode: mode, runId: runId, runNonce: runNonce, sourceRepo: sourceRepo, baseRef: baseRef,
            preferredSlot: preferredSlot, ttlSec: ttlSec, authorizedFolders: authorizedFolders
        ) { reserved in
            var resolvedRepo: String?
            var baseCommit: String?
            var workDir = reserved.slotDir
            var acqWarnings: [String] = []
            var stagedInputs: [String] = []
            let inputsDir = reserved.slotDir.appendingPathComponent("inputs", isDirectory: true)
            try FileManager.default.createDirectory(at: inputsDir, withIntermediateDirectories: true)
            if mode == "git" || mode == "readonly", let rawRepo = sourceRepo {
                let validRepo = try Security.validateMountFolderPath(rawRepo)
                guard !Security.pathsOverlap(validRepo, reserved.slotDir.path) else {
                    throw SecurityError.forbiddenMountPath("Source repo cannot overlap slot directory.")
                }
                let top = try await Self.runGitAsync(
                    cwd: URL(fileURLWithPath: validRepo), args: ["rev-parse", "--show-toplevel"])
                guard top.exitCode == 0 else {
                    throw SecurityError.invalidPath("Not a git repo: \(validRepo)")
                }
                let repoRoot = try Security.validateMountFolderPath(
                    top.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines))
                let repoURL = URL(fileURLWithPath: repoRoot)
                let rev = try await Self.runGitAsync(
                    cwd: repoURL, args: ["rev-parse", "--verify", "\(baseRef)^{commit}"])
                guard rev.exitCode == 0 else {
                    throw SecurityError.invalidPath("Cannot resolve baseRef '\(baseRef)'.")
                }
                let commit = rev.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                let dirtyLines =
                    (try await Self.runGitAsync(
                        cwd: repoURL, args: ["status", "--porcelain=v1"], timeout: 15))
                    .stdoutString.split(whereSeparator: \.isNewline).map(String.init)
                if !dirtyLines.isEmpty {
                    let untracked = dirtyLines.filter { $0.hasPrefix("??") }.count
                    let modified = dirtyLines.count - untracked
                    acqWarnings.append(
                        "Source repo has uncommitted changes (\(modified) modified, \(untracked) untracked); slot workspace cloned committed \(baseRef) only. Commit first or pass explicit `files` for untracked files."
                    )
                    if diff == nil && modified > 0,
                        let wt =
                            (try? await Self.runGitAsync(
                                cwd: repoURL, args: ["diff", "--no-color", "--"], timeout: 20,
                                maxStdoutBytes: 512 * 1024))?.stdoutString, !wt.isEmpty
                    {
                        try GDDPaths.atomicWritePrivate(
                            Data(Security.scrubSecrets(wt).utf8),
                            to: inputsDir.appendingPathComponent("WORKING_TREE.patch"))
                        stagedInputs.append("inputs/WORKING_TREE.patch")
                    }
                }
                let ws = reserved.slotDir.appendingPathComponent("workspace", isDirectory: true)
                let br =
                    reserved.branch ?? "gemini/\(reserved.slotId)-\(UUID().uuidString.prefix(6).lowercased())"
                let cl = try await Self.runGitAsync(
                    cwd: reserved.slotDir,
                    args: ["clone", "--local", "--no-hardlinks", "--no-checkout", repoRoot, ws.path],
                    timeout: 120)
                guard cl.exitCode == 0 else {
                    throw SecurityError.invalidPath("git clone failed: \(cl.stderrString.prefix(240))")
                }
                let co = try await Self.runGitAsync(cwd: ws, args: ["checkout", "-b", br, commit])
                guard co.exitCode == 0 else {
                    throw SecurityError.invalidPath("git checkout failed: \(co.stderrString.prefix(240))")
                }
                resolvedRepo = repoRoot
                baseCommit = commit
                workDir = ws
            }
            var usedNames = Set(stagedInputs.map { URL(fileURLWithPath: $0).lastPathComponent })
            for (idx, item) in inputFiles.enumerated() {
                let valid = try Security.validateInputFile(item.path)
                let preferredName = try Self.resolveInputFileName(item, validatedPath: valid)
                let dstName =
                    usedNames.contains(preferredName) ? "\(idx + 1)-\(preferredName)" : preferredName
                usedNames.insert(dstName)
                let dst = inputsDir.appendingPathComponent(dstName)
                try? FileManager.default.removeItem(at: dst)
                if Self.isBinaryFile(atPath: valid) {
                    try Self.copyCoWSync(from: valid, to: dst.path)
                } else if let rawData = try? Data(contentsOf: URL(fileURLWithPath: valid)),
                    let text = String(data: rawData, encoding: .utf8)
                {
                    try GDDPaths.atomicWritePrivate(
                        Data(
                            Security.scrubSecrets(
                                Self.sliceLines(text, startLine: item.startLine, endLine: item.endLine)
                            ).utf8), to: dst)
                } else {
                    try Self.copyCoWSync(from: valid, to: dst.path)
                }
                stagedInputs.append("inputs/\(dstName)")
            }
            if let (_, scrubbedDiff) = try await Self.fetchValidatedDiff(
                repoPath: resolvedRepo ?? sourceRepo, rawDiff: diff)
            {
                try GDDPaths.atomicWritePrivate(
                    Data(scrubbedDiff.utf8), to: inputsDir.appendingPathComponent("DIFF.patch"))
                stagedInputs.append("inputs/DIFF.patch")
            }
            try GDDPaths.ensurePrivateDirectory(
                reserved.slotDir.appendingPathComponent("outputs", isDirectory: true))
            try GDDPaths.atomicWritePrivate(
                Data(
                    Self.buildFileBusBrief(
                        brief: brief, mode: mode, runNonce: runNonce,
                        workDirName: workDir == reserved.slotDir ? "." : "workspace",
                        stagedInputs: stagedInputs,
                        warnings: acqWarnings
                    ).utf8), to: reserved.slotDir.appendingPathComponent("BRIEF.md"))
            return (resolvedRepo, baseCommit, workDir, acqWarnings)
        }
    }

    public func acquireSlotFromPartialSnapshot(
        snapshotPath: String, mode: String, runId: String, oldNonce: String?, newNonce: String,
        fallbackBrief: String,
        sourceRepo: String? = nil, baseCommit: String? = nil, branch: String? = nil,
        preferredSlot: String? = nil,
        ttlSec: Double = defaultTTLSeconds, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> AcquiredWorkspace {
        guard isDirectoryPath(snapshotPath) else { throw SecurityError.fileNotFound(snapshotPath) }
        return try await materializeSlot(
            mode: mode, runId: runId, runNonce: newNonce, sourceRepo: sourceRepo, baseRef: "HEAD",
            preferredSlot: preferredSlot, overrideBranch: branch, ttlSec: ttlSec,
            authorizedFolders: authorizedFolders
        ) { reserved in
            for item
                in ((try? FileManager.default.contentsOfDirectory(
                    at: URL(fileURLWithPath: snapshotPath, isDirectory: true), includingPropertiesForKeys: nil
                )) ?? [])
            where item.lastPathComponent != "STATUS.json" && !Security.isSymlink(item.path) {
                try Self.copyCoWSync(
                    from: item.path, to: reserved.slotDir.appendingPathComponent(item.lastPathComponent).path)
            }
            for sub in ["inputs", "outputs"] {
                try FileManager.default.createDirectory(
                    at: reserved.slotDir.appendingPathComponent(sub, isDirectory: true),
                    withIntermediateDirectories: true)
            }
            let wsCandidate = reserved.slotDir.appendingPathComponent("workspace", isDirectory: true)
            let workDir =
                ((mode == "git" || mode == "readonly")
                    && FileManager.default.fileExists(atPath: wsCandidate.path))
                ? wsCandidate : reserved.slotDir
            let briefURL = reserved.slotDir.appendingPathComponent("BRIEF.md")
            if FileManager.default.fileExists(atPath: briefURL.path) {
                updateBriefNonce(
                    slotPath: reserved.slotDir.path, oldNonce: oldNonce ?? "", newNonce: newNonce)
            } else {
                try GDDPaths.atomicWritePrivate(
                    Data(
                        Self.buildFileBusBrief(
                            brief: fallbackBrief, mode: mode, runNonce: newNonce,
                            workDirName: workDir == reserved.slotDir ? "." : "workspace"
                        ).utf8), to: briefURL)
            }
            var resolvedCommit = baseCommit
            if resolvedCommit == nil, let src = sourceRepo,
                FileManager.default.fileExists(atPath: (src as NSString).appendingPathComponent(".git")),
                let rev = try? await Self.runGitAsync(
                    cwd: URL(fileURLWithPath: src), args: ["rev-parse", "--verify", "HEAD^{commit}"]),
                rev.exitCode == 0
            {
                resolvedCommit = rev.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return (sourceRepo, resolvedCommit, workDir, [])
        }
    }

    public func bindConversation(slotId: String, convId: String) {
        mutateSlot(slotId) { $0.convId = convId }
    }

    public func removeStaleBeacon(slotPath: String) {
        let url = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent(
            "STATUS.json")
        if !Security.isSymlink(url.path) { try? FileManager.default.removeItem(at: url) }
    }

    public func updateBriefNonce(slotPath: String, oldNonce: String, newNonce: String) {
        let briefURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent(
            "BRIEF.md")
        guard !Security.isSymlink(briefURL.path),
            var text = try? String(contentsOf: briefURL, encoding: .utf8)
        else {
            return
        }
        if !oldNonce.isEmpty && text.contains(oldNonce) {
            text = text.replacingOccurrences(of: oldNonce, with: newNonce)
        } else {
            for pat in [#"(-\s*\*\*Run Nonce\*\*:\s*`)([^`]+)(`)"#, #"("run_nonce"\s*:\s*")([^"]+)(")"#] {
                if let re = try? NSRegularExpression(pattern: pat) {
                    text = re.stringByReplacingMatches(
                        in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
                        withTemplate: "$1\(newNonce)$3")
                }
            }
        }
        try? GDDPaths.atomicWritePrivate(Data(text.utf8), to: briefURL)
    }

    private static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "ico", "avif",
        "pdf", "zip", "tar", "gz", "7z", "rar", "bin", "dylib", "so", "wasm", "mp4", "mov",
        "mp3", "wav", "m4a", "sqlite", "sqlite3", "db", "psd", "ai", "fig",
    ]

    public static func isKnownBinaryExtension(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return binaryExtensions.contains(ext)
    }

    /// Inspects only the first 4096 bytes (plus known binary extensions) so large
    /// images or archives are never loaded into heap memory.
    public static func isBinaryFile(atPath path: String) -> Bool {
        if isKnownBinaryExtension(path) { return true }
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 4096) else { return false }
        return head.contains(0)
    }

    public static func validateSafeInputAlias(_ raw: String) throws -> String {
        if raw.contains("\0") {
            throw SecurityError.nulByteDetected("as_name")
        }
        if raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw SecurityError.invalidControlCharacter("as_name")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.contains("/"),
            !trimmed.contains("\\"),
            trimmed != ".",
            trimmed != "..",
            !trimmed.hasPrefix(".")
        else {
            throw SecurityError.invalidPath(
                "Unsafe file alias '\(raw)': must be a plain non-hidden filename without path separators."
            )
        }
        return trimmed
    }

    internal static func resolveInputFileName(
        _ item: ContextFileSpec, validatedPath: String, validateFallback: Bool = false
    ) throws -> String {
        if let rawAlias = item.asName,
            !validateFallback || !rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return try validateSafeInputAlias(rawAlias)
        }
        let fallback = URL(fileURLWithPath: validatedPath).lastPathComponent
        return validateFallback ? try validateSafeInputAlias(fallback) : fallback
    }

    public static func copyCoWSync(from src: String, to dst: String) throws {
        let cloned = src.withCString { sPtr in
            dst.withCString { dPtr in posixClonefile(sPtr, dPtr, posixCloneNoFollow) }
        }
        if cloned != 0 {
            try FileManager.default.copyItem(atPath: src, toPath: dst)
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dst, isDirectory: &isDir), !isDir.boolValue {
            _ = Darwin.chmod(dst, 0o600)
        }
    }

    private func prepareSnapshotDest(runId: String, subdir: String) throws -> URL {
        let dest = runsRoot.appendingPathComponent(runId, isDirectory: true).appendingPathComponent(
            subdir, isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(dest.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: dest)
        return dest
    }

    private static func partialSubdir(_ tag: String) -> String {
        let clean = tag.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return "partial-\(clean.isEmpty ? "latest" : clean)"
    }

    internal func snapshotPartialSync(slotPath: String, runId: String, tag: String) throws -> String {
        let dest = try prepareSnapshotDest(runId: runId, subdir: Self.partialSubdir(tag))
        try Self.copyCoWSync(from: slotPath, to: dest.path)
        return dest.path
    }

    public func snapshotStage(slotPath: String, runId: String, stage: String) async throws -> String {
        let dest = try prepareSnapshotDest(runId: runId, subdir: stage)
        try Self.copyCoWSync(from: slotPath, to: dest.path)
        return dest.path
    }

    public func snapshotPartial(slotPath: String, runId: String, tag: String) async throws -> String {
        try await snapshotStage(slotPath: slotPath, runId: runId, stage: Self.partialSubdir(tag))
    }

    public func renewSlotLease(
        slotId: String, restoreLeased: Bool = false, accrueActiveTime: Bool = true,
        expectedLeaseId: String? = nil, ttlSec: Double = defaultTTLSeconds, now: Double? = nil
    ) {
        let refNow = now ?? wallNowProvider()
        let effectiveTTL = max(300, ttlSec)
        let newWallExp = refNow + effectiveTTL
        let nowUptime = effectiveUptime(at: refNow)
        let key = monotonicLeaseKey(for: slotId)
        let prevEntry = Self.monotonicLeaseTable.withLock { $0[key] }
        var renewedRecord: SlotLeaseRecord?
        var resolvedAcqWall = refNow
        var resolvedAcqUptime = nowUptime
        var resolvedAccumulated = 0.0
        mutateSlot(slotId) {
            guard $0.status != "idle", $0.status != "releasing", $0.status != "quarantined",
                expectedLeaseId == nil || $0.leaseId == expectedLeaseId
            else { return }
            if restoreLeased { $0.status = "leased" }
            let persistedPrior = $0.accumulatedActiveSeconds.flatMap { $0.isFinite ? max(0, $0) : nil }
            let acqWall: Double
            let acqUp: Double
            let nextAccumulated: Double
            if let leaseId = $0.leaseId, let prev = prevEntry, prev.leaseId == leaseId {
                acqWall = prev.recordedWallAcquiredAt
                acqUp = prev.acquiredUptime
                let baseAcc = max(persistedPrior ?? 0, prev.accumulatedActiveSeconds)
                let delta = accrueActiveTime ? max(0, nowUptime - prev.lastSampledUptime) : 0
                nextAccumulated = baseAcc + delta
            } else {
                acqWall = $0.acquiredAt ?? refNow
                let priorElapsed = persistedPrior ?? (accrueActiveTime ? max(0, refNow - acqWall) : 0)
                acqUp = nowUptime - priorElapsed
                nextAccumulated = priorElapsed
            }
            $0.expiresAt = newWallExp
            $0.accumulatedActiveSeconds = nextAccumulated
            resolvedAcqWall = acqWall
            resolvedAcqUptime = acqUp
            resolvedAccumulated = nextAccumulated
            renewedRecord = $0
        }
        if let rec = renewedRecord, let leaseId = rec.leaseId {
            recordMonotonicLease(
                slotId: slotId, leaseId: leaseId, runId: rec.runId,
                wallAcquiredAt: resolvedAcqWall, wallExpiresAt: newWallExp,
                acquiredUptime: resolvedAcqUptime, lastSampledUptime: nowUptime,
                accumulatedActiveSeconds: resolvedAccumulated,
                expiresAtUptime: nowUptime + effectiveTTL)
        }
    }

    @discardableResult
    public func quarantineSlot(
        _ slotId: String, expectedLeaseId: String? = nil, runId: String? = nil,
        convId: String? = nil, now: Double? = nil, ttlSec: Double = quarantineRetrySeconds
    ) -> SlotLeaseRecord? {
        let refNow = now ?? wallNowProvider()
        let quarantined =
            (try? ledger.withSlotTransaction { map -> SlotLeaseRecord? in
                guard var rec = map[slotId], rec.status != "idle",
                    expectedLeaseId == nil || rec.leaseId == expectedLeaseId
                else { return nil }
                let qStart = (rec.status == "quarantined" ? rec.quarantinedAt : nil) ?? refNow
                rec.status = "quarantined"
                rec.quarantinedAt = qStart
                if rec.leaseId == nil {
                    rec.leaseId = "lease-q-\(UUID().uuidString.prefix(8).lowercased())"
                }
                if let runId, !runId.isEmpty { rec.runId = runId }
                if let convId, !convId.isEmpty { rec.convId = convId }
                let hardCap = qStart + Self.maxQuarantineDurationSeconds
                rec.expiresAt = min(hardCap, refNow + max(1, ttlSec))
                map[slotId] = rec
                return rec
            }) ?? nil
        if quarantined != nil { clearMonotonicLease(slotId: slotId) }
        return quarantined
    }

    /// Verifies via `Darwin.lstat` that `expectedParent`, `wsURL`, and `wsURL/.git` are ALL genuine
    /// directories (`S_IFDIR`, rejecting both symlinks and plain-text `gitdir:` pointer files) and that
    /// `wsURL` canonicalizes strictly inside `expectedParent` — preventing cross-boundary host repo damage.
    public static func isValidIsolatedGitWorktreeRoot(_ wsURL: URL, expectedParent: URL) -> Bool {
        guard inode(of: expectedParent.path) != nil, inode(of: wsURL.path) != nil else { return false }
        let canonParent = Security.canonicalizePath(expectedParent.path)
        let canonWS = Security.canonicalizePath(wsURL.path)
        guard canonWS.hasPrefix(canonParent.hasSuffix("/") ? canonParent : canonParent + "/") else {
            return false
        }
        return inode(of: wsURL.appendingPathComponent(".git").path) != nil
    }

    public func sanitizeIsolatedGitWorktree(at dir: String, expectedParent: String? = nil) async
        -> Bool
    {
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        let parent =
            expectedParent.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? url.deletingLastPathComponent()
        guard Self.isValidIsolatedGitWorktreeRoot(url, expectedParent: parent) else { return false }
        let rs = try? await Self.runGitAsync(cwd: url, args: ["reset", "--hard", "HEAD"], timeout: 30)
        let cl = try? await Self.runGitAsync(cwd: url, args: ["clean", "-fdx"], timeout: 30)
        return rs?.exitCode == 0 && cl?.exitCode == 0
    }

    public func releaseSlot(_ slotOrLease: String, force: Bool = true) throws -> SlotLeaseRecord {
        let isLease = slotOrLease.hasPrefix("lease-")
        let now = wallNowProvider()
        let relLease = "release-\(UUID().uuidString.prefix(8).lowercased())"
        let target = try ledger.withSlotTransaction { map -> (key: String, dir: URL) in
            guard
                let key = map.keys.first(where: {
                    isLease
                        ? map[$0]?.leaseId == slotOrLease
                        : ($0 == slotOrLease || map[$0]?.leaseId == slotOrLease)
                }), var rec = map[key]
            else { throw SecurityError.invalidPath("Slot or lease '\(slotOrLease)' not found.") }
            if !force && rec.status == "leased" {
                throw SecurityError.invalidPath(
                    "Slot '\(key)' has not been harvested; pass force=true or harvest first.")
            }
            rec.status = "releasing"
            rec.leaseId = relLease
            rec.expiresAt = now + 120
            map[key] = rec
            return (key, URL(fileURLWithPath: rec.path, isDirectory: true))
        }
        clearMonotonicLease(slotId: target.key)
        _ = try Self.cleanChildrenPreservingRoot(target.dir)
        return try ledger.withSlotTransaction { map in
            if map[target.key]?.status == "releasing" && map[target.key]?.leaseId == relLease {
                let idle = SlotLeaseRecord(
                    slotId: target.key, path: target.dir.path, inode: Self.inode(of: target.dir.path),
                    status: "idle")
                map[target.key] = idle
                return idle
            }
            return map[target.key]
                ?? SlotLeaseRecord(
                    slotId: target.key, path: target.dir.path, inode: Self.inode(of: target.dir.path),
                    status: "idle")
        }
    }

    public func readValidBeacon(slotPath: String, expectedNonce: String) -> StatusBeacon? {
        let url = URL(fileURLWithPath: slotPath).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
            let beacon = try? JSONDecoder().decode(StatusBeacon.self, from: data),
            StatusBeacon.matchesNormalizedNonce(expectedNonce, candidate: beacon.runNonce)
        else { return nil }
        return beacon
    }

    private static func isTerminalOrAttentionBeacon(_ beacon: StatusBeacon) -> Bool {
        beacon.status.map { ["done", "failed", "needs_approval", "blocked"].contains($0.lowercased()) }
            ?? false
    }

    public func waitForAnyBeaconEvent(
        slots: [(slotPath: String, expectedNonce: String)], maxWait: TimeInterval
    ) async {
        guard !slots.isEmpty, !Task.isCancelled,
            !slots.contains(where: {
                readValidBeacon(slotPath: $0.slotPath, expectedNonce: $0.expectedNonce).map(
                    Self.isTerminalOrAttentionBeacon) == true
            })
        else { return }
        let bounded = max(0.05, maxWait)
        let openedFDs:
            [(
                fd: Int32, mask: DispatchSource.FileSystemEvent,
                slot: (slotPath: String, expectedNonce: String)
            )] =
                slots.flatMap { s in
                    [
                        (
                            Darwin.open(s.slotPath, O_EVTONLY | O_CLOEXEC),
                            DispatchSource.FileSystemEvent([.write, .rename, .extend]), s
                        ),
                        (
                            Darwin.open(
                                (s.slotPath as NSString).appendingPathComponent("STATUS.json"),
                                O_EVTONLY | O_CLOEXEC | O_NOFOLLOW),
                            DispatchSource.FileSystemEvent([.write, .extend, .attrib, .rename]), s
                        ),
                    ].filter { $0.0 >= 0 }
                }
        guard !openedFDs.isEmpty else {
            return (try? await Task.sleep(nanoseconds: UInt64(bounded * 1_000_000_000))) ?? ()
        }
        let snapshotSlots = slots
        let box = WatchSettleBox()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let queue = DispatchQueue(label: "com.gdd.filebus.watch", qos: .utility)
                let timer = DispatchSource.makeTimerSource(queue: queue)
                @Sendable func finish() { box.settle(timer) { cont.resume() } }
                let allSources: [DispatchSourceFileSystemObject] = openedFDs.map { entry in
                    let src = DispatchSource.makeFileSystemObjectSource(
                        fileDescriptor: entry.fd, eventMask: entry.mask, queue: queue)
                    src.setCancelHandler { _ = Darwin.close(entry.fd) }
                    src.setEventHandler {
                        if let b = readValidBeacon(
                            slotPath: entry.slot.slotPath, expectedNonce: entry.slot.expectedNonce),
                            Self.isTerminalOrAttentionBeacon(b)
                        {
                            finish()
                        }
                    }
                    return src
                }
                box.state.withLock { ($0.sources, $0.onCancel) = (allSources, { finish() }) }
                timer.schedule(deadline: .now() + bounded)
                timer.setEventHandler { finish() }
                allSources.forEach { $0.resume() }
                timer.resume()
                if Task.isCancelled {
                    finish()
                } else {
                    queue.async {
                        if snapshotSlots.contains(where: {
                            readValidBeacon(slotPath: $0.slotPath, expectedNonce: $0.expectedNonce).map(
                                Self.isTerminalOrAttentionBeacon) == true
                        }) {
                            finish()
                        }
                    }
                }
            }
        } onCancel: {
            box.state.withLock { $0.onCancel }?()
        }
    }

    private static func parseNulPaths(_ data: Data) -> [String] {
        data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { !$0.isEmpty }
    }

    public func harvest(
        slotPath: String, slotId: String, mode: String, sourceRepo: String?, baseCommit: String?,
        branch: String?,
        runId: String, expectedNonce: String, expectedLeaseId: String? = nil
    ) async throws -> HarvestReport {
        var warnings: [String] = []
        var changedFiles: [String] = []
        var outputFiles: [String] = []
        var aheadCommits = 0
        var patchPath: String?
        var cleanMergeable: Bool?
        var primaryMarkdown: String?
        let beacon = readValidBeacon(slotPath: slotPath, expectedNonce: expectedNonce)
        let outDir = URL(fileURLWithPath: slotPath).appendingPathComponent("outputs", isDirectory: true)
        let runArtifactDir = runsRoot.appendingPathComponent(runId, isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(runArtifactDir)
        if FileManager.default.fileExists(atPath: outDir.path), !Security.isSymlink(outDir.path) {
            let copiedOut = runArtifactDir.appendingPathComponent("outputs", isDirectory: true)
            try? FileManager.default.removeItem(at: copiedOut)
            try GDDPaths.ensurePrivateDirectory(copiedOut)
            Self.harvestDirectorySafely(
                rootOutDir: outDir, currentRelDir: "", copiedRoot: copiedOut, outputFiles: &outputFiles,
                primaryMarkdown: &primaryMarkdown, warnings: &warnings)
        }
        if mode == "git", let srcRepo = sourceRepo, let base = baseCommit, let br = branch {
            let slotURL = URL(fileURLWithPath: slotPath, isDirectory: true)
            let ws = slotURL.appendingPathComponent("workspace", isDirectory: true)
            guard Self.isValidIsolatedGitWorktreeRoot(ws, expectedParent: slotURL) else {
                throw SecurityError.symlinkRejected(
                    "Slot git workspace '\(ws.path)' failed isolated real-directory integrity check.")
            }
            let st = try await Self.runGitAsync(
                cwd: ws, args: ["status", "--porcelain=v1", "-z", "-uall"])
            if st.exitCode == 0 {
                var safePaths: [String] = []
                var blockedStagingPaths: [String] = []
                for p in parsePorcelainPaths(st.stdout) {
                    let (norm, kind) = Security.classifyRepoRelativePath(
                        repoRootResolved: ws.path, rawRelative: p)
                    if kind == .ok, let norm {
                        safePaths.append(norm)
                    } else {
                        let candidate = norm ?? p.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !candidate.isEmpty && !candidate.contains("\0") {
                            blockedStagingPaths.append(candidate)
                        }
                        warnings.append("Blocked unsafe/sensitive path from harvest: '\(p)'.")
                    }
                }
                if !blockedStagingPaths.isEmpty {
                    _ = try await Self.runGitAsync(
                        cwd: ws, args: ["reset", "-q", "HEAD", "--"] + blockedStagingPaths)
                }
                if !safePaths.isEmpty {
                    _ = try await Self.runGitAsync(cwd: ws, args: ["add", "-A", "--"] + safePaths)
                }
                if (try await Self.runGitAsync(cwd: ws, args: ["diff", "--cached", "--quiet"])).exitCode
                    == 1
                {
                    let preStagedBlocked = Self.parseNulPaths(
                        (try await Self.runGitAsync(cwd: ws, args: ["diff", "--cached", "--name-only", "-z"]))
                            .stdout
                    ).filter {
                        Security.classifyRepoRelativePath(repoRootResolved: ws.path, rawRelative: $0).kind
                            != .ok
                    }
                    if !preStagedBlocked.isEmpty {
                        _ = try await Self.runGitAsync(
                            cwd: ws, args: ["reset", "-q", "HEAD", "--"] + preStagedBlocked)
                    }
                    if (try await Self.runGitAsync(cwd: ws, args: ["diff", "--cached", "--quiet"])).exitCode
                        == 1
                    {
                        _ = try await Self.runGitAsync(
                            cwd: ws,
                            args: [
                                "-c", "user.name=gdd", "-c", "user.email=gdd@local", "commit", "-m",
                                "gdd(\(slotId)): \(runId)",
                            ])
                    }
                }
            }
            let head = (try await Self.runGitAsync(cwd: ws, args: ["rev-parse", "HEAD"])).stdoutString
                .trimmingCharacters(in: .whitespacesAndNewlines)
            aheadCommits =
                Int(
                    (try await Self.runGitAsync(cwd: ws, args: ["rev-list", "--count", "\(base)..\(head)"]))
                        .stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if aheadCommits > 0 {
                changedFiles = Self.parseNulPaths(
                    (try await Self.runGitAsync(
                        cwd: ws, args: ["diff", "--name-only", "-z", "\(base)..\(head)"]))
                        .stdout)
                let blocked = changedFiles.filter {
                    Security.classifyRepoRelativePath(repoRootResolved: ws.path, rawRelative: $0).kind != .ok
                }
                if !blocked.isEmpty {
                    throw SecurityError.sensitivePathBlocked(
                        "Refusing to fetch branch with sensitive files: \(blocked.joined(separator: ", "))")
                }
                let patchRes = try await Self.runGitAsync(
                    cwd: ws, args: ["diff", "--binary", "\(base)..\(head)"])
                let patchText = String(decoding: patchRes.stdout, as: UTF8.self)
                let scrubbedPatchText = Security.scrubSecrets(patchText)
                let patchHasSecrets = (scrubbedPatchText != patchText)
                let pURL = runArtifactDir.appendingPathComponent("changes.patch")
                if patchHasSecrets {
                    warnings.append(
                        "Outbound patch 'changes.patch' contained secret/credential material; redacted patch saved and git fetch into source repo blocked for manual review."
                    )
                    try GDDPaths.atomicWritePrivate(Data(scrubbedPatchText.utf8), to: pURL)
                    patchPath = pURL.path
                    cleanMergeable = false
                } else {
                    try GDDPaths.atomicWritePrivate(patchRes.stdout, to: pURL)
                    patchPath = pURL.path
                    let refSpec =
                        br.hasPrefix("gemini/slot-")
                        ? "+refs/heads/\(br):refs/heads/\(br)" : "refs/heads/\(br):refs/heads/\(br)"
                    let fetch = try await Self.runGitAsync(
                        cwd: URL(fileURLWithPath: srcRepo), args: ["fetch", ws.path, refSpec])
                    if fetch.exitCode != 0 {
                        warnings.append("git fetch branch warning: \(fetch.stderrString.prefix(160))")
                    }
                    cleanMergeable =
                        (try await Self.runGitAsync(
                            cwd: URL(fileURLWithPath: srcRepo), args: ["apply", "--3way", "--check", pURL.path]))
                        .exitCode == 0
                }
            }
        }
        mutateSlot(slotId, expectedLeaseId: expectedLeaseId) { rec in
            guard rec.status != "idle", rec.status != "releasing",
                rec.runId == nil || rec.runId == runId
            else { return }
            rec.status = "harvested"
        }
        return HarvestReport(
            slotId: slotId, mode: mode, branch: branch, aheadCommits: aheadCommits,
            changedFiles: changedFiles,
            patchPath: patchPath, cleanMergeable: cleanMergeable, outputFiles: outputFiles,
            beacon: beacon,
            primaryMarkdown: primaryMarkdown, warnings: warnings)
    }

    public static func estimateContext(files: [ContextFileSpec], repoDir: String?) -> (
        bytes: Int, isGitRepo: Bool
    ) {
        let fm = FileManager.default
        var total = files.reduce(0) { acc, f in
            guard let valid = try? Security.validateInputFile(f.path), !isBinaryFile(atPath: valid) else {
                return acc
            }
            let sz = ((try? fm.attributesOfItem(atPath: valid))?[.size] as? NSNumber)?.intValue ?? 0
            return acc + sz
        }
        var isGit = false
        if let repoDir, let valid = try? Security.validateMountFolderPath(repoDir) {
            isGit = fm.fileExists(atPath: (valid as NSString).appendingPathComponent(".git"))
            if let en = fm.enumerator(atPath: valid) {
                var sampled = 0
                while let rel = en.nextObject() as? String {
                    if ignoredDirs.contains(rel.split(separator: "/").first.map(String.init) ?? rel) {
                        en.skipDescendants()
                    } else if !ignoredExts.contains((rel as NSString).pathExtension.lowercased()),
                        let sz =
                            (try? fm.attributesOfItem(atPath: (valid as NSString).appendingPathComponent(rel)))?[
                                .size] as? NSNumber
                    {
                        total = total + sz.intValue
                        sampled = sampled + 1
                        if total > 128_000 || sampled > 40 { break }
                    }
                }
            }
        }
        return (total, isGit)
    }

    public static func packSmallContext(
        basePrompt: String, files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil,
        budgetChars: Int = smallPackBudgetChars
    ) async throws -> PackedContext {
        try Security.validateNoNul(basePrompt, label: "prompt")
        if files.isEmpty && (repoDir?.isEmpty ?? true) {
            return PackedContext(
                prompt: Security.scrubSecrets(basePrompt), attachedPaths: [], truncated: false,
                omittedFiles: [],
                totalChars: basePrompt.count, warning: nil)
        }
        var sections: [String] = []
        var attached: [String] = []
        var omitted: [String] = []
        var used = 0
        for item in files {
            let valid = try Security.validateInputFile(item.path)
            let name = try Self.resolveInputFileName(item, validatedPath: valid)
            let data = try Data(contentsOf: URL(fileURLWithPath: valid))
            if data.prefix(4096).contains(0) { throw SecurityError.binaryFileRejected(name) }
            let text = Security.scrubSecrets(
                Self.sliceLines(
                    String(decoding: data.prefix(1_048_576), as: UTF8.self), startLine: item.startLine,
                    endLine: item.endLine))
            let rem = budgetChars - used
            if rem > 200 {
                if text.count > rem { omitted.append("\(name) (truncated)") }
                let sec =
                    "### File: \(name)\n````text\n\(text.count > rem ? String(text.prefix(rem)) + "\n...[truncated]..." : text)\n````"
                sections = sections + [sec]
                used = used + sec.count
                attached = attached + [valid]
            } else {
                omitted.append(name)
            }
        }
        if let repoDir, !repoDir.isEmpty,
            let (safeSpec, scrubbedDiff) = try await fetchValidatedDiff(
                repoPath: try Security.validateMountFolderPath(repoDir), rawDiff: diff)
        {
            let diffCap = min(40_000, max(500, budgetChars - used))
            let safeSlice = ExecutionPipeline.utf8BoundarySafePrefix(
                of: Data(scrubbedDiff.utf8), maxBytes: diffCap)
            let safeDiff = String(decoding: safeSlice, as: UTF8.self)
            let sec = "### Git Diff (\(safeSpec))\n````diff\n\(safeDiff)\n````"
            sections.append(sec)
            used += sec.count
        }
        let warn =
            omitted.isEmpty
            ? nil
            : "Context budget reached; omitted/truncated: \(omitted.joined(separator: ", ")). Pass slot_mode='git'/'pack' for zero-truncation full read."
        let merged =
            sections.isEmpty
            ? Security.scrubSecrets(basePrompt)
            : Security.scrubSecrets(
                "\(basePrompt)\n\n---\nLocal context (read-only):\n\n\(sections.joined(separator: "\n\n"))")
        return PackedContext(
            prompt: merged, attachedPaths: attached, truncated: !omitted.isEmpty, omittedFiles: omitted,
            totalChars: used, warning: warn)
    }

    private static func fetchValidatedDiff(repoPath: String?, rawDiff: String?) async throws -> (
        spec: String, scrubbed: String
    )? {
        guard let repoPath, !repoPath.isEmpty,
            let trimmed = rawDiff?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty,
            FileManager.default.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git"))
        else { return nil }
        let safeSpec = try Security.validateDiffSpec(trimmed)
        let res = try await runGitAsync(
            cwd: URL(fileURLWithPath: repoPath), args: gitDiffArguments(for: safeSpec), timeout: 20,
            maxStdoutBytes: 512 * 1024)
        return res.stdoutString.isEmpty ? nil : (safeSpec, Security.scrubSecrets(res.stdoutString))
    }

    private static func sliceLines(_ text: String, startLine: Int?, endLine: Int?) -> String {
        guard startLine != nil || endLine != nil else { return text }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(
            String.init)
        let s = max(1, startLine ?? 1)
        let e = min(lines.count, endLine ?? lines.count)
        return (s <= e && !lines.isEmpty) ? lines[(s - 1)..<e].joined(separator: "\n") : ""
    }

    internal static func gitDiffArguments(for validatedSpec: String) -> [String] {
        ["staged", "cached"].contains(validatedSpec)
            ? ["diff", "--cached", "--no-color", "--"]
            : (["working", "true"].contains(validatedSpec)
                ? ["diff", "--no-color", "--"] : ["diff", "--no-color", validatedSpec, "--"])
    }

    private static func harvestDirectorySafely(
        rootOutDir: URL, currentRelDir: String, copiedRoot: URL, outputFiles: inout [String],
        primaryMarkdown: inout String?, warnings: inout [String]
    ) {
        let dirURL =
            currentRelDir.isEmpty
            ? rootOutDir : rootOutDir.appendingPathComponent(currentRelDir, isDirectory: true)
        for item
            in ((try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil))
            ?? [])
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        {
            let rel =
                currentRelDir.isEmpty
                ? item.lastPathComponent : "\(currentRelDir)/\(item.lastPathComponent)"
            guard
                Security.classifyRepoRelativePath(repoRootResolved: rootOutDir.path, rawRelative: rel).kind
                    == .ok
            else {
                warnings.append("Skipped unsafe/sensitive output '\(rel)'.")
                continue
            }
            var st = Darwin.stat()
            guard Darwin.lstat(item.path, &st) == 0 else { continue }
            let ftype = st.st_mode & S_IFMT
            if ftype == S_IFLNK {
                warnings.append("Skipped symlink output '\(rel)'.")
            } else if ftype == S_IFDIR {
                harvestDirectorySafely(
                    rootOutDir: rootOutDir, currentRelDir: rel, copiedRoot: copiedRoot,
                    outputFiles: &outputFiles,
                    primaryMarkdown: &primaryMarkdown, warnings: &warnings)
            } else if ftype == S_IFREG {
                let dst = copiedRoot.appendingPathComponent(rel)
                try? FileManager.default.createDirectory(
                    at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dst)
                do {
                    try FileManager.default.copyItem(at: item, to: dst)
                    outputFiles.append(dst.path)
                    if primaryMarkdown == nil, ["md", "txt"].contains(item.pathExtension.lowercased()),
                        let txt = try? String(contentsOf: dst, encoding: .utf8),
                        !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        primaryMarkdown = Security.scrubSecrets(txt)
                    }
                } catch { warnings.append("Failed to copy output '\(rel)': \(error.localizedDescription)") }
            }
        }
    }

    internal static func buildFileBusBrief(
        brief: String, mode: String, runNonce: String, workDirName: String, stagedInputs: [String] = [],
        warnings: [String] = []
    ) -> String {
        let inputsLine =
            stagedInputs.isEmpty
            ? ""
            : "\n- **Staged Context Files (`inputs/`)**: \(stagedInputs.map { "`\($0)`" }.joined(separator: ", "))"
        let warnLine =
            warnings.isEmpty
            ? ""
            : "\n\n> **Workspace Notice**: \(warnings.map(Security.scrubSecrets).joined(separator: " | "))"
        let lines = [
            "# GDD v\(Tools.version) Slot Task Brief",
            "",
            "- **Mode**: `\(mode)`",
            "- **Run Nonce**: `\(runNonce)`",
            "- **Working Directory**: `\(workDirName)`",
            "- **Outputs Directory**: `outputs/`\(inputsLine)\(warnLine)",
            "",
            "## Task Instructions",
            Security.scrubSecrets(brief),
            "",
            "## Required Completion Contract (File Bus)",
            "1. Write all final prose reports, HTML prototypes, or review JSON directly into `outputs/` "
                + "(e.g. `outputs/REPORT.md`, `outputs/index.html`, or `outputs/REVIEW.json`). "
                + "For `git` mode, apply code edits directly inside `workspace/`.",
            "2. **Local Commands Zero-Network Default (本地命令免联网审批契约)**: "
                + "When running purely local build, test, format, git, or file-inspection commands inside this "
                + "already-authorized slot, keep the command tool's network parameter `RequiresNetworkAccess` "
                + "set to `false` (auto-approved without prompting), and set `RequiresNetworkAccess` to `true` "
                + "ONLY when external internet access is genuinely required.",
            "3. **Staged Checkpointing (< 20 min / 阶段落盘契约)**: For long-running tasks, save completed "
                + "milestones incrementally into `outputs/` or `workspace/` as you go, and complete staged disk "
                + "writes within **20 分钟** (20 minutes) so progress is never lost near the 30-minute (30 分钟) "
                + "turn timeout.",
            "4. As your **final step**, write `STATUS.json` in the slot root with this exact `run_nonce`:",
            "```json",
            "{",
            "  \"schema\": \"gdd-slot-pack/v1\",",
            "  \"run_nonce\": \"\(runNonce)\",",
            "  \"status\": \"done\",",
            "  \"summary\": \"Brief 1-2 sentence summary of completed work\",",
            "  \"outputs\": [\"outputs/...\"]",
            "}",
            "```",
        ]
        return lines.joined(separator: "\n")
    }

    internal static func runGitAsync(
        cwd: URL, args: [String], timeout: TimeInterval = 60, maxStdoutBytes: Int = 16 * 1024 * 1024
    ) async throws -> SubprocessResult {
        try await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: [
                "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c",
                "protocol.file.allow=always", "-c", "core.quotepath=false",
            ] + args, currentDirectory: cwd,
            environment: [
                "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "GIT_TERMINAL_PROMPT": "0",
                "GIT_LITERAL_PATHSPECS": "1", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
            ], timeoutSeconds: timeout, maxStdoutBytes: maxStdoutBytes)
    }

    private func parsePorcelainPaths(_ data: Data) -> [String] {
        var out: [String] = []
        var i = 0
        let tokens = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        while i < tokens.count {
            if tokens[i].count >= 4 {
                out.append(String(tokens[i].dropFirst(3)))
                if tokens[i].prefix(2).contains("R") || tokens[i].prefix(2).contains("C"),
                    i + 1 < tokens.count
                {
                    (i, out) = (i + 1, out + [tokens[i + 1]])
                }
            }
            i += 1
        }
        return out
    }

    public static func inode(of path: String) -> UInt64? {
        var st = Darwin.stat()
        return (Darwin.lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR) ? st.st_ino : nil
    }
    @discardableResult
    public static func cleanChildrenPreservingRoot(_ dir: URL) throws -> UInt64? {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            if !Security.isSymlink(item.path) {
                _ = try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
            }
            if (try? fm.removeItem(at: item)) == nil {
                makeWritableTreeNoSymlinks(at: item)
                try fm.removeItem(at: item)
            }
        }
        return inode(of: dir.path)
    }

    private static func makeWritableTreeNoSymlinks(at url: URL) {
        var st = Darwin.stat()
        guard Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK else { return }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            _ = Darwin.chmod(url.path, 0o700)
            ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))
                ?? []).forEach {
                    makeWritableTreeNoSymlinks(at: $0)
                }
        } else {
            _ = Darwin.chmod(url.path, 0o600)
        }
    }
}
