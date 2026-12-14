import Darwin
import Foundation
@testable import GDDCore
import SQLite3
import Testing

private actor UpdateMockDriver: GeminiDriving {
    var submitCount = 0
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
    }
    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        submitCount += 1
        return SubmitResult(conversation: ConversationRef(id: "c_update_mock"), appliedModel: request.model)
    }
    func read(_ conv: ConversationRef) async throws -> TurnState {
        .done(markdown: "ok", steps: [])
    }
    func recordedSubmitCount() -> Int { submitCount }
}

private actor HTTPProbeRecorder {
    struct Call: Sendable, Equatable {
        var url: URL
        var headers: [String: String]
    }
    var calls: [Call] = []
    func record(url: URL, headers: [String: String]) {
        calls.append(Call(url: url, headers: headers))
    }
    func allCalls() -> [Call] { calls }
    func reset() { calls.removeAll() }
}

private actor SubprocessCallRecorder {
    struct Invocation: Sendable, Equatable {
        var executable: String
        var arguments: [String]
        var cwd: String
    }
    var invocations: [Invocation] = []
    func record(executable: String, arguments: [String], cwd: String) {
        invocations.append(Invocation(executable: executable, arguments: arguments, cwd: cwd))
    }
    func all() -> [Invocation] { invocations }
}

@Suite("UpdateChecker: SemVer, Dual-Source Probing, SQLite kv_meta, 4-Surface Prompts & CLI")
struct UpdateCheckerTests {
    private func makeTempDir(_ prefix: String = "gdd-update-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("SemVer strictly parses v/V prefixes, prereleases, build metadata, and SemVer 2.0.0 precedence")
    func semVerParsingAndOrdering() throws {
        let vBasic = try #require(SemVer.parse("5.4.0"))
        #expect(vBasic == SemVer(major: 5, minor: 4, patch: 0))
        #expect(vBasic.normalizedString == "5.4.0")

        let vPrefixed = try #require(SemVer.parse("  v5.5.0  "))
        let upperPrefixed = try #require(SemVer.parse("V5.5.0+build.20261214"))
        #expect(vPrefixed == upperPrefixed)
        #expect(upperPrefixed.normalizedString == "5.5.0")

        let alpha1 = try #require(SemVer.parse("5.5.0-alpha.1"))
        let beta2 = try #require(SemVer.parse("v5.5.0-beta.2"))
        let beta10 = try #require(SemVer.parse("V5.5.0-beta.10+sha.abc123"))
        let rc1 = try #require(SemVer.parse("5.5.0-rc.1"))
        let release550 = try #require(SemVer.parse("5.5.0"))
        let release551 = try #require(SemVer.parse("5.5.1"))
        let major6 = try #require(SemVer.parse("6.0.0-alpha.1"))

        #expect(vBasic < alpha1)
        #expect(alpha1 < beta2)
        #expect(beta2 < beta10)
        #expect(beta10 < rc1)
        #expect(rc1 < release550)
        #expect(release550 < release551)
        #expect(release551 < major6)

        let numPre = try #require(SemVer.parse("5.5.0-1"))
        let alphaShort = try #require(SemVer.parse("5.5.0-alpha"))
        #expect(numPre < alphaShort)
        #expect(alphaShort < alpha1)

        for invalid in [
            "", "   ", "v", "5.5", "5.5.0.1", "01.5.0", "5.05.0", "5.5.00",
            "5.5.0-", "5.5.0+", "5.5.0-beta..1", "5.5.0+build..2", "-1.0.0",
            "5.5.x", "5.5.0 beta",
        ] {
            #expect(SemVer.parse(invalid) == nil, "Expected SemVer.parse to reject '\(invalid)'")
        }
    }

    @Test("validateRepo enforces strict owner/repo syntax and rejects dot segments, extra slashes, or query tokens")
    func repositoryFormatValidation() {
        #expect(UpdateChecker.validateRepo("Esmeralda-11/gemini-desktop-dispatch")
            == "Esmeralda-11/gemini-desktop-dispatch")
        #expect(UpdateChecker.validateRepo("  Org.Name_1/repo-2.0  ") == "Org.Name_1/repo-2.0")

        let twoDots = String(repeating: ".", count: 2)
        for candidate in [
            "", "only-owner", "/repo", "owner/", "a/b/c",
            "\(twoDots)/other", "owner/\(twoDots)", "./repo", "owner/.",
            "owner/repo?k=v", "owner/repo#tag", "owner:sub/repo",
            "owner/re po", "owner/repo\n",
            String(repeating: "a", count: 110) + "/" + String(repeating: "b", count: 110),
        ] {
            #expect(UpdateChecker.validateRepo(candidate) == nil, "Expected validateRepo to reject '\(candidate)'")
        }
    }

    @Test("defaultHTTPFetcher rejects non-HTTPS schemes and disallowed hosts before network IO")
    func defaultFetcherHostAllowlistGuard() async {
        var httpComps = URLComponents()
        (httpComps.scheme, httpComps.host, httpComps.path) = ("http", "raw.githubusercontent.com", "/a/b/plugin.json")
        var otherHostComps = URLComponents()
        (otherHostComps.scheme, otherHostComps.host, otherHostComps.path) = ("https", "docs.swift.org", "/plugin.json")
        let disallowedURLs = [httpComps.url, otherHostComps.url].compactMap { $0 }
        #expect(disallowedURLs.count == 2)
        for url in disallowedURLs {
            await #expect(throws: CommandParseError.self) {
                _ = try await UpdateChecker.defaultHTTPFetcher(url: url, headers: ["User-Agent": "gdd/5.4.0"])
            }
        }
    }

    private func makeURLString(_ scheme: String, _ host: String, _ path: String) -> String {
        var c = URLComponents()
        (c.scheme, c.host, c.path) = (scheme, host, path)
        return c.url?.absoluteString ?? ""
    }

    @Test(
        "Dual-source probing: CDN primary avoids API rate limit, falls back, tolerates 404, and uses zero-telemetry UA"
    )
    func dualSourceProbingThrottlingAndErrorBackoff() async throws {
        let dir = try makeTempDir("gdd-dual-probe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = try LedgerStore.persistent(stateDir: dir)
        let recorder = HTTPProbeRecorder()
        let baseNow: Double = 1_800_000_000
        let repoSlug = UpdateCheckConfig.defaultRepo
        let expectedHome = makeURLString("https", "github.com", "/\(repoSlug)")
        let expectedTagURL = makeURLString("https", "github.com", "/\(repoSlug)/releases/tag/v5.6.0")
        let cfg = UpdateCheckConfig(
            enabled: true, repo: repoSlug, checkIntervalHours: 12, remindIntervalHours: 24)

        let snap1 = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0",
            force: false, includeReleaseNotes: false, now: baseNow
        ) { url, headers in
            await recorder.record(url: url, headers: headers)
            let payload: JSONValue = .object([
                "version": .string("5.5.0"), "homepage": .string(expectedHome),
            ])
            return UpdateHTTPResponse(statusCode: 200, body: Data(payload.prettyPrintedJSONString().utf8))
        }
        let calls1 = await recorder.allCalls()
        #expect(calls1.count == 1)
        #expect(calls1.first?.url.host == "raw.githubusercontent.com")
        #expect(calls1.first?.headers["User-Agent"] == "gdd/5.4.0")
        #expect(calls1.first?.headers.keys.count == 1)
        #expect(snap1.updateAvailable == true)
        #expect(snap1.latestVersion == "5.5.0")
        #expect(snap1.releaseURL == expectedHome)
        #expect(snap1.lastError == nil)

        let stateFiles = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(stateFiles.allSatisfy { $0.hasPrefix("gdd.sqlite3") })

        await recorder.reset()
        let throttled = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0",
            force: false, now: baseNow + 11 * 3_600
        ) { url, headers in
            await recorder.record(url: url, headers: headers)
            return UpdateHTTPResponse(statusCode: 500, body: Data())
        }
        #expect(await recorder.allCalls().isEmpty)
        #expect(throttled.latestVersion == "5.5.0")
        #expect(throttled.updateAvailable == true)

        await recorder.reset()
        let nonTLS = makeURLString("http", "docs.swift.org", "/demo")
        let pureTagRepoSnap = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0",
            force: true, includeReleaseNotes: true, now: baseNow + 600
        ) { url, headers in
            await recorder.record(url: url, headers: headers)
            if url.host == "raw.githubusercontent.com" {
                let payload: JSONValue = .object([
                    "version": .string("5.5.1"), "homepage": .string(nonTLS),
                ])
                return UpdateHTTPResponse(statusCode: 200, body: Data(payload.prettyPrintedJSONString().utf8))
            }
            return UpdateHTTPResponse(statusCode: 404, body: Data(#"{"message":"Not Found"}"#.utf8))
        }
        #expect(await recorder.allCalls().count == 2)
        #expect(pureTagRepoSnap.latestVersion == "5.5.1")
        #expect(pureTagRepoSnap.lastError == nil)
        #expect(pureTagRepoSnap.releaseURL == expectedHome)

        await recorder.reset()
        let syntheticToken = "sk-" + "test-" + String(repeating: "z", count: 24)
        let longBody =
            "Highlights: \(syntheticToken) "
            + String(repeating: "Fast native Swift 6 update check summary notes. ", count: 10)
        let fallbackSnap = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0",
            force: false, now: baseNow + 13 * 3_600
        ) { url, headers in
            await recorder.record(url: url, headers: headers)
            if url.host == "raw.githubusercontent.com" {
                return UpdateHTTPResponse(statusCode: 503, body: Data())
            }
            let payload: JSONValue = .object([
                "tag_name": .string("v5.6.0"),
                "html_url": .string(expectedTagURL),
                "body": .string(longBody),
            ])
            return UpdateHTTPResponse(statusCode: 200, body: Data(payload.prettyPrintedJSONString().utf8))
        }
        #expect(await recorder.allCalls().count == 2)
        #expect(fallbackSnap.latestVersion == "5.6.0")
        #expect(fallbackSnap.releaseURL == expectedTagURL)
        let summaryNotes = try #require(fallbackSnap.releaseNotes)
        #expect(summaryNotes.count == 240)
        #expect(!summaryNotes.contains(syntheticToken))
        #expect(summaryNotes.contains("[REDACTED]"))

        let failTime = baseNow + 26 * 3_600
        let offlineSnap = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0",
            force: false, now: failTime
        ) { _, _ in
            throw URLError(.notConnectedToInternet)
        }
        #expect(offlineSnap.latestVersion == "5.6.0")
        #expect(offlineSnap.updateAvailable == true)
        #expect(offlineSnap.lastError != nil)
        #expect(UpdateChecker.isCheckDue(ledger: ledger, config: cfg, now: failTime + 1_800) == false)
        #expect(UpdateChecker.isCheckDue(ledger: ledger, config: cfg, now: failTime + 3_601) == true)
    }

    @Test(
        "Legacy schema v5 SQLite DB without kv_meta works in RO mode and auto-creates kv_meta on RW open at v5"
    )
    func legacySchemaV5CompatibilityAndKVMeta() throws {
        let dir = try makeTempDir("gdd-legacy-v5-kv")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("gdd.sqlite3")
        let homeURL = makeURLString("https", "github.com", "/\(UpdateCheckConfig.defaultRepo)")

        var rawDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK)
        if let rawDB {
            _ = sqlite3_exec(rawDB, "PRAGMA journal_mode=WAL", nil, nil, nil)
            _ = sqlite3_exec(
                rawDB,
                "CREATE TABLE runs (run_id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL, session_id TEXT, "
                    + "batch_id TEXT, status TEXT NOT NULL, delivery_state TEXT NOT NULL DEFAULT 'running', "
                    + "strategy TEXT NOT NULL, model TEXT NOT NULL, created_at REAL NOT NULL, "
                    + "updated_at REAL NOT NULL, payload_json TEXT NOT NULL)",
                nil, nil, nil)
            _ = sqlite3_exec(rawDB, "PRAGMA user_version = 5", nil, nil, nil)
            sqlite3_close(rawDB)
        }
        _ = Darwin.chmod(dbURL.path, 0o600)

        let roBefore = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: dir))
        #expect(roBefore.getMetaValue(UpdateChecker.metaKey) == nil)
        let roSnap = UpdateChecker.cachedStatus(
            ledger: roBefore, config: UpdateCheckConfig(), currentVersion: "5.4.0")
        #expect(roSnap.updateAvailable == false)
        #expect(roSnap.latestVersion == nil)

        let rw = try LedgerStore.persistent(stateDir: dir)
        UpdateChecker.saveState(
            UpdateCheckState(
                currentVersion: "5.4.0", latestVersion: "5.5.0",
                releaseURL: homeURL, checkedAt: 1_800_000_100),
            ledger: rw)
        let roAfter = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: dir))
        let afterSnap = UpdateChecker.cachedStatus(
            ledger: roAfter, config: UpdateCheckConfig(), currentVersion: "5.4.0")
        #expect(afterSnap.updateAvailable == true)
        #expect(afterSnap.latestVersion == "5.5.0")

        var checkDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &checkDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        if let checkDB {
            defer { sqlite3_close(checkDB) }
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(checkDB, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK)
            if let stmt {
                defer { sqlite3_finalize(stmt) }
                #expect(sqlite3_step(stmt) == SQLITE_ROW)
                #expect(sqlite3_column_int(stmt, 0) == 5)
            }
        }
    }

    @Test(
        "GDDConfig backward compatibility: missing defaults, snake/camelCase decoding, clamping, and snapshot JSON"
    )
    func configBackwardCompatibilityAndClamping() throws {
        let dir = try makeTempDir("gdd-cfg-update")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfgURL = GDDConfigStore.configFileURL(stateDir: dir)
        let sampleSourceDir = dir.appendingPathComponent("src-gdd").path

        try GDDPaths.atomicWritePrivate(Data(#"{"profile":"power","keep_unread_dot":true}"#.utf8), to: cfgURL)
        let legacyLoaded = GDDConfigStore.load(stateDir: dir)
        #expect(legacyLoaded.profile == .power)
        #expect(legacyLoaded.updateCheck == nil)
        #expect(legacyLoaded.effectiveUpdateCheck == UpdateCheckConfig())

        let camelRaw = """
        {
          "profile": "balanced",
          "updateCheck": {
            "enabled": false,
            "repo": "  CustomOrg/custom-gdd  ",
            "checkIntervalHours": 0,
            "remindIntervalHours": 9999,
            "skippedVersion": " 5.5.0 ",
            "sourceRepoPath": " \(sampleSourceDir) "
          }
        }
        """
        try GDDPaths.atomicWritePrivate(Data(camelRaw.utf8), to: cfgURL)
        let clamped = GDDConfigStore.load(stateDir: dir).effectiveUpdateCheck
        #expect(clamped.enabled == false)
        #expect(clamped.repo == "CustomOrg/custom-gdd")
        #expect(clamped.checkIntervalHours == 1)
        #expect(clamped.remindIntervalHours == 720)
        #expect(clamped.skippedVersion == "5.5.0")
        #expect(clamped.sourceRepoPath == sampleSourceDir)

        let highClamp = UpdateCheckConfig(checkIntervalHours: 500, remindIntervalHours: -10)
        #expect(highClamp.checkIntervalHours == 168)
        #expect(highClamp.remindIntervalHours == 1)

        _ = try GDDConfigStore.update(stateDir: dir) { $0.keepUnreadDot = true }
        let snap = GDDConfigStore.loadSnapshot(stateDir: dir)
        #expect(snap.config.effectiveUpdateCheck.repo == "CustomOrg/custom-gdd")
        let json = snap.toJSON()
        #expect(json["update_check"]?["repo"]?.stringValue == "CustomOrg/custom-gdd")
        #expect(json["update_check"]?["enabled"]?.boolValue == false)
        #expect(json["update_check"]?["skipped_version"]?.stringValue == "5.5.0")
    }

    @Test(
        "HookEngine PreInvocation emits 1-line update notice on invNum==0, enforces 24h anti-spam, and re-notifies"
    )
    func hookEnginePreInvocationUpdateReminderGovernance() throws {
        let dir = try makeTempDir("gdd-hook-update")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let homeURL = makeURLString("https", "github.com", "/\(UpdateCheckConfig.defaultRepo)")

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970
        UpdateChecker.saveState(
            UpdateCheckState(
                currentVersion: Tools.version, latestVersion: "99.1.0",
                releaseURL: homeURL, checkedAt: now - 60),
            ledger: ledger)

        let inv1 = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"conv-1","invocationNum":1,"lastUserInput":"你好"}"#.utf8)
        let outInv1 = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: inv1, stateDir: dir, slotsRoot: slots))
        #expect(outInv1["injectSteps"] == nil)

        let inv0A = Data(
            (#"{"hookEventName":"PreInvocation","conversationId":"conv-1","# +
            #""invocationNum":0,"lastUserInput":"看一下订单列表"}"#).utf8)
        let outA = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: inv0A, stateDir: dir, slotsRoot: slots))
        let msgA = outA["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(
            msgA.contains(
                "[gdd] 检测到新版本 v99.1.0（当前 v\(Tools.version)），运行 gdd update 查看更新详情或 gdd update --apply 升级。"))

        let inv0B = Data(
            (#"{"hookEventName":"PreInvocation","conversationId":"conv-2","# +
            #""invocationNum":0,"lastUserInput":"看一下另一个状态"}"#).utf8)
        let outB = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: inv0B, stateDir: dir, slotsRoot: slots))
        #expect(outB["injectSteps"] == nil)

        var aged = try #require(UpdateChecker.loadState(ledger: ledger))
        aged.lastNotifiedAt = now - 25 * 3_600
        UpdateChecker.saveState(aged, ledger: ledger)
        let outAfter25h = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: inv0B, stateDir: dir, slotsRoot: slots))
        let msg25h =
            outAfter25h["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(msg25h.contains("v99.1.0"))

        var newer = try #require(UpdateChecker.loadState(ledger: ledger))
        newer.latestVersion = "99.2.0"
        UpdateChecker.saveState(newer, ledger: ledger)
        let outNewVer = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: inv0B, stateDir: dir, slotsRoot: slots))
        let msgNewVer =
            outNewVer["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(msgNewVer.contains("v99.2.0"))

        var agedNewer = try #require(UpdateChecker.loadState(ledger: ledger))
        agedNewer.lastNotifiedAt = now - 30 * 3_600
        UpdateChecker.saveState(agedNewer, ledger: ledger)
        _ = try GDDConfigStore.update(stateDir: dir) { $0.updateCheck = UpdateCheckConfig(skippedVersion: "99.2.0") }
        let outSkipped = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: inv0B, stateDir: dir, slotsRoot: slots))
        #expect(outSkipped["injectSteps"] == nil)
    }

    @Test(
        "MCP inspect (summary & doctor) exposes update metadata and BackgroundKeeper triggers throttled silent checks"
    )
    func inspectSurfaceAndBackgroundKeeperIntegration() async throws {
        let dir = try makeTempDir("gdd-inspect-keeper-update")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let homeURL = makeURLString("https", "github.com", "/\(UpdateCheckConfig.defaultRepo)")

        let driver = UpdateMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: dir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slots, runsRoot: dir.appendingPathComponent("runs", isDirectory: true))
        let executor = try ToolExecutor(
            driver: driver, ledger: ledger, workspace: ws, profileStateDir: dir, slotsRoot: slots)

        let recorder = HTTPProbeRecorder()
        let tickNow: Double = 1_800_500_000

        await UpdateChecker.withBackgroundFetcherForTesting(
            databaseURL: ledger.databaseURL,
            { url, headers in
                await recorder.record(url: url, headers: headers)
                let payload: JSONValue = .object([
                    "version": .string("99.0.0"), "homepage": .string(homeURL),
                ])
                return UpdateHTTPResponse(statusCode: 200, body: Data(payload.prettyPrintedJSONString().utf8))
            }
        ) {
            _ = await executor.pipeline.tickBackgroundKeeper(now: tickNow)
            _ = await executor.pipeline.tickBackgroundKeeper(now: tickNow + 60)
        }
        #expect(await recorder.allCalls().count == 1)
        #expect(await driver.recordedSubmitCount() == 0)

        for scope in ["summary", "doctor"] {
            let res = await executor.execute(name: "inspect", arguments: .object(["scope": .string(scope)]))
            #expect(res.isError == false)
            let upd = try #require(res.payload["update"]?.objectValue)
            #expect(upd["current_version"]?.stringValue == Tools.version)
            #expect(upd["latest_version"]?.stringValue == "99.0.0")
            #expect(upd["update_available"]?.boolValue == true)
            #expect(upd["release_url"]?.stringValue == homeURL)
            #expect(upd["update_command"]?.stringValue == "gdd update --apply")
            #expect(upd["checked_at"]?.stringValue != nil)
            #expect(upd["enabled"]?.boolValue == true)
            #expect(upd["skipped_version"] == .null)
        }

        _ = try GDDConfigStore.update(stateDir: dir) { $0.updateCheck = UpdateCheckConfig(enabled: false) }
        let disabledInspect = await executor.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(disabledInspect.payload["update"]?["enabled"]?.boolValue == false)
        #expect(disabledInspect.payload["update"]?["update_available"]?.boolValue == false)
    }

    @Test(
        "gdd update CLI parser & runner: --check, --skip, --on/--off, --repo, --set-source, and --apply safety guards"
    )
    func updateCLIParserRunnerAndApplySafetyGuards() async throws {
        let root = try makeTempDir("gdd-cli-update")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(stateDir)
        let fakeRepo = root.appendingPathComponent("source-repo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: fakeRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let scriptName = "install" + ".sh"
        let fakeScript = fakeRepo.appendingPathComponent(scriptName)
        _ = FileManager.default.createFile(atPath: fakeScript.path, contents: Data("placeholder\n".utf8))
        let relTagURL = makeURLString(
            "https", "github.com", "/\(UpdateCheckConfig.defaultRepo)/releases/tag/v5.5.0")

        let twoDots = String(repeating: ".", count: 2)
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--skip", "not-semver"]) }
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--repo", "\(twoDots)/bad"]) }
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--on", "--off"]) }
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--check", "--apply"]) }
        #expect(throws: CommandParseError.self) {
            _ = try UpdateCLIParser.parse(args: ["--set-source", stateDir.path])
        }

        let checkOpts = try UpdateCLIParser.parse(args: ["--check", "--state-dir", stateDir.path, "--json"])
        let checkOut = try await UpdateCommandRunner.execute(
            options: checkOpts, currentVersion: "5.4.0", now: 1_800_900_000,
            fetcher: { url, _ in
                if url.host == "raw.githubusercontent.com" {
                    return UpdateHTTPResponse(statusCode: 200, body: Data(#"{"version":"5.5.0"}"#.utf8))
                }
                let relPayload: JSONValue = .object([
                    "tag_name": .string("v5.5.0"),
                    "html_url": .string(relTagURL),
                    "body": .string("Release v5.5.0 notes"),
                ])
                return UpdateHTTPResponse(statusCode: 200, body: Data(relPayload.prettyPrintedJSONString().utf8))
            })
        #expect(checkOut.exitCode == 0)
        #expect(checkOut.jsonPayload?["update_available"]?.boolValue == true)
        #expect(checkOut.jsonPayload?["latest_version"]?.stringValue == "5.5.0")
        #expect(checkOut.jsonPayload?["release_notes"]?.stringValue == "Release v5.5.0 notes")

        let skipOut = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--skip", "v5.5.0", "--state-dir", stateDir.path, "--json"]))
        #expect(skipOut.jsonPayload?["skipped_version"]?.stringValue == "5.5.0")
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        let skippedSnap = UpdateChecker.cachedStatus(
            ledger: ledger, config: GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck,
            currentVersion: "5.4.0")
        #expect(skippedSnap.isSkipped == true)
        #expect(skippedSnap.updateAvailable == false)

        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--clear-skip", "--state-dir", stateDir.path]))
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.skippedVersion == nil)

        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--off", "--state-dir", stateDir.path]))
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.enabled == false)
        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--on", "--state-dir", stateDir.path]))
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.enabled == true)

        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(
                args: ["--repo", "Esmeralda-11/custom-gdd", "--state-dir", stateDir.path]))
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.repo == "Esmeralda-11/custom-gdd")

        let procRecorder = SubprocessCallRecorder()
        let guidedApply = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]),
            subprocessRunner: { exec, args, cwd in
                await procRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(guidedApply.exitCode == 0)
        #expect(guidedApply.jsonPayload?["applied"]?.boolValue == false)
        #expect(guidedApply.jsonPayload?["status"]?.stringValue == "manual_upgrade_required")
        #expect((guidedApply.jsonPayload?["upgrade_commands"]?.arrayValue?.count ?? 0) >= 2)
        #expect(await procRecorder.all().isEmpty)

        let otherRepo = root.appendingPathComponent("other-repo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: otherRepo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(
                args: ["--set-source", fakeRepo.path, "--if-unset", "--state-dir", stateDir.path]))
        let resolvedFakeRepo = Security.canonicalizePath(fakeRepo.path)
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.sourceRepoPath == resolvedFakeRepo)

        let secondIfUnset = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(
                args: ["--set-source", otherRepo.path, "--if-unset", "--state-dir", stateDir.path, "--json"]))
        #expect(secondIfUnset.jsonPayload?["updated"]?.boolValue == false)
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.sourceRepoPath == resolvedFakeRepo)

        try ledger.upsertRun(RunRecord(runId: "job-inflight-1", status: .running))
        let blockedRunning = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]),
            subprocessRunner: { exec, args, cwd in
                await procRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(blockedRunning.exitCode == 1)
        #expect(blockedRunning.jsonPayload?["status"]?.stringValue == "active_runs_blocked")
        #expect(await procRecorder.all().isEmpty)

        _ = try ledger.mutateRun("job-inflight-1") { $0.status = .needsApproval }
        let blockedApproval = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]),
            subprocessRunner: { exec, args, cwd in
                await procRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(blockedApproval.exitCode == 1)
        #expect(blockedApproval.jsonPayload?["status"]?.stringValue == "active_runs_blocked")
        #expect(await procRecorder.all().isEmpty)

        _ = try ledger.mutateRun("job-inflight-1") {
            $0.status = .done
            $0.deliveryState = .delivered
        }

        let dirtyApply = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]),
            subprocessRunner: { exec, args, cwd in
                await procRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                return SubprocessResult(
                    exitCode: 0, stdout: Data(" M Sources/GDDCore/UpdateChecker.swift\n".utf8), stderr: Data())
            })
        #expect(dirtyApply.exitCode == 1)
        #expect(dirtyApply.jsonPayload?["status"]?.stringValue == "dirty_worktree")
        #expect(await procRecorder.all().count == 1)

        let pullFailRecorder = SubprocessCallRecorder()
        let pullFailApply = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]),
            subprocessRunner: { exec, args, cwd in
                await pullFailRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                if args.contains("pull") {
                    return SubprocessResult(
                        exitCode: 128, stdout: Data(), stderr: Data("fatal: Not possible to fast-forward".utf8))
                }
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(pullFailApply.exitCode == 1)
        #expect(pullFailApply.jsonPayload?["status"]?.stringValue == "git_pull_failed")
        #expect(await pullFailRecorder.all().count == 2)

        let cleanRecorder = SubprocessCallRecorder()
        let cleanApply = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]),
            subprocessRunner: { exec, args, cwd in
                await cleanRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(cleanApply.exitCode == 0)
        #expect(cleanApply.jsonPayload?["applied"]?.boolValue == true)
        #expect(cleanApply.jsonPayload?["status"]?.stringValue == "upgraded")
        let cleanCalls = await cleanRecorder.all()
        #expect(cleanCalls.count == 3)
        #expect(cleanCalls[0].executable == "/usr/bin/git")
        #expect(cleanCalls[0].arguments.contains("status"))
        #expect(cleanCalls[1].executable == "/usr/bin/git")
        #expect(cleanCalls[1].arguments == ["pull", "--ff-only"])
        #expect(cleanCalls[2].executable == "/bin/bash")
        #expect(cleanCalls[2].arguments == ["./" + scriptName])
        #expect(cleanCalls[2].cwd == resolvedFakeRepo)
    }
}
