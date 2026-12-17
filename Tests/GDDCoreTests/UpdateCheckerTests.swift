import Darwin
import Foundation
import SQLite3
import Testing
import os

@testable import GDDCore

private actor SubprocessCallRecorder {
    struct Invocation: Sendable, Equatable {
        var executable: String
        var arguments: [String]
        var cwd: String
    }
    private var invocations: [Invocation] = []
    func record(_ executable: String, _ arguments: [String], _ cwd: String) {
        invocations.append(Invocation(executable: executable, arguments: arguments, cwd: cwd))
    }
    func all() -> [Invocation] { invocations }
    func reset() { invocations.removeAll() }
}

@Suite("UpdateChecker: Security Hardening, flock State, Fail-Closed Idle Gate, Strict CLI & Once-Per-Version Notice")
struct UpdateCheckerTests {
    private func makeTempDir(_ prefix: String = "gdd-update") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCheckout(
        at dir: URL,
        gitAsFile: Bool = false,
        installMode: mode_t = 0o755,
        pluginName: String = "gemini-desktop-dispatch"
    ) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let gitURL = dir.appendingPathComponent(".git")
        if gitAsFile {
            try Data("gitdir: ../.git/worktrees/slot\n".utf8).write(to: gitURL)
        } else {
            try FileManager.default.createDirectory(at: gitURL, withIntermediateDirectories: true)
        }
        let installURL = dir.appendingPathComponent("install.sh")
        try Data("#!/usr/bin/env bash\nexit 0\n".utf8).write(to: installURL)
        _ = Darwin.chmod(installURL.path, installMode)
        let manifest = #"{"name":"\#(pluginName)","version":"5.6.0"}"#
        try Data(manifest.utf8).write(to: dir.appendingPathComponent("plugin.json"))
        _ = Darwin.chmod(dir.appendingPathComponent("plugin.json").path, 0o644)
    }

    @Test("Three-segment version parser supports optional v/V prefix and rejects malformed or prerelease strings")
    func threeSegmentVersionComparison() {
        #expect(UpdateChecker.parseVersion("5.6.0")! == (5, 6, 0))
        #expect(UpdateChecker.parseVersion("  v5.6.12 ")! == (5, 6, 12))
        #expect(UpdateChecker.parseVersion("V10.0.3")! == (10, 0, 3))
        for invalid in ["", "v", "5.6", "5.6.0.1", "5.6.0-beta.1", "5.6.x", "-1.0.0"] {
            #expect(UpdateChecker.parseVersion(invalid) == nil)
        }
        #expect(UpdateChecker.isNewerVersion("v5.7.0", than: "5.6.9") == true)
        #expect(UpdateChecker.isNewerVersion("5.6.0", than: "v5.6.0") == false)
        #expect(UpdateChecker.isNewerVersion("5.5.9", than: "5.6.0") == false)
    }

    @Test("Legacy config.json fields and empty object under update_check decode cleanly while source_repo_path uses update_state.json")
    func legacyUpdateCheckConfigAndExplicitStateSourceRepo() async throws {
        let stateDir = try makeTempDir("gdd-legacy-cfg")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let localRepo = stateDir.appendingPathComponent("local-checkout", isDirectory: true)
        try makeCheckout(at: localRepo)
        let legacyJSON = """
            {
              "profile": "power",
              "update_check": {
                "enabled": true,
                "repo": "Esmeralda-11/gemini-desktop-dispatch",
                "source_repo_path": "\(localRepo.path)",
                "skipped_version": "5.5.0",
                "check_interval_hours": 12,
                "remind_interval_hours": 24
              }
            }
            """
        try GDDPaths.atomicWritePrivate(Data(legacyJSON.utf8), to: GDDConfigStore.configFileURL(stateDir: stateDir))
        let snap = GDDConfigStore.loadSnapshot(stateDir: stateDir)
        #expect(snap.source == .configFile)
        #expect(snap.config.profile == .power)
        #expect(snap.config.effectiveUpdateCheck == UpdateCheckConfig(enabled: true))
        #expect(snap.toJSON()["update_check"] == .object(["enabled": .bool(true)]))

        // R-01: Empty `{}` under `update_check` decodes to `enabled: true`, and `config.json` `source_repo_path` is ignored.
        #expect(UpdateChecker.resolveEffectiveSourceRepoPath(stateDir: stateDir) == nil)
        let emptyObjJSON = #"{"profile":"balanced","update_check":{}}"#
        try GDDPaths.atomicWritePrivate(Data(emptyObjJSON.utf8), to: GDDConfigStore.configFileURL(stateDir: stateDir))
        let emptySnap = GDDConfigStore.loadSnapshot(stateDir: stateDir)
        #expect(emptySnap.config.effectiveUpdateCheck == UpdateCheckConfig(enabled: true))

        // Recording `source_repo_path` in `update_state.json` enables local fast-forward `git pull` upgrade.
        try UpdateChecker.recordSourceRepoPath(localRepo.path, stateDir: stateDir)
        let recorder = SubprocessCallRecorder()
        let msg = try await UpdateChecker.applyUpdate(stateDir: stateDir) { bin, args, cwd in
            await recorder.record(bin, args, cwd.path)
            if args.contains("remote.origin.url") {
                let originOut = Data((UpdateChecker.repoCloneURL + "\n").utf8)
                return SubprocessResult(exitCode: 0, stdout: originOut, stderr: Data())
            }
            let out = args.contains("symbolic-ref") ? "main\n" : ""
            return SubprocessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
        }
        #expect(msg.contains(localRepo.standardizedFileURL.path))
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.sourceRepoPath == localRepo.standardizedFileURL.path)
        let calls = await recorder.all()
        #expect(calls.count == 5)
        #expect(calls[3].arguments == ["pull", "--ff-only", "origin", "main"])
    }

    @Test("update_state.json flock persistence, 24h cooldown, Keeper tick, real Task.cancel(), and >64KB payload guard")
    func fileStatePersistence24hRefreshRealCancelAndOversizedGuard() async throws {
        let stateDir = try makeTempDir("gdd-state-json")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let repoDir = stateDir.appendingPathComponent("checkout", isDirectory: true)
        try makeCheckout(at: repoDir)
        try UpdateChecker.recordSourceRepoPath(repoDir.path, stateDir: stateDir)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.sourceRepoPath == repoDir.standardizedFileURL.path)

        var st = Darwin.stat()
        #expect(Darwin.lstat(UpdateChecker.stateFileURL(stateDir: stateDir).path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        var lockSt = Darwin.stat()
        #expect(Darwin.lstat(UpdateChecker.stateLockFileURL(stateDir: stateDir).path, &lockSt) == 0)
        #expect((lockSt.st_mode & 0o777) == 0o600)

        // 1. Real Task.cancel() before/during fetch MUST throw CancellationError in strict check
        //    and MUST NOT persist state in refreshIfDue even if custom fetcher returns payload after cancel!
        let enteredFetch = OSAllocatedUnfairLock<Bool>(initialState: false)
        let cancelRefreshTask = Task {
            await UpdateChecker.refreshIfDue(
                stateDir: stateDir, now: 1_799_000_000, force: true, currentVersion: "5.6.0"
            ) { _ in
                enteredFetch.withLock { $0 = true }
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                return Data(#"{"name":"gemini-desktop-dispatch","version":"99.9.9"}"#.utf8)
            }
        }
        for _ in 0..<100 where !enteredFetch.withLock({ $0 }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(enteredFetch.withLock { $0 } == true)
        cancelRefreshTask.cancel()
        _ = await cancelRefreshTask.value
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.latestVersion == nil)

        let enteredStrict = OSAllocatedUnfairLock<Bool>(initialState: false)
        let strictCancelTask = Task {
            try await UpdateChecker.checkRemoteVersionStrict(
                stateDir: stateDir, now: 1_799_000_100, currentVersion: "5.6.0"
            ) { _ in
                enteredStrict.withLock { $0 = true }
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return Data(#"{"name":"gemini-desktop-dispatch","version":"99.9.9"}"#.utf8)
            }
        }
        for _ in 0..<100 where !enteredStrict.withLock({ $0 }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        strictCancelTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await strictCancelTask.value
        }
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.latestVersion == nil)

        // 2. >64KB oversized manifest payload is rejected in both refreshIfDue and checkRemoteVersionStrict!
        let padding = String(repeating: "A", count: 70_000)
        let oversized = Data(#"{"name":"gemini-desktop-dispatch","version":"v99.0.0","pad":"\#(padding)"}"#.utf8)
        #expect(oversized.count > UpdateChecker.maxManifestBytes)
        let overSnap = await UpdateChecker.refreshIfDue(
            stateDir: stateDir, now: 1_799_500_000, force: true, currentVersion: "5.6.0"
        ) { _ in oversized }
        #expect(overSnap.latestVersion == nil)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.latestVersion == nil)
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.checkRemoteVersionStrict(
                stateDir: stateDir, now: 1_799_500_000, currentVersion: "5.6.0"
            ) { _ in oversized }
        }

        // 3. Valid refresh + 24h cooldown + BackgroundKeeper integration.
        let fetchCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let baseNow: Double = 1_800_000_000
        let snap1 = await UpdateChecker.refreshIfDue(
            stateDir: stateDir, now: baseNow, currentVersion: "5.6.0"
        ) { url in
            #expect(url == UpdateChecker.manifestURL)
            fetchCount.withLock { $0 += 1 }
            return Data(#"{"name":"gemini-desktop-dispatch","version":"v5.7.0"}"#.utf8)
        }
        #expect(fetchCount.withLock { $0 } == 1)
        #expect(snap1.latestVersion == "5.7.0" && snap1.updateAvailable == true)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.sourceRepoPath == repoDir.standardizedFileURL.path)

        _ = await UpdateChecker.refreshIfDue(
            stateDir: stateDir, now: baseNow + 3_600, currentVersion: "5.6.0"
        ) { _ in
            fetchCount.withLock { $0 += 1 }
            return Data(#"{"version":"5.8.0"}"#.utf8)
        }
        #expect(fetchCount.withLock { $0 } == 1)
        #expect(UpdateChecker.cachedSnapshot(stateDir: stateDir, currentVersion: "5.6.0").latestVersion == "5.7.0")

        let key = UpdateChecker.stateFileURL(stateDir: stateDir).path
        UpdateChecker.testFetchers.withLock {
            $0[key] = { _ in
                fetchCount.withLock { $0 += 1 }
                return Data(#"{"name":"gemini-desktop-dispatch","version":"5.8.0"}"#.utf8)
            }
        }
        defer { _ = UpdateChecker.testFetchers.withLock { $0.removeValue(forKey: key) } }
        let exec = try ToolExecutor(
            driver: SharedMockGeminiDriver(), profileStateDir: stateDir,
            slotsRoot: stateDir.appendingPathComponent("slots", isDirectory: true))
        // BackgroundKeeper tick and GDDEngine startup perform ZERO automatic network update refreshes.
        _ = await exec.pipeline.tickBackgroundKeeper(now: baseNow + 86_401)
        #expect(fetchCount.withLock { $0 } == 1)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.latestVersion == "5.7.0")

        // Explicit manual refresh after 24h updates state cleanly.
        _ = await UpdateChecker.refreshIfDue(stateDir: stateDir, now: baseNow + 86_401, currentVersion: "5.6.0")
        #expect(fetchCount.withLock { $0 } == 2)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.latestVersion == "5.8.0")
    }

    @Test("dispatch failed/needs_approval and state write error keep once-per-version notice intact")
    func oncePerVersionDispatchNoticeGuardsAndZeroHookPollution() async throws {
        let stateDir = try makeTempDir("gdd-once-notice")
        let slotsDir = stateDir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }

        _ = await UpdateChecker.refreshIfDue(
            stateDir: stateDir, now: 1_800_100_000, force: true, currentVersion: Tools.version
        ) { _ in Data(#"{"name":"gemini-desktop-dispatch","version":"99.1.0"}"#.utf8) }

        // 1. All 3 HookEngine entrypoints emit ZERO update notice pollution.
        let codexPrompt = Data(#"{"hook_event_name":"UserPromptSubmit","session_id":"cx-1","prompt":"hello"}"#.utf8)
        let cxPromptOut = HookEngine.handleEvent(eventName: "codex-prompt", stdinData: codexPrompt, stateDir: stateDir)
        #expect(try JSONDecoder().decode(JSONValue.self, from: cxPromptOut) == .object([:]))

        let preInv = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"ag-1","invocationNum":0,"lastUserInput":"看一下状态"}"#
                .utf8)
        let agOut = HookEngine.handleEvent(
            eventName: "PreInvocation", stdinData: preInv, stateDir: stateDir, slotsRoot: slotsDir)
        #expect(try JSONDecoder().decode(JSONValue.self, from: agOut)["injectSteps"] == nil)

        let codexStop = Data(#"{"hook_event_name":"Stop","session_id":"cx-1","stop_hook_active":false}"#.utf8)
        let cxStopOut = HookEngine.handleEvent(eventName: "codex-stop", stdinData: codexStop, stateDir: stateDir)
        #expect(try JSONDecoder().decode(JSONValue.self, from: cxStopOut) == .object([:]))

        let driver = SharedMockGeminiDriver(conversationPrefix: "conv-up")
        let exec = try ToolExecutor(
            driver: driver, pollIntervalNanoseconds: 5_000_000,
            profileStateDir: stateDir, slotsRoot: slotsDir)

        // 2. MCP `inspect` is read-only and does not consume `notified_version`.
        for scope in ["summary", "doctor"] {
            let ins = await exec.execute(name: "inspect", arguments: .object(["scope": .string(scope)]))
            #expect(ins.payload["update"]?["latest_version"]?.stringValue == "99.1.0")
            #expect(ins.payload["update"]?["update_available"]?.boolValue == true)
        }
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.notifiedVersion == nil)

        // 3. Failing dispatch (both validation error and runtime .failed) MUST NOT burn once-per-version notice!
        let badDisp = await exec.execute(name: "dispatch", arguments: .object([:]))
        #expect(badDisp.isError == true)
        #expect(badDisp.payload["update_notice"] == nil)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.notifiedVersion == nil)

        await driver.setResponses(for: "conv-up-1", states: [.failed(reason: "Simulated desktop failure")])
        let runtimeFail = await exec.execute(
            name: "dispatch", arguments: .object(["prompt": .string("will fail"), "mode": .string("ask")]))
        #expect(runtimeFail.isError == true)
        #expect(runtimeFail.payload["update_notice"] == nil)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.notifiedVersion == nil)

        // 4. `needs_approval` dispatch MUST NOT burn once-per-version notice either!
        await driver.setResponses(
            for: "conv-up-2",
            states: [.needsApproval(prompt: "Allow file write?", buttons: ["Allow", "Deny"])])
        let approvalDisp = await exec.execute(
            name: "dispatch", arguments: .object(["prompt": .string("needs approval"), "mode": .string("ask")]))
        #expect(approvalDisp.isError == false)
        #expect(approvalDisp.payload["status"]?.stringValue == "needs_approval")
        #expect(approvalDisp.payload["update_notice"] == nil)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.notifiedVersion == nil)

        // 5. If persisting `notified_version` fails (e.g. symlink tampering on update_state.json),
        //    consumeDispatchUpdateNoticeIfDue MUST return nil instead of spamming unpersisted notices!
        let stateFile = UpdateChecker.stateFileURL(stateDir: stateDir)
        let backupData = try Data(contentsOf: stateFile)
        try FileManager.default.removeItem(at: stateFile)
        let dummyTarget = stateDir.appendingPathComponent("dummy.json")
        try backupData.write(to: dummyTarget)
        try FileManager.default.createSymbolicLink(at: stateFile, withDestinationURL: dummyTarget)
        let blockedNotice = UpdateChecker.consumeDispatchUpdateNoticeIfDue(
            stateDir: stateDir, currentVersion: Tools.version)
        #expect(blockedNotice == nil)
        try FileManager.default.removeItem(at: stateFile)
        try GDDPaths.atomicWritePrivate(backupData, to: stateFile)

        // 6. Succeeding `dispatch` business responses NEVER inject `update_notice` promotional fields.
        let disp1 = await exec.execute(
            name: "dispatch", arguments: .object(["prompt": .string("hi"), "mode": .string("ask")]))
        #expect(disp1.isError == false)
        #expect(disp1.payload["update_notice"] == nil)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.notifiedVersion == nil)

        // 7. Direct UpdateChecker.consumeDispatchUpdateNoticeIfDue still enforces once-per-version & config gate.
        let directNotice = try #require(
            UpdateChecker.consumeDispatchUpdateNoticeIfDue(stateDir: stateDir, currentVersion: Tools.version))
        #expect(directNotice.contains("v99.1.0"))
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.notifiedVersion == "99.1.0")
        let repeatNotice = UpdateChecker.consumeDispatchUpdateNoticeIfDue(
            stateDir: stateDir, currentVersion: Tools.version)
        #expect(repeatNotice == nil)

        _ = await UpdateChecker.refreshIfDue(
            stateDir: stateDir, now: 1_800_300_000, force: true, currentVersion: Tools.version
        ) { _ in Data(#"{"name":"gemini-desktop-dispatch","version":"99.2.0"}"#.utf8) }
        try GDDConfigStore.update(stateDir: stateDir) { $0.updateCheck = UpdateCheckConfig(enabled: false) }
        let disabledNotice = UpdateChecker.consumeDispatchUpdateNoticeIfDue(
            stateDir: stateDir, currentVersion: Tools.version)
        #expect(disabledNotice == nil)

        try GDDConfigStore.update(stateDir: stateDir) { $0.updateCheck = UpdateCheckConfig(enabled: true) }
        let disp3 = await exec.execute(
            name: "dispatch", arguments: .object(["prompt": .string("enabled"), "mode": .string("ask")]))
        #expect(disp3.payload["update_notice"] == nil)
    }

    @Test("Checkout security boundary: intermediate parent symlink, install.sh perms, plugin.json, origin & env scrub")
    func checkoutSecurityAncestorsPermsOriginAndEnvironmentSanitization() async throws {
        let root = try makeTempDir("gdd-sec-checkout")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(stateDir)

        // 1. Valid checkout (both S_IFDIR .git and S_IFREG worktree .git) passes.
        let realParent = root.appendingPathComponent("real-parent", isDirectory: true)
        let validRepo = realParent.appendingPathComponent("gdd-repo", isDirectory: true)
        try makeCheckout(at: validRepo)
        #expect(UpdateChecker.isValidCheckout(validRepo.path) == true)

        let worktreeRepo = realParent.appendingPathComponent("gdd-worktree", isDirectory: true)
        try makeCheckout(at: worktreeRepo, gitAsFile: true)
        #expect(UpdateChecker.isValidCheckout(worktreeRepo.path) == true)

        // 2. Intermediate parent symlink (`symlink-parent/gdd-repo`) MUST be rejected!
        let symlinkParent = root.appendingPathComponent("symlink-parent")
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: realParent)
        let viaSymlinkParent = symlinkParent.appendingPathComponent("gdd-repo").path
        #expect(UpdateChecker.isValidCheckout(viaSymlinkParent) == false)
        #expect(throws: CommandParseError.self) {
            try UpdateChecker.recordSourceRepoPath(viaSymlinkParent, stateDir: stateDir)
        }
        // Even `symlink-parent/../real-parent/gdd-repo` traversal through symlink MUST be rejected!
        let dotDotBypass = symlinkParent.path + "/../real-parent/gdd-repo"
        #expect(UpdateChecker.isValidCheckout(dotDotBypass) == false)

        // Even if update_state.json was manually edited to point through symlink-parent, applyUpdate MUST throw
        // rather than silently falling back or executing through the symlink!
        let forgedJSON = #"{"source_repo_path":"\#(viaSymlinkParent)"}"#
        try GDDPaths.atomicWritePrivate(Data(forgedJSON.utf8), to: UpdateChecker.stateFileURL(stateDir: stateDir))
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.applyUpdate(stateDir: stateDir) { _, _, _ in
                SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            }
        }

        // 3. Group/world-writable install.sh (`0775` / `0664`) or wrong plugin.json `"name"` MUST be rejected!
        let groupWritableRepo = root.appendingPathComponent("group-writable", isDirectory: true)
        try makeCheckout(at: groupWritableRepo, installMode: 0o775)
        #expect(UpdateChecker.isValidCheckout(groupWritableRepo.path) == false)

        let wrongManifestRepo = root.appendingPathComponent("wrong-plugin", isDirectory: true)
        try makeCheckout(at: wrongManifestRepo, pluginName: "evil-other-plugin")
        #expect(UpdateChecker.isValidCheckout(wrongManifestRepo.path) == false)

        // 4. Official origin URL matcher accepts HTTPS & SSH case-insensitively and rejects forks/lookalikes.
        let httpsBase = String(UpdateChecker.repoCloneURL.dropLast(4))
        #expect(UpdateChecker.isOfficialRemoteOriginURL(UpdateChecker.repoCloneURL) == true)
        #expect(UpdateChecker.isOfficialRemoteOriginURL(httpsBase.uppercased() + "/") == true)
        let sshColonGit = "git@github.com:Esmeralda-11/gemini-desktop-dispatch.git"
        let sshSchemeGit = "ssh://git@github.com/Esmeralda-11/gemini-desktop-dispatch.git"
        #expect(UpdateChecker.isOfficialRemoteOriginURL(sshColonGit) == true)
        #expect(UpdateChecker.isOfficialRemoteOriginURL("git@github.com:esmeralda-11/gemini-desktop-dispatch") == true)
        #expect(UpdateChecker.isOfficialRemoteOriginURL(sshSchemeGit) == true)
        for badOrigin in [
            "",
            "git@github.com:evil-fork/gemini-desktop-dispatch.git",
            "git@evil.example.com:Esmeralda-11/gemini-desktop-dispatch.git",
            httpsBase + "-fork.git",
            "/tmp/Esmeralda-11/gemini-desktop-dispatch",
        ] {
            #expect(UpdateChecker.isOfficialRemoteOriginURL(badOrigin) == false)
        }

        // Non-official remote.origin.url blocks applyUpdate BEFORE git pull or install.sh runs!
        try UpdateChecker.recordSourceRepoPath(validRepo.path, stateDir: stateDir)
        let originRecorder = SubprocessCallRecorder()
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.applyUpdate(stateDir: stateDir) { bin, args, cwd in
                await originRecorder.record(bin, args, cwd.path)
                return SubprocessResult(
                    exitCode: 0,
                    stdout: Data("git@github.com:attacker/gemini-desktop-dispatch.git\n".utf8),
                    stderr: Data())
            }
        }
        let abortedCalls = await originRecorder.all()
        #expect(abortedCalls.count == 1)
        #expect(abortedCalls[0].arguments == ["config", "--get", "remote.origin.url"])

        // 5. Subprocess environment sanitization preserves proxies & codesign identity while stripping attack vars.
        let dirtyEnv: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/demo",
            "HTTPS_PROXY": "socks5://127.0.0.1:7890",
            "http_proxy": "socks5://127.0.0.1:7890",
            "NO_PROXY": "localhost,127.0.0.1",
            "GDD_CODESIGN_IDENTITY": "ABCDEF1234567890",
            "GIT_SSH_COMMAND": "/tmp/pwn.sh",
            "GIT_DIR": "/tmp/evil.git",
            "BASH_ENV": "/tmp/inject.sh",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
        ]
        let cleanEnv = UpdateChecker.sanitizedUpgradeEnvironment(from: dirtyEnv)
        #expect(cleanEnv["HTTPS_PROXY"] == "socks5://127.0.0.1:7890")
        #expect(cleanEnv["http_proxy"] == "socks5://127.0.0.1:7890")
        #expect(cleanEnv["NO_PROXY"] == "localhost,127.0.0.1")
        #expect(cleanEnv["GDD_CODESIGN_IDENTITY"] == "ABCDEF1234567890")
        #expect(cleanEnv["GIT_SSH_COMMAND"] == nil)
        #expect(cleanEnv["GIT_DIR"] == nil)
        #expect(cleanEnv["BASH_ENV"] == nil)
        #expect(cleanEnv["DYLD_INSERT_LIBRARIES"] == nil)
    }

    @Test("Fail-closed assertIdleForUpgrade on busy/SQLITE_BUSY contention, residual kv_meta DB, and shallow clone")
    func failClosedIdleGateLockContentionResidualKvMetaAndShallowClone() async throws {
        let root = try makeTempDir("gdd-apply-update")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(stateDir)
        let dbURL = stateDir.appendingPathComponent("gdd.sqlite3")

        // 1. Pre-seed residual legacy `kv_meta` table in gdd.sqlite3 -> persistent & readOnly open cleanly!
        var seedDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &seedDB) == SQLITE_OK)
        if let seedDB {
            let ddl = """
                CREATE TABLE kv_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at REAL NOT NULL);
                INSERT INTO kv_meta(key, value, updated_at) VALUES('update.latest_version', '5.5.0', 1700000000);
                """
            #expect(sqlite3_exec(seedDB, ddl, nil, nil, nil) == SQLITE_OK)
            sqlite3_close(seedDB)
        }
        var ledger: LedgerStore? = try LedgerStore.persistent(stateDir: stateDir)
        try ledger?.assertIdleForUpgrade()
        #expect(ledger?.summary().totalRuns == 0)

        // 2. Busy runs (.running / .queued / .needsApproval) and busy slots block assertIdleForUpgrade & applyUpdate.
        for status: RunStatus in [.running, .queued, .needsApproval] {
            try ledger?.upsertRun(RunRecord(runId: "job-busy", status: status))
            #expect(throws: CommandParseError.self) {
                try ledger?.assertIdleForUpgrade()
            }
            await #expect(throws: CommandParseError.self) {
                _ = try await UpdateChecker.applyUpdate(stateDir: stateDir, ledger: ledger)
            }
        }
        _ = try ledger?.mutateRun("job-busy") { ($0.status, $0.deliveryState) = (.done, .delivered) }
        let now = Date().timeIntervalSince1970
        try ledger?.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(
                slotId: "slot-1", path: "/tmp/slot-1", status: "leased", leaseId: "l1",
                acquiredAt: now, expiresAt: now + 600)
        }
        #expect(throws: CommandParseError.self) {
            try ledger?.assertIdleForUpgrade()
        }
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.applyUpdate(stateDir: stateDir, ledger: ledger)
        }
        try ledger?.withSlotTransaction { $0.removeAll() }
        try ledger?.assertIdleForUpgrade()

        // 3. Genuine SQLITE_BUSY lock contention MUST fail closed (throw), NEVER masquerade as idle!
        ledger = nil
        var lockConn: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &lockConn) == SQLITE_OK)
        defer { if let lockConn { sqlite3_close(lockConn) } }
        if let lockConn {
            #expect(sqlite3_exec(lockConn, "PRAGMA journal_mode=DELETE;", nil, nil, nil) == SQLITE_OK)
        }
        let roLocked = try LedgerStore(databaseURL: dbURL, readOnly: true, busyTimeoutMs: 25)
        try roLocked.assertIdleForUpgrade()
        if let lockConn {
            #expect(sqlite3_exec(lockConn, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)
        }
        #expect(throws: (any Error).self) {
            try roLocked.assertIdleForUpgrade()
        }
        await #expect(throws: (any Error).self) {
            _ = try await UpdateChecker.applyUpdate(stateDir: stateDir)
        }
        if let conn = lockConn {
            #expect(sqlite3_exec(conn, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(conn)
            lockConn = nil
        }
        try roLocked.assertIdleForUpgrade()
        let reopenedLedger = try LedgerStore.persistent(stateDir: stateDir)

        // 4. Registered `source_repo_path`: rejects non-main or dirty worktree, succeeds on clean official `main`.
        let checkout = root.appendingPathComponent("local-repo", isDirectory: true)
        try makeCheckout(at: checkout)
        try UpdateChecker.recordSourceRepoPath(checkout.path, stateDir: stateDir)

        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.applyUpdate(stateDir: stateDir, ledger: reopenedLedger) { _, args, _ in
                if args.contains("remote.origin.url") {
                    return SubprocessResult(
                        exitCode: 0, stdout: Data((UpdateChecker.repoCloneURL + "\n").utf8), stderr: Data())
                }
                let out = args.contains("symbolic-ref") ? "feature-branch\n" : ""
                return SubprocessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            }
        }
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.applyUpdate(stateDir: stateDir, ledger: reopenedLedger) { _, args, _ in
                if args.contains("remote.origin.url") {
                    return SubprocessResult(
                        exitCode: 0, stdout: Data((UpdateChecker.repoCloneURL + "\n").utf8), stderr: Data())
                }
                let out = args.contains("symbolic-ref") ? "main\n" : " M Package.swift\n"
                return SubprocessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            }
        }

        let recorder = SubprocessCallRecorder()
        let localMsg = try await UpdateChecker.applyUpdate(
            stateDir: stateDir, ledger: reopenedLedger
        ) { bin, args, cwd in
            await recorder.record(bin, args, cwd.path)
            if args.contains("remote.origin.url") {
                return SubprocessResult(
                    exitCode: 0,
                    stdout: Data("git@github.com:Esmeralda-11/gemini-desktop-dispatch.git\n".utf8),
                    stderr: Data())
            }
            let out = args.contains("symbolic-ref") ? "main\n" : ""
            return SubprocessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
        }
        #expect(localMsg.contains("git pull --ff-only"))
        let localCalls = await recorder.all()
        #expect(localCalls.count == 5)
        #expect(localCalls[0].arguments == ["config", "--get", "remote.origin.url"])
        #expect(localCalls[3].arguments == ["pull", "--ff-only", "origin", "main"])
        #expect(localCalls[4].executable == "/bin/bash" && localCalls[4].arguments == ["./install.sh", "--upgrade"])

        // 5. Deleted `source_repo_path`: shallow-clones `--depth 1 --branch main --single-branch` and cleans temp dir.
        try FileManager.default.removeItem(at: checkout)
        await recorder.reset()
        let clonedPathBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        let cloneMsg = try await UpdateChecker.applyUpdate(
            stateDir: stateDir, ledger: reopenedLedger
        ) { bin, args, cwd in
            await recorder.record(bin, args, cwd.path)
            if args.first == "clone", let dst = args.last {
                let dstURL = URL(fileURLWithPath: dst, isDirectory: true)
                clonedPathBox.withLock { $0 = dstURL.deletingLastPathComponent().path }
                try makeCheckout(at: dstURL)
            }
            return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
        }
        #expect(cloneMsg.contains("浅克隆"))
        let cloneCalls = await recorder.all()
        #expect(cloneCalls.count == 2)
        #expect(
            Array(cloneCalls[0].arguments.prefix(7)) == [
                "clone", "--depth", "1", "--branch", "main", "--single-branch", UpdateChecker.repoCloneURL,
            ])
        #expect(cloneCalls[1].executable == "/bin/bash" && cloneCalls[1].arguments == ["./install.sh", "--upgrade"])
        let tempParent = try #require(clonedPathBox.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: tempParent))
    }

    @Test("gdd update CLI enforces flag mutual exclusion, --if-unset under flock, and strict --check network errors")
    func cliMutualExclusionIfUnsetAndStrictCheckOfflineError() async throws {
        let root = try makeTempDir("gdd-update-cli")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let repoA = root.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = root.appendingPathComponent("repo-b", isDirectory: true)
        try makeCheckout(at: repoA)
        try makeCheckout(at: repoB)

        // 1. Mutually exclusive flags & standalone `--if-unset` MUST exit with 1!
        for badArgs in [
            ["--check", "--apply", "--state-dir", stateDir.path],
            ["--check", "--set-source", repoA.path, "--state-dir", stateDir.path],
            ["--apply", "--set-source", repoA.path, "--state-dir", stateDir.path],
            ["--if-unset", "--state-dir", stateDir.path],
            ["--if-unset", "--check", "--state-dir", stateDir.path],
        ] {
            let res = await UpdateChecker.runCLI(args: badArgs)
            #expect(res.exitCode == 1)
            #expect(!res.stderr.isEmpty)
        }

        // 2. `--set-source` + `--if-unset` keeps first registered path inside flock critical section.
        let set1 = await UpdateChecker.runCLI(
            args: ["--set-source", repoA.path, "--if-unset", "--state-dir", stateDir.path, "--json"])
        #expect(set1.exitCode == 0)
        let keep1 = await UpdateChecker.runCLI(
            args: ["--set-source", repoB.path, "--if-unset", "--state-dir", stateDir.path, "--json"])
        #expect(keep1.exitCode == 0)
        let keepJSON = try JSONDecoder().decode(JSONValue.self, from: Data(keep1.stdout.utf8))
        #expect(keepJSON["source_repo_path"]?.stringValue == repoA.standardizedFileURL.path)

        let overrideB = await UpdateChecker.runCLI(
            args: ["--set-source", repoB.path, "--state-dir", stateDir.path])
        #expect(overrideB.exitCode == 0)
        #expect(UpdateChecker.loadState(stateDir: stateDir)?.sourceRepoPath == repoB.standardizedFileURL.path)

        // 3. `gdd update --check` offline / HTTP error MUST return exitCode == 1 (`"ok": false` in `--json`)
        //    and NEVER claim "当前已是最新版本"!
        let offlinePlain = await UpdateChecker.runCLI(
            args: ["--check", "--state-dir", stateDir.path],
            currentVersion: "5.6.0",
            fetcher: { _ in throw URLError(.notConnectedToInternet) }
        )
        #expect(offlinePlain.exitCode == 1)
        #expect(offlinePlain.stderr.contains("检查更新失败"))
        #expect(!offlinePlain.stdout.contains("当前已是最新版本"))

        let offlineJSONRes = await UpdateChecker.runCLI(
            args: ["--check", "--state-dir", stateDir.path, "--json"],
            currentVersion: "5.6.0",
            fetcher: { _ in throw URLError(.cannotFindHost) }
        )
        #expect(offlineJSONRes.exitCode == 1)
        let errObj = try JSONDecoder().decode(JSONValue.self, from: Data(offlineJSONRes.stdout.utf8))
        #expect(errObj["ok"]?.boolValue == false)
        #expect(errObj["error"]?.stringValue?.contains("检查更新失败") == true)

        // 4. `gdd update --check` online success returns exitCode == 0 and `"ok": true`.
        let onlineRes = await UpdateChecker.runCLI(
            args: ["--check", "--state-dir", stateDir.path, "--json"],
            currentVersion: "5.6.0",
            fetcher: { _ in Data(#"{"name":"gemini-desktop-dispatch","version":"5.7.0"}"#.utf8) }
        )
        #expect(onlineRes.exitCode == 0)
        let okObj = try JSONDecoder().decode(JSONValue.self, from: Data(onlineRes.stdout.utf8))
        #expect(okObj["ok"]?.boolValue == true)
        #expect(okObj["latest_version"]?.stringValue == "5.7.0")
        #expect(okObj["update_available"]?.boolValue == true)
    }
}
