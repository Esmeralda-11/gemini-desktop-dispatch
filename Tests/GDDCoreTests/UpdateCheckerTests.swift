import Darwin
import Foundation
@testable import GDDCore
import SQLite3
import Testing
import os

private actor UpdateMockDriver: GeminiDriving {
    var submitCount = 0
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
    }
    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        submitCount += 1
        return SubmitResult(conversation: ConversationRef(id: "c_update_mock"), appliedModel: request.model)
    }
    func read(_ conv: ConversationRef) async throws -> TurnState { .done(markdown: "ok", steps: []) }
    func recordedSubmitCount() -> Int { submitCount }
}

private actor HTTPProbeRecorder {
    struct Call: Sendable, Equatable { var url: URL, headers: [String: String] }
    var calls: [Call] = []
    func record(url: URL, headers: [String: String]) { calls.append(Call(url: url, headers: headers)) }
    func allCalls() -> [Call] { calls }
    func reset() { calls.removeAll() }
}

private actor SubprocessCallRecorder {
    struct Invocation: Sendable, Equatable { var executable: String, arguments: [String], cwd: String }
    var invocations: [Invocation] = []
    func record(executable: String, arguments: [String], cwd: String) {
        invocations.append(Invocation(executable: executable, arguments: arguments, cwd: cwd))
    }
    func all() -> [Invocation] { invocations }
}

private final class MockUpdateURLProtocol: URLProtocol, @unchecked Sendable {
    enum Action: Sendable {
        case redirect(URL)
        case respond(status: Int, headers: [String: String], chunks: [Data])
    }
    private static let handlers = OSAllocatedUnfairLock<[String: Action]>(initialState: [:])
    static func register(for url: URL, action: Action) { handlers.withLock { $0[url.absoluteString] = action } }
    static func reset() { handlers.withLock { $0.removeAll() } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let action = Self.handlers.withLock({ $0[url.absoluteString] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        switch action {
        case .redirect(let target):
            let resp = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            var nextReq = URLRequest(url: target)
            nextReq.httpMethod = "GET"
            client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: resp)
        case .respond(let status, let headers, let chunks):
            let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@Suite("UpdateChecker: SemVer, Redirect/OOM Hardening, Repo Cache, Transactional kv_meta, 3-Client Reminders & Apply")
struct UpdateCheckerTests {
    private func makeTempDir(_ prefix: String = "gdd-update-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeURL(_ scheme: String, _ host: String, _ path: String) throws -> URL {
        var c = URLComponents()
        (c.scheme, c.host, c.path) = (scheme, host, path)
        return try #require(c.url)
    }

    private func makeURLString(_ scheme: String, _ host: String, _ path: String) -> String {
        var c = URLComponents()
        (c.scheme, c.host, c.path) = (scheme, host, path)
        return c.url?.absoluteString ?? ""
    }

    private func populateValidSourceRepo(
        at repoDir: URL, version: String = "5.4.0", pluginName: String = "gemini-desktop-dispatch",
        worktreeGitFile: Bool = false
    ) throws {
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        let gitEntry = repoDir.appendingPathComponent(".git")
        if worktreeGitFile {
            try Data("gitdir: /tmp/mock-main/.git/worktrees/w1\n".utf8).write(to: gitEntry)
        } else {
            try FileManager.default.createDirectory(at: gitEntry, withIntermediateDirectories: true)
        }
        try Data("// swift-tools-version: 6.0\n".utf8).write(to: repoDir.appendingPathComponent("Package" + ".swift"))
        let pluginObj: JSONValue = .object(["name": .string(pluginName), "version": .string(version)])
        try Data(pluginObj.prettyPrintedJSONString().utf8).write(to: repoDir.appendingPathComponent("plugin.json"))
        try Data("placeholder\n".utf8).write(to: repoDir.appendingPathComponent("install" + ".sh"))
    }

    @Test("SemVer strictly parses v/V prefixes, prereleases, build metadata, and SemVer 2.0.0 precedence")
    func semVerParsingAndOrdering() throws {
        let vBasic = try #require(SemVer.parse("5.4.0"))
        #expect(vBasic == SemVer(major: 5, minor: 4, patch: 0) && vBasic.normalizedString == "5.4.0")
        let vPrefixed = try #require(SemVer.parse("  v5.5.0  "))
        let upperPrefixed = try #require(SemVer.parse("V5.5.0+build.20261214"))
        #expect(vPrefixed == upperPrefixed && upperPrefixed.normalizedString == "5.5.0")
        let chain = try ["5.4.0", "5.5.0-1", "5.5.0-alpha", "5.5.0-alpha.1", "v5.5.0-beta.2",
            "V5.5.0-beta.10+sha.abc123", "5.5.0-rc.1", "5.5.0", "5.5.1", "6.0.0-alpha.1"]
            .map { try #require(SemVer.parse($0)) }
        for i in 0..<(chain.count - 1) { #expect(chain[i] < chain[i + 1]) }
        for invalid in [
            "", "   ", "v", "5.5", "5.5.0.1", "01.5.0", "5.05.0", "5.5.00", "5.5.0-", "5.5.0+",
            "5.5.0-beta..1", "5.5.0+build..2", "-1.0.0", "5.5.x", "5.5.0 beta",
        ] { #expect(SemVer.parse(invalid) == nil) }
    }

    @Test("validateRepo, URL domain clamping, and ANSI CSI/OSC/control stripping")
    func repositoryValidationURLClampingAndANSIStripping() {
        let defaultSlug = "Esmeralda-11/gemini-desktop-dispatch"
        #expect(UpdateChecker.validateRepo(defaultSlug) == defaultSlug)
        #expect(UpdateChecker.validateRepo("  Org.Name_1/repo-2.0  ") == "Org.Name_1/repo-2.0")
        let twoDots = String(repeating: ".", count: 2)
        for bad in [
            "", "only-owner", "/repo", "owner/", "a/b/c", "\(twoDots)/other", "owner/\(twoDots)",
            "./repo", "owner/.", "owner/repo?k=v", "owner/repo#tag", "owner:sub/repo", "owner/re po",
            "owner/repo\n", String(repeating: "a", count: 110) + "/" + String(repeating: "b", count: 110),
        ] { #expect(UpdateChecker.validateRepo(bad) == nil) }
        let validRoot = makeURLString("https", "github.com", "/\(defaultSlug)")
        let validTag = makeURLString(
            "https", "github.com", "/esmeralda-11/GEMINI-DESKTOP-DISPATCH/releases/tag/v5.6.0")
        #expect(UpdateChecker.sanitizeHTTPSURL(validRoot, forRepo: defaultSlug) == validRoot)
        #expect(UpdateChecker.sanitizeHTTPSURL(validTag, forRepo: defaultSlug) == validTag)
        for disallowed in [
            makeURLString("http", "github.com", "/\(defaultSlug)/releases"),
            makeURLString("https", "docs.swift.org", "/\(defaultSlug)/releases"),
            makeURLString("https", "github.com", "/OtherOrg/other-repo/releases"),
            makeURLString("https", "github.com", "/\(defaultSlug)-fork/releases"),
            makeURLString("https", "github.com", "/\(defaultSlug)") + "/\(twoDots)/\(twoDots)/OtherOrg/other-repo",
            makeURLString("https", "github.com", "/\(defaultSlug)") + "/%2e%2e/OtherOrg/other-repo",
        ] { #expect(UpdateChecker.sanitizeHTTPSURL(disallowed, forRepo: defaultSlug) == nil) }
        let s = String(UnicodeScalar(0x3B))
        let rawNotes = "\u{001B}]8\(s)\(s)" + makeURLString("https", "docs.swift.org", "/note")
            + "\u{0007}\u{001B}[31\(s)1mSecurity\u{001B}[0m\u{001B}]8\(s)\(s)\u{0007} "
            + "\u{001B}]52\(s)c\(s)dGVzdA==\u{001B}\\fix\u{0007}\u{0008}\u{007F}\u{009B}32m:\n  bullet 1\r\n  bullet 2"
        let summarized = UpdateChecker.summarizeReleaseNotes(rawNotes)
        #expect(summarized == "Security fix: bullet 1 bullet 2")
        #expect(summarized?.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) == false)
    }

    @Test("HTTP fetcher blocks 30x redirects to non-HTTPS/disallowed hosts and aborts >256 KiB streams")
    func httpFetcherRedirectAndStreamingCapGuards() async throws {
        defer { MockUpdateURLProtocol.reset() }
        let classes: [AnyClass] = [MockUpdateURLProtocol.self]
        for u in [
            try makeURL("http", "raw.githubusercontent.com", "/a/b/plugin.json"),
            try makeURL("https", "docs.swift.org", "/plugin.json"),
        ] {
            await #expect(throws: CommandParseError.self) {
                _ = try await UpdateChecker.defaultHTTPFetcher(url: u, headers: ["User-Agent": "gdd/5.4.0"])
            }
        }
        let srcA = try makeURL("https", "raw.githubusercontent.com", "/Org/Repo/main/plugin.json")
        MockUpdateURLProtocol.register(
            for: srcA,
            action: .redirect(try makeURL("http", "raw.githubusercontent.com", "/Org/Repo/main/plugin.json")))
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.performHTTPFetch(url: srcA, headers: [:], protocolClasses: classes)
        }
        MockUpdateURLProtocol.register(
            for: srcA, action: .redirect(try makeURL("https", "docs.swift.org", "/plugin.json")))
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.performHTTPFetch(url: srcA, headers: [:], protocolClasses: classes)
        }
        let allowedHop = try makeURL("https", "api.github.com", "/repos/Org/Repo/releases/latest")
        MockUpdateURLProtocol.register(for: srcA, action: .redirect(allowedHop))
        MockUpdateURLProtocol.register(
            for: allowedHop,
            action: .respond(status: 200, headers: [:], chunks: [Data(#"{"version":"5.5.0"}"#.utf8)]))
        let okRedirect = try await UpdateChecker.performHTTPFetch(url: srcA, headers: [:], protocolClasses: classes)
        #expect(okRedirect.statusCode == 200 && String(decoding: okRedirect.body, as: UTF8.self).contains("5.5.0"))
        let declaredHugeURL = try makeURL("https", "raw.githubusercontent.com", "/Org/HugeHeader/plugin.json")
        MockUpdateURLProtocol.register(
            for: declaredHugeURL,
            action: .respond(status: 200, headers: ["Content-Length": "1048576"], chunks: [Data("{}".utf8)]))
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.performHTTPFetch(url: declaredHugeURL, headers: [:], protocolClasses: classes)
        }
        let streamedHugeURL = try makeURL("https", "raw.githubusercontent.com", "/Org/HugeStream/plugin.json")
        let bigChunks = Array(repeating: Data(repeating: 0x41, count: 65_536), count: 5)
        MockUpdateURLProtocol.register(
            for: streamedHugeURL, action: .respond(status: 200, headers: [:], chunks: bigChunks))
        await #expect(throws: CommandParseError.self) {
            _ = try await UpdateChecker.performHTTPFetch(url: streamedHugeURL, headers: [:], protocolClasses: classes)
        }
    }

    @Test("Dual-source probing, --repo cache invalidation, URL fallback to /releases, and cancellation non-backoff")
    func dualSourceProbingRepoIsolationAndCancellation() async throws {
        let dir = try makeTempDir("gdd-dual-probe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = try LedgerStore.persistent(stateDir: dir)
        let recorder = HTTPProbeRecorder()
        let baseNow: Double = 1_800_000_000
        let repoSlug = UpdateCheckConfig.defaultRepo
        let expectedHome = makeURLString("https", "github.com", "/\(repoSlug)")
        let expectedReleases = makeURLString("https", "github.com", "/\(repoSlug)/releases")
        let expectedTagURL = makeURLString("https", "github.com", "/\(repoSlug)/releases/tag/v5.6.0")
        let cfg = UpdateCheckConfig(enabled: true, repo: repoSlug, checkIntervalHours: 12, remindIntervalHours: 24)
        let snap1 = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0", force: false, now: baseNow
        ) { url, headers in
            await recorder.record(url: url, headers: headers)
            let payload: JSONValue = .object(["version": .string("5.5.0"), "homepage": .string(expectedHome)])
            return UpdateHTTPResponse(statusCode: 200, body: Data(payload.prettyPrintedJSONString().utf8))
        }
        let calls1 = await recorder.allCalls()
        #expect(calls1.count == 1 && calls1.first?.headers == ["User-Agent": "gdd/5.4.0"])
        #expect(snap1.updateAvailable == true && snap1.latestVersion == "5.5.0" && snap1.releaseURL == expectedHome)
        #expect(UpdateChecker.isCheckDue(ledger: ledger, config: cfg, now: baseNow + 60) == false)
        let forkCfg = UpdateCheckConfig(enabled: true, repo: "ForkOrg/fork-gdd", checkIntervalHours: 12)
        let forkCached = UpdateChecker.cachedStatus(
            ledger: ledger, config: forkCfg, currentVersion: "5.4.0", now: baseNow + 60)
        #expect(forkCached.updateAvailable == false && forkCached.latestVersion == nil && forkCached.checkedAt == nil)
        #expect(forkCached.releaseURL == makeURLString("https", "github.com", "/ForkOrg/fork-gdd/releases"))
        #expect(UpdateChecker.isCheckDue(ledger: ledger, config: forkCfg, now: baseNow + 60) == true)
        await recorder.reset()
        let foreignURL = makeURLString("https", "docs.swift.org", "/demo")
        let clampedSnap = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0",
            force: true, includeReleaseNotes: true, now: baseNow + 600
        ) { url, headers in
            await recorder.record(url: url, headers: headers)
            if url.host == "raw.githubusercontent.com" {
                let p: JSONValue = .object(["version": .string("5.5.1"), "homepage": .string(foreignURL)])
                return UpdateHTTPResponse(statusCode: 200, body: Data(p.prettyPrintedJSONString().utf8))
            }
            return UpdateHTTPResponse(statusCode: 404, body: Data(#"{"message":"Not Found"}"#.utf8))
        }
        #expect(clampedSnap.latestVersion == "5.5.1" && clampedSnap.releaseURL == expectedReleases)
        let syntheticToken = "sk-" + "test-" + String(repeating: "z", count: 24)
        let longBody = "Highlights: \(syntheticToken) "
            + String(repeating: "Native Swift 6 update summary. ", count: 10)
        let fallbackSnap = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0", force: false, now: baseNow + 13 * 3_600
        ) { url, _ in
            if url.host == "raw.githubusercontent.com" { return UpdateHTTPResponse(statusCode: 503, body: Data()) }
            let p: JSONValue = .object([
                "tag_name": .string("v5.6.0"), "html_url": .string(expectedTagURL), "body": .string(longBody),
            ])
            return UpdateHTTPResponse(statusCode: 200, body: Data(p.prettyPrintedJSONString().utf8))
        }
        #expect(fallbackSnap.latestVersion == "5.6.0" && fallbackSnap.releaseURL == expectedTagURL)
        let notes = try #require(fallbackSnap.releaseNotes)
        #expect(notes.count == 240 && !notes.contains(syntheticToken) && notes.contains("[REDACTED]"))
        let dueTime = baseNow + 26 * 3_600
        for err: any Error in [CancellationError(), URLError(.cancelled)] {
            let cancelledSnap = await UpdateChecker.checkIfDue(
                ledger: ledger, config: cfg, currentVersion: "5.4.0", force: false, now: dueTime
            ) { _, _ in throw err }
            #expect(cancelledSnap.lastError == nil)
            #expect(UpdateChecker.isCheckDue(ledger: ledger, config: cfg, now: dueTime + 10) == true)
        }
        let offlineSnap = await UpdateChecker.checkIfDue(
            ledger: ledger, config: cfg, currentVersion: "5.4.0", force: false, now: dueTime
        ) { _, _ in throw URLError(.notConnectedToInternet) }
        #expect(offlineSnap.lastError != nil && offlineSnap.latestVersion == "5.6.0")
        #expect(UpdateChecker.isCheckDue(ledger: ledger, config: cfg, now: dueTime + 1_800) == false)
        #expect(UpdateChecker.isCheckDue(ledger: ledger, config: cfg, now: dueTime + 3_601) == true)
    }

    @Test("Schema v5 DDL read-only short-circuit under write lock, legacy v5 migration, and transactional kv_meta")
    func ddlShortCircuitTransactionalConcurrencyAndLegacyV5() async throws {
        let dir = try makeTempDir("gdd-ddl-tx-kv")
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
                    + "updated_at REAL NOT NULL, payload_json TEXT NOT NULL)", nil, nil, nil)
            _ = sqlite3_exec(rawDB, "PRAGMA user_version = 5", nil, nil, nil)
            sqlite3_close(rawDB)
        }
        _ = Darwin.chmod(dbURL.path, 0o600)
        let roBefore = try #require(LedgerStore.openReadOnlyIfPresent(stateDir: dir))
        #expect(roBefore.getMetaValue(UpdateChecker.metaKey) == nil)
        let rw = try LedgerStore.persistent(stateDir: dir)
        UpdateChecker.saveState(
            UpdateCheckState(currentVersion: "5.4.0", latestVersion: "5.5.0", releaseURL: homeURL, checkedAt: 100),
            ledger: rw)
        #expect(UpdateChecker.cachedStatus(
            ledger: LedgerStore.openReadOnlyIfPresent(stateDir: dir),
            config: UpdateCheckConfig(), currentVersion: "5.4.0").updateAvailable == true)
        var lockerDB: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &lockerDB) == SQLITE_OK)
        defer {
            if let lockerDB {
                _ = sqlite3_exec(lockerDB, "ROLLBACK", nil, nil, nil)
                sqlite3_close(lockerDB)
            }
        }
        if let lockerDB { #expect(sqlite3_exec(lockerDB, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK) }
        let hookConnWhileLocked = LedgerStore.openForHookWrite(stateDir: dir, busyTimeoutMs: 10)
        #expect(hookConnWhileLocked != nil && hookConnWhileLocked?.getMetaValue(UpdateChecker.metaKey) != nil)
        let notifyBlockedByLock = UpdateChecker.recordHookNotification(
            writer: hookConnWhileLocked, stateDir: dir, latestVersion: "5.5.0",
            currentVersion: "5.4.0", now: 1_800_000_500)
        #expect(notifyBlockedByLock == false)
        if let lockerDB { _ = sqlite3_exec(lockerDB, "ROLLBACK", nil, nil, nil) }
        let notifyTime: Double = 1_800_001_000
        // Also verify legacy real-world `kv_meta(k, v, updated_at)` schema compatibility.
        let legacyKVDir = try makeTempDir("gdd-legacy-kv-cols")
        defer { try? FileManager.default.removeItem(at: legacyKVDir) }
        let legacyDBURL = legacyKVDir.appendingPathComponent("gdd.sqlite3")
        var legacyRaw: OpaquePointer?
        #expect(sqlite3_open(legacyDBURL.path, &legacyRaw) == SQLITE_OK)
        if let legacyRaw {
            _ = sqlite3_exec(legacyRaw, "PRAGMA journal_mode=WAL", nil, nil, nil)
            _ = sqlite3_exec(
                legacyRaw,
                "CREATE TABLE kv_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL, updated_at REAL NOT NULL)",
                nil, nil, nil)
            _ = sqlite3_exec(legacyRaw, "PRAGMA user_version = 5", nil, nil, nil)
            sqlite3_close(legacyRaw)
        }
        _ = Darwin.chmod(legacyDBURL.path, 0o600)
        let legacyLedger = try LedgerStore.persistent(stateDir: legacyKVDir)
        let legacySnap = await UpdateChecker.checkIfDue(
            ledger: legacyLedger, config: UpdateCheckConfig(), currentVersion: "5.4.0", force: true, now: 200
        ) { _, _ in UpdateHTTPResponse(statusCode: 200, body: Data(#"{"version":"5.5.0"}"#.utf8)) }
        #expect(legacySnap.latestVersion == "5.5.0" && legacySnap.updateAvailable == true)
        #expect(UpdateChecker.cachedStatus(
            ledger: LedgerStore.openReadOnlyIfPresent(stateDir: legacyKVDir),
            config: UpdateCheckConfig(), currentVersion: "5.4.0").latestVersion == "5.5.0")
        let snap = await UpdateChecker.checkIfDue(
            ledger: rw, config: UpdateCheckConfig(), currentVersion: "5.4.0", force: true, now: notifyTime + 5
        ) { _, _ in
            #expect(UpdateChecker.recordHookNotification(
                stateDir: dir, latestVersion: "5.5.0", currentVersion: "5.4.0", now: notifyTime) == true)
            return UpdateHTTPResponse(statusCode: 200, body: Data(#"{"version":"5.6.0"}"#.utf8))
        }
        let merged = try #require(UpdateChecker.loadState(ledger: rw))
        #expect(snap.latestVersion == "5.6.0" && merged.latestVersion == "5.6.0")
        #expect(merged.lastNotifiedAt == notifyTime && merged.lastNotifiedVersion == "5.5.0")
        #expect(merged.repo == UpdateCheckConfig.defaultRepo)
    }

    @Test("GDDConfig clamping, GDDEngine cold-start tick & stop cancel, and gdd doctor remote update passthrough")
    func configColdStartCancelAndDoctorRemotePassthrough() async throws {
        let dir = try makeTempDir("gdd-coldstart-doctor")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfgURL = GDDConfigStore.configFileURL(stateDir: dir)
        try GDDPaths.atomicWritePrivate(
            Data(#"{"profile":"power","updateCheck":{"checkIntervalHours":0,"remindIntervalHours":9999}}"#.utf8),
            to: cfgURL)
        let clamped = GDDConfigStore.load(stateDir: dir).effectiveUpdateCheck
        #expect(clamped.checkIntervalHours == 1 && clamped.remindIntervalHours == 720)
        try FileManager.default.removeItem(at: cfgURL)
        let driver = UpdateMockDriver()
        let ledger = try LedgerStore.persistent(stateDir: dir)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slots, runsRoot: dir.appendingPathComponent("runs", isDirectory: true))
        let homeURL = makeURLString("https", "github.com", "/\(UpdateCheckConfig.defaultRepo)")
        let coldRecorder = HTTPProbeRecorder()
        try await UpdateChecker.withBackgroundFetcherForTesting(
            databaseURL: ledger.databaseURL,
            { url, headers in
                await coldRecorder.record(url: url, headers: headers)
                let p: JSONValue = .object(["version": .string("99.0.0"), "homepage": .string(homeURL)])
                return UpdateHTTPResponse(statusCode: 200, body: Data(p.prettyPrintedJSONString().utf8))
            }
        ) {
            let exec = try ToolExecutor(
                driver: driver, ledger: ledger, workspace: ws, profileStateDir: dir, slotsRoot: slots)
            let engine = GDDEngine(executor: exec)
            for _ in 0..<200 where UpdateChecker.loadState(ledger: ledger)?.latestVersion == nil {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            engine.markStopped()
        }
        #expect(await coldRecorder.allCalls().count == 1)
        #expect(UpdateChecker.loadState(ledger: ledger)?.latestVersion == "99.0.0")
        let cancelDir = try makeTempDir("gdd-cancel-stop")
        defer { try? FileManager.default.removeItem(at: cancelDir) }
        let cancelLedger = try LedgerStore.persistent(stateDir: cancelDir)
        let startedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        try await UpdateChecker.withBackgroundFetcherForTesting(
            databaseURL: cancelLedger.databaseURL,
            { _, _ in
                startedFlag.withLock { $0 = true }
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return UpdateHTTPResponse(statusCode: 200, body: Data(#"{"version":"99.1.0"}"#.utf8))
            }
        ) {
            let exec = try ToolExecutor(driver: driver, ledger: cancelLedger, profileStateDir: cancelDir)
            let engine = GDDEngine(executor: exec)
            for _ in 0..<200 where !startedFlag.withLock({ $0 }) { try? await Task.sleep(nanoseconds: 10_000_000) }
            #expect(startedFlag.withLock { $0 } == true)
            engine.markStopped()
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        #expect(UpdateChecker.loadState(ledger: cancelLedger)?.lastError == nil)
        #expect(UpdateChecker.isCheckDue(ledger: cancelLedger, config: UpdateCheckConfig()) == true)
        let remotePayload: JSONValue = .object([
            "current_version": .string("5.4.0"), "latest_version": .string("99.5.0"),
            "update_available": .bool(true), "release_url": .string(homeURL),
            "update_command": .string("gdd update --apply"), "checked_at": .string("2026-12-14T00:00:00Z"),
            "enabled": .bool(true), "skipped_version": .null,
        ])
        let viaDaemon = UpdateChecker.resolveDoctorUpdate(
            remoteUpdate: remotePayload, stateDir: cancelDir,
            localConfig: UpdateCheckConfig(), currentVersion: "5.4.0")
        #expect(viaDaemon.json["latest_version"]?.stringValue == "99.5.0")
        #expect(viaDaemon.notice?.contains("v99.5.0") == true)
        let offlineFallback = UpdateChecker.resolveDoctorUpdate(
            remoteUpdate: nil, stateDir: dir, localConfig: UpdateCheckConfig(), currentVersion: "5.4.0")
        #expect(offlineFallback.json["latest_version"]?.stringValue == "99.0.0")
        #expect(offlineFallback.notice?.contains("v99.0.0") == true)
    }

    @Test("Antigravity PreInvocation, Codex prompt/stop, and MCP/CLI dispatch share one 24h anti-spam cooldown")
    func crossClient24hReminderLoopGovernance() async throws {
        let dir = try makeTempDir("gdd-3client-remind")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let homeURL = makeURLString("https", "github.com", "/\(UpdateCheckConfig.defaultRepo)")
        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970
        UpdateChecker.saveState(
            UpdateCheckState(
                currentVersion: Tools.version, latestVersion: "99.1.0",
                releaseURL: homeURL, checkedAt: now - 60, repo: UpdateCheckConfig.defaultRepo), ledger: ledger)
        let ws = WorkspaceEngine(
            ledger: ledger, slotsRoot: slots, runsRoot: dir.appendingPathComponent("runs", isDirectory: true))
        let executor = try ToolExecutor(
            driver: UpdateMockDriver(), ledger: ledger, workspace: ws, profileStateDir: dir, slotsRoot: slots)
        let codexPrompt = Data(
            #"{"hook_event_name":"UserPromptSubmit","session_id":"cx-1","prompt":"@g[carbon high] 检查"}"#.utf8)
        let rawCx1 = HookEngine.handleEvent(eventName: "codex-prompt", stdinData: codexPrompt, stateDir: dir)
        let cxOut1 = try JSONDecoder().decode(JSONValue.self, from: rawCx1)
        #expect(cxOut1["systemMessage"]?.stringValue?.contains("v99.1.0") == true)
        #expect(cxOut1["hookSpecificOutput"]?["additionalContext"]?.stringValue?.contains("v99.1.0") == true)
        #expect(ledger.latestActiveTurnIntent(conversationId: "cx-1")?.explicitModel == "carbon")
        let preInv = Data(
            (#"{"hookEventName":"PreInvocation","conversationId":"ag-1","#
                + #""invocationNum":0,"lastUserInput":"看一下状态"}"#).utf8)
        let rawAg1 = HookEngine.handleEvent(
            eventName: "PreInvocation", stdinData: preInv, stateDir: dir, slotsRoot: slots)
        let agSilent = try JSONDecoder().decode(JSONValue.self, from: rawAg1)
        #expect(agSilent["injectSteps"] == nil)
        let codexStop = Data(#"{"hook_event_name":"Stop","session_id":"cx-1","stop_hook_active":false}"#.utf8)
        let rawStop1 = HookEngine.handleEvent(eventName: "codex-stop", stdinData: codexStop, stateDir: dir)
        #expect(try JSONDecoder().decode(JSONValue.self, from: rawStop1) == .object([:]))
        let dispSilent = await executor.execute(
            name: "dispatch", arguments: .object(["prompt": .string("hello"), "mode": .string("ask")]))
        #expect(dispSilent.isError == false && dispSilent.payload["update_notice"] == nil)
        _ = UpdateChecker.mutateState(ledger: ledger) {
            $0?.lastNotifiedAt = now - 25 * 3_600
            return true
        }
        let dispNotified = await executor.execute(
            name: "dispatch", arguments: .object(["prompt": .string("hello again"), "mode": .string("ask")]))
        #expect(dispNotified.payload["update_notice"]?.stringValue?.contains("v99.1.0") == true)
        let rawCx2 = HookEngine.handleEvent(eventName: "codex-prompt", stdinData: codexPrompt, stateDir: dir)
        #expect(try JSONDecoder().decode(JSONValue.self, from: rawCx2) == .object([:]))
        let inv1 = Data(
            (#"{"hookEventName":"PreInvocation","conversationId":"ag-1","#
                + #""invocationNum":1,"lastUserInput":"ok"}"#).utf8)
        _ = UpdateChecker.mutateState(ledger: ledger) {
            $0?.latestVersion = "99.2.0"
            return true
        }
        let rawInv1 = HookEngine.handleEvent(
            eventName: "PreInvocation", stdinData: inv1, stateDir: dir, slotsRoot: slots)
        #expect(try JSONDecoder().decode(JSONValue.self, from: rawInv1)["injectSteps"] == nil)
        let rawAgNew = HookEngine.handleEvent(
            eventName: "PreInvocation", stdinData: preInv, stateDir: dir, slotsRoot: slots)
        let agNewVer = try JSONDecoder().decode(JSONValue.self, from: rawAgNew)
        let agMsg = agNewVer["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(agMsg.contains("v99.2.0"))
        _ = UpdateChecker.mutateState(ledger: ledger) {
            $0?.lastNotifiedAt = now - 26 * 3_600
            return true
        }
        let rawStop2 = HookEngine.handleEvent(eventName: "codex-stop", stdinData: codexStop, stateDir: dir)
        let cxStopNotified = try JSONDecoder().decode(JSONValue.self, from: rawStop2)
        #expect(cxStopNotified["decision"] == nil)
        #expect(cxStopNotified["systemMessage"]?.stringValue?.contains("v99.2.0") == true)
        _ = UpdateChecker.mutateState(ledger: ledger) {
            $0?.lastNotifiedAt = now - 30 * 3_600
            return true
        }
        _ = try GDDConfigStore.update(stateDir: dir) { $0.updateCheck = UpdateCheckConfig(skippedVersion: "99.2.0") }
        let skippedOut = await executor.execute(
            name: "dispatch", arguments: .object(["prompt": .string("test skip"), "mode": .string("ask")]))
        #expect(skippedOut.payload["update_notice"] == nil)
    }

    @Test("MCP inspect (summary & doctor) exposes update metadata and BackgroundKeeper triggers throttled checks")
    func inspectSurfaceAndBackgroundKeeperIntegration() async throws {
        let dir = try makeTempDir("gdd-inspect-keeper")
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
                let p: JSONValue = .object(["version": .string("99.0.0"), "homepage": .string(homeURL)])
                return UpdateHTTPResponse(statusCode: 200, body: Data(p.prettyPrintedJSONString().utf8))
            }
        ) {
            _ = await executor.pipeline.tickBackgroundKeeper(now: tickNow)
            _ = await executor.pipeline.tickBackgroundKeeper(now: tickNow + 60)
        }
        #expect(await recorder.allCalls().count == 1)
        #expect(await driver.recordedSubmitCount() == 0)
        for scope in ["summary", "doctor"] {
            let res = await executor.execute(name: "inspect", arguments: .object(["scope": .string(scope)]))
            let upd = try #require(res.payload["update"]?.objectValue)
            #expect(res.isError == false && upd["latest_version"]?.stringValue == "99.0.0")
            #expect(upd["update_available"]?.boolValue == true && upd["release_url"]?.stringValue == homeURL)
        }
    }

    @Test("gdd update CLI & --apply: repo identity, worktree, TOCTOU, queued/slot/ledger guards & env passthrough")
    func updateCLIAndApplyFullHardeningGuards() async throws {
        let root = try makeTempDir("gdd-cli-apply")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(stateDir)
        let (scriptName, manifestName) = ("install" + ".sh", "Package" + ".swift")
        let fakeRepo = root.appendingPathComponent("source-repo", isDirectory: true)
        try populateValidSourceRepo(at: fakeRepo, version: "5.4.0")
        let resolvedFakeRepo = try #require(UpdateChecker.validateSourceRepoDirectory(fakeRepo.path))
        let worktreeRepo = root.appendingPathComponent("worktree-repo", isDirectory: true)
        try populateValidSourceRepo(at: worktreeRepo, version: "5.4.0", worktreeGitFile: true)
        #expect(UpdateChecker.validateSourceRepoDirectory(worktreeRepo.path) != nil)
        let wrongNameRepo = root.appendingPathComponent("wrong-plugin", isDirectory: true)
        try populateValidSourceRepo(at: wrongNameRepo, pluginName: "other-plugin")
        #expect(UpdateChecker.validateSourceRepoDirectory(wrongNameRepo.path) == nil)
        let missingPkgRepo = root.appendingPathComponent("no-pkg", isDirectory: true)
        try populateValidSourceRepo(at: missingPkgRepo)
        try FileManager.default.removeItem(at: missingPkgRepo.appendingPathComponent(manifestName))
        #expect(UpdateChecker.validateSourceRepoDirectory(missingPkgRepo.path) == nil)
        let symParent = root.appendingPathComponent("sym-parent")
        try FileManager.default.createSymbolicLink(at: symParent, withDestinationURL: root)
        #expect(UpdateChecker.validateSourceRepoDirectory(symParent.appendingPathComponent("source-repo").path) == nil)
        let proxyVal = makeURLString("http", "127.0.0.1", "") + ":7890"
        let envOut = UpdateChecker.upgradeSubprocessEnvironment(from: [
            "PATH": "/usr/bin:/bin", "HTTPS_PROXY": proxyVal, "no_proxy": "localhost",
            "SSH_AUTH_SOCK": "/tmp/agent.sock", "GDD_CODESIGN_IDENTITY": "Apple Development: Test",
            "CUSTOM_UNLISTED_VAR": "should-not-pass",
        ])
        #expect(envOut["HTTPS_PROXY"] == proxyVal && envOut["no_proxy"] == "localhost")
        #expect(envOut["SSH_AUTH_SOCK"] == "/tmp/agent.sock" && envOut["CUSTOM_UNLISTED_VAR"] == nil)
        #expect(envOut["GDD_CODESIGN_IDENTITY"] == "Apple Development: Test")
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--skip", "bad"]) }
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--on", "--off"]) }
        #expect(throws: CommandParseError.self) { _ = try UpdateCLIParser.parse(args: ["--check", "--apply"]) }
        #expect(throws: CommandParseError.self) {
            _ = try UpdateCLIParser.parse(args: ["--set-source", wrongNameRepo.path])
        }
        let checkOut = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--check", "--state-dir", stateDir.path, "--json"]),
            currentVersion: "5.4.0", now: 1_800_900_000,
            fetcher: { url, _ in
                if url.host == "raw.githubusercontent.com" {
                    return UpdateHTTPResponse(statusCode: 200, body: Data(#"{"version":"5.5.0"}"#.utf8))
                }
                return UpdateHTTPResponse(
                    statusCode: 200, body: Data(#"{"tag_name":"v5.5.0","body":"\u001b[32mNotes\u001b[0m"}"#.utf8))
            })
        #expect(checkOut.exitCode == 0 && checkOut.jsonPayload?["release_notes"]?.stringValue == "Notes")
        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--skip", "v5.5.0", "--state-dir", stateDir.path]))
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.skippedVersion == "5.5.0")
        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--clear-skip", "--state-dir", stateDir.path]))
        let repoOpt = try UpdateCLIParser.parse(
            args: ["--repo", "Esmeralda-11/custom-gdd", "--state-dir", stateDir.path])
        _ = try await UpdateCommandRunner.execute(options: repoOpt)
        let guided = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]))
        #expect(guided.exitCode == 0 && guided.jsonPayload?["status"]?.stringValue == "manual_upgrade_required")
        _ = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(
                args: ["--set-source", fakeRepo.path, "--if-unset", "--state-dir", stateDir.path]))
        let secondIfUnset = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(
                args: ["--set-source", worktreeRepo.path, "--if-unset", "--state-dir", stateDir.path, "--json"]))
        #expect(secondIfUnset.jsonPayload?["updated"]?.boolValue == false)
        #expect(GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck.sourceRepoPath == resolvedFakeRepo)
        let brokenStateDir = root.appendingPathComponent("broken-state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(brokenStateDir)
        try GDDConfigStore.save(GDDConfigStore.load(stateDir: stateDir), stateDir: brokenStateDir)
        try FileManager.default.createSymbolicLink(
            at: brokenStateDir.appendingPathComponent("gdd.sqlite3"),
            withDestinationURL: root.appendingPathComponent("missing-target.db"))
        let ledgerFail = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", brokenStateDir.path, "--json"]))
        #expect(ledgerFail.exitCode == 1 && ledgerFail.jsonPayload?["status"]?.stringValue == "ledger_unavailable")
        let ledger = try LedgerStore.persistent(stateDir: stateDir)
        for blockedStatus: RunStatus in [.running, .needsApproval, .queued] {
            try ledger.upsertRun(RunRecord(runId: "job-guard", status: blockedStatus))
            let res = try await UpdateCommandRunner.execute(
                options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]))
            #expect(res.exitCode == 1 && res.jsonPayload?["status"]?.stringValue == "active_runs_blocked")
        }
        _ = try ledger.mutateRun("job-guard") { ($0.status, $0.deliveryState) = (.done, .delivered) }
        let now = Date().timeIntervalSince1970
        try ledger.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(
                slotId: "slot-1", path: "/tmp/slot-1", status: "leased", leaseId: "lease-1",
                acquiredAt: now, expiresAt: now + 600)
        }
        let slotBlocked = try await UpdateCommandRunner.execute(
            options: try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"]))
        #expect(slotBlocked.exitCode == 1 && slotBlocked.jsonPayload?["status"]?.stringValue == "active_runs_blocked")
        try ledger.withSlotTransaction { $0.removeAll() }
        let applyOpt = try UpdateCLIParser.parse(args: ["--apply", "--state-dir", stateDir.path, "--json"])
        let dirty = try await UpdateCommandRunner.execute(
            options: applyOpt,
            subprocessRunner: { _, _, _ in
                SubprocessResult(exitCode: 0, stdout: Data(" M README.md\n".utf8), stderr: Data())
            })
        #expect(dirty.exitCode == 1 && dirty.jsonPayload?["status"]?.stringValue == "dirty_worktree")
        let nonMain = try await UpdateCommandRunner.execute(
            options: applyOpt,
            subprocessRunner: { _, args, _ in
                let out = args.contains("symbolic-ref") ? "dev\n" : ""
                return SubprocessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            })
        #expect(nonMain.exitCode == 1 && nonMain.jsonPayload?["status"]?.stringValue == "non_main_branch")
        let otherOrigin = makeURLString("https", "github.com", "/OtherUser/other-repo.git") + "\n"
        let mismatch = try await UpdateCommandRunner.execute(
            options: applyOpt,
            subprocessRunner: { _, args, _ in
                let out = args.contains("symbolic-ref") ? "main\n" : (args.contains("remote") ? otherOrigin : "")
                return SubprocessResult(exitCode: 0, stdout: Data(out.utf8), stderr: Data())
            })
        #expect(mismatch.exitCode == 1 && mismatch.jsonPayload?["status"]?.stringValue == "repo_mismatch")
        let toctouRecorder = SubprocessCallRecorder()
        let installURL = fakeRepo.appendingPathComponent(scriptName)
        let decoyTarget = root.appendingPathComponent("decoy.txt")
        try Data("placeholder\n".utf8).write(to: decoyTarget)
        let toctouRes = try await UpdateCommandRunner.execute(
            options: applyOpt,
            subprocessRunner: { exec, args, cwd in
                await toctouRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                if args.contains("symbolic-ref") {
                    return SubprocessResult(exitCode: 0, stdout: Data("main\n".utf8), stderr: Data())
                }
                if args.contains("remote") {
                    let sshOrigin = "git@github.com:esmeralda-11/CUSTOM-GDD.git\n"
                    return SubprocessResult(exitCode: 0, stdout: Data(sshOrigin.utf8), stderr: Data())
                }
                if args.contains("pull") {
                    try? FileManager.default.removeItem(at: installURL)
                    try? FileManager.default.createSymbolicLink(at: installURL, withDestinationURL: decoyTarget)
                }
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(toctouRes.exitCode == 1 && toctouRes.jsonPayload?["status"]?.stringValue == "install_script_unsafe")
        #expect(await toctouRecorder.all().contains(where: { $0.executable == "/bin/bash" }) == false)
        try? FileManager.default.removeItem(at: installURL)
        try Data("placeholder\n".utf8).write(to: installURL)
        let cleanRecorder = SubprocessCallRecorder()
        let validOrigin = makeURLString("https", "github.com", "/Esmeralda-11/custom-gdd.git") + "\n"
        let cleanApply = try await UpdateCommandRunner.execute(
            options: applyOpt,
            subprocessRunner: { exec, args, cwd in
                await cleanRecorder.record(executable: exec, arguments: args, cwd: cwd.path)
                if args.contains("symbolic-ref") {
                    return SubprocessResult(exitCode: 0, stdout: Data("main\n".utf8), stderr: Data())
                }
                if args.contains("remote") {
                    return SubprocessResult(exitCode: 0, stdout: Data(validOrigin.utf8), stderr: Data())
                }
                if args.contains("pull") {
                    let upgradedPlugin = #"{"name":"gemini-desktop-dispatch","version":"5.6.0"}"#
                    try? Data(upgradedPlugin.utf8).write(to: fakeRepo.appendingPathComponent("plugin.json"))
                }
                return SubprocessResult(exitCode: 0, stdout: Data(), stderr: Data())
            })
        #expect(cleanApply.exitCode == 0 && cleanApply.jsonPayload?["applied"]?.boolValue == true)
        #expect(cleanApply.jsonPayload?["status"]?.stringValue == "upgraded")
        #expect(cleanApply.jsonPayload?["installed_version"]?.stringValue == "5.6.0")
        let calls = await cleanRecorder.all()
        #expect(calls.count == 5 && calls[1].arguments == ["symbolic-ref", "--short", "-q", "HEAD"])
        #expect(
            calls[2].arguments == ["remote", "get-url", "origin"]
                && calls[3].arguments == ["pull", "--ff-only", "origin", "main"])
        #expect(calls[4].executable == "/bin/bash" && calls[4].arguments == ["./" + scriptName, "--upgrade"])
        #expect(calls[4].cwd == resolvedFakeRepo)
    }
}
