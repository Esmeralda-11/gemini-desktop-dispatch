import Darwin
import Foundation
import os

public struct ContextFileSpec: Codable, Sendable, Equatable {
    public var path: String
    public var startLine: Int? = nil
    public var endLine: Int? = nil
    public var asName: String? = nil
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
    public var schema: String? = nil
    public var runNonce: String? = nil
    public var status: String? = nil
    public var summary: String? = nil
    public var outputs: [String]? = nil
    public var blockingIssues: [String]? = nil

    enum CodingKeys: String, CodingKey {
        case schema, status, summary, outputs
        case runNonce = "run_nonce"
        case blockingIssues = "blocking_issues"
    }

    public static func normalizeNonce(_ raw: String?) -> String {
        raw?.lowerTrimmed ?? ""
    }

    public static func matchesNormalizedNonce(_ expected: String?, candidate: String?) -> Bool {
        let lhs = normalizeNonce(expected)
        let rhs = normalizeNonce(candidate)
        return !lhs.isEmpty && !rhs.isEmpty && lhs == rhs
    }
}

extension StatusBeacon {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(String.self, forKey: .schema)
        runNonce = try c.decodeIfPresent(String.self, forKey: .runNonce)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        let rawStatus = (try c.decodeIfPresent(String.self, forKey: .status))?
            .lowerTrimmed
        status = (rawStatus == "completed") ? "done" : rawStatus
        outputs = try c.decodeIfPresent([String].self, forKey: .outputs)
        blockingIssues = try c.decodeIfPresent([String].self, forKey: .blockingIssues)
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
                "changed_files": .strings(changedFiles),
                "output_files": .strings(outputFiles),
                "warnings": .strings(warnings),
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
        let url = slotPath.fileURL.appendingPathComponent("STATUS.json")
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
        let outDir = slotPath.dirURL.appendingPathComponent("outputs", isDirectory: true)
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
            let slotURL = slotPath.dirURL
            let ws = slotURL.appendingPathComponent("workspace", isDirectory: true)
            guard Self.isValidIsolatedGitWorktreeRoot(ws, expectedParent: slotURL) else {
                throw SecurityError.symlinkRejected(
                    "Slot git workspace '\(ws.path)' failed isolated real-directory integrity check.")
            }
            func gitWS(_ args: [String]) async throws -> SubprocessResult {
                try await Self.runGitAsync(cwd: ws, args: args, strictIsolatedSlot: true)
            }
            let st = try await gitWS(["status", "--porcelain=v1", "-z", "-uall"])
            if st.exitCode == 0 {
                var safePaths: [String] = []
                var blockedStagingPaths: [String] = []
                for p in parsePorcelainPaths(st.stdout) {
                    let (norm, kind) = Security.classifyRepoRelativePath(
                        repoRootResolved: ws.path, rawRelative: p)
                    if kind == .ok, let norm {
                        safePaths.append(norm)
                    } else {
                        let candidate = norm ?? p.trimmed
                        if !candidate.isEmpty && !candidate.contains("\0") {
                            blockedStagingPaths.append(candidate)
                        }
                        warnings.append("Blocked unsafe/sensitive path from harvest: '\(p)'.")
                    }
                }
                if !blockedStagingPaths.isEmpty {
                    _ = try await gitWS(["reset", "-q", "HEAD", "--"] + blockedStagingPaths)
                }
                if !safePaths.isEmpty {
                    _ = try await gitWS(["add", "-A", "--"] + safePaths)
                }
                if (try await gitWS(["diff", "--cached", "--quiet", "--no-ext-diff", "--no-textconv"])).exitCode == 1 {
                    let preStagedBlocked = Self.parseNulPaths(
                        (try await gitWS([
                            "diff", "--cached", "--name-only", "-z", "--no-ext-diff", "--no-textconv",
                        ])).stdout
                    ).filter {
                        Security.classifyRepoRelativePath(repoRootResolved: ws.path, rawRelative: $0).kind != .ok
                    }
                    if !preStagedBlocked.isEmpty {
                        _ = try await gitWS(["reset", "-q", "HEAD", "--"] + preStagedBlocked)
                    }
                    if (try await gitWS(["diff", "--cached", "--quiet", "--no-ext-diff", "--no-textconv"])).exitCode
                        == 1
                    {
                        _ = try await gitWS([
                            "-c", "user.name=gdd", "-c", "user.email=gdd@local", "commit", "--no-gpg-sign", "-m",
                            "gdd(\(slotId)): \(runId)",
                        ])
                    }
                }
            }
            let head = (try await gitWS(["rev-parse", "HEAD"])).stdoutString.trimmed
            aheadCommits = Int((try await gitWS(["rev-list", "--count", "\(base)..\(head)"])).stdoutString.trimmed) ?? 0
            if aheadCommits > 0 {
                let diffOut = (try await gitWS([
                    "diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", "\(base)..\(head)",
                ])).stdout
                changedFiles = Self.parseNulPaths(diffOut)
                let blocked = changedFiles.filter {
                    Security.classifyRepoRelativePath(repoRootResolved: ws.path, rawRelative: $0).kind != .ok
                }
                if !blocked.isEmpty {
                    throw SecurityError.sensitivePathBlocked(
                        "Refusing to fetch branch with sensitive files: \(blocked.joined(separator: ", "))")
                }
                let patchRes = try await gitWS([
                    "diff", "--binary", "--no-ext-diff", "--no-textconv", "\(base)..\(head)",
                ])
                let patchText = String(decoding: patchRes.stdout, as: UTF8.self)
                let scrubbedPatchText = Security.scrubSecrets(patchText)
                let pURL = runArtifactDir.appendingPathComponent("changes.patch")
                patchPath = pURL.path
                if scrubbedPatchText != patchText {
                    warnings.append(
                        "Outbound patch 'changes.patch' contained secret/credential material; "
                            + "redacted patch saved and git fetch into source repo blocked for manual review.")
                    try GDDPaths.atomicWritePrivate(Data(scrubbedPatchText.utf8), to: pURL)
                    cleanMergeable = false
                } else {
                    try GDDPaths.atomicWritePrivate(patchRes.stdout, to: pURL)
                    let refSpec =
                        br.hasPrefix("gemini/slot-")
                        ? "+refs/heads/\(br):refs/heads/\(br)" : "refs/heads/\(br):refs/heads/\(br)"
                    let srcURL = srcRepo.fileURL
                    let fetch = try await Self.runGitAsync(
                        cwd: srcURL, args: ["fetch", ws.path, refSpec], allowFileProtocol: true)
                    if fetch.exitCode != 0 {
                        warnings.append("git fetch branch warning: \(fetch.stderrString.prefix(160))")
                    }
                    cleanMergeable =
                        (try await Self.runGitAsync(cwd: srcURL, args: ["apply", "--3way", "--check", pURL.path]))
                        .exitCode == 0
                }
            }
        }
        var harvestedLeaseId: String?
        mutateSlot(slotId, expectedLeaseId: expectedLeaseId) { rec in
            guard rec.status != "idle", rec.status != "releasing", rec.status != "quarantined",
                rec.runId == nil || rec.runId == runId
            else { return }
            rec.status = "harvested"
            harvestedLeaseId = rec.leaseId
        }
        if let harvestedLeaseId {
            renewSlotLease(
                slotId: slotId, expectedLeaseId: harvestedLeaseId,
                ttlSec: max(600, Self.defaultTTLSeconds))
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
            let data = try Data(contentsOf: valid.fileURL)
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
            let trimmed = rawDiff?.trimmed,
            !trimmed.isEmpty,
            FileManager.default.fileExists(atPath: (repoPath as NSString).appendingPathComponent(".git"))
        else { return nil }
        let safeSpec = try Security.validateDiffSpec(trimmed)
        let res = try await runGitAsync(
            cwd: repoPath.fileURL, args: gitDiffArguments(for: safeSpec), timeout: 20,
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
            ? ["diff", "--cached", "--no-color", "--no-ext-diff", "--no-textconv", "--"]
            : (["working", "true"].contains(validatedSpec)
                ? ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--"]
                : ["diff", "--no-color", "--no-ext-diff", "--no-textconv", validatedSpec, "--"])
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
                        !txt.trimmed.isEmpty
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

    private static let safeIsolatedGitConfigKeysBySection: [String: Set<String>] = [
        "core": [
            "repositoryformatversion", "filemode", "bare", "logallrefupdates",
            "ignorecase", "precomposeunicode", "symlinks", "autocrlf", "eol",
            "safecrlf", "quotepath",
        ],
        "remote": ["url", "fetch", "tagopt"],
        "branch": ["remote", "merge", "vscode-merge-base"],
        "user": ["name", "email"],
    ]

    internal static func readRegularFileNoFollow(_ path: String, maxBytes: Int = 512 * 1024) throws -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            if errno == ELOOP { throw SecurityError.symlinkRejected(path) }
            throw SecurityError.invalidPath("Cannot safely open '\(path)' (errno=\(errno)).")
        }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SecurityError.invalidPath("Git config path is not a regular file: \(path)")
        }
        guard st.st_size <= Int64(maxBytes) else {
            throw SecurityError.invalidPath("Git config exceeds safety size cap: \(path)")
        }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while out.count <= maxBytes {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                out.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw SecurityError.invalidPath("Failed reading '\(path)' (errno=\(errno)).")
            }
        }
        return out
    }

    private static func parseStrictGitConfigSectionHeader(
        _ line: String
    ) -> (section: String, hasTrailingNonComment: Bool)? {
        guard line.hasPrefix("[") else { return nil }
        var idx = line.index(after: line.startIndex)
        let end = line.endIndex
        let secStart = idx
        while idx < end, !line[idx].isWhitespace, line[idx] != "]", line[idx] != "\"" {
            idx = line.index(after: idx)
        }
        let section = String(line[secStart..<idx]).lowercased()
        guard !section.isEmpty, idx < end else { return nil }
        if line[idx].isWhitespace {
            while idx < end, line[idx].isWhitespace { idx = line.index(after: idx) }
            guard idx < end, line[idx] == "\"" else { return nil }
            idx = line.index(after: idx)
            var escaped = false
            var closedQuote = false
            while idx < end {
                let ch = line[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    closedQuote = true
                    idx = line.index(after: idx)
                    break
                }
                idx = line.index(after: idx)
            }
            guard closedQuote, idx < end, line[idx] == "]" else { return nil }
        } else {
            guard line[idx] == "]" else { return nil }
        }
        let trailing = String(line[line.index(after: idx)...]).trimmed
        let hasTrailing = !trailing.isEmpty && !trailing.hasPrefix("#") && !trailing.hasPrefix(";")
        return (section, hasTrailing)
    }

    private static func collectDynamicGitOverridesFromNullList(_ stdout: String) -> [String] {
        var seen: Set<String> = []
        var overrides: [String] = []
        let filterValueKeys: Set<String> = ["clean", "smudge", "process"]
        let diffValueKeys: Set<String> = ["textconv", "command", "external"]
        for rawEntry in stdout.split(separator: "\0", omittingEmptySubsequences: true) {
            let entry = String(rawEntry)
            let key = entry.firstIndex(of: "\n").map { String(entry[..<$0]) } ?? entry
            guard !key.isEmpty, !key.contains("=") else { continue }
            let lower = key.lowercased()
            let overrideVal: String?
            if lower == "core.gitproxy" {
                overrideVal = ""
            } else if lower.hasPrefix("filter.") {
                let leaf = lower.split(separator: ".").last.map(String.init) ?? ""
                overrideVal = filterValueKeys.contains(leaf) ? "" : (leaf == "required" ? "false" : nil)
            } else if lower.hasPrefix("diff.") {
                let leaf = lower.split(separator: ".").last.map(String.init) ?? ""
                overrideVal = diffValueKeys.contains(leaf) ? "" : nil
            } else if lower.hasPrefix("merge.") {
                let leaf = lower.split(separator: ".").last.map(String.init) ?? ""
                overrideVal = (leaf == "driver") ? "" : nil
            } else if lower.hasPrefix("remote.") {
                let leaf = lower.split(separator: ".").last.map(String.init) ?? ""
                overrideVal = (leaf == "uploadpack" || leaf == "receivepack") ? "" : nil
            } else {
                overrideVal = nil
            }
            if let overrideVal, seen.insert(key).inserted {
                overrides += ["-c", "\(key)=\(overrideVal)"]
            }
        }
        return overrides
    }

    private static let isolatedGitEnvironment: [String: String] = [
        "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin",
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_LITERAL_PATHSPECS": "1",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
    ]

    internal static func inspectGitConfigSafety(
        repoRoot: URL, strictIsolatedSlot: Bool
    ) async throws -> [String] {
        let dotGit = repoRoot.appendingPathComponent(".git")
        var gitSt = Darwin.stat()
        guard Darwin.lstat(dotGit.path, &gitSt) == 0 else { return [] }
        let gitMode = gitSt.st_mode & S_IFMT
        if gitMode == S_IFLNK { throw SecurityError.symlinkRejected(dotGit.path) }
        let configPath: String
        if gitMode == S_IFDIR {
            if strictIsolatedSlot {
                for forbidden in ["commondir", "config.worktree", "gitdir"] {
                    var metaSt = Darwin.stat()
                    let metaPath = dotGit.appendingPathComponent(forbidden).path
                    if Darwin.lstat(metaPath, &metaSt) == 0 || errno != ENOENT {
                        throw SecurityError.invalidPath(
                            "Forbidden git worktree metadata '\(forbidden)' rejected in isolated slot.")
                    }
                }
            }
            configPath = dotGit.appendingPathComponent("config").path
        } else if gitMode == S_IFREG && !strictIsolatedSlot {
            guard let ptrData = try readRegularFileNoFollow(dotGit.path, maxBytes: 4096),
                let ptrLine = String(data: ptrData, encoding: .utf8)?.trimmed,
                ptrLine.lowercased().hasPrefix("gitdir:")
            else { return [] }
            let rawTarget = String(ptrLine.dropFirst("gitdir:".count)).trimmed
            let gitDirURL =
                rawTarget.hasPrefix("/")
                ? rawTarget.dirURL : repoRoot.appendingPathComponent(rawTarget, isDirectory: true)
            let commonPathFile = gitDirURL.appendingPathComponent("commondir").path
            if let commonData = try readRegularFileNoFollow(commonPathFile, maxBytes: 4096),
                let relCommon = String(data: commonData, encoding: .utf8)?.trimmed, !relCommon.isEmpty
            {
                let commonURL =
                    relCommon.hasPrefix("/")
                    ? relCommon.dirURL : gitDirURL.appendingPathComponent(relCommon, isDirectory: true)
                configPath = commonURL.appendingPathComponent("config").path
            } else {
                configPath = gitDirURL.appendingPathComponent("config").path
            }
        } else if strictIsolatedSlot {
            throw SecurityError.symlinkRejected("Isolated slot .git is not a real directory.")
        } else {
            return []
        }
        let rawConfigData = try readRegularFileNoFollow(configPath)
        if !strictIsolatedSlot {
            let repoArgs =
                hardenedGitBaseArguments(allowFileProtocol: false)
                + ["-C", repoRoot.path, "config", "--local", "-z", "--includes", "--list"]
            if let repoProbe = try? await SubprocessRunner.run(
                executable: "/usr/bin/git", arguments: repoArgs, currentDirectory: repoRoot,
                environment: isolatedGitEnvironment, timeoutSeconds: 5.0),
                repoProbe.exitCode == 0
            {
                return collectDynamicGitOverridesFromNullList(
                    String(decoding: repoProbe.stdout, as: UTF8.self))
            }
            if rawConfigData != nil {
                let fileArgs =
                    ["--no-pager", "config", "-z", "--includes", "--file", configPath, "--list"]
                if let fileProbe = try? await SubprocessRunner.run(
                    executable: "/usr/bin/git", arguments: fileArgs, currentDirectory: repoRoot,
                    environment: isolatedGitEnvironment, timeoutSeconds: 5.0),
                    fileProbe.exitCode == 0
                {
                    return collectDynamicGitOverridesFromNullList(
                        String(decoding: fileProbe.stdout, as: UTF8.self))
                }
            }
            return []
        }
        guard let data = rawConfigData else { return [] }
        guard let content = String(data: data, encoding: .utf8) else {
            throw SecurityError.invalidPath("Isolated slot .git/config is not valid UTF-8.")
        }
        var currentSection = ""
        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmed
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasSuffix("\\") {
                throw SecurityError.invalidPath(
                    "Line continuation rejected in isolated slot .git/config.")
            }
            if line.hasPrefix("[") {
                guard let parsed = parseStrictGitConfigSectionHeader(line),
                    !parsed.hasTrailingNonComment
                else {
                    throw SecurityError.invalidPath(
                        "Malformed or compound git config section header rejected in isolated slot.")
                }
                currentSection = parsed.section
                guard Self.safeIsolatedGitConfigKeysBySection[currentSection] != nil else {
                    throw SecurityError.invalidPath(
                        "Unsafe git config section '[\(currentSection)]' rejected in isolated slot.")
                }
                continue
            }
            let key = (line.firstIndex(of: "=").map { String(line[..<$0]) } ?? line).lowerTrimmed
            guard let allowedKeys = Self.safeIsolatedGitConfigKeysBySection[currentSection],
                allowedKeys.contains(key)
            else {
                throw SecurityError.invalidPath(
                    "Unsafe git config entry '\(currentSection).\(key)' rejected in isolated slot.")
            }
        }
        return []
    }

    internal static func hardenedGitBaseArguments(allowFileProtocol: Bool) -> [String] {
        [
            "--no-pager", "--no-optional-locks",
            "-c", "core.hooksPath=/dev/null",
            "-c", "core.fsmonitor=false",
            "-c", "core.quotepath=false",
            "-c", "core.pager=/bin/cat",
            "-c", "core.sshCommand=/usr/bin/false",
            "-c", "commit.gpgsign=false",
            "-c", "tag.gpgSign=false",
            "-c", "gpg.program=/usr/bin/false",
            "-c", "gpg.ssh.program=/usr/bin/false",
            "-c", "gpg.x509.program=/usr/bin/false",
            "-c", "diff.external=",
            "-c", "credential.helper=",
            "-c", "protocol.file.allow=\(allowFileProtocol ? "always" : "never")",
        ]
    }

    internal static func runGitAsync(
        cwd: URL, args: [String], timeout: TimeInterval = 60, maxStdoutBytes: Int = 16 * 1024 * 1024,
        allowFileProtocol: Bool = false, strictIsolatedSlot: Bool = false
    ) async throws -> SubprocessResult {
        let dynamicOverrides = try await inspectGitConfigSafety(
            repoRoot: cwd, strictIsolatedSlot: strictIsolatedSlot)
        var env = isolatedGitEnvironment
        if strictIsolatedSlot {
            env["GIT_COMMON_DIR"] = cwd.appendingPathComponent(".git", isDirectory: true).path
        }
        return try await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: hardenedGitBaseArguments(allowFileProtocol: allowFileProtocol)
                + dynamicOverrides + args,
            currentDirectory: cwd,
            environment: env, timeoutSeconds: timeout, maxStdoutBytes: maxStdoutBytes)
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
