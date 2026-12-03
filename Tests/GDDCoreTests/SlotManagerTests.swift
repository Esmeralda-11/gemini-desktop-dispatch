import Darwin
import Foundation
import Testing
@testable import GDDCore

@Suite("SlotManager Native Pool & Security Invariants")
struct SlotManagerTests {

    // MARK: - Test Harness Helpers

    private struct TestEnv {
        let root: URL
        let slotsRoot: URL
        let stateDir: URL
        let manager: SlotManager

        init() throws {
            let base = URL(fileURLWithPath: "/tmp/gdd-slot-test-\(UUID().uuidString)", isDirectory: true)
            let slots = base.appendingPathComponent("slots", isDirectory: true)
            let state = base.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: slots, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
            self.root = base
            self.slotsRoot = slots
            self.stateDir = state
            self.manager = SlotManager(defaultSlotsRoot: slots, defaultStateDir: state)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }

        func makeGitRepo(name: String = "repo") async throws -> URL {
            let repo = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try await runGit(cwd: repo, ["init", "-b", "main"])
            try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try await runGit(cwd: repo, ["add", "README.md"])
            try await runGit(cwd: repo, ["-c", "user.name=Test", "-c", "user.email=test@local", "commit", "-m", "initial"])
            return repo
        }
    }

    @discardableResult
    private static func runGit(cwd: URL, _ args: [String]) async throws -> SubprocessResult {
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        let res = try await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: ["-C", cwd.path] + args,
            environment: env,
            timeoutSeconds: 30.0
        )
        #expect(res.exitCode == 0, "git \(args.joined(separator: " ")) failed: \(res.stderrString)")
        return res
    }

    private static func dirInode(_ path: String) -> UInt64? {
        var st = Darwin.stat()
        guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return UInt64(st.st_ino)
    }

    // MARK: - 1. Init, Status, Permissions & Inode Preservation

    @Test("init creates persistent slots, status reports counts quickly, and slots.json is 0600")
    func initAndStatusAndPermissions() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }

        let initOut = await env.manager.execute(args: ["action": .string("init"), "count": .int(4)])
        #expect(!initOut.isError)
        #expect(initOut.payload["ok"]?.boolValue == true)
        #expect(initOut.payload["slot_count"]?.intValue == 4)

        let slot1Path = env.slotsRoot.appendingPathComponent("slot-1").path
        let initialInode = Self.dirInode(slot1Path)
        #expect(initialInode != nil)

        // Idempotent re-init preserves exact inode
        let reInit = await env.manager.execute(args: ["action": .string("init"), "count": .int(4)])
        #expect(!reInit.isError)
        #expect(reInit.payload["existing"]?.arrayValue?.count == 4)
        #expect(Self.dirInode(slot1Path) == initialInode)

        // Verify slots.json exists with 0600 permissions
        let stateFile = env.stateDir.appendingPathComponent("slots.json").path
        var st = Darwin.stat()
        #expect(Darwin.lstat(stateFile, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Fast status check
        let t0 = ContinuousClock.now
        let statusOut = await env.manager.execute(args: ["action": .string("status")])
        let elapsed = ContinuousClock.now - t0
        #expect(!statusOut.isError)
        #expect(statusOut.payload["ok"]?.boolValue == true)
        #expect(statusOut.payload["total"]?.intValue == 4)
        #expect(statusOut.payload["idle"]?.intValue == 4)
        #expect(statusOut.payload["busy"]?.intValue == 0)
        #expect(statusOut.payload["expired"]?.intValue == 0)
        #expect(statusOut.payload["summary"]?["idle"]?.intValue == 4)
        #expect(statusOut.payload["slots"]?.arrayValue?.count == 4)
        #expect(elapsed < .milliseconds(500))

        let firstSlot = statusOut.payload["slots"]?.arrayValue?.first
        #expect(firstSlot?["slot"]?.stringValue == "slot-1")
        #expect(firstSlot?["exists"]?.boolValue == true)
        #expect(firstSlot?["state"]?.stringValue == "idle")
        #expect(firstSlot?["inode"]?.intValue == Int(clamping: initialInode!))
    }

    // MARK: - 2. Git Clone Mode (Default), Harvest, Patch, Bind, Release & Inode Preservation

    @Test("git clone mode preserves slot inode across acquire/bind/harvest/release and fetches branch without touching main")
    func gitCloneFullLifecycleAndInodePreservation() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        let repo = try await env.makeGitRepo()
        let exportDir = env.root.appendingPathComponent("exports", isDirectory: true)

        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])
        let slot1Dir = env.slotsRoot.appendingPathComponent("slot-1").path
        let inoBefore = Self.dirInode(slot1Dir)!

        // Acquire defaults to git_strategy = "clone"
        let acq = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("git"),
            "slot": .string("slot-1"),
            "source_repo": .string(repo.path),
            "owner": .string("tester"),
            "task_id": .string("feat-login"),
        ])
        #expect(!acq.isError, "acquire failed: \(acq.payload)")
        #expect(acq.payload["git_strategy"]?.stringValue == "clone")
        let leaseId = try #require(acq.payload["lease_id"]?.stringValue)
        let branch = try #require(acq.payload["branch"]?.stringValue)
        let workDir = try #require(acq.payload["work_dir"]?.stringValue)
        #expect(branch.hasPrefix("gemini/slot-1-feat-login-"))
        #expect(Self.dirInode(slot1Dir) == inoBefore)

        // Clone workspace has a self-contained .git directory (not a worktree file)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: (workDir as NSString).appendingPathComponent(".git"), isDirectory: &isDir))
        #expect(isDir.boolValue == true)

        // Bind job_id, conv_id, extend_ttl_sec by lease_id
        let bindOut = await env.manager.execute(args: [
            "action": .string("bind"),
            "slot": .string(leaseId),
            "job_id": .string("job-abc123"),
            "conv_id": .string("conv-xyz789"),
            "extend_ttl_sec": .int(7200),
        ])
        #expect(!bindOut.isError)
        #expect(bindOut.payload["slot"]?["job_id"]?.stringValue == "job-abc123")
        #expect(bindOut.payload["slot"]?["conv_id"]?.stringValue == "conv-xyz789")

        // Status reflects busy slot with bound metadata
        let stOut = await env.manager.execute(args: ["action": .string("status")])
        #expect(stOut.payload["busy"]?.intValue == 1)
        #expect(stOut.payload["idle"]?.intValue == 1)
        let s1 = stOut.payload["slots"]?.arrayValue?.first
        #expect(s1?["state"]?.stringValue == "busy")
        #expect(s1?["job_id"]?.stringValue == "job-abc123")
        #expect(s1?["conv_id"]?.stringValue == "conv-xyz789")

        // Unharvested release without force must fail
        let earlyRel = await env.manager.execute(args: ["action": .string("release"), "slot": .string(leaseId)])
        #expect(earlyRel.isError)

        // Create safe files (.env.example + feature.swift) AND sensitive file (.env) inside workspace
        try "API_KEY=placeholder\n".write(toFile: "\(workDir)/.env.example", atomically: true, encoding: .utf8)
        try "SECRET=real-secret\n".write(toFile: "\(workDir)/.env", atomically: true, encoding: .utf8)
        try "let feature = true\n".write(toFile: "\(workDir)/feature.swift", atomically: true, encoding: .utf8)
        // Also leave a symlink child inside slot-1 to verify cleanup never deletes target
        let outsideFile = env.root.appendingPathComponent("outside-keep.txt")
        try "keep-me".write(to: outsideFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: "\(slot1Dir)/dangling-ref", withDestinationPath: outsideFile.path)

        // Harvest with custom commit_message and export_dir
        let harv = await env.manager.execute(args: [
            "action": .string("harvest"),
            "slot": .string(leaseId),
            "export_dir": .string(exportDir.path),
            "commit_message": .string("feat: add login helper"),
            "auto_commit": .bool(true),
            "create_patch": .bool(true),
        ])
        #expect(!harv.isError, "harvest failed: \(harv.payload)")
        let manifest = harv.payload["harvest"]
        #expect(manifest?["committed_new"]?.boolValue == true)
        #expect(manifest?["fetched_to_source"]?.boolValue == true)
        #expect(manifest?["ahead_commits"]?.intValue == 1)
        let changed = manifest?["changed_files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let skipped = manifest?["skipped_sensitive"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(changed.contains("feature.swift"))
        #expect(changed.contains(".env.example"))
        #expect(!changed.contains(".env"))
        #expect(skipped.contains(".env"))

        // Patch written both in state harvests and export_dir, without .env
        let patchPath = try #require(manifest?["patch_path"]?.stringValue)
        let exportedPatch = try #require(manifest?["exported_patch_path"]?.stringValue)
        let patchContent = try String(contentsOfFile: patchPath, encoding: .utf8)
        #expect(patchContent.contains("feature.swift"))
        #expect(patchContent.contains(".env.example"))
        #expect(!patchContent.contains("real-secret"))
        #expect(FileManager.default.fileExists(atPath: exportedPatch))

        // Verify source_repo received the isolated branch with exact commit message, while `main` is untouched
        let mainFiles = try await Self.runGit(cwd: repo, ["ls-tree", "--name-only", "main"]).stdoutString
        #expect(!mainFiles.contains("feature.swift"))
        let branchMsg = try await Self.runGit(cwd: repo, ["log", "-1", "--pretty=%s", branch]).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(branchMsg == "feat: add login helper")
        let branchFiles = try await Self.runGit(cwd: repo, ["ls-tree", "--name-only", branch]).stdoutString
        #expect(branchFiles.contains("feature.swift"))
        #expect(branchFiles.contains(".env.example"))
        #expect(!branchFiles.contains(".env\n"))

        // Release preserves branch by default, cleans children, keeps outside symlink target & preserves slot-1 inode
        let rel = await env.manager.execute(args: ["action": .string("release"), "slot": .string(leaseId)])
        #expect(!rel.isError)
        #expect(rel.payload["branch_preserved"]?.boolValue == true)
        #expect(Self.dirInode(slot1Dir) == inoBefore)
        #expect(try FileManager.default.contentsOfDirectory(atPath: slot1Dir).isEmpty)
        #expect(FileManager.default.fileExists(atPath: outsideFile.path))

        // Branch still exists in source_repo
        let brCheck = try await Self.runGit(cwd: repo, ["show-ref", "--verify", "refs/heads/\(branch)"])
        #expect(brCheck.exitCode == 0)
    }

    // MARK: - 3. Git Worktree Mode, auto_commit=false & delete_branch

    @Test("git worktree mode works end-to-end, respects auto_commit=false and delete_branch=true")
    func gitWorktreeAndDeleteBranch() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        let repo = try await env.makeGitRepo()
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])

        let slot1Dir = env.slotsRoot.appendingPathComponent("slot-1").path
        let inoBefore = Self.dirInode(slot1Dir)!

        let acq = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("git"),
            "git_strategy": .string("worktree"),
            "source_repo": .string(repo.path),
            "branch": .string("gemini/custom-wt-branch"),
        ])
        #expect(!acq.isError, "worktree acquire failed: \(acq.payload)")
        #expect(acq.payload["git_strategy"]?.stringValue == "worktree")
        let workDir = try #require(acq.payload["work_dir"]?.stringValue)
        let leaseId = try #require(acq.payload["lease_id"]?.stringValue)

        // Worktree .git is a regular file pointing to main repo
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: "\(workDir)/.git", isDirectory: &isDir))
        #expect(isDir.boolValue == false)

        // Uncommitted file + auto_commit: false -> nothing committed
        try "draft\n".write(toFile: "\(workDir)/draft.txt", atomically: true, encoding: .utf8)
        let harvNoCommit = await env.manager.execute(args: [
            "action": .string("harvest"),
            "slot": .string(leaseId),
            "auto_commit": .bool(false),
            "create_patch": .bool(false),
        ])
        #expect(!harvNoCommit.isError)
        #expect(harvNoCommit.payload["harvest"]?["committed_new"]?.boolValue == false)
        #expect(harvNoCommit.payload["harvest"]?["ahead_commits"]?.intValue == 0)
        #expect(harvNoCommit.payload["harvest"]?["patch_path"] == .null)

        // Release with delete_branch=true removes worktree & branch, keeps inode
        let rel = await env.manager.execute(args: [
            "action": .string("release"),
            "slot": .string("slot-1"),
            "delete_branch": .bool(true),
        ])
        #expect(!rel.isError)
        #expect(rel.payload["branch_preserved"]?.boolValue == false)
        #expect(Self.dirInode(slot1Dir) == inoBefore)

        // Confirm branch was deleted from source_repo while main remains intact
        var envVars = ProcessInfo.processInfo.environment
        envVars["GIT_CONFIG_GLOBAL"] = "/dev/null"
        let checkDel = try await SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: ["-C", repo.path, "show-ref", "--verify", "--quiet", "refs/heads/gemini/custom-wt-branch"],
            environment: envVars
        )
        #expect(checkDel.exitCode != 0)
        _ = try await Self.runGit(cwd: repo, ["show-ref", "--verify", "--quiet", "refs/heads/main"])
    }

    // MARK: - 4. Pack Mode, Input/Output Filtering & Export

    @Test("pack mode stages BRIEF.md + safe inputs, filters sensitive/symlink outputs, and exports cleanly")
    func packModeLifecycle() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])

        let fixturesDir = env.root.appendingPathComponent("inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: fixturesDir, withIntermediateDirectories: true)
        let specFile = fixturesDir.appendingPathComponent("spec.md")
        let envExample = fixturesDir.appendingPathComponent(".env.example")
        let briefSrc = fixturesDir.appendingPathComponent("brief_src.md")
        try "Spec content".write(to: specFile, atomically: true, encoding: .utf8)
        try "TOKEN=example".write(to: envExample, atomically: true, encoding: .utf8)
        try "# Task Brief\nDeliver report.md".write(to: briefSrc, atomically: true, encoding: .utf8)

        let slot1Dir = env.slotsRoot.appendingPathComponent("slot-1").path
        let inoBefore = Self.dirInode(slot1Dir)!

        let acq = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("pack"),
            "brief_file": .string(briefSrc.path),
            "input_files": .array([.string(specFile.path), .string(envExample.path)]),
            "expected_outputs": .array([.string("report.md")]),
        ])
        #expect(!acq.isError, "pack acquire failed: \(acq.payload)")
        let packDir = try #require(acq.payload["pack_dir"]?.stringValue)
        let leaseId = try #require(acq.payload["lease_id"]?.stringValue)
        let staged = acq.payload["staged_inputs"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(staged == ["spec.md", ".env.example"])
        #expect(try String(contentsOfFile: "\(packDir)/BRIEF.md", encoding: .utf8).contains("Deliver report.md"))
        #expect(FileManager.default.fileExists(atPath: "\(packDir)/inputs/spec.md"))
        #expect(FileManager.default.fileExists(atPath: "\(packDir)/inputs/.env.example"))

        // Populate outputs with safe files, sensitive .env, .env/ dir, and a symlink escape
        let outputsDir = "\(packDir)/outputs"
        try "# Final Report\nDone".write(toFile: "\(outputsDir)/report.md", atomically: true, encoding: .utf8)
        try "SAMPLE=1".write(toFile: "\(outputsDir)/.env.example", atomically: true, encoding: .utf8)
        try "SECRET=nope".write(toFile: "\(outputsDir)/.env", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(outputsDir)/sub/.env", withIntermediateDirectories: true)
        try "NESTED=nope".write(toFile: "\(outputsDir)/sub/.env/config.txt", atomically: true, encoding: .utf8)
        let outsideSecret = env.root.appendingPathComponent("outside.txt")
        try "outside-data".write(to: outsideSecret, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: "\(outputsDir)/escape.txt", withDestinationPath: outsideSecret.path)

        let exportDir = env.root.appendingPathComponent("pack-export", isDirectory: true)
        let harv = await env.manager.execute(args: [
            "action": .string("harvest"),
            "slot": .string(leaseId),
            "export_dir": .string(exportDir.path),
        ])
        #expect(!harv.isError, "pack harvest failed: \(harv.payload)")
        let manifest = harv.payload["harvest"]
        let exportedFiles = manifest?["output_files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let skippedSens = manifest?["skipped_sensitive"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let skippedUnsafe = manifest?["skipped_unsafe"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(exportedFiles.contains("report.md"))
        #expect(exportedFiles.contains(".env.example"))
        #expect(!exportedFiles.contains(".env"))
        #expect(!exportedFiles.contains("sub/.env/config.txt"))
        #expect(!exportedFiles.contains("escape.txt"))
        #expect(skippedSens.contains(".env"))
        #expect(skippedSens.contains("sub/.env"))
        #expect(skippedUnsafe.contains("escape.txt"))
        #expect(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("report.md").path))
        #expect(!FileManager.default.fileExists(atPath: exportDir.appendingPathComponent(".env").path))
        #expect(!FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("sub/.env/config.txt").path))
        #expect(!FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("escape.txt").path))

        let rel = await env.manager.execute(args: ["action": .string("release"), "slot": .string(leaseId)])
        #expect(!rel.isError)
        #expect(Self.dirInode(slot1Dir) == inoBefore)
    }

    // MARK: - 5. Security Validation & Redlines

    @Test("rejects main/master branches, lease_id path traversal, invalid slot IDs, and NUL bytes")
    func branchAndIdentifierSecurityValidation() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        let repo = try await env.makeGitRepo()
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])

        for badBranch in ["main", "master", "MAIN", "Master", "HEAD", "refs/heads/main", "a..b", "-bad"] {
            let res = await env.manager.execute(args: [
                "action": .string("acquire"),
                "mode": .string("git"),
                "source_repo": .string(repo.path),
                "branch": .string(badBranch),
            ])
            #expect(res.isError, "Expected branch '\(badBranch)' to be rejected")
        }

        for badLease in ["../../etc/passwd", "../slot-1", "....", "foo..bar", ".hidden", "abc", "slot-0", "slot-9", "a/b"] {
            let st = await env.manager.execute(args: ["action": .string("status"), "slot": .string(badLease)])
            #expect(st.isError, "Expected status identifier '\(badLease)' to be rejected")
            let rel = await env.manager.execute(args: ["action": .string("release"), "slot": .string(badLease)])
            #expect(rel.isError, "Expected release identifier '\(badLease)' to be rejected")
        }

        let nulRes = await env.manager.execute(args: ["action": .string("status"), "slot": .string("slot-1\0evil")])
        #expect(nulRes.isError)
    }

    @Test("blocks .env inputs/commits/renames, Seatbelt dirs, LaunchAgents, and export_dir overlap")
    func envAndExportDirRedlines() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        let repo = try await env.makeGitRepo()
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])

        // Block .env and .env.local and symlink in pack input_files / brief_file
        let badDir = env.root.appendingPathComponent("bad-inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        let dotEnv = badDir.appendingPathComponent(".env")
        let dotEnvLocal = badDir.appendingPathComponent(".env.local")
        let normalFile = badDir.appendingPathComponent("note.md")
        let linkFile = badDir.appendingPathComponent("link.md")
        try "K=V".write(to: dotEnv, atomically: true, encoding: .utf8)
        try "K=V".write(to: dotEnvLocal, atomically: true, encoding: .utf8)
        try "ok".write(to: normalFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: linkFile.path, withDestinationPath: normalFile.path)

        for blocked in [dotEnv.path, dotEnvLocal.path, linkFile.path] {
            let res = await env.manager.execute(args: [
                "action": .string("acquire"),
                "mode": .string("pack"),
                "input_files": .array([.string(blocked)]),
            ])
            #expect(res.isError, "Expected input_file '\(blocked)' to be blocked")
        }
        let badBrief = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("pack"),
            "brief_file": .string(dotEnv.path),
        ])
        #expect(badBrief.isError)

        // Block all 7 macOS Seatbelt dirs as source_repo
        for seatbeltDir in [".local", ".npm", ".nvm", ".cache", ".cargo", ".bun", ".deno"] {
            let seatbeltRepo = await env.manager.execute(args: [
                "action": .string("acquire"),
                "mode": .string("git"),
                "source_repo": .string("~/\(seatbeltDir)"),
            ])
            #expect(seatbeltRepo.isError, "Expected Seatbelt dir ~/\(seatbeltDir) to be blocked")
        }

        // Block source_repo overlapping slots_root
        let nestedRepo = env.slotsRoot.appendingPathComponent("nested-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedRepo, withIntermediateDirectories: true)
        try await Self.runGit(cwd: nestedRepo, ["init", "-b", "main"])
        try "x\n".write(to: nestedRepo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await Self.runGit(cwd: nestedRepo, ["add", "a.txt"])
        try await Self.runGit(cwd: nestedRepo, ["-c", "user.name=T", "-c", "user.email=t@l", "commit", "-m", "init"])
        let overlapRepo = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("git"),
            "source_repo": .string(nestedRepo.path),
        ])
        #expect(overlapRepo.isError)

        // Acquire a pack slot to test export_dir rejections
        let acq = await env.manager.execute(args: ["action": .string("acquire"), "mode": .string("pack"), "slot": .string("slot-1")])
        #expect(!acq.isError)
        let leaseId = try #require(acq.payload["lease_id"]?.stringValue)
        let slot1Path = env.slotsRoot.appendingPathComponent("slot-1").path

        let exportLink = env.root.appendingPathComponent("export-link")
        let realExport = env.root.appendingPathComponent("real-export", isDirectory: true)
        try FileManager.default.createDirectory(at: realExport, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: exportLink.path, withDestinationPath: realExport.path)

        let badExports = [
            slot1Path,
            "\(slot1Path)/nested",
            env.slotsRoot.path,
            env.root.path,
            "~/Library/LaunchAgents",
            "~/Library/LaunchAgents/sub",
            "/Library/LaunchDaemons",
            "~/.local/bin",
            "~/.ssh",
            "/etc/gdd-export",
            exportLink.path,
        ]
        for badExp in badExports {
            let h = await env.manager.execute(args: [
                "action": .string("harvest"),
                "slot": .string(leaseId),
                "export_dir": .string(badExp),
            ])
            #expect(h.isError, "Expected export_dir '\(badExp)' to be rejected")
        }

        // Release slot-1 with force=true
        let rel1 = await env.manager.execute(args: ["action": .string("release"), "slot": .string(leaseId), "force": .bool(true)])
        #expect(!rel1.isError)

        // Test committed .env rejection during git harvest
        let gitAcq = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("git"),
            "slot": .string("slot-2"),
            "source_repo": .string(repo.path),
        ])
        #expect(!gitAcq.isError)
        let workDir = try #require(gitAcq.payload["work_dir"]?.stringValue)
        let gitLease = try #require(gitAcq.payload["lease_id"]?.stringValue)
        try "LEAK=1\n".write(toFile: "\(workDir)/.env", atomically: true, encoding: .utf8)
        try await Self.runGit(cwd: URL(fileURLWithPath: workDir), ["add", ".env"])
        try await Self.runGit(cwd: URL(fileURLWithPath: workDir), ["-c", "user.name=T", "-c", "user.email=t@l", "commit", "-m", "oops"])

        let taintedHarvest = await env.manager.execute(args: ["action": .string("harvest"), "slot": .string(gitLease)])
        #expect(taintedHarvest.isError)
        #expect(taintedHarvest.payload["error"]?.stringValue?.contains(".env") == true)
    }

    // MARK: - 6. TTL Expiration & Reclaim

    @Test("TTL expiry shows state=expired and reclaim_expired=true reclaims slot preserving inode")
    func ttlExpirationAndReclaim() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(1)])

        let slot1Dir = env.slotsRoot.appendingPathComponent("slot-1").path
        let inoBefore = Self.dirInode(slot1Dir)!

        let acq1 = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("pack"),
            "ttl_sec": .int(1),
            "brief": .string("short lease"),
        ])
        #expect(!acq1.isError)
        let lease1 = try #require(acq1.payload["lease_id"]?.stringValue)

        // Wait past 1-second TTL
        try await Task.sleep(nanoseconds: 1_150_000_000)

        let st = await env.manager.execute(args: ["action": .string("status")])
        #expect(st.payload["expired"]?.intValue == 1)
        #expect(st.payload["busy"]?.intValue == 0)
        #expect(st.payload["slots"]?.arrayValue?.first?["state"]?.stringValue == "expired")

        // Without reclaim_expired, acquire fails because slot-1 is not idle
        let failAcq = await env.manager.execute(args: ["action": .string("acquire"), "mode": .string("pack")])
        #expect(failAcq.isError)

        // With reclaim_expired=true, slot-1 is reclaimed cleanly with inode preserved
        let acq2 = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("pack"),
            "reclaim_expired": .bool(true),
            "brief": .string("reclaimed lease"),
        ])
        #expect(!acq2.isError, "reclaim acquire failed: \(acq2.payload)")
        let lease2 = try #require(acq2.payload["lease_id"]?.stringValue)
        #expect(lease2 != lease1)
        let reclaimed = acq2.payload["reclaimed_slots"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(reclaimed == ["slot-1"])
        #expect(Self.dirInode(slot1Dir) == inoBefore)
    }

    // MARK: - 7. Bind Errors, Idempotent Release, Staged Secret Unstage & Corrupt State Recovery

    @Test("bind rejects idle slot and bad job_id; staged .env is unstaged on harvest; init recovers corrupt slots.json")
    func edgeCasesAndCorruptRecovery() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        let repo = try await env.makeGitRepo()
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])

        let slot1Path = env.slotsRoot.appendingPathComponent("slot-1").path
        let inoBefore = Self.dirInode(slot1Path)!

        // Binding an idle slot fails
        let bindIdle = await env.manager.execute(args: ["action": .string("bind"), "slot": .string("slot-1"), "job_id": .string("job-1")])
        #expect(bindIdle.isError)

        // Releasing an already-idle slot succeeds cleanly preserving inode
        let relIdle = await env.manager.execute(args: ["action": .string("release"), "slot": .string("slot-1")])
        #expect(!relIdle.isError)
        #expect(relIdle.payload["already_idle"]?.boolValue == true)
        #expect(Self.dirInode(slot1Path) == inoBefore)

        // Acquire git slot, manually stage .env alongside safe.txt -> harvest unstages .env and commits only safe.txt
        let acq = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("git"),
            "slot": .string("slot-1"),
            "source_repo": .string(repo.path),
        ])
        #expect(!acq.isError)
        let leaseId = try #require(acq.payload["lease_id"]?.stringValue)
        let workDir = try #require(acq.payload["work_dir"]?.stringValue)

        // Invalid job_id rejected by bind
        let badBind = await env.manager.execute(args: ["action": .string("bind"), "slot": .string(leaseId), "job_id": .string("../evil")])
        #expect(badBind.isError)

        try "SECRET=123\n".write(toFile: "\(workDir)/.env", atomically: true, encoding: .utf8)
        try "ok\n".write(toFile: "\(workDir)/safe.txt", atomically: true, encoding: .utf8)
        try await Self.runGit(cwd: URL(fileURLWithPath: workDir), ["add", ".env", "safe.txt"])

        let harv = await env.manager.execute(args: ["action": .string("harvest"), "slot": .string(leaseId)])
        #expect(!harv.isError, "harvest should unstage .env and commit safe.txt: \(harv.payload)")
        let changed = harv.payload["harvest"]?["changed_files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let skipped = harv.payload["harvest"]?["skipped_sensitive"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(changed == ["safe.txt"])
        #expect(skipped.contains(".env"))

        _ = await env.manager.execute(args: ["action": .string("release"), "slot": .string(leaseId)])
        #expect(Self.dirInode(slot1Path) == inoBefore)

        // Corrupt slots.json: status fails closed; init backs up and recovers cleanly
        let stateFile = env.stateDir.appendingPathComponent("slots.json")
        try "{not valid json".write(to: stateFile, atomically: true, encoding: .utf8)
        let failStatus = await env.manager.execute(args: ["action": .string("status")])
        #expect(failStatus.isError)

        let recInit = await env.manager.execute(args: ["action": .string("init"), "count": .int(2)])
        #expect(!recInit.isError)
        #expect(recInit.payload["recovered_from_corrupt"]?.stringValue != nil)
        #expect(Self.dirInode(slot1Path) == inoBefore)
    }

    // MARK: - 8. Concurrent Acquire Safety, Read-Only Cleanup & Rename Smuggling Defense

    @Test("concurrent 4-slot acquire assigns distinct slots without races and cleans read-only children preserving inodes")
    func concurrentAcquireAndReadOnlyCleanup() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(4)])

        var beforeInodes: [String: UInt64] = [:]
        for idx in 1...4 {
            let sid = "slot-\(idx)"
            let ino: UInt64 = try #require(Self.dirInode(env.slotsRoot.appendingPathComponent(sid).path))
            beforeInodes[sid] = ino
        }

        // Acquire all 4 slots concurrently
        let manager = env.manager
        let results: [ToolCallOutcome] = await withTaskGroup(of: ToolCallOutcome.self) { group in
            for idx in 1...4 {
                group.addTask {
                    await manager.execute(args: [
                        "action": .string("acquire"),
                        "mode": .string("pack"),
                        "task_id": .string("parallel-\(idx)"),
                        "brief": .string("Parallel task \(idx)"),
                    ])
                }
            }
            var collected: [ToolCallOutcome] = []
            for await r in group { collected.append(r) }
            return collected
        }

        #expect(results.count == 4)
        let assignedSlots = Set(results.compactMap { $0.payload["slot_id"]?.stringValue })
        let assignedLeases = Set(results.compactMap { $0.payload["lease_id"]?.stringValue })
        #expect(results.allSatisfy { !$0.isError })
        #expect(assignedSlots == ["slot-1", "slot-2", "slot-3", "slot-4"])
        #expect(assignedLeases.count == 4)

        // Single-slot status lookup by lease_id works cleanly
        let sampleLease = try #require(assignedLeases.first)
        let singleStatus = await env.manager.execute(args: ["action": .string("status"), "slot": .string(sampleLease)])
        #expect(!singleStatus.isError)
        #expect(singleStatus.payload["slot"]?["lease_id"]?.stringValue == sampleLease)

        // Create read-only dir (0555) and read-only file (0444) inside slot-1, then force-release all 4
        let roDir = env.slotsRoot.appendingPathComponent("slot-1/ro_dir")
        let roFile = roDir.appendingPathComponent("locked.dat")
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        try "readonly".write(to: roFile, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(roFile.path, 0o444)
        _ = Darwin.chmod(roDir.path, 0o555)

        for sid in ["slot-1", "slot-2", "slot-3", "slot-4"] {
            let rel = await env.manager.execute(args: ["action": .string("release"), "slot": .string(sid), "force": .bool(true)])
            #expect(!rel.isError, "release \(sid) failed: \(rel.payload)")
            let afterIno = Self.dirInode(env.slotsRoot.appendingPathComponent(sid).path)
            #expect(afterIno == beforeInodes[sid])
        }
    }

    @Test("git mv smuggling from sensitive filename to .env.example is unstaged and blocked on harvest")
    func gitRenameSmugglingBlocked() async throws {
        let env = try TestEnv()
        defer { env.cleanup() }
        // Create a source repo that already tracks a sensitive-named file (`prod_secret.txt`)
        let repo = try await env.makeGitRepo(name: "rename-repo")
        try "TOP_SECRET=999\n".write(to: repo.appendingPathComponent("prod_secret.txt"), atomically: true, encoding: .utf8)
        try await Self.runGit(cwd: repo, ["add", "prod_secret.txt"])
        try await Self.runGit(cwd: repo, ["-c", "user.name=T", "-c", "user.email=t@l", "commit", "-m", "track sensitive"])

        _ = await env.manager.execute(args: ["action": .string("init"), "count": .int(1)])
        let acq = await env.manager.execute(args: [
            "action": .string("acquire"),
            "mode": .string("git"),
            "source_repo": .string(repo.path),
        ])
        #expect(!acq.isError)
        let leaseId = try #require(acq.payload["lease_id"]?.stringValue)
        let workDir = try #require(acq.payload["work_dir"]?.stringValue)

        // Stage a rename from sensitive file to benign `.env.example`, plus a normal safe file
        try await Self.runGit(cwd: URL(fileURLWithPath: workDir), ["mv", "prod_secret.txt", ".env.example"])
        try "normal\n".write(toFile: "\(workDir)/normal.txt", atomically: true, encoding: .utf8)

        let harv = await env.manager.execute(args: ["action": .string("harvest"), "slot": .string(leaseId)])
        #expect(!harv.isError, "harvest failed: \(harv.payload)")
        let changed = harv.payload["harvest"]?["changed_files"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let skipped = harv.payload["harvest"]?["skipped_sensitive"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(changed == ["normal.txt"])
        #expect(!changed.contains(".env.example"))
        #expect(skipped.contains("prod_secret.txt"))
    }
}
