import Darwin
import Foundation

/// Input specification for an explicit reference file attached to a prompt.
public struct ContextFileInput: Codable, Sendable, Equatable {
    public var path: String
    public var startLine: Int?
    public var endLine: Int?

    public init(path: String, startLine: Int? = nil, endLine: Int? = nil) {
        self.path = path
        self.startLine = startLine
        self.endLine = endLine
    }
}

/// Summary metadata produced when packing a repository context.
public struct RepoSummary: Codable, Sendable, Equatable {
    public var repoDir: String
    public var isGitRepo: Bool
    public var branch: String?
    public var head: String?
    public var gitDiffMode: String?
    public var gitDiffIncluded: Bool
    public var gitDiffTruncated: Bool
    public var skippedSensitiveDiffCount: Int
    public var packedFilesCount: Int
    public var totalMatchedFiles: Int
    public var skippedSensitiveCount: Int
    public var skippedBinaryCount: Int
    public var truncated: Bool
    public var totalContextChars: Int
    public var warning: String?
}

/// Output of `ContextPacker.pack(...)`.
public struct PackResult: Sendable, Equatable {
    public var prompt: String
    public var attachedPaths: [String]
    public var repoSummary: RepoSummary?

    public init(prompt: String, attachedPaths: [String], repoSummary: RepoSummary? = nil) {
        self.prompt = prompt
        self.attachedPaths = attachedPaths
        self.repoSummary = repoSummary
    }
}

public enum ContextPackerError: Error, LocalizedError, Sendable, Equatable {
    case invalidLineRange(String)
    case invalidGitDiffArg(String)
    case gitRequired(String)
    case notAGitRepo(String)
    case gitCommandFailed(String)
    case invalidRepoDirectory(String)

    public var errorDescription: String? {
        switch self {
        case .invalidLineRange(let msg),
             .invalidGitDiffArg(let msg),
             .gitRequired(let msg),
             .notAGitRepo(let msg),
             .gitCommandFailed(let msg),
             .invalidRepoDirectory(let msg):
            return msg
        }
    }
}

/// ReDoS-safe glob matcher running in strictly linear O(P * T) DP time per pattern.
public enum GlobMatcher {
    private enum Token {
        case literal(Character)
        case anyNonSlash
        case starNonSlash
        case doubleStar
        case doubleStarSlash
        case slashDoubleStarEnd
        case charClass(negated: Bool, ranges: [ClosedRange<Character>], singles: Set<Character>)
    }

    public static func matches(path relPosix: String, globs: [String]) -> Bool {
        let cleanedGlobs = globs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if cleanedGlobs.isEmpty {
            return true
        }
        let basename = (relPosix as NSString).lastPathComponent
        for raw in cleanedGlobs {
            if matchSingle(rawPattern: raw, relPosix: relPosix, basename: basename) {
                return true
            }
        }
        return false
    }

    private static func matchSingle(rawPattern: String, relPosix: String, basename: String) -> Bool {
        var pat = rawPattern
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !pat.isEmpty else { return false }

        // Collapse duplicate slashes, stars (*** -> **), and repeated **/ to keep patterns canonical.
        while pat.contains("//") {
            pat = pat.replacingOccurrences(of: "//", with: "/")
        }
        if pat == "/" || pat == "./" || pat == "." {
            return true
        }

        let anchored = pat.hasPrefix("/") || pat.hasPrefix("./")
        while pat.hasPrefix("./") || pat.hasPrefix("/") {
            if pat.hasPrefix("./") {
                pat = String(pat.dropFirst(2))
            } else {
                pat = String(pat.dropFirst())
            }
        }
        if pat.isEmpty { return true }

        if pat.hasSuffix("/") && !pat.contains(where: { "*?[".contains($0) }) {
            return relPosix.hasPrefix(pat)
        }

        let normalized = normalizeGlobStars(pat)
        let tokens = tokenize(normalized)

        if anchored || normalized.contains("/") {
            return matchTokens(tokens, against: relPosix)
        }
        return matchTokens(tokens, against: relPosix) || matchTokens(tokens, against: basename)
    }

    private static func normalizeGlobStars(_ pat: String) -> String {
        // Collapse `***...` -> `**`
        var out = ""
        var starRun = 0
        for ch in pat {
            if ch == "*" {
                starRun += 1
                if starRun <= 2 {
                    out.append(ch)
                }
            } else {
                starRun = 0
                out.append(ch)
            }
        }
        // Collapse repeated `**/**/` -> `**/`
        while let range = out.range(of: "**/**/") {
            if range.lowerBound == out.startIndex || out[out.index(before: range.lowerBound)] == "/" {
                out.replaceSubrange(range, with: "**/")
            } else {
                break
            }
        }
        return out
    }

    private static func tokenize(_ pattern: String) -> [Token] {
        let chars = Array(pattern)
        let n = chars.count
        var i = 0
        var tokens: [Token] = []

        while i < n {
            if i + 3 == n, chars[i] == "/", chars[i + 1] == "*", chars[i + 2] == "*" {
                tokens.append(.slashDoubleStarEnd)
                i += 3
                break
            }
            if i + 2 < n, chars[i] == "*", chars[i + 1] == "*", chars[i + 2] == "/",
               (i == 0 || chars[i - 1] == "/") {
                if i + 3 == n {
                    tokens.append(.doubleStar)
                } else {
                    tokens.append(.doubleStarSlash)
                }
                i += 3
                continue
            }
            if i + 1 < n, chars[i] == "*", chars[i + 1] == "*" {
                tokens.append(.doubleStar)
                i += 2
                continue
            }
            let ch = chars[i]
            if ch == "/", i == n - 1 {
                tokens.append(.literal("/"))
                tokens.append(.doubleStar)
                i += 1
            } else if ch == "*" {
                // Collapse consecutive single stars if adjacent
                if case .starNonSlash = tokens.last {
                    // skip duplicate *
                } else {
                    tokens.append(.starNonSlash)
                }
                i += 1
            } else if ch == "?" {
                tokens.append(.anyNonSlash)
                i += 1
            } else if ch == "[" {
                var j = i + 1
                if j < n && (chars[j] == "!" || chars[j] == "^") {
                    j += 1
                }
                if j < n && chars[j] == "]" {
                    j += 1
                }
                while j < n && chars[j] != "]" {
                    j += 1
                }
                if j >= n {
                    tokens.append(.literal("["))
                    i += 1
                } else {
                    let slice = Array(chars[(i + 1)..<j])
                    let negated = slice.first == "!" || slice.first == "^"
                    let body = negated ? Array(slice.dropFirst()) : slice
                    var ranges: [ClosedRange<Character>] = []
                    var singles: Set<Character> = []
                    var k = 0
                    while k < body.count {
                        if k + 2 < body.count && body[k + 1] == "-" {
                            let lo = body[k]
                            let hi = body[k + 2]
                            if lo <= hi {
                                ranges.append(lo...hi)
                            } else {
                                singles.insert(lo)
                                singles.insert("-")
                                singles.insert(hi)
                            }
                            k += 3
                        } else {
                            singles.insert(body[k])
                            k += 1
                        }
                    }
                    tokens.append(.charClass(negated: negated, ranges: ranges, singles: singles))
                    i = j + 1
                }
            } else {
                tokens.append(.literal(ch))
                i += 1
            }
        }
        return tokens
    }

    private static func matchTokens(_ tokens: [Token], against text: String) -> Bool {
        let chars = Array(text)
        let n = chars.count
        var curr = Array(repeating: false, count: n + 1)
        curr[0] = true

        for token in tokens {
            var next = Array(repeating: false, count: n + 1)
            switch token {
            case .literal(let target):
                for j in 0..<n where curr[j] && chars[j] == target {
                    next[j + 1] = true
                }

            case .anyNonSlash:
                for j in 0..<n where curr[j] && chars[j] != "/" {
                    next[j + 1] = true
                }

            case .charClass(let negated, let ranges, let singles):
                for j in 0..<n where curr[j] && chars[j] != "/" {
                    let ch = chars[j]
                    let inSet = singles.contains(ch) || ranges.contains { $0.contains(ch) }
                    if negated ? !inSet : inSet {
                        next[j + 1] = true
                    }
                }

            case .starNonSlash:
                var active = false
                for j in 0...n {
                    if j > 0 && chars[j - 1] == "/" {
                        active = false
                    }
                    if curr[j] {
                        active = true
                    }
                    if active {
                        next[j] = true
                    }
                }

            case .doubleStar:
                var active = false
                for j in 0...n {
                    if curr[j] {
                        active = true
                    }
                    if active {
                        next[j] = true
                    }
                }

            case .slashDoubleStarEnd:
                var matchedSlash = false
                for j in 0...n {
                    if matchedSlash {
                        next[j] = true
                    }
                    if curr[j] && j < n && chars[j] == "/" {
                        matchedSlash = true
                    }
                }

            case .doubleStarSlash:
                var seenCurr = false
                for j in 0...n {
                    if curr[j] {
                        next[j] = true
                    }
                    if j > 0 && seenCurr && chars[j - 1] == "/" {
                        next[j] = true
                    }
                    if curr[j] {
                        seenCurr = true
                    }
                }
            }
            curr = next
        }

        return curr[n]
    }
}

public enum ContextPacker {
    public static let defaultMaxContextChars = 110_000
    public static let maxContextFileReadBytes = 2 * 1024 * 1024
    public static let maxRepoFiles = 60
    public static let maxRepoFileChars = 24_000
    public static let maxRepoTreeEntries = 250
    public static let maxRepoTreeChars = 8_000
    public static let maxGitDiffChars = 45_000
    public static let gitDiffPathBatchSize = 80

    public static let ignoredRepoDirs: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", "bower_components", "vendor",
        "venv", ".venv", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".tox", "dist", "build", "out", "target", ".next", ".nuxt", ".svelte-kit",
        ".turbo", ".cache", ".parcel-cache", ".gradle", ".idea", ".vscode",
        "coverage", ".nyc_output", "pods", "deriveddata", "obj", ".terraform",
        ".dart_tool", ".pub-cache", ".build", ".swiftpm",
    ]

    public static let ignoredRepoFilenames: Set<String> = [
        ".ds_store", "thumbs.db", "package-lock.json", "yarn.lock", "pnpm-lock.yaml",
        "cargo.lock", "poetry.lock", "composer.lock", "gemfile.lock", "uv.lock",
        "package.resolved",
    ]

    public static let ignoredRepoExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "ico", "bmp", "tiff", "svg",
        "pdf", "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar",
        "exe", "dll", "so", "dylib", "bin", "wasm", "pyc", "pyo", "class",
        "jar", "war", "mp3", "mp4", "mov", "avi", "mkv", "wav", "flac",
        "ttf", "otf", "woff", "woff2", "eot", "sqlite", "sqlite3", "db",
        "psd", "ai", "sketch", "fig", "map",
    ]

    public static func makeSafeFence(for text: String) -> String {
        var maxRun = 0
        var currentRun = 0
        for ch in text {
            if ch == "`" {
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
            }
        }
        return String(repeating: "`", count: max(4, maxRun + 1))
    }

    public static func isIgnoredRepoFile(_ relPosix: String) -> Bool {
        let parts = relPosix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if parts.dropLast().contains(where: { ignoredRepoDirs.contains($0.lowercased()) }) {
            return true
        }
        let name = (parts.last ?? relPosix).lowercased()
        if ignoredRepoFilenames.contains(name) {
            return true
        }
        if name.hasSuffix(".min.js") || name.hasSuffix(".min.css") {
            return true
        }
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty && ignoredRepoExtensions.contains(ext) {
            return true
        }
        return false
    }

    public static func normalizeGitDiffArg(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if ["false", "0", "none", "no"].contains(lower) {
            return nil
        }
        if ["true", "1", "yes", "working", "worktree"].contains(lower) {
            return "working"
        }
        if ["staged", "cached"].contains(lower) {
            return "staged"
        }
        try Security.validateNoNul(trimmed, label: "diff")
        guard Security.isValidGitRef(trimmed) else {
            throw ContextPackerError.invalidGitDiffArg("Invalid git diff reference or range: '\(trimmed)'.")
        }
        return trimmed
    }

    public static func pack(
        basePrompt: String,
        files: [ContextFileInput] = [],
        repoDir: String? = nil,
        repoGlobs: [String] = [],
        diff: String? = nil,
        budgetChars: Int = defaultMaxContextChars
    ) throws -> PackResult {
        try Security.validateNoNul(basePrompt, label: "prompt")
        let diffSpec = try normalizeGitDiffArg(diff)
        if diffSpec != nil && (repoDir == nil || repoDir?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true) {
            throw ContextPackerError.invalidGitDiffArg("Parameter 'repo' is required when 'diff' is enabled.")
        }

        if files.isEmpty && (repoDir == nil || repoDir?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true) {
            return PackResult(
                prompt: Security.scrubSecrets(basePrompt),
                attachedPaths: [],
                repoSummary: nil
            )
        }

        let effectiveBudget = max(1_000, budgetChars)
        var attachedPaths: [String] = []
        var sections: [String] = []
        var totalChars = 0

        func appendSection(_ sec: String) {
            let sepCost = sections.isEmpty ? 0 : 2
            sections.append(sec)
            totalChars += sec.count + sepCost
        }

        func remainingBudget() -> Int {
            let sepCost = sections.isEmpty ? 0 : 2
            return effectiveBudget - totalChars - sepCost
        }

        // 1. Explicit files take highest priority
        for item in files {
            let resolvedPath = try Security.validateInputFile(item.path)
            let rawData = try readPrefix(path: resolvedPath, maxBytes: maxContextFileReadBytes + 1)
            if isBinary(rawData) {
                throw SecurityError.binaryFileRejected(URL(fileURLWithPath: resolvedPath).lastPathComponent)
            }
            let truncated2MB = rawData.count > maxContextFileReadBytes
            let sliceData = truncated2MB ? rawData.prefix(maxContextFileReadBytes) : rawData[...]
            var text = String(decoding: sliceData, as: UTF8.self)
            if truncated2MB {
                text += "\n...[truncated at 2MB file read limit]..."
            }

            if item.startLine != nil || item.endLine != nil {
                let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
                let sVal = item.startLine ?? 1
                if sVal < 1 {
                    throw ContextPackerError.invalidLineRange("start_line must be >= 1.")
                }
                let eVal = item.endLine ?? lines.count
                if eVal < sVal {
                    throw ContextPackerError.invalidLineRange("end_line (\(eVal)) cannot be less than start_line (\(sVal)).")
                }
                let upper = min(eVal, lines.count)
                if sVal <= upper {
                    text = lines[(sVal - 1)..<upper].joined(separator: "\n")
                } else {
                    text = ""
                }
            }

            text = Security.scrubSecrets(text)
            let rem = remainingBudget()
            if rem <= 0 { break }
            let fileName = URL(fileURLWithPath: resolvedPath).lastPathComponent
            if let sec = buildFencedSection(
                prefix: "### File: \(fileName)\n",
                lang: "text",
                body: text,
                remaining: rem,
                truncNotice: "\n...[truncated by context budget]..."
            ).section {
                appendSection(sec)
                attachedPaths.append(resolvedPath)
            } else {
                break
            }
        }

        var repoSummary: RepoSummary? = nil

        // 2. Local directory / Git repository context
        if let repoDir, !repoDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let validatedDir = try Security.validateMountFolderPath(repoDir)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: validatedDir, isDirectory: &isDir), isDir.boolValue else {
                throw ContextPackerError.invalidRepoDirectory("Repository path does not exist or is not a directory: \(validatedDir)")
            }

            let globsClean = repoGlobs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            for g in globsClean {
                try Security.validateNoNul(g, label: "globs")
            }

            let gitContext = try collectGitContext(repoRoot: validatedDir, diffSpec: diffSpec, globs: globsClean)
            let (allCandidates, skippedSensitiveFiles) = try listRepoCandidateFiles(
                repoRoot: validatedDir,
                isGitRepo: gitContext.isGitRepo
            )
            var filtered = allCandidates.filter { GlobMatcher.matches(path: $0, globs: globsClean) }
            let changedSet = Set(gitContext.changedFiles)
            filtered.sort { lhs, rhs in
                repoFilePriority(lhs, changedSet: changedSet) < repoFilePriority(rhs, changedSet: changedSet)
            }

            var allSkippedSensitive = skippedSensitiveFiles.union(gitContext.skippedSensitiveDiffPaths)
            var truncatedRepo = gitContext.diffTruncated
            var gitDiffIncluded = false
            var diffBudgetTruncated = false
            let diffBodyNonEmpty = !gitContext.diffText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            var headerLines: [String] = ["### Repository: \(URL(fileURLWithPath: validatedDir).lastPathComponent)"]
            if gitContext.isGitRepo {
                headerLines.append("- Branch: `\(gitContext.branch)` | HEAD: `\(gitContext.head)` | Changed: \(gitContext.changedFiles.count)")
            }
            if let warning = gitContext.warning {
                headerLines.append("- Note: \(warning)")
            }
            if !globsClean.isEmpty {
                headerLines.append("- Globs: `\(globsClean.joined(separator: ", "))`")
            }
            headerLines.append("- Matched text files: \(filtered.count) (skipped sensitive: \(allSkippedSensitive.count))")

            let treeSlice = filtered.prefix(maxRepoTreeEntries)
            var treeText = treeSlice.joined(separator: "\n")
            if filtered.count > maxRepoTreeEntries {
                treeText += "\n...(\(filtered.count - maxRepoTreeEntries) more files omitted)"
                truncatedRepo = true
            }
            if treeText.count > maxRepoTreeChars {
                treeText = String(treeText.prefix(maxRepoTreeChars)) + "\n...[file tree truncated]..."
                truncatedRepo = true
            }

            let treeBuilt = buildFencedSection(
                prefix: headerLines.joined(separator: "\n") + "\n\nFiles:\n",
                lang: "text",
                body: treeText,
                remaining: remainingBudget(),
                truncNotice: "\n...[file tree truncated by context budget]..."
            )
            if let sec = treeBuilt.section {
                appendSection(sec)
                if treeBuilt.truncated { truncatedRepo = true }
            } else {
                truncatedRepo = true
            }

            if let diffSpec {
                let rem = remainingBudget()
                var diffBody = Security.scrubSecrets(gitContext.diffText.trimmingCharacters(in: .whitespacesAndNewlines))
                if diffBody.isEmpty {
                    let msg = gitContext.skippedSensitiveDiffPaths.isEmpty
                        ? "No diff changes matched."
                        : "No packable diff changes (skipped \(gitContext.skippedSensitiveDiffPaths.count) sensitive diff file(s))."
                    let emptySec = "### Git Diff (\(diffSpec))\n\(msg)"
                    if rem >= emptySec.count {
                        appendSection(emptySec)
                    }
                } else {
                    if diffBody.count > maxGitDiffChars {
                        diffBody = String(diffBody.prefix(maxGitDiffChars)) + "\n...[git diff truncated at size limit]..."
                        diffBudgetTruncated = true
                        truncatedRepo = true
                    }
                    let diffBuilt = buildFencedSection(
                        prefix: "### Git Diff (\(diffSpec))\n",
                        lang: "diff",
                        body: diffBody,
                        remaining: rem,
                        truncNotice: "\n...[git diff truncated by context budget]..."
                    )
                    if let sec = diffBuilt.section {
                        appendSection(sec)
                        gitDiffIncluded = true
                        if diffBuilt.truncated {
                            diffBudgetTruncated = true
                            truncatedRepo = true
                        }
                    } else {
                        diffBudgetTruncated = true
                        truncatedRepo = true
                    }
                }
            }

            var packedFilesCount = 0
            var skippedBinary = 0
            let explicitSet = Set(attachedPaths)
            let maxRepoReadBytes = min(maxContextFileReadBytes, maxRepoFileChars * 4)

            for rel in filtered {
                let (relNormOpt, kind) = Security.classifyRepoRelativePath(repoRootResolved: validatedDir, rawRelative: rel)
                if kind == .sensitive {
                    if let relNormOpt { allSkippedSensitive.insert(relNormOpt) }
                    continue
                }
                guard kind == .ok, let relNorm = relNormOpt else { continue }

                let fullPath = (validatedDir as NSString).appendingPathComponent(relNorm)
                guard let resolvedFile = Security.resolveRealPath(fullPath) else { continue }
                if explicitSet.contains(resolvedFile) { continue }

                if packedFilesCount >= maxRepoFiles {
                    truncatedRepo = true
                    break
                }
                let rem = remainingBudget()
                if rem <= 400 {
                    truncatedRepo = true
                    break
                }

                guard let rawBytes = try? readPrefix(path: resolvedFile, maxBytes: maxRepoReadBytes + 1) else {
                    continue
                }
                if isBinary(rawBytes) {
                    skippedBinary += 1
                    continue
                }
                let hitByteCap = rawBytes.count > maxRepoReadBytes
                let slice = hitByteCap ? rawBytes.prefix(maxRepoReadBytes) : rawBytes[...]
                var fileText = String(decoding: slice, as: UTF8.self)
                var fileTruncated = false
                if hitByteCap {
                    fileText += "\n...[truncated at read limit]..."
                    fileTruncated = true
                }
                if fileText.count > maxRepoFileChars {
                    fileText = String(fileText.prefix(maxRepoFileChars)) + "\n...[truncated at per-file limit]..."
                    fileTruncated = true
                }
                fileText = Security.scrubSecrets(fileText)

                let fileBuilt = buildFencedSection(
                    prefix: "### Repo File: \(relNorm)\n",
                    lang: "text",
                    body: fileText,
                    remaining: rem,
                    truncNotice: "\n...[truncated by context budget]..."
                )
                guard let sec = fileBuilt.section else {
                    truncatedRepo = true
                    break
                }
                if fileTruncated || fileBuilt.truncated {
                    truncatedRepo = true
                }
                appendSection(sec)
                packedFilesCount += 1
                attachedPaths.append(resolvedFile)
            }

            let diffWasTruncated = gitContext.diffTruncated
                || diffBudgetTruncated
                || (diffBodyNonEmpty && !gitDiffIncluded)

            repoSummary = RepoSummary(
                repoDir: validatedDir,
                isGitRepo: gitContext.isGitRepo,
                branch: gitContext.isGitRepo ? gitContext.branch : nil,
                head: gitContext.isGitRepo ? gitContext.head : nil,
                gitDiffMode: diffSpec,
                gitDiffIncluded: gitDiffIncluded,
                gitDiffTruncated: diffWasTruncated,
                skippedSensitiveDiffCount: gitContext.skippedSensitiveDiffPaths.count,
                packedFilesCount: packedFilesCount,
                totalMatchedFiles: filtered.count,
                skippedSensitiveCount: allSkippedSensitive.count,
                skippedBinaryCount: skippedBinary,
                truncated: truncatedRepo,
                totalContextChars: totalChars,
                warning: gitContext.warning
            )
        }

        if sections.isEmpty {
            return PackResult(
                prompt: Security.scrubSecrets(basePrompt),
                attachedPaths: attachedPaths,
                repoSummary: repoSummary
            )
        }

        let trimmedPrompt = basePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let merged = """
        \(trimmedPrompt)

        ---
        Local context materials (read-only):

        \(sections.joined(separator: "\n\n"))
        """

        return PackResult(
            prompt: Security.scrubSecrets(merged),
            attachedPaths: attachedPaths,
            repoSummary: repoSummary
        )
    }

    // MARK: - Private Helpers

    private struct GitContextData {
        var isGitRepo: Bool
        var branch: String
        var head: String
        var changedFiles: [String]
        var diffText: String
        var diffTruncated: Bool
        var skippedSensitiveDiffPaths: Set<String>
        var warning: String?
    }

    private struct GitResult {
        var exitCode: Int32
        var stdoutData: Data
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    private static func findGitBinary() -> String? {
        let candidates = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = (String(dir) as NSString).appendingPathComponent("git")
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func runGit(repoRoot: String, args: [String], timeoutSeconds: TimeInterval = 10.0) -> GitResult {
        guard let gitBin = findGitBinary() else {
            return GitResult(exitCode: -1, stdoutData: Data())
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: gitBin)
        proc.arguments = [
            "--no-optional-locks",
            "--literal-pathspecs",
            "-c", "core.quotepath=false",
            "-c", "core.fsmonitor=false",
            "-c", "core.hooksPath=/dev/null",
            "-c", "diff.external=",
            "-c", "core.pager=cat",
            "-c", "protocol.file.allow=never",
            "-c", "filter.lfs.smudge=",
            "-c", "filter.lfs.process=",
            "-C", repoRoot,
        ] + args

        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return GitResult(exitCode: -1, stdoutData: Data())
        }

        // Drain stdout AND stderr concurrently to avoid 64KB pipe buffer deadlock, with bounded timeout.
        let deadline = DispatchTime.now() + timeoutSeconds
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: deadline)
        timer.setEventHandler {
            if proc.isRunning {
                proc.terminate()
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let outBox = DataBox()
        let group = DispatchGroup()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outHandle.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            withExtendedLifetime(errHandle) {
                let errFD = errHandle.fileDescriptor
                var buf = [UInt8](repeating: 0, count: 16_384)
                while true {
                    let n = Darwin.read(errFD, &buf, buf.count)
                    if n > 0 { continue }
                    if n == 0 { break }
                    if errno == EINTR { continue }
                    break
                }
            }
            group.leave()
        }

        group.wait()
        proc.waitUntilExit()
        return GitResult(exitCode: proc.terminationStatus, stdoutData: outBox.data)
    }

    private static func collectGitContext(
        repoRoot: String,
        diffSpec: String?,
        globs: [String]
    ) throws -> GitContextData {
        guard findGitBinary() != nil else {
            if diffSpec != nil {
                throw ContextPackerError.gitRequired("git binary not found; cannot extract diff.")
            }
            let hasGitDir = FileManager.default.fileExists(atPath: (repoRoot as NSString).appendingPathComponent(".git"))
            return GitContextData(
                isGitRepo: false,
                branch: "",
                head: "",
                changedFiles: [],
                diffText: "",
                diffTruncated: false,
                skippedSensitiveDiffPaths: [],
                warning: hasGitDir ? "git command unavailable; falling back to plain directory scan." : nil
            )
        }

        let topRes = runGit(repoRoot: repoRoot, args: ["rev-parse", "--is-inside-work-tree"])
        let topStr = String(decoding: topRes.stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard topRes.exitCode == 0, topStr == "true" else {
            if diffSpec != nil {
                throw ContextPackerError.notAGitRepo("Directory is not a Git repository: \(repoRoot)")
            }
            return GitContextData(
                isGitRepo: false,
                branch: "",
                head: "",
                changedFiles: [],
                diffText: "",
                diffTruncated: false,
                skippedSensitiveDiffPaths: [],
                warning: nil
            )
        }

        let branchRes = runGit(repoRoot: repoRoot, args: ["rev-parse", "--abbrev-ref", "HEAD"])
        var branch = branchRes.exitCode == 0
            ? String(decoding: branchRes.stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        if branch.isEmpty || branch == "HEAD" {
            let symRes = runGit(repoRoot: repoRoot, args: ["symbolic-ref", "--short", "HEAD"])
            if symRes.exitCode == 0 {
                let sym = String(decoding: symRes.stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sym.isEmpty { branch = sym }
            }
        }
        if branch.isEmpty { branch = "(unborn)" }

        let headRes = runGit(repoRoot: repoRoot, args: ["rev-parse", "--short", "HEAD"])
        let headRaw = headRes.exitCode == 0
            ? String(decoding: headRes.stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let headShort = headRaw.isEmpty ? "(none)" : headRaw

        let prefixRes = runGit(repoRoot: repoRoot, args: ["rev-parse", "--show-prefix"])
        var prefix = ""
        if prefixRes.exitCode == 0 {
            prefix = String(decoding: prefixRes.stdoutData, as: UTF8.self)
                .trimmingCharacters(in: .newlines)
                .replacingOccurrences(of: "\\", with: "/")
            if prefix == "." || prefix == "./" {
                prefix = ""
            } else if !prefix.isEmpty && !prefix.hasSuffix("/") {
                prefix += "/"
            }
        }

        let statusRes = runGit(repoRoot: repoRoot, args: ["status", "--porcelain=v1", "-z", "-uall", "--", "."])
        var changedFiles: [String] = []
        var changedSeen: Set<String> = []
        if statusRes.exitCode == 0 && !statusRes.stdoutData.isEmpty {
            let tokens = splitNullSeparatedStrings(statusRes.stdoutData)
            var idx = 0
            while idx < tokens.count {
                let token = tokens[idx]
                if token.count < 4 {
                    idx += 1
                    continue
                }
                let xy = String(token.prefix(2))
                let rawRepoPath = String(token.dropFirst(3)).replacingOccurrences(of: "\\", with: "/")
                if xy.contains("R") || xy.contains("C") {
                    idx += 2
                } else {
                    idx += 1
                }
                let relCandidate: String
                if !prefix.isEmpty {
                    guard rawRepoPath.hasPrefix(prefix) else { continue }
                    relCandidate = String(rawRepoPath.dropFirst(prefix.count))
                } else {
                    relCandidate = rawRepoPath
                }
                let (relNorm, kind) = Security.classifyRepoRelativePath(repoRootResolved: repoRoot, rawRelative: relCandidate)
                guard kind == .ok, let relNorm, !isIgnoredRepoFile(relNorm) else { continue }
                if changedSeen.insert(relNorm).inserted {
                    changedFiles.append(relNorm)
                }
            }
        }

        guard let diffSpec else {
            return GitContextData(
                isGitRepo: true,
                branch: branch,
                head: headShort,
                changedFiles: changedFiles,
                diffText: "",
                diffTruncated: false,
                skippedSensitiveDiffPaths: [],
                warning: nil
            )
        }

        let commonFlags = ["--no-color", "--no-ext-diff", "--no-textconv", "--relative"]
        let diffPasses: [[String]]
        let isCustomRef: Bool
        if diffSpec == "staged" {
            diffPasses = [["--cached"]]
            isCustomRef = false
        } else if diffSpec == "working" {
            let verifyHead = runGit(repoRoot: repoRoot, args: ["rev-parse", "--verify", "HEAD"])
            if verifyHead.exitCode == 0 {
                diffPasses = [["HEAD"]]
            } else {
                diffPasses = [["--cached"], []]
            }
            isCustomRef = false
        } else {
            diffPasses = [[diffSpec]]
            isCustomRef = true
        }

        var skippedSensitiveDiffPaths: Set<String> = []
        var diffChunks: [String] = []
        var accumulatedChars = 0
        var batchTruncated = false

        for baseArgs in diffPasses {
            let namesRes = runGit(
                repoRoot: repoRoot,
                args: ["diff"] + commonFlags + ["--name-status", "-z"] + baseArgs + ["--", "."]
            )
            if namesRes.exitCode != 0 {
                if isCustomRef {
                    throw ContextPackerError.gitCommandFailed("Failed to run git diff for ref '\(diffSpec)'.")
                }
                continue
            }

            let tokens = splitNullSeparatedStrings(namesRes.stdoutData)
            var safePaths: [String] = []
            var passSeen: Set<String> = []
            var tIdx = 0
            while tIdx < tokens.count {
                let statusTok = tokens[tIdx]
                tIdx += 1
                if statusTok.isEmpty { continue }
                let statusCode = statusTok.uppercased().first
                if statusCode == "R" || statusCode == "C" {
                    guard tIdx + 1 < tokens.count else { break }
                    let oldRaw = tokens[tIdx]
                    let newRaw = tokens[tIdx + 1]
                    tIdx += 2

                    let (oldNorm, oldKind) = Security.classifyRepoRelativePath(repoRootResolved: repoRoot, rawRelative: oldRaw)
                    let (newNorm, newKind) = Security.classifyRepoRelativePath(repoRootResolved: repoRoot, rawRelative: newRaw)

                    if oldKind == .sensitive || newKind == .sensitive {
                        if oldKind == .sensitive, let oldNorm { skippedSensitiveDiffPaths.insert(oldNorm) }
                        if newKind == .sensitive, let newNorm { skippedSensitiveDiffPaths.insert(newNorm) }
                        continue
                    }
                    guard oldKind == .ok, newKind == .ok, let newNorm else { continue }
                    if let oldNorm, isIgnoredRepoFile(oldNorm) { continue }
                    if isIgnoredRepoFile(newNorm) { continue }
                    if !globs.isEmpty && !GlobMatcher.matches(path: newNorm, globs: globs) { continue }

                    if let oldNorm, (globs.isEmpty || GlobMatcher.matches(path: oldNorm, globs: globs)) {
                        if passSeen.insert(oldNorm).inserted {
                            safePaths.append(oldNorm)
                        }
                    }
                    if passSeen.insert(newNorm).inserted {
                        safePaths.append(newNorm)
                    }
                    if changedSeen.insert(newNorm).inserted {
                        changedFiles.append(newNorm)
                    }
                } else {
                    guard tIdx < tokens.count else { break }
                    let rawName = tokens[tIdx]
                    tIdx += 1
                    if rawName.isEmpty { continue }

                    let (relNorm, kind) = Security.classifyRepoRelativePath(repoRootResolved: repoRoot, rawRelative: rawName)
                    if kind == .sensitive {
                        if let relNorm { skippedSensitiveDiffPaths.insert(relNorm) }
                        continue
                    }
                    guard kind == .ok, let relNorm else { continue }
                    if isIgnoredRepoFile(relNorm) { continue }
                    if !globs.isEmpty && !GlobMatcher.matches(path: relNorm, globs: globs) { continue }

                    if passSeen.insert(relNorm).inserted {
                        safePaths.append(relNorm)
                    }
                    if changedSeen.insert(relNorm).inserted {
                        changedFiles.append(relNorm)
                    }
                }
            }

            // Never run unfiltered diff when safePaths is empty.
            if safePaths.isEmpty { continue }

            var start = 0
            while start < safePaths.count {
                if accumulatedChars >= maxGitDiffChars {
                    batchTruncated = true
                    break
                }
                let end = min(start + gitDiffPathBatchSize, safePaths.count)
                let batch = Array(safePaths[start..<end])
                start = end

                let diffRes = runGit(
                    repoRoot: repoRoot,
                    args: ["diff"] + commonFlags + ["--no-renames"] + baseArgs + ["--"] + batch
                )
                if diffRes.exitCode != 0 {
                    if isCustomRef {
                        throw ContextPackerError.gitCommandFailed("Failed to run git diff for ref '\(diffSpec)'.")
                    }
                    continue
                }
                let chunk = String(decoding: diffRes.stdoutData, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\n\r"))
                if !chunk.isEmpty {
                    diffChunks.append(chunk)
                    accumulatedChars += chunk.count + 1
                }
            }
        }

        var diffText = diffChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        var diffTruncated = batchTruncated
        if !diffText.isEmpty {
            if diffText.count > maxGitDiffChars {
                diffText = String(diffText.prefix(maxGitDiffChars)) + "\n...[git diff truncated at size limit]..."
                diffTruncated = true
            } else if batchTruncated {
                diffText += "\n...[git diff truncated at size limit; remaining files omitted]..."
            }
        }

        return GitContextData(
            isGitRepo: true,
            branch: branch,
            head: headShort,
            changedFiles: changedFiles,
            diffText: diffText,
            diffTruncated: diffTruncated,
            skippedSensitiveDiffPaths: skippedSensitiveDiffPaths,
            warning: nil
        )
    }

    private static func listRepoCandidateFiles(
        repoRoot: String,
        isGitRepo: Bool
    ) throws -> (eligible: [String], skippedSensitive: Set<String>) {
        var rawRels: [String] = []

        if isGitRepo {
            let lsRes = runGit(
                repoRoot: repoRoot,
                args: ["ls-files", "--cached", "--others", "--exclude-standard", "-z"]
            )
            guard lsRes.exitCode == 0 else {
                throw ContextPackerError.gitCommandFailed("git ls-files failed with exit code \(lsRes.exitCode).")
            }
            for item in splitNullSeparatedStrings(lsRes.stdoutData) where !item.isEmpty {
                rawRels.append(item.replacingOccurrences(of: "\\", with: "/"))
            }
        } else {
            rawRels = walkNonGitDirectory(repoRoot: repoRoot)
        }

        var eligible: [String] = []
        var skippedSensitive: Set<String> = []
        var seen: Set<String> = []

        for rel in rawRels {
            if !seen.insert(rel).inserted || isIgnoredRepoFile(rel) {
                continue
            }
            let (relNorm, kind) = Security.classifyRepoRelativePath(repoRootResolved: repoRoot, rawRelative: rel)
            if kind == .sensitive {
                if let relNorm { skippedSensitive.insert(relNorm) }
                continue
            }
            guard kind == .ok, let relNorm else { continue }
            let full = (repoRoot as NSString).appendingPathComponent(relNorm)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                eligible.append(relNorm)
            }
        }
        return (eligible, skippedSensitive)
    }

    private static func walkNonGitDirectory(repoRoot: String) -> [String] {
        var results: [String] = []
        let fm = FileManager.default

        func walk(currentDir: String, relPrefix: String) {
            guard let entries = try? fm.contentsOfDirectory(atPath: currentDir) else { return }
            for name in entries.sorted() {
                let full = (currentDir as NSString).appendingPathComponent(name)
                if Security.isSymlink(full) { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                if isDir.boolValue {
                    if ignoredRepoDirs.contains(name.lowercased()) || name.lowercased() == ".git" {
                        continue
                    }
                    walk(currentDir: full, relPrefix: rel)
                } else {
                    results.append(rel)
                }
            }
        }

        walk(currentDir: repoRoot, relPrefix: "")
        return results
    }

    private static func splitNullSeparatedStrings(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        return data.split(separator: 0, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    private static func repoFilePriority(_ relPosix: String, changedSet: Set<String>) -> (Int, Int, String) {
        let lower = relPosix.lowercased()
        let name = (lower as NSString).lastPathComponent
        let depth = relPosix.filter { $0 == "/" }.count
        if changedSet.contains(relPosix) {
            return (0, depth, relPosix)
        }
        let manifests: Set<String> = [
            "readme.md", "readme.txt", "agents.md", "package.swift",
            "package.json", "pyproject.toml", "cargo.toml", "go.mod",
        ]
        if manifests.contains(name) {
            return (1, depth, relPosix)
        }
        return (2, depth, relPosix)
    }

    private static func readPrefix(path: String, maxBytes: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? fh.close() }
        return try fh.read(upToCount: maxBytes) ?? Data()
    }

    private static func isBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    private static func buildFencedSection(
        prefix: String,
        lang: String,
        body: String,
        remaining: Int,
        truncNotice: String
    ) -> (section: String?, truncated: Bool) {
        if remaining <= 0 {
            return (nil, true)
        }
        let fullFence = makeSafeFence(for: body)
        let fullOverhead = prefix.count + fullFence.count * 2 + lang.count + 2
        if body.count <= remaining - fullOverhead {
            return ("\(prefix)\(fullFence)\(lang)\n\(body)\n\(fullFence)", false)
        }

        let minOverhead = prefix.count + 8 + lang.count + 2
        if remaining <= minOverhead {
            return (nil, true)
        }

        let avail = remaining - minOverhead
        var clipped: String
        if avail > truncNotice.count {
            clipped = String(body.prefix(avail - truncNotice.count)) + truncNotice
        } else {
            clipped = String(body.prefix(avail))
        }

        for _ in 0..<3 {
            let finalFence = makeSafeFence(for: clipped)
            let rendered = "\(prefix)\(finalFence)\(lang)\n\(clipped)\n\(finalFence)"
            if rendered.count <= remaining {
                return (rendered, true)
            }
            let excess = rendered.count - remaining
            if clipped.count <= excess {
                return (nil, true)
            }
            if !truncNotice.isEmpty && clipped.hasSuffix(truncNotice) && clipped.count - truncNotice.count > excess {
                let keepLen = clipped.count - truncNotice.count - excess
                clipped = String(clipped.prefix(keepLen)) + truncNotice
            } else {
                clipped = String(clipped.dropLast(excess))
            }
        }
        return (nil, true)
    }
}
