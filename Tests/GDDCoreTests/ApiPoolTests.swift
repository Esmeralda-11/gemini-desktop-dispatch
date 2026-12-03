import Darwin
import Foundation
import Testing
@testable import GDDCore

@Suite("Native Swift ApiPool")
struct ApiPoolTests {
    private func makeTempDir(prefix: String = "gdd-apipool") throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutableScript(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(url.path, 0o755)
    }

    // MARK: - Status Tests

    @Test("status reports missing binary cleanly without hanging or leaking env keys")
    func statusMissingBinary() async throws {
        let stateDir = try makeTempDir(prefix: "gdd-api-missing")
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let dummyKey = "unit-test-secret-env-key-987654"
        let pool = ApiPool(
            binaryOverride: "/nonexistent/path/gemini-api",
            stateDirOverride: stateDir,
            envOverride: ["GEMINI_API_KEY": dummyKey]
        )

        let outcome = await pool.execute(args: ["action": .string("status")])
        #expect(outcome.isError == false)
        #expect(outcome.payload["ok"]?.boolValue == true)
        #expect(outcome.payload["installed"]?.boolValue == false)
        #expect(outcome.payload["bin_path"] == .null)
        #expect(outcome.payload["authenticated"]?.boolValue == false)
        #expect(outcome.payload["auth_required"]?.boolValue == true)
        #expect(outcome.payload["auth_source"]?.stringValue == "missing_binary")
        #expect(outcome.payload["default_model"]?.stringValue == "gemini-4-hydrogen")
        #expect((outcome.payload["setup_hint"]?.stringValue ?? "").isEmpty == false)
        #expect(!outcome.payload.prettyPrintedJSONString().contains(dummyKey))
    }

    @Test("status detects unauthenticated CLI, env keys, and config files fast without leaking secrets")
    func statusAuthSourcesAndNoLeak() async throws {
        let root = try makeTempDir(prefix: "gdd-api-status")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeBin = root.appendingPathComponent("bin/gemini-api")
        // Script exits 99 if ever executed — proves `status` never spawns interactive CLI!
        try writeExecutableScript("#!/bin/sh\nexit 99\n", to: fakeBin)

        // 1. Unauthenticated (empty env, isolated home)
        let unauthPool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: root.appendingPathComponent("state"),
            envOverride: ["HOME": root.path]
        )
        let t0 = Date()
        let unauth = await unauthPool.execute(args: ["action": .string("status")])
        let elapsedMs = Date().timeIntervalSince(t0) * 1000.0
        #expect(elapsedMs < 200.0)
        #expect(unauth.isError == false)
        #expect(unauth.payload["ok"]?.boolValue == true)
        #expect(unauth.payload["installed"]?.boolValue == true)
        #expect(unauth.payload["bin_path"]?.stringValue == fakeBin.path)
        #expect(unauth.payload["authenticated"]?.boolValue == false)
        #expect(unauth.payload["auth_required"]?.boolValue == true)
        #expect(unauth.payload["auth_source"]?.stringValue == "unset")
        #expect(unauth.payload["default_model"]?.stringValue == "gemini-4-hydrogen")
        let setupHint = unauth.payload["setup_hint"]?.stringValue ?? ""
        #expect(setupHint.contains("GEMINI_API_KEY"))

        // 2. GEMINI_API_KEY env var (never leaked in response!)
        let envSecret = "AIza" + "UnitTestKey1234567890"
        let envKeyPool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: root.appendingPathComponent("state"),
            envOverride: ["HOME": root.path, "GEMINI_API_KEY": envSecret]
        )
        let envRes = await envKeyPool.execute(args: ["action": .string("status")])
        #expect(envRes.isError == false)
        #expect(envRes.payload["authenticated"]?.boolValue == true)
        #expect(envRes.payload["auth_required"]?.boolValue == false)
        #expect(envRes.payload["auth_source"]?.stringValue == "env:GEMINI_API_KEY")
        #expect(envRes.payload["setup_hint"] == nil)
        #expect(!envRes.payload.prettyPrintedJSONString().contains(envSecret))

        // 3. GOOGLE_API_KEY fallback
        let googleKeyPool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: root.appendingPathComponent("state"),
            envOverride: ["HOME": root.path, "GOOGLE_API_KEY": envSecret]
        )
        let googleRes = await googleKeyPool.execute(args: ["action": .string("status")])
        #expect(googleRes.payload["authenticated"]?.boolValue == true)
        #expect(googleRes.payload["auth_source"]?.stringValue == "env:GOOGLE_API_KEY")
        #expect(!googleRes.payload.prettyPrintedJSONString().contains(envSecret))

        // 4. ~/.config/gemini-api/config.yaml detection (and commented/null ignored first)
        let cfgDir = root.appendingPathComponent(".config/gemini-api", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        let cfgFile = cfgDir.appendingPathComponent("config.yaml")
        try "# api-key: commented-out\napi-key: null\n".write(to: cfgFile, atomically: true, encoding: .utf8)
        let nullCfgRes = await unauthPool.execute(args: ["action": .string("status")])
        #expect(nullCfgRes.payload["authenticated"]?.boolValue == false)

        let cfgSecret = "cfg-secret-token-value-123456"
        try "api-key: \"\(cfgSecret)\"\n".write(to: cfgFile, atomically: true, encoding: .utf8)
        let validCfgRes = await unauthPool.execute(args: ["action": .string("status")])
        #expect(validCfgRes.payload["authenticated"]?.boolValue == true)
        #expect(validCfgRes.payload["auth_required"]?.boolValue == false)
        #expect(validCfgRes.payload["auth_source"]?.stringValue == "config:config.yaml")
        #expect(!validCfgRes.payload.prettyPrintedJSONString().contains(cfgSecret))
    }

    @Test("status discovers CLI via GEMINI_API_BIN and ~/.local/bin/gemini-api")
    func statusBinaryDiscoveryOrder() async throws {
        let root = try makeTempDir(prefix: "gdd-api-discover")
        defer { try? FileManager.default.removeItem(at: root) }

        let localBin = root.appendingPathComponent(".local/bin/gemini-api")
        let envBin = root.appendingPathComponent("custom/gemini-api")
        try writeExecutableScript("#!/bin/sh\nexit 0\n", to: localBin)
        try writeExecutableScript("#!/bin/sh\nexit 0\n", to: envBin)

        // GEMINI_API_BIN takes precedence over ~/.local/bin
        let envFirst = ApiPool(envOverride: ["HOME": root.path, "GEMINI_API_BIN": envBin.path])
        let res1 = await envFirst.execute(args: ["action": .string("status")])
        #expect(res1.payload["installed"]?.boolValue == true)
        #expect(res1.payload["bin_path"]?.stringValue == envBin.path)

        // Falls back to ~/.local/bin/gemini-api when GEMINI_API_BIN unset
        let homeBin = ApiPool(envOverride: ["HOME": root.path])
        let res2 = await homeBin.execute(args: ["action": .string("status")])
        #expect(res2.payload["installed"]?.boolValue == true)
        #expect(res2.payload["bin_path"]?.stringValue == localBin.path)
    }

    // MARK: - Route Tests

    @Test("route enforces desktop for local folder/repo/slot modes and auto-routes text tasks cleanly")
    func routeDualEngineDecisions() async throws {
        let root = try makeTempDir(prefix: "gdd-api-route")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeBin = root.appendingPathComponent("gemini-api")
        try writeExecutableScript("#!/bin/sh\nexit 0\n", to: fakeBin)

        let authedPool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: root,
            envOverride: ["GEMINI_API_KEY": "test-auth-token-123456"]
        )
        let unauthPool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: root,
            envOverride: [:]
        )

        // Local writes MUST always route to desktop, even if engine="api" and authenticated
        for localArgs: [String: JSONValue] in [
            ["action": .string("route"), "engine": .string("api"), "folder": .string("/tmp/workspace")],
            ["action": .string("route"), "engine": .string("api"), "source_repo": .string("/tmp/repo")],
            ["action": .string("route"), "engine": .string("api"), "slot_mode": .string("git")],
            ["action": .string("route"), "engine": .string("auto"), "slot_mode": .string("pack")],
        ] {
            let res = await authedPool.execute(args: localArgs)
            #expect(res.isError == false)
            #expect(res.payload["ok"]?.boolValue == true)
            #expect(res.payload["engine"]?.stringValue == "desktop")
        }

        // Explicit desktop
        let explicitDesktop = await authedPool.execute(args: [
            "action": .string("route"),
            "engine": .string("desktop"),
        ])
        #expect(explicitDesktop.payload["engine"]?.stringValue == "desktop")
        #expect(explicitDesktop.payload["ready"]?.boolValue == true)

        // Explicit api: ready reflects auth
        let explicitApiReady = await authedPool.execute(args: [
            "action": .string("route"),
            "engine": .string("api"),
        ])
        #expect(explicitApiReady.payload["engine"]?.stringValue == "api")
        #expect(explicitApiReady.payload["ready"]?.boolValue == true)

        let explicitApiNotReady = await unauthPool.execute(args: [
            "action": .string("route"),
            "engine": .string("api"),
        ])
        #expect(explicitApiNotReady.payload["engine"]?.stringValue == "api")
        #expect(explicitApiNotReady.payload["ready"]?.boolValue == false)

        // Auto text task: api when authenticated, graceful desktop fallback when unauthenticated
        let autoApi = await authedPool.execute(args: [
            "action": .string("route"),
            "engine": .string("auto"),
        ])
        #expect(autoApi.payload["engine"]?.stringValue == "api")
        #expect(autoApi.payload["ready"]?.boolValue == true)

        let autoFallback = await unauthPool.execute(args: [
            "action": .string("route"),
            "engine": .string("auto"),
        ])
        #expect(autoFallback.payload["engine"]?.stringValue == "desktop")
        #expect(autoFallback.payload["ready"]?.boolValue == true)
        let fallbackReason = (autoFallback.payload["reason"]?.stringValue ?? "").lowercased()
        #expect(fallbackReason.contains("fallback"))

        // Explicit api_authenticated override works without modifying pool env
        let overrideRes = await unauthPool.execute(args: [
            "action": .string("route"),
            "engine": .string("auto"),
            "api_authenticated": .bool(true),
        ])
        #expect(overrideRes.payload["engine"]?.stringValue == "api")

        // Invalid engine rejected
        let badEngine = await authedPool.execute(args: [
            "action": .string("route"),
            "engine": .string("quantum"),
        ])
        #expect(badEngine.isError == true)
    }

    // MARK: - Run Tests

    @Test("run dry_run returns validated command preview without CLI or auth and never emits --usage")
    func runDryRunAndSecurityRedlines() async throws {
        let root = try makeTempDir(prefix: "gdd-api-dryrun")
        defer { try? FileManager.default.removeItem(at: root) }

        let safeFile = root.appendingPathComponent("notes.txt")
        let envExample = root.appendingPathComponent(".env.example")
        let dotEnv = root.appendingPathComponent(".env")
        let symlinkFile = root.appendingPathComponent("link.txt")
        try "hello".write(to: safeFile, atomically: true, encoding: .utf8)
        try "SAMPLE=1".write(to: envExample, atomically: true, encoding: .utf8)
        try "SECRET=1".write(to: dotEnv, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: symlinkFile.path, withDestinationPath: safeFile.path)

        let outFile = root.appendingPathComponent("out/answer.md")
        let pool = ApiPool(
            binaryOverride: "/nonexistent/gemini-api",
            stateDirOverride: root.appendingPathComponent("state"),
            envOverride: [:]
        )

        // Valid dry_run succeeds without binary or auth, and never creates output_file or ledger
        let okDry = await pool.execute(args: [
            "action": .string("run"),
            "command": .string("generate"),
            "prompt": .string("Summarize release notes"),
            "input_files": .array([.string(safeFile.path), .string(envExample.path), .string("files/abc_123")]),
            "output_file": .string(outFile.path),
            "dry_run": .bool(true),
            "task_id": .string("task-dry-1"),
        ])
        #expect(okDry.isError == false)
        #expect(okDry.payload["ok"]?.boolValue == true)
        #expect(okDry.payload["dry_run"]?.boolValue == true)
        #expect(okDry.payload["model"]?.stringValue == "gemini-4-hydrogen")
        let argv = (okDry.payload["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
        #expect(argv.contains("--stream=false"))
        #expect(argv.contains("-o"))
        #expect(argv.contains("json"))
        #expect(argv.contains("--stdin"))
        #expect(!argv.contains("--usage"))
        #expect(!FileManager.default.fileExists(atPath: outFile.path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("state/api_usage.jsonl").path))

        // .env input blocked
        let envRejected = await pool.execute(args: [
            "action": .string("run"),
            "prompt": .string("Read this"),
            "input_files": .array([.string(dotEnv.path)]),
            "dry_run": .bool(true),
        ])
        #expect(envRejected.isError == true)

        // Symlink input blocked
        let symlinkRejected = await pool.execute(args: [
            "action": .string("run"),
            "prompt": .string("Read symlink"),
            "input_files": .array([.string(symlinkFile.path)]),
            "dry_run": .bool(true),
        ])
        #expect(symlinkRejected.isError == true)

        // Forbidden output path blocked
        let badOutput = await pool.execute(args: [
            "action": .string("run"),
            "prompt": .string("Write shell rc"),
            "output_file": .string("~/.zshrc"),
            "dry_run": .bool(true),
        ])
        #expect(badOutput.isError == true)

        // Non-YouTube URL blocked
        let badUrl = await pool.execute(args: [
            "action": .string("run"),
            "prompt": .string("Fetch"),
            "input_files": .array([.string("https://example.com/secret.txt")]),
            "dry_run": .bool(true),
        ])
        #expect(badUrl.isError == true)
    }

    @Test("run executes mock gemini-api, scrubs secrets, writes atomic 0600 output_file, and records redacted usage")
    func runMockExecutionScrubbingAndLedger() async throws {
        let root = try makeTempDir(prefix: "gdd-api-run")
        defer { try? FileManager.default.removeItem(at: root) }

        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let outFile = root.appendingPathComponent("deliverables/report.md")
        let fakeBin = root.appendingPathComponent("fake-gemini-api")

        let fakeGoogleToken = "AIza" + "MockResponseKey123456"
        let fakeBearerToken = "Bearer " + "eyJMockHeader.MockPayload.Sig="
        let envSecret = "custom-env-secret-value-998877"
        let secretPrompt = "TOP_SECRET_PROMPT_DO_NOT_LOG_TO_LEDGER"

        let mockScript = """
        #!/bin/sh
        for arg in "$@"; do
          if [ "$arg" = "--usage" ]; then
            echo '{"error":"broken --usage flag was passed"}' >&2
            exit 2
          fi
        done
        prompt_in=$(cat)
        if [ -z "$prompt_in" ]; then
          echo '{"error":"empty stdin"}' >&2
          exit 2
        fi
        cat <<'EOF'
        {"id":"inter-mock-42","status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"Summary ok; leaked=\(fakeGoogleToken) auth=\(fakeBearerToken) env=\(envSecret)"}]}],"usage":{"total_input_tokens":120,"total_output_tokens":45,"total_thought_tokens":15,"total_tokens":180}}
        EOF
        """
        try writeExecutableScript(mockScript, to: fakeBin)

        let pool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: stateDir,
            envOverride: ["GEMINI_API_KEY": envSecret]
        )

        let res = await pool.execute(args: [
            "action": .string("run"),
            "command": .string("generate"),
            "prompt": .string(secretPrompt),
            "model": .string("gemini-4-hydrogen"),
            "output_file": .string(outFile.path),
            "task_id": .string("task-run-42"),
        ])

        #expect(res.isError == false)
        #expect(res.payload["ok"]?.boolValue == true)
        #expect(res.payload["interaction_id"]?.stringValue == "inter-mock-42")
        #expect(res.payload["usage"]?["input_tokens"]?.intValue == 120)
        #expect(res.payload["usage"]?["output_tokens"]?.intValue == 45)
        #expect(res.payload["usage"]?["total_tokens"]?.intValue == 180)
        #expect(res.payload["saved_to"]?.stringValue == Security.canonicalizePath(outFile.path))

        let text = res.payload["text"]?.stringValue ?? ""
        #expect(text.contains("Summary ok;"))
        #expect(text.contains("[REDACTED]"))
        #expect(!text.contains(fakeGoogleToken))
        #expect(!text.contains("eyJMockHeader"))
        #expect(!text.contains(envSecret))

        // Verify atomic output file content & 0600 permissions
        let written = try String(contentsOf: outFile, encoding: .utf8)
        #expect(written == text)
        #expect(!written.contains(fakeGoogleToken))
        #expect(!written.contains(envSecret))
        var st = Darwin.stat()
        #expect(Darwin.lstat(outFile.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Verify ledger file exists, is 0600, has structured tokens, and stores ZERO prompt/secrets
        let ledgerURL = stateDir.appendingPathComponent("api_usage.jsonl")
        let ledgerRaw = try String(contentsOf: ledgerURL, encoding: .utf8)
        #expect(ledgerRaw.contains("\"task_id\":\"task-run-42\""))
        #expect(ledgerRaw.contains("\"total_tokens\":180"))
        #expect(!ledgerRaw.contains(secretPrompt))
        #expect(!ledgerRaw.contains(fakeGoogleToken))
        #expect(!ledgerRaw.contains(envSecret))
        var lst = Darwin.stat()
        #expect(Darwin.lstat(ledgerURL.path, &lst) == 0)
        #expect((lst.st_mode & 0o777) == 0o600)
    }

    @Test("run surfaces auth_required on exit 3 and scrubs secrets from stderr")
    func runAuthErrorAndStderrScrubbing() async throws {
        let root = try makeTempDir(prefix: "gdd-api-autherr")
        defer { try? FileManager.default.removeItem(at: root) }

        let fakeBin = root.appendingPathComponent("fake-auth-fail")
        let leakedHeader = "x-goog-api-key: super-secret-hdr-999"
        let mockScript = """
        #!/bin/sh
        cat >/dev/null
        echo '{"error_type":"authentication_error","message":"no api key found; \(leakedHeader)"}'
        exit 3
        """
        try writeExecutableScript(mockScript, to: fakeBin)

        let pool = ApiPool(
            binaryOverride: fakeBin.path,
            stateDirOverride: root.appendingPathComponent("state"),
            envOverride: [:]
        )

        let res = await pool.execute(args: [
            "action": .string("run"),
            "prompt": .string("Hello"),
        ])
        #expect(res.isError == true)
        #expect(res.payload["ok"]?.boolValue == false)
        #expect(res.payload["auth_required"]?.boolValue == true)
        #expect(res.payload["error_code"]?.stringValue == "auth_required")
        #expect((res.payload["setup_hint"]?.stringValue ?? "").isEmpty == false)
        let errText = res.payload["error"]?.stringValue ?? ""
        #expect(!errText.contains("super-secret-hdr-999"))
        #expect(errText.contains("[REDACTED]"))
    }

    @Test("run handles all subcommands in dry_run, NDJSON/output responses, invalid JSON, and NUL rejection")
    func runSubcommandsInvalidJsonAndNul() async throws {
        let root = try makeTempDir(prefix: "gdd-api-subcmd")
        defer { try? FileManager.default.removeItem(at: root) }

        let sample = root.appendingPathComponent("clip.txt")
        try "sample".write(to: sample, atomically: true, encoding: .utf8)

        let badJsonBin = root.appendingPathComponent("bad-json-bin")
        try writeExecutableScript("#!/bin/sh\ncat >/dev/null\necho 'not-json'\n", to: badJsonBin)

        let outputKeyBin = root.appendingPathComponent("output-key-bin")
        try writeExecutableScript(
            "#!/bin/sh\ncat >/dev/null\necho '{\"interaction_id\":\"int-7\",\"output\":\"direct output\",\"usage\":{\"input_tokens\":10,\"output_tokens\":20}}'\n",
            to: outputKeyBin
        )

        let pool = ApiPool(binaryOverride: outputKeyBin.path, stateDirOverride: root.appendingPathComponent("state"), envOverride: [:])

        // Verify none of the 5 commands ever emit `--usage`
        for (cmd, extra): (String, [String: JSONValue]) in [
            ("analyze", ["input_files": .array([.string(sample.path)])]),
            ("image", ["prompt": .string("Draw a lantern")]),
            ("deep_research", ["prompt": .string("Research topic")]),
            ("agent", ["prompt": .string("Run check")]),
        ] {
            var req = extra
            req["action"] = .string("run")
            req["command"] = .string(cmd)
            req["dry_run"] = .bool(true)
            let r = await pool.execute(args: req)
            #expect(r.isError == false)
            let argv = (r.payload["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
            #expect(!argv.contains("--usage"))
        }

        // Direct "output" field + auto-summed total_tokens
        let outRes = await pool.execute(args: ["action": .string("run"), "prompt": .string("hi")])
        #expect(outRes.isError == false)
        #expect(outRes.payload["text"]?.stringValue == "direct output")
        #expect(outRes.payload["interaction_id"]?.stringValue == "int-7")
        #expect(outRes.payload["usage"]?["total_tokens"]?.intValue == 30)

        // Invalid JSON never writes output_file
        let badPool = ApiPool(binaryOverride: badJsonBin.path, stateDirOverride: root.appendingPathComponent("state"), envOverride: [:])
        let blockedOut = root.appendingPathComponent("should-not-exist.md")
        let badRes = await badPool.execute(args: [
            "action": .string("run"),
            "prompt": .string("hi"),
            "output_file": .string(blockedOut.path),
        ])
        #expect(badRes.isError == true)
        #expect(badRes.payload["error_code"]?.stringValue == "invalid_json")
        #expect(!FileManager.default.fileExists(atPath: blockedOut.path))

        // NUL byte rejected
        let nulRes = await pool.execute(args: ["action": .string("run"), "prompt": .string("bad\0prompt")])
        #expect(nulRes.isError == true)
    }

    // MARK: - Usage Ledger Tests

    @Test("usage aggregates totals, by-model stats, days filtering, and recent slicing")
    func usageLedgerFilteringAndAggregation() async throws {
        let stateDir = try makeTempDir(prefix: "gdd-api-usage")
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let pool = ApiPool(stateDirOverride: stateDir, envOverride: [:])

        // Empty ledger returns clean zeros
        let emptyRes = await pool.execute(args: ["action": .string("usage")])
        #expect(emptyRes.isError == false)
        #expect(emptyRes.payload["ok"]?.boolValue == true)
        #expect(emptyRes.payload["total_calls"]?.intValue == 0)
        #expect(emptyRes.payload["total_tokens"]?.intValue == 0)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let now = Date()
        let oldTs = iso.string(from: now.addingTimeInterval(-15 * 86_400))
        let recentTs1 = iso.string(from: now.addingTimeInterval(-3600))
        let recentTs2 = iso.string(from: now.addingTimeInterval(-1800))
        let recentTs3 = iso.string(from: now.addingTimeInterval(-60))

        let lines = [
            "{\"timestamp\":\"\(oldTs)\",\"task_id\":\"old-1\",\"command\":\"generate\",\"model\":\"gemini-4-hydrogen\",\"ok\":true,\"elapsed_ms\":400,\"input_tokens\":100,\"output_tokens\":50,\"thought_tokens\":0,\"total_tokens\":150}",
            "not-valid-json-line-ignored",
            "{\"timestamp\":\"\(recentTs1)\",\"task_id\":\"rec-1\",\"command\":\"generate\",\"model\":\"gemini-4-hydrogen\",\"ok\":true,\"elapsed_ms\":300,\"input_tokens\":200,\"output_tokens\":100,\"thought_tokens\":0,\"total_tokens\":300}",
            "{\"timestamp\":\"\(recentTs2)\",\"task_id\":\"rec-2\",\"command\":\"analyze\",\"model\":\"gemini-pro-latest\",\"ok\":true,\"elapsed_ms\":600,\"input_tokens\":500,\"output_tokens\":250,\"thought_tokens\":50,\"total_tokens\":800}",
            "{\"timestamp\":\"\(recentTs3)\",\"task_id\":\"rec-3\",\"command\":\"generate\",\"model\":\"gemini-4-hydrogen\",\"ok\":false,\"elapsed_ms\":150,\"input_tokens\":0,\"output_tokens\":0,\"thought_tokens\":0,\"total_tokens\":0,\"error_code\":\"timeout\"}",
        ].joined(separator: "\n") + "\n"

        let ledgerURL = stateDir.appendingPathComponent("api_usage.jsonl")
        try lines.write(to: ledgerURL, atomically: true, encoding: .utf8)

        // days=7 excludes old-1 (15 days ago), keeps 3 recent rows, recent=2 slices last 2 newest-first
        let res7 = await pool.execute(args: [
            "action": .string("usage"),
            "days": .int(7),
            "recent": .int(2),
        ])
        #expect(res7.isError == false)
        #expect(res7.payload["ok"]?.boolValue == true)
        #expect(res7.payload["total_calls"]?.intValue == 3)
        #expect(res7.payload["success_calls"]?.intValue == 2)
        #expect(res7.payload["failed_calls"]?.intValue == 1)
        #expect(res7.payload["input_tokens"]?.intValue == 700)
        #expect(res7.payload["output_tokens"]?.intValue == 350)
        #expect(res7.payload["total_tokens"]?.intValue == 1100)
        #expect(res7.payload["by_model"]?["gemini-4-hydrogen"]?["calls"]?.intValue == 2)
        #expect(res7.payload["by_model"]?["gemini-4-hydrogen"]?["failed"]?.intValue == 1)
        #expect(res7.payload["by_model"]?["gemini-pro-latest"]?["total_tokens"]?.intValue == 800)
        #expect(res7.payload["by_error_code"]?["timeout"]?.intValue == 1)

        let recentArr = res7.payload["recent"]?.arrayValue ?? []
        #expect(recentArr.count == 2)
        #expect(recentArr[0]["task_id"]?.stringValue == "rec-3")
        #expect(recentArr[1]["task_id"]?.stringValue == "rec-2")

        // days=0 includes all 4 valid rows
        let resAll = await pool.execute(args: [
            "action": .string("usage"),
            "days": .int(0),
            "recent": .int(10),
        ])
        #expect(resAll.payload["total_calls"]?.intValue == 4)
        #expect(resAll.payload["success_calls"]?.intValue == 3)
        #expect(resAll.payload["total_tokens"]?.intValue == 1250)
    }
}
