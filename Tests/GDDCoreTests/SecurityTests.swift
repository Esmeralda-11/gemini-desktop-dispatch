import Darwin
import Foundation
import Testing
@testable import GDDCore

@Suite("Security Redlines and Scrubbing")
struct SecurityTests {
    @Test("Sensitive path blocks .env variants and .env/ directory while exempting examples")
    func envSensitivePatterns() {
        #expect(Security.isSensitivePath(".env") == true)
        #expect(Security.isSensitivePath("/repo/.env") == true)
        #expect(Security.isSensitivePath("/repo/.env/config.txt") == true)
        #expect(Security.isSensitivePath("/repo/.env.local") == true)
        #expect(Security.isSensitivePath("/repo/.env.production") == true)
        #expect(Security.isSensitivePath("/repo/prod.env") == true)
        #expect(Security.isSensitivePath("/repo/.envrc") == true)
        #expect(Security.isSensitivePath("/repo/.env.example/nested.txt") == true)

        #expect(Security.isSensitivePath(".env.example") == false)
        #expect(Security.isSensitivePath("/repo/.env.sample") == false)
        #expect(Security.isSensitivePath("/repo/.env.template") == false)
    }

    @Test("Sensitive path blocks credentials, SSH keys, and cloud configs")
    func credentialPaths() {
        #expect(Security.isSensitivePath("/Users/alice/.ssh/id_rsa") == true)
        #expect(Security.isSensitivePath("/Users/alice/.aws/credentials") == true)
        #expect(Security.isSensitivePath("/Users/alice/.kube/config") == true)
        #expect(Security.isSensitivePath("/Users/alice/.gcloud/adc.json") == true)
        #expect(Security.isSensitivePath("/repo/cert.pem") == true)
        #expect(Security.isSensitivePath("/repo/server.key") == true)
        #expect(Security.isSensitivePath("/repo/my_api_key.txt") == true)
    }

    @Test("Forbidden mount trees, exact roots, and all 7 Seatbelt dirs are blocked while /tmp is allowed")
    func mountFolderRedlines() throws {
        for forbidden in ["/", "/Users", "/Volumes", "/Applications", "/etc", "/private/var", "/var", "/usr", "/System", "/Library"] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateMountFolderPath(forbidden)
            }
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateMountFolderPath("~")
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateMountFolderPath("~/.ssh")
        }
        for seatbeltDir in [".local", ".npm", ".nvm", ".cache", ".cargo", ".bun", ".deno"] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateMountFolderPath("~/\(seatbeltDir)")
            }
            #expect(throws: SecurityError.self) {
                _ = try Security.validateMountFolderPath("~/\(seatbeltDir)/subdir")
            }
        }

        // /tmp resolves to /private/tmp which is NOT in /private/var
        let tmpDir = "/tmp/gdd-mount-check-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }
        let validated = try Security.validateMountFolderPath(tmpDir)
        #expect(validated.hasPrefix("/private/tmp/"))
    }

    @Test("Forbidden output patterns block macOS shell RCs and LaunchAgents/Daemons only")
    func outputPathRedlines() throws {
        for badOut in [
            "~/.zshrc",
            "~/.bashrc",
            "~/.zprofile",
            "~/.zshenv",
            "~/.bash_profile",
            "~/.profile",
            "~/.gitconfig",
            "~/Library/LaunchAgents/com.evil.plist",
            "/Library/LaunchDaemons/com.evil.plist",
            "/tmp/out.txt\0evil",
            "/tmp/out\nnewline.md",
        ] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateOutputPath(badOut)
            }
        }

        // Non-macOS script/startup filenames are not blocked on macOS-only build.
        #expect(Security.isForbiddenOutputPath("/tmp/docs/profile.ps1") == false)
        #expect(Security.isForbiddenOutputPath("/tmp/docs/Start Menu/Programs/Startup/note.md") == false)

        let goodOut = "/tmp/gdd-out-\(UUID().uuidString)/result.md"
        let resolved = try Security.validateOutputPath(goodOut)
        #expect(resolved.hasSuffix("/result.md"))

        let written = try Security.writeExplicitOutput(to: goodOut, content: "hello")
        defer { try? FileManager.default.removeItem(atPath: (written as NSString).deletingLastPathComponent) }
        #expect(try String(contentsOfFile: written, encoding: .utf8) == "hello")
    }

    @Test("classifyRepoRelativePath handles deleted/renamed non-existent files via canonicalizePath while blocking symlinks")
    func symlinkContainmentAndDeletedPaths() throws {
        let base = "/tmp/gdd-sec-\(UUID().uuidString)"
        let repo = "\(base)/repo"
        let outside = "\(base)/outside.txt"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try "secret-outside".write(toFile: outside, atomically: true, encoding: .utf8)
        try "safe-inside".write(toFile: "\(repo)/safe.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: "\(repo)/escape_link.txt", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: "\(repo)/escape_dir", withDestinationPath: base)
        defer { try? FileManager.default.removeItem(atPath: base) }

        let repoReal = try Security.validateMountFolderPath(repo)

        let safeRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "safe.txt")
        #expect(safeRes.kind == .ok)

        // Deleted file & deleted nested directory must still classify as `.ok` (not dropped!)
        let deletedRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "deleted.swift")
        #expect(deletedRes.kind == .ok)
        #expect(deletedRes.relativePath == "deleted.swift")

        let deletedNestedRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "removed_dir/old_name.swift")
        #expect(deletedNestedRes.kind == .ok)
        #expect(deletedNestedRes.relativePath == "removed_dir/old_name.swift")

        // Deleted sensitive file must still classify as `.sensitive`
        let deletedEnv = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: ".env")
        #expect(deletedEnv.kind == .sensitive)

        // Symlinks (leaf or intermediate dir, existing or non-existent target) must remain `.unsafe`
        let linkRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "escape_link.txt")
        #expect(linkRes.kind == .unsafe)

        let linkDirMissing = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "escape_dir/missing.txt")
        #expect(linkDirMissing.kind == .unsafe)

        let traversalRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "../outside.txt")
        #expect(traversalRes.kind == .unsafe)

        // validateInputFile also rejects leaf symlink
        #expect(throws: SecurityError.symlinkRejected("\(repo)/escape_link.txt")) {
            _ = try Security.validateInputFile("\(repo)/escape_link.txt")
        }
    }

    @Test("pathsOverlap detects case-insensitive exact and parent-child overlap without false positives")
    func pathsOverlapChecks() throws {
        let base = "/tmp/gdd-overlap-\(UUID().uuidString)"
        let slot1 = "\(base)/slot-1"
        let slot1Sub = "\(base)/slot-1/workspace"
        let slot2 = "\(base)/slot-2"
        let slot10 = "\(base)/slot-10"
        try FileManager.default.createDirectory(atPath: slot1Sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: slot2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: slot10, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }

        #expect(Security.pathsOverlap(slot1, slot1) == true)
        #expect(Security.pathsOverlap(slot1, slot1.uppercased()) == true)
        #expect(Security.pathsOverlap(slot1, "/private" + slot1) == true)
        #expect(Security.pathsOverlap(slot1, slot1Sub) == true)
        #expect(Security.pathsOverlap(slot1Sub, slot1) == true)
        #expect(Security.pathsOverlap(slot1, slot2) == false)
        #expect(Security.pathsOverlap(slot1, slot10) == false)
    }

    @Test("NUL bytes are rejected across Security validators")
    func nulByteRejection() {
        #expect(Security.containsNul("abc\0def") == true)
        #expect(throws: SecurityError.self) {
            try Security.validateJobId("job\0bad")
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateInputFile("/tmp/test\0.txt")
        }
    }

    @Test("scrubSecrets redacts tokens and PEM blocks without corrupting identifiers containing sk-")
    func secretScrubbingAnchoredSk() {
        // Legitimate source identifiers containing `sk-` must NEVER be corrupted!
        let benignCode = """
        let scheduler = "task-scheduler-1234567890abcdef"
        let cache = "disk-cache-directory-1234567890"
        let ext = "flask-sqlalchemy-extension"
        let img = "mask-image-composite-1234567890"
        let region = "asianfooddelivery123456"
        """
        #expect(Security.scrubSecrets(benignCode) == benignCode)

        let input = """
        google=AIzaSyDummyKey1234567890abcdef
        auth=Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.abc.def=
        oauth=ya29.a0AfH6SMBxDummyToken12345
        openai=sk-proj-1234567890abcdef123456
        bare_sk="sk-1234567890abcdef123456"
        gh1=ghp_1234567890abcdef12345678
        gh2=gho_1234567890abcdef12345678
        gh3=github_pat_11ABCDEF0123456789_xyz
        aws1=AKIAIOSFODNN7EXAMPLE
        aws2=ASIAIOSFODNN7EXAMPLE
        slack=xoxb-1234567890-abcdef123456
        header=x-goog-api-key: supersecretvalue
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAtestkeyline1
        testkeyline2
        -----END RSA PRIVATE KEY-----
        -----BEGIN PGP PRIVATE KEY BLOCK-----
        lQOYBFtestpgpkeyblock
        -----END PGP PRIVATE KEY BLOCK-----
        """
        let scrubbed = Security.scrubSecrets(input)
        #expect(!scrubbed.contains("AIzaSyDummyKey"))
        #expect(!scrubbed.contains("eyJhbGci"))
        #expect(!scrubbed.contains("ya29.a0Af"))
        #expect(!scrubbed.contains("sk-proj-"))
        #expect(!scrubbed.contains("sk-123456"))
        #expect(!scrubbed.contains("ghp_12345"))
        #expect(!scrubbed.contains("gho_12345"))
        #expect(!scrubbed.contains("github_pat_11"))
        #expect(!scrubbed.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!scrubbed.contains("ASIAIOSFODNN7EXAMPLE"))
        #expect(!scrubbed.contains("xoxb-1234567890"))
        #expect(!scrubbed.contains("supersecretvalue"))
        #expect(!scrubbed.contains("MIIEowIBAAKCAQEAtestkeyline1"))
        #expect(!scrubbed.contains("lQOYBFtestpgpkeyblock"))
        #expect(scrubbed.contains("[REDACTED]"))
    }

    @Test("isIsolatedSlotPath normalizes case/traversal, writeExplicitOutput enforces 0600, and scrubSecrets covers Basic & x-api-key")
    func isolatedSlotPathPrivateOutputAndExtendedSecretPatterns() throws {
        // 1. Unified isolated slot path check (case-insensitive, canonicalized against '..' traversal).
        #expect(Security.isIsolatedSlotPath("~/gemini-slots/slot-1") == true)
        #expect(Security.isIsolatedSlotPath("/tmp/GEMINI-SLOTS/SLOT-6/") == true)
        #expect(Security.isIsolatedSlotPath("/Users/alice/gemini-slots/slot-2/workspace") == true)
        #expect(Security.isIsolatedSlotPath("/Users/alice/gemini-slots") == false)
        #expect(Security.isIsolatedSlotPath("/Users/alice/Documents/private-vault") == false)
        #expect(Security.isIsolatedSlotPath("/tmp/gemini-slots/slot-1/../../private-vault") == false)
        #expect(Security.isIsolatedSlotPath("   ") == false)

        // 2. writeExplicitOutput enforces 0600 private permissions atomically.
        let outDir = "/tmp/gdd-priv-out-\(UUID().uuidString)"
        let outFile = "\(outDir)/report.md"
        defer { try? FileManager.default.removeItem(atPath: outDir) }
        let writtenPath = try Security.writeExplicitOutput(to: outFile, content: "private report")
        var st = stat()
        #expect(stat(writtenPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        var dirSt = stat()
        #expect(stat(outDir, &dirSt) == 0)
        #expect((dirSt.st_mode & 0o777) == 0o700)

        // 3. Authorization: Basic and x-api-key scrubbing (case-insensitive) without harming benign code identifiers.
        let benignIdentifiers = """
        let id1 = "sk-scheduler"
        let id2 = "task-scheduler-1234567890abcdef"
        let headerKey = "x-api-key"
        let headerConst = "x-api-key-header = default_header"
        let placeholder = "x-api-key: <YOUR_API_KEY>"
        let shortBasic = "Authorization: Basic short"
        """
        #expect(Security.scrubSecrets(benignIdentifiers) == benignIdentifiers)

        let secretSamples = """
        h1 = Authorization: Basic dXNlcjpzdXBlcnNlY3JldHBhc3M=
        h2 = authorization:   basic   YWRtaW46cGFzc3dvcmQxMjM0NTY=
        h3 = x-api-key: live_key_9876543210abcdef
        h4 = X-API-KEY=prod_secret_token_12345678
        h5 = "note":"X-Api-Key: json_embedded_secret_12345"
        """
        let scrubbedSamples = Security.scrubSecrets(secretSamples)
        #expect(!scrubbedSamples.contains("dXNlcjpzdXBlcnNlY3JldHBhc3M="))
        #expect(!scrubbedSamples.contains("YWRtaW46cGFzc3dvcmQxMjM0NTY="))
        #expect(!scrubbedSamples.contains("live_key_9876543210abcdef"))
        #expect(!scrubbedSamples.contains("prod_secret_token_12345678"))
        #expect(!scrubbedSamples.contains("json_embedded_secret_12345"))
        // Closing JSON quote must remain intact.
        #expect(scrubbedSamples.contains(#""note":"[REDACTED]""#))
    }

    @Test("v5.3.0 P0: validateOutputPath blocks app bundles, host hooks, toolchain dirs, and DB state files while allowing runs/outputs; SubprocessRunner kills entire process group")
    func outputPathHardeningAndSubprocessProcessGroupKill() async throws {
        let stateDir = GDDPaths.stateDirectoryURL.path
        for forbidden in [
            "~/Applications/gdd.app/Contents/MacOS/gdd",
            "/Applications/Fake.app/Contents/MacOS/fake",
            "~/.local/bin/gemini-api",
            "~/.npm/malicious.js",
            "~/.gemini/config/plugins/gemini-desktop-dispatch/hooks.json",
            "~/.codex/hooks.json",
            "~/.codex/config.toml",
            "~/.cursor/mcp.json",
            "~/Library/Application Support/Claude/claude_desktop_config.json",
            "\(stateDir)/gdd.sqlite3",
            "\(stateDir)/stage_prefs.json",
            "/tmp/custom.app/Contents/Info.plist",
        ] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateOutputPath(forbidden)
            }
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateOutputDirectoryPath("~/Applications/gdd.app/Contents/MacOS")
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateOutputDirectoryPath("~/.local/bin")
        }

        // Default internal run output path under <stateDir>/runs/<id>/outputs/ remains allowed.
        let allowedRunOut = "\(stateDir)/runs/job-test-allow/outputs/job-test-allow.png"
        let validAllowed = try Security.validateOutputPath(allowedRunOut)
        #expect(validAllowed.hasSuffix("/runs/job-test-allow/outputs/job-test-allow.png"))

        // SubprocessRunner spawns in isolated process group and kills spawned grandchild on timeout.
        let pidFile = "/tmp/gdd-pgkill-\(UUID().uuidString.prefix(8)).pid"
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        let res = try await SubprocessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "/bin/sleep 30 & echo $! > \(pidFile); wait"],
            timeoutSeconds: 0.6
        )
        #expect(res.timedOut == true)
        if let rawPid = try? String(contentsOfFile: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let grandchildPid = Int32(rawPid), grandchildPid > 0
        {
            var alive = true
            for _ in 0..<25 {
                if Darwin.kill(grandchildPid, 0) != 0 && errno == ESRCH {
                    alive = false
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            #expect(alive == false)
        }
    }

    @Test("v5.3.0 blind-review regressions: grandchild SIGKILL after parent exit, 256KB stdin + early cancel FD stability, 0755 parent dir preserved, extended host hooks & narrowed plugins guard")
    func blindReviewSubprocessSandboxAndManifestRegressions() async throws {
        // 1. Extended forbidden output targets (host hooks + cross-job run metadata), while runs/<id>/outputs/ stays allowed.
        let stateDir = GDDPaths.stateDirectoryURL.path
        for forbidden in [
            "~/.gemini/settings.json",
            "~/.claude/settings.json",
            "~/.claude.json",
            "~/.cursor/hooks.json",
            "~/.codex/skills/injected.md",
            "/tmp/project/.vscode/tasks.json",
            "/tmp/project/.vscode/mcp.json",
            "\(stateDir)/runs/job-other/verify.json",
            "\(stateDir)/runs/job-other/STATUS.json",
        ] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateOutputPath(forbidden)
            }
        }
        #expect(VerifyGate.isProtectedManifestPath("src/plugins/auth.ts") == false)
        #expect(VerifyGate.isProtectedManifestPath("Sources/App/Plugins/Theme.swift") == false)
        #expect(VerifyGate.isProtectedManifestPath("Plugins/CodeGen/plugin.swift") == true)
        #expect(VerifyGate.isProtectedManifestPath(".gemini/config/plugins/gdd/hooks.json") == true)

        // 2. Existing 0755 user output directory MUST keep 0755 mode when writing output file (file itself is 0600).
        let tmpDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gdd-sec-perm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        _ = Darwin.chmod(tmpDir.path, 0o755)
        let outPath = tmpDir.appendingPathComponent("report.md").path
        _ = try Security.writeExplicitOutput(to: outPath, content: "hello\n")
        var dirSt = Darwin.stat()
        #expect(Darwin.lstat(tmpDir.path, &dirSt) == 0)
        #expect((dirSt.st_mode & 0o777) == 0o755)
        var fileSt = Darwin.stat()
        #expect(Darwin.lstat(outPath, &fileSt) == 0)
        #expect((fileSt.st_mode & 0o777) == 0o600)

        // 3. Parent exits immediately while grandchild holds stdout open and ignores SIGTERM -> SIGKILL reaps grandchild!
        let gcPidFile = "/tmp/gdd-gc-term-\(UUID().uuidString.prefix(8)).pid"
        defer { try? FileManager.default.removeItem(atPath: gcPidFile) }
        let gcRes = try await SubprocessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "(/bin/sh -c 'trap \"\" TERM; /bin/sleep 30') & echo $! > \(gcPidFile); exit 0"],
            timeoutSeconds: 0.6
        )
        #expect(gcRes.timedOut == true)
        if let rawPid = try? String(contentsOfFile: gcPidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let gcPid = Int32(rawPid), gcPid > 0
        {
            var alive = true
            for _ in 0..<35 {
                if Darwin.kill(gcPid, 0) != 0 && errno == ESRCH {
                    alive = false
                    break
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            #expect(alive == false)
        }

        // 4. Non-blocking 256 KB stdin into a non-reading child times out cleanly + early cancel loop leaks zero FDs.
        func openFDCount() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
        }
        let baselineFD = openFDCount()
        let bigStdin = Data(repeating: 0x41, count: 256 * 1024)
        let stdinTimeout = try await SubprocessRunner.run(
            executable: "/bin/sleep",
            arguments: ["10"],
            stdinData: bigStdin,
            timeoutSeconds: 0.5
        )
        #expect(stdinTimeout.timedOut == true)
        for _ in 0..<8 {
            let t = Task {
                try await SubprocessRunner.run(
                    executable: "/bin/sleep", arguments: ["5"], stdinData: bigStdin, timeoutSeconds: 5.0)
            }
            try await Task.sleep(nanoseconds: 5_000_000)
            t.cancel()
            _ = try? await t.value
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let afterFD = openFDCount()
        #expect(afterFD <= baselineFD + 6)

        // 5. Concurrent spawn/exit stress: 24 parallel short-lived processes (empty-IO + output) never hang.
        try await withThrowingTaskGroup(of: SubprocessResult.self) { group in
            for i in 0..<24 {
                group.addTask {
                    if i % 2 == 0 {
                        return try await SubprocessRunner.run(
                            executable: "/usr/bin/true", arguments: [], timeoutSeconds: 4.0)
                    }
                    return try await SubprocessRunner.run(
                        executable: "/bin/echo", arguments: ["ok-\(i)"], timeoutSeconds: 4.0)
                }
            }
            for try await res in group {
                #expect(res.timedOut == false)
                #expect(res.exitCode == 0)
            }
        }

        // 6. [v5.4 Wave B] Unified GDDPaths.atomicCopyPrivate enforces 0600, preserves 0755 parent, and rejects symlinks.
        let copyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-atomic-copy-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: copyDir) }
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
        let dstParent = copyDir.appendingPathComponent("out-0755", isDirectory: true)
        try FileManager.default.createDirectory(at: dstParent, withIntermediateDirectories: true)
        _ = Darwin.chmod(dstParent.path, 0o755)
        let srcFile = copyDir.appendingPathComponent("payload.bin")
        let payload = Data((0..<4096).map { UInt8($0 & 0xFF) })
        try payload.write(to: srcFile)
        _ = Darwin.chmod(srcFile.path, 0o755)
        let dstFile = dstParent.appendingPathComponent("copied.bin")
        try GDDPaths.atomicCopyPrivate(from: srcFile, to: dstFile, preserveExistingParentPermissions: true)
        #expect(try Data(contentsOf: dstFile) == payload)
        var dstStat = Darwin.stat(), parentStat = Darwin.stat()
        #expect(Darwin.lstat(dstFile.path, &dstStat) == 0 && (dstStat.st_mode & 0o777) == 0o600)
        #expect(Darwin.lstat(dstParent.path, &parentStat) == 0 && (parentStat.st_mode & 0o777) == 0o755)

        let symSrc = copyDir.appendingPathComponent("sym-src.bin")
        try FileManager.default.createSymbolicLink(at: symSrc, withDestinationURL: srcFile)
        #expect(throws: SecurityError.symlinkRejected(symSrc.path)) {
            try GDDPaths.atomicCopyPrivate(from: symSrc, to: dstParent.appendingPathComponent("bad1.bin"))
        }
        let symDst = dstParent.appendingPathComponent("sym-dst.bin")
        try FileManager.default.createSymbolicLink(at: symDst, withDestinationURL: srcFile)
        #expect(throws: SecurityError.symlinkRejected(symDst.path)) {
            try GDDPaths.atomicCopyPrivate(from: srcFile, to: symDst)
        }
    }
}
