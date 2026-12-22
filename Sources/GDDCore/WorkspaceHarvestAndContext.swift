import Darwin
import Foundation
import os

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
    public var prompt: String
    public var attachedPaths: [String]
    public var truncated: Bool
    public var omittedFiles: [String]
    public var totalChars: Int
    public var warning: String?
}

public struct StatusBeacon: Codable, Sendable, Equatable {
    public var schema: String?
    public var runNonce: String?
    public var status: String?
    public var summary: String?
    public var outputs: [String]?
    public var blockingIssues: [String]?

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
    public var slotId: String
    public var mode: String
    public var branch: String?
    public var aheadCommits: Int
    public var changedFiles: [String]
    public var patchPath: String?
    public var cleanMergeable: Bool?
    public var outputFiles: [String]
    public var beacon: StatusBeacon?
    public var primaryMarkdown: String?
    public var warnings: [String]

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

internal final class WatchSettleBox: Sendable {
    struct State: @unchecked Sendable {
        var settled = false
        var sources: [DispatchSourceFileSystemObject] = []
        var onCancel: (@Sendable () -> Void)?
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func settle(_ timer: DispatchSourceTimer, _ resume: () -> Void) {
        guard
            let srcs = state.withLock({ s -> [DispatchSourceFileSystemObject]? in
                guard !s.settled else { return nil }
                let existing = s.sources
                s.settled = true
                s.sources = []
                s.onCancel = nil
                return existing
            })
        else { return }
        timer.cancel()
        srcs.forEach { $0.cancel() }
        resume()
    }
}

extension WorkspaceEngine {
    public func readValidBeacon(slotPath: String, expectedNonce: String) -> StatusBeacon? {
        let url = URL(fileURLWithPath: slotPath).appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
            let beacon = try? JSONDecoder().decode(StatusBeacon.self, from: data),
            StatusBeacon.matchesNormalizedNonce(expectedNonce, candidate: beacon.runNonce)
        else { return nil }
        return beacon
    }

    internal static func isTerminalOrAttentionBeacon(_ beacon: StatusBeacon) -> Bool {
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
                box.state.withLock { state in
                    state.sources = allSources
                    state.onCancel = { finish() }
                }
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

    internal static func parseNulPaths(_ data: Data) -> [String] {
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
                        "Outbound patch 'changes.patch' contained secret/credential material; "
                            + "redacted patch saved and git fetch into source repo blocked for manual review."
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
                let body = text.count > rem ? String(text.prefix(rem)) + "\n...[truncated]..." : text
                let sec = "### File: \(name)\n````text\n\(body)\n````"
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
            : "Context budget reached; omitted/truncated: \(omitted.joined(separator: ", ")). "
                + "Pass slot_mode='git'/'pack' for zero-truncation full read."
        let merged =
            sections.isEmpty
            ? Security.scrubSecrets(basePrompt)
            : Security.scrubSecrets(
                "\(basePrompt)\n\n---\nLocal context (read-only):\n\n\(sections.joined(separator: "\n\n"))")
        return PackedContext(
            prompt: merged, attachedPaths: attached, truncated: !omitted.isEmpty, omittedFiles: omitted,
            totalChars: used, warning: warn)
    }

    internal static func fetchValidatedDiff(repoPath: String?, rawDiff: String?) async throws -> (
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

    internal static func sliceLines(_ text: String, startLine: Int?, endLine: Int?) -> String {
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

    internal static func harvestDirectorySafely(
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
        let formattedInputs = stagedInputs.map { "`\($0)`" }.joined(separator: ", ")
        let inputsLine =
            stagedInputs.isEmpty
            ? ""
            : "\n- **Staged Context Files (`inputs/`)**: \(formattedInputs)"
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

    internal func parsePorcelainPaths(_ data: Data) -> [String] {
        var out: [String] = []
        var i = 0
        let tokens = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        while i < tokens.count {
            if tokens[i].count >= 4 {
                out.append(String(tokens[i].dropFirst(3)))
                if tokens[i].prefix(2).contains("R") || tokens[i].prefix(2).contains("C"),
                    i + 1 < tokens.count
                {
                    i += 1
                    out.append(tokens[i])
                }
            }
            i += 1
        }
        return out
    }
}
