import Foundation
import Testing
@testable import GDDCore

@Suite("ContextPacker")
struct ContextPackerTests {
    private func runGit(_ dir: String, _ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["-C", dir] + args
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(decoding: errData, as: UTF8.self)
            Issue.record("git \(args.joined(separator: " ")) failed: \(errText)")
        }
    }

    @Test("ReDoS-safe glob matcher handles pathological star patterns quickly")
    func redosSafeGlobs() {
        let start = ContinuousClock.now
        let evilPattern = "*******a*a*a*a*a*a*a*a*a*a*a*a*b"
        let longText = String(repeating: "a", count: 500)
        let matched = GlobMatcher.matches(path: longText, globs: [evilPattern])
        let elapsed = ContinuousClock.now - start

        #expect(matched == false)
        #expect(elapsed < .seconds(1))

        #expect(GlobMatcher.matches(path: "Sources/GDDCore/Security.swift", globs: ["Sources/**/*.swift"]) == true)
        #expect(GlobMatcher.matches(path: "Sources/Security.swift", globs: ["Sources/**/*.swift"]) == true)
        #expect(GlobMatcher.matches(path: "Sources/Security.swift", globs: ["*.swift"]) == true)
        #expect(GlobMatcher.matches(path: "bin/dispatch", globs: ["bin/dispatch/**"]) == false)
        #expect(GlobMatcher.matches(path: "bin/dispatch/run.sh", globs: ["bin/dispatch/**"]) == true)
        #expect(GlobMatcher.matches(path: "a1.txt", globs: ["a[0-9].txt"]) == true)
        #expect(GlobMatcher.matches(path: "a/x.txt", globs: ["a[!b].txt"]) == false)
    }

    @Test("Dynamic safe markdown fences exceed internal backtick runs")
    func dynamicSafeFences() {
        #expect(ContextPacker.makeSafeFence(for: "plain text") == "````")
        #expect(ContextPacker.makeSafeFence(for: "```swift\ncode\n```") == "````")
        #expect(ContextPacker.makeSafeFence(for: "````nested````") == "`````")
    }

    @Test("Git diff, staged, range, rename sensitive filtering, and secret scrubbing")
    func gitDiffAndRenameFiltering() throws {
        let repo = "/tmp/gdd-packer-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: repo) }

        try runGit(repo, ["init", "-q"])
        try runGit(repo, ["config", "user.email", "test@example.com"])
        try runGit(repo, ["config", "user.name", "Tester"])

        try "let x = 1\n".write(toFile: "\(repo)/app.swift", atomically: true, encoding: .utf8)
        try "old_secret_value\n".write(toFile: "\(repo)/plain.txt", atomically: true, encoding: .utf8)
        try "````\nbackticks inside file\n````\n".write(toFile: "\(repo)/fenced.md", atomically: true, encoding: .utf8)
        try "initial docs\n".write(toFile: "\(repo)/docs.md", atomically: true, encoding: .utf8)
        try "EXAMPLE=1\n".write(toFile: "\(repo)/.env.example", atomically: true, encoding: .utf8)
        try runGit(repo, ["add", "."])
        try runGit(repo, ["commit", "-q", "-m", "initial"])

        // Commit 2: update app.swift and introduce a token that must be scrubbed on egress
        try "let x = 2\nlet token = \"AIzaSySecretKey1234567890abcdef\"\n".write(
            toFile: "\(repo)/app.swift",
            atomically: true,
            encoding: .utf8
        )
        try runGit(repo, ["add", "app.swift"])
        try runGit(repo, ["commit", "-q", "-m", "update app"])

        // Staged rename from plain.txt -> .env (sensitive on new side, must be filtered out of diff!)
        try runGit(repo, ["mv", "plain.txt", ".env"])
        // Also stage a safe file edit
        try "staged change ghp_1234567890abcdef12345678\n".write(
            toFile: "\(repo)/docs.md",
            atomically: true,
            encoding: .utf8
        )
        try runGit(repo, ["add", "docs.md"])

        // Test staged diff
        let stagedRes = try ContextPacker.pack(
            basePrompt: "Review staged",
            repoDir: repo,
            diff: "staged"
        )
        #expect(stagedRes.repoSummary?.isGitRepo == true)
        #expect(stagedRes.repoSummary?.gitDiffIncluded == true)
        #expect(stagedRes.repoSummary?.skippedSensitiveDiffCount == 1)
        #expect(!stagedRes.prompt.contains("old_secret_value"))
        #expect(!stagedRes.prompt.contains("ghp_1234567890abcdef12345678"))
        #expect(stagedRes.prompt.contains("[REDACTED]"))
        #expect(stagedRes.prompt.contains("`````text")) // fenced.md has ```` so fence must be 5 backticks

        // Test commit range diff HEAD~1..HEAD
        let rangeRes = try ContextPacker.pack(
            basePrompt: "Review commit range",
            repoDir: repo,
            diff: "HEAD~1..HEAD"
        )
        #expect(rangeRes.repoSummary?.gitDiffIncluded == true)
        #expect(rangeRes.prompt.contains("let x = 2"))
        #expect(!rangeRes.prompt.contains("AIzaSySecretKey"))
        #expect(rangeRes.prompt.contains("[REDACTED]"))
        #expect(rangeRes.prompt.contains(".env.example"))
    }
}
