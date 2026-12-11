import Foundation
import Testing
@testable import GDDCore

@Suite("RouteCompiler, Anti-Downgrade, Desktop-First Quota & VerifyGate")
struct RouteAndVerifyTests {
    @Test("CommandParser detects @g/@g2, bracket overrides, and extractHumanBracketOverride flags")
    func commandParserAndHumanBracketExtraction() throws {
        let p1 = try CommandParser.parse("@g[hydrogen low] 快速回答一下")
        #expect(p1.bracketModel == "hydrogen")
        #expect(p1.bracketLevel == "low")
        #expect(p1.fromBracketOverride == true)
        #expect(p1.cleanedPrompt == "快速回答一下")

        let b1 = CommandParser.extractHumanBracketOverride(from: "@g[hydrogen low] test")
        #expect(b1.allowDowngrade == true)
        #expect(b1.model == "hydrogen")
        #expect(b1.level == "low")

        // `@g[neon high] review staged` preserves subcommand and diffSpec.
        let pSub = try CommandParser.parse("@g[neon high] review staged 检查边界")
        #expect(pSub.bracketModel == "neon")
        #expect(pSub.bracketLevel == "high")
        #expect(pSub.explicitIntent == .review)
        #expect(pSub.diffSpec == "staged")
        #expect(pSub.cleanedPrompt == "检查边界")

        let b2 = CommandParser.extractHumanBracketOverride(from: "@g 帮我设计一个新版页面原型")
        #expect(b2.allowDowngrade == false)
        #expect(b2.model == nil)
        #expect(b2.level == nil)

        // v4.1 6-slot upgrade: power profile concurrency is 6, and compare supports up to 12 items.
        #expect(RoutingProfile.power.defaultConcurrency == 6)
        #expect(RoutingProfile.balanced.defaultConcurrency == 2)
        let cmp12 = (1...12).map { "Option \($0)" }.joined(separator: " vs ")
        let parsed12 = try CommandParser.parse("@g compare \(cmp12)")
        #expect(parsed12.compareTasks?.count == 12)
        let cmp13 = (1...13).map { "Option \($0)" }.joined(separator: " vs ")
        #expect(throws: CommandParseError.tooManyCompareTasks(13)) {
            _ = try CommandParser.parse("@g compare \(cmp13)")
        }
    }

    @Test("RouteCompiler recognizes product/design build cues, auto-escalates >16KB to slot, and enforces Task level=nil")
    func routeCompilerProductCuesAndAutoSlotEscalation() throws {
        // 1. Product/design cue "交互原型" -> build -> packSlot, mode = .task, level = nil!
        let protoPlan = try RouteCompiler.compile(
            prompt: "帮我做一个可点击的新版后台交互原型单页",
            profile: .power
        )
        #expect(protoPlan.resolvedIntent == .build)
        #expect(protoPlan.tracks.count == 1)
        #expect(protoPlan.tracks[0].strategy == .slotPack)
        #expect(protoPlan.tracks[0].mode == .task)
        #expect(protoPlan.tracks[0].model == "carbon")
        #expect(protoPlan.tracks[0].level == nil)

        // 2. >16KB repo context on review auto-escalates to File Bus slot AND keeps 2-track parallel fan-out (v4.1)!
        let bigRepoPlan = try RouteCompiler.compile(
            prompt: "全面盲审整个仓库的架构与安全边界",
            requestedIntent: .review,
            profile: .power,
            repoDir: "/tmp/example-repo",
            estimatedContextBytes: 64_000,
            hasIdleSlot: true,
            idleSlotCount: 4,
            isGitRepoDir: true
        )
        #expect(bigRepoPlan.escalatedToSlot == true)
        #expect(bigRepoPlan.tracks.count == 2)
        #expect(bigRepoPlan.tracks.map(\.model) == ["carbon", "neon"])
        #expect(bigRepoPlan.tracks.allSatisfy { $0.strategy.usesSlot })
        #expect(bigRepoPlan.tracks.allSatisfy { $0.mode == .task && $0.level == nil })

        // 2b. Slot-mode brainstorm respects idleSlotCount cap (e.g. 2 idle slots -> 2 tracks, never over-commits).
        let bigBrainstormCap = try RouteCompiler.compile(
            prompt: "头脑风暴三套产品改版方案",
            requestedIntent: .brainstorm,
            profile: .power,
            slotMode: "pack",
            hasIdleSlot: true,
            idleSlotCount: 2
        )
        #expect(bigBrainstormCap.tracks.count == 2)
        #expect(bigBrainstormCap.tracks.allSatisfy { $0.strategy == .slotPack && $0.mode == .task && $0.level == nil })

        // Explicit `slot_mode: "none"` suppresses auto-slot escalation.
        let noSlotPlan = try RouteCompiler.compile(
            prompt: "重构路由层",
            requestedIntent: .build,
            profile: .power,
            slotMode: "none"
        )
        #expect(noSlotPlan.tracks[0].strategy == .ask)
        #expect(noSlotPlan.tracks[0].mode == .ask)

        // 3. Explicit level in Task mode is always stripped cleanly with skip note.
        let taskWithLevel = try RouteCompiler.compile(
            prompt: "重构路由层",
            requestedIntent: .build,
            profile: .power,
            explicitMode: .task,
            explicitLevel: "high"
        )
        #expect(taskWithLevel.tracks[0].level == nil)
        #expect((taskWithLevel.tracks[0].note ?? "").contains("skipped"))
    }

    @Test("Zero-trust anti-downgrade guard blocks unauthorized Hydrogen/low under power profile but honors human brackets")
    func zeroTrustAntiDowngradeGuard() throws {
        // 1. Unauthorized model="hydrogen" + level="low" without human bracket or turn_intent -> BLOCKED & upgraded!
        let blocked = try RouteCompiler.compile(
            prompt: "深度分析整个架构优化方向",
            requestedIntent: .deep,
            profile: .power,
            explicitModel: "hydrogen",
            explicitLevel: "low",
            fromBracketOverride: false,
            humanTurnIntent: nil
        )
        #expect(blocked.tracks[0].downgradeBlocked == true)
        #expect(blocked.tracks[0].model != "hydrogen")
        #expect(blocked.tracks[0].level != "low")

        // 2. Explicit human `@g[hydrogen low]` (fromBracketOverride: true) -> HONORED!
        let allowedBracket = try RouteCompiler.compile(
            prompt: "简短翻译",
            requestedIntent: .quick,
            profile: .power,
            explicitModel: "hydrogen",
            explicitLevel: "low",
            fromBracketOverride: true,
            humanTurnIntent: nil
        )
        #expect(allowedBracket.tracks[0].downgradeBlocked == false)
        #expect(allowedBracket.tracks[0].model == "hydrogen")
        #expect(allowedBracket.tracks[0].level == "low")

        // 3. PreInvocation hook recorded TurnIntentRecord(allowDowngrade: true) -> HONORED!
        let now = Date().timeIntervalSince1970
        let humanIntent = TurnIntentRecord(
            conversationId: "c1",
            allowDowngrade: true,
            explicitModel: "hydrogen",
            explicitLevel: "low",
            updatedAt: now,
            expiresAt: now + 600
        )
        let allowedHook = try RouteCompiler.compile(
            prompt: "简短翻译",
            requestedIntent: .quick,
            profile: .power,
            explicitModel: "hydrogen",
            explicitLevel: "low",
            fromBracketOverride: false,
            humanTurnIntent: humanIntent
        )
        #expect(allowedHook.tracks[0].downgradeBlocked == false)
        #expect(allowedHook.tracks[0].model == "hydrogen")
        #expect(allowedHook.tracks[0].level == "low")

        // 4. Self-prefixed `fromBracketOverride: true` must not bypass ledger `humanTurnIntent(allowDowngrade: false)`.
        let denyIntent = TurnIntentRecord(
            conversationId: "c-deny", allowDowngrade: false, explicitModel: nil, explicitLevel: nil, updatedAt: now, expiresAt: now + 600
        )
        let bypassAttempt = try RouteCompiler.compile(
            prompt: "深度分析架构",
            requestedIntent: .deep,
            profile: .balanced,
            explicitModel: "hydrogen",
            explicitLevel: "low",
            fromBracketOverride: true,
            humanTurnIntent: denyIntent
        )
        #expect(bypassAttempt.tracks[0].downgradeBlocked == true)
        #expect(bypassAttempt.tracks[0].model == "neon")
        #expect(bypassAttempt.tracks[0].level == "high")
    }

    @Test("Desktop-first quota policy keeps pure-text Ask on Gemini.app and routes explicit API / media to ApiMediaClient")
    func desktopFirstQuotaPolicy() throws {
        let plan = try RouteCompiler.compile(
            prompt: "头脑风暴三套产品改版方案",
            requestedIntent: .brainstorm,
            profile: .power,
            quotaPolicy: .desktopFirst,
            engine: "auto"
        )
        #expect(plan.tracks.count == 3)
        #expect(plan.tracks.allSatisfy { $0.strategy == .ask })
        #expect(plan.tracks.map(\.model) == ["carbon", "neon", "carbon"])
        #expect(plan.tracks.allSatisfy { $0.level == "high" })

        // Explicit engine="api" routes to API media strategy.
        let apiPlan = try RouteCompiler.compile(
            prompt: "Generate image banner",
            profile: .power,
            engine: "api"
        )
        #expect(apiPlan.tracks[0].strategy == .apiMedia)
    }

    @Test("VerifyGate enforces closed-set profiles, rejects arbitrary shell_command/detect_py, and validates HTML")
    func verifyGateClosedSetAndHtmlCheck() async throws {
        #expect(try VerifyProfile.parse(.string("test")) == .test)
        #expect(try VerifyProfile.parse(.string("code_test")) == .test)
        #expect(try VerifyProfile.parse(.string("html_check")) == .htmlCheck)
        #expect(try VerifyProfile.parse(nil) == .none)
        #expect(throws: SecurityError.self) { _ = try VerifyProfile.parse(.string("ai_tone")) }

        // Security invariant: reject arbitrary shell commands / custom executable paths.
        for badKey in ["shell_command", "command", "cmd", "detect_py", "bin_path"] {
            #expect(throws: SecurityError.self) {
                _ = try VerifyProfile.parse(.object([
                    "profile": .string("test"),
                    badKey: .string("/bin/sh -c 'id'"),
                ]))
            }
        }

        // Built-in pure-Swift htmlCheck catches bare file:// links & unclosed tags.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-htmlcheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let badHtml = dir.appendingPathComponent("bad.html")
        try #"<!doctype html><html><body><a href="file:///etc/passwd">x</a><script>console.log(1)</body></html>"#.write(to: badHtml, atomically: true, encoding: .utf8)
        let badOutcome = await VerifyGate.run(profile: .htmlCheck, workDir: dir.path)
        #expect(badOutcome.passed == false)
        let issueText = badOutcome.issues.joined(separator: " ")
        #expect(issueText.contains("file://") || issueText.contains("Unbalanced"))

        try FileManager.default.removeItem(at: badHtml)
        let goodHtml = dir.appendingPathComponent("good.html")
        try #"<!doctype html><html><head><style>body{color:#fff}</style></head><body><h1>Hello</h1><script>console.log(1)</script></body></html>"#.write(to: goodHtml, atomically: true, encoding: .utf8)
        let goodOutcome = await VerifyGate.run(profile: .htmlCheck, workDir: dir.path)
        #expect(goodOutcome.passed == true)

        // Diff flag injection defense
        #expect(throws: SecurityError.self) { _ = try Security.validateDiffSpec("--output=/tmp/pwn") }
        #expect(throws: SecurityError.self) { _ = try Security.validateDiffSpec("--no-index") }
        #expect(try Security.validateDiffSpec("HEAD~1..HEAD") == "HEAD~1..HEAD")
        #expect(try Security.validateDiffSpec("staged") == "staged")

        // VerifyGate refuses auto-exec when slot modified build manifest and strips secret env vars.
        let manifestBlocked = await VerifyGate.run(profile: .test, workDir: dir.path, changedFiles: ["src/a.ts", "package.json"])
        #expect(manifestBlocked.passed == false)
        #expect(manifestBlocked.nonReworkable == true)
        let cleanEnv = VerifyGate.sanitizedHostEnvironment(from: [
            "PATH": "/usr/bin:/bin",
            "GEMINI_API_KEY": "secret-1",
            "OPENAI_API_KEY": "secret-2",
            "AWS_SECRET_ACCESS_KEY": "secret-3",
        ])
        #expect(cleanEnv["GEMINI_API_KEY"] == nil)
        #expect(cleanEnv["OPENAI_API_KEY"] == nil)
        #expect(cleanEnv["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(cleanEnv["PATH"] == "/usr/bin:/bin")

        // Explicit `html_check` fails when no HTML file exists, while prose mentioning `file://` does not false-fail.
        let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-nohtml-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let missingHtmlOutcome = await VerifyGate.run(profile: .htmlCheck, workDir: emptyDir.path)
        #expect(missingHtmlOutcome.passed == false)
        #expect(missingHtmlOutcome.nonReworkable == false)
        let proseFileProtoIssues = VerifyGate.validateHTML("<!doctype html><html><body><p>禁止使用 file:// 链接</p></body></html>", label: "doc.html")
        #expect(proseFileProtoIssues.isEmpty)

        // Single-source-of-truth: composite heavy prompt classified as `.deep` (never `.quick`).
        let ssotIntent = RouteCompiler.classifyIntent(prompt: "帮我整体优化一下全局规则，先出一个方案分析一下怎么提速。")
        #expect(ssotIntent == .deep)

        // VerifyGate detectSafeCommand: package.json takes priority over tests/ folder, and SwiftPM uses --disable-sandbox.
        let mixedNodeDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-mixed-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: mixedNodeDir.appendingPathComponent("tests", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mixedNodeDir) }
        try #"{"scripts":{"test":"vitest"}}"#.write(to: mixedNodeDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        #expect(VerifyGate.detectSafeCommand(in: mixedNodeDir, buildOnly: false) == ["npm", "test"])

        let swiftDir = FileManager.default.temporaryDirectory.appendingPathComponent("gdd-swift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: swiftDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: swiftDir) }
        try "// swift-tools-version: 6.0\n".write(to: swiftDir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        #expect(VerifyGate.detectSafeCommand(in: swiftDir, buildOnly: false) == ["swift", "test", "--disable-sandbox"])
        #expect(VerifyGate.detectSafeCommand(in: swiftDir, buildOnly: true) == ["swift", "build", "--disable-sandbox"])
    }

    @Test("M3 Round-1 Pack 2: Tools.definitions strict schema (<7500B), unknown model/level PresetError, bracket priority & @g[high]/@g[carbon] anti-downgrade, ApiMediaClient agent argv, and multi-monitor cursor clamp")
    func m3Pack2SchemaPresetBracketAgentAndStageClampRegressions() async throws {
        // 1. [Carbon P0-1] Strict MCP JSON Schema validation (`items`, `anyOf`, API media params, `wait_seconds` max 1800, < 7,500 bytes):
        let encodedDefs = try JSONEncoder().encode(Tools.definitions)
        #expect(encodedDefs.count < 7_500)
        let defsByName = Dictionary(uniqueKeysWithValues: Tools.definitions.map { ($0.name, $0.inputSchema["properties"]?.objectValue ?? [:]) })
        let dispatchProps = try #require(defsByName["dispatch"])
        let continueProps = try #require(defsByName["continue"])

        for arrayProp in [dispatchProps["tasks"], dispatchProps["files"], continueProps["files"]] {
            let itemsAnyOf = try #require(arrayProp?["items"]?["anyOf"]?.arrayValue)
            #expect(itemsAnyOf.compactMap { $0["type"]?.stringValue } == ["string", "object"])
        }
        for diffProp in [dispatchProps["diff"], continueProps["diff"]] {
            let diffAnyOf = try #require(diffProp?["anyOf"]?.arrayValue)
            #expect(diffAnyOf.compactMap { $0["type"]?.stringValue } == ["string", "boolean"])
        }
        #expect(dispatchProps["command"]?["enum"]?.arrayValue?.compactMap(\.stringValue) == ["generate", "analyze", "image", "deep_research", "agent"])
        #expect(dispatchProps["input_files"]?["items"]?["type"]?.stringValue == "string")
        #expect(dispatchProps["system"]?["type"]?.stringValue == "string")
        #expect(dispatchProps["dry_run"]?["type"]?.stringValue == "boolean")
        #expect(dispatchProps["keep_history"] == nil)
        #expect(dispatchProps["wait_seconds"]?["maximum"]?.intValue == 1_800)
        #expect(continueProps["wait_seconds"]?["maximum"]?.intValue == 1_800)

        // 2. [Carbon P1-3] Unknown desktop model/level throws `PresetError.unknownModel` / `PresetError.unknownLevel`:
        #expect(throws: PresetError.unknownModel("gpt-99")) {
            _ = try RouteCompiler.compile(prompt: "Quick check", requestedIntent: .quick, explicitModel: "gpt-99")
        }
        #expect(throws: PresetError.unknownLevel("ultra")) {
            _ = try RouteCompiler.compile(prompt: "Quick check", requestedIntent: .quick, explicitLevel: "ultra")
        }
        // Discovered desktop model in non-empty `availableModels` and custom model on `.apiMedia` remain permitted:
        let customDesktop = try RouteCompiler.compile(prompt: "Quick check", requestedIntent: .quick, explicitModel: "experimental-pro", availableModels: ["experimental-pro", "carbon"])
        #expect(customDesktop.tracks[0].model == "experimental-pro")
        let customApi = try RouteCompiler.compile(prompt: "Generate poster", engine: "api", explicitModel: "imagen-custom-v9", apiCommand: "image")
        #expect(customApi.tracks[0].strategy == .apiMedia)

        // 3. [Carbon P1-3] `@g[high]` and `@g[carbon]` NEVER grant downgrade permission to outer `hydrogen` / `low` args:
        let highBracketNoModelDowngrade = try RouteCompiler.compile(
            prompt: "深度分析架构演进",
            requestedIntent: .deep,
            profile: .power,
            explicitModel: "hydrogen",
            explicitLevel: "high",
            fromBracketOverride: true,
            bracketModel: nil,
            bracketLevel: "high"
        )
        #expect(highBracketNoModelDowngrade.tracks[0].downgradeBlocked == true)
        #expect(highBracketNoModelDowngrade.tracks[0].model == "neon")
        #expect(highBracketNoModelDowngrade.tracks[0].level == "high")

        let carbonBracketNoLevelDowngrade = try RouteCompiler.compile(
            prompt: "深度分析架构演进",
            requestedIntent: .deep,
            profile: .power,
            explicitModel: "carbon",
            explicitLevel: "low",
            fromBracketOverride: true,
            bracketModel: "carbon",
            bracketLevel: nil
        )
        #expect(carbonBracketNoLevelDowngrade.tracks[0].downgradeBlocked == true)
        #expect(carbonBracketNoLevelDowngrade.tracks[0].model == "carbon")
        #expect(carbonBracketNoLevelDowngrade.tracks[0].level == "high")

        // 4. [Carbon P1-5] `ApiMediaClient.run` handles `"agent"` identically to `"deep_research"` with `defaultDeepResearchAgent`:
        let api = ApiMediaClient()
        let agentDry = await api.run(command: "agent", prompt: "Survey Swift 6 actors", dryRun: true)
        #expect(agentDry.isError == false)
        #expect(agentDry.payload["model"]?.stringValue == ApiMediaClient.defaultDeepResearchAgent)
        let argv = (agentDry.payload["argv"]?.arrayValue ?? []).compactMap(\.stringValue)
        #expect(Array(argv.dropFirst()) == [
            "agent", "run", "--no-interactive", "-o", "json",
            "--agent", ApiMediaClient.defaultDeepResearchAgent,
            "--background", "--", "Survey Swift 6 actors",
        ])

        // 4B. [v5.4 Wave A] ApiMediaClient blocks leading-hyphen / whitespace model injection and scrubs child environment:
        for badModel in ["-m", "--evil-flag", "gemini\n--inject", "gemini bad"] {
            let rej = await api.run(command: "generate", prompt: "hi", model: badModel, dryRun: true)
            #expect(rej.isError == true)
            #expect(rej.payload["error_code"]?.stringValue == "validation_error")
        }
        let filteredEnv = ApiMediaClient.sanitizedEnvironment(from: [
            "PATH": "/usr/bin:/bin",
            "HOME": "/tmp/fakehome",
            "GEMINI_API_KEY": "test-api-key",
            "HTTPS_PROXY": "http://127.0.0.1:7890",
            "AWS_SECRET_ACCESS_KEY": "must-not-leak",
            "GITHUB_TOKEN": "ghp_must_not_leak",
            "SSH_AUTH_SOCK": "/tmp/ssh-agent.sock",
        ])
        #expect(filteredEnv["GEMINI_API_KEY"] == "test-api-key")
        #expect(filteredEnv["HTTPS_PROXY"] == "http://127.0.0.1:7890")
        #expect(filteredEnv["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(filteredEnv["GITHUB_TOKEN"] == nil)
        #expect(filteredEnv["SSH_AUTH_SOCK"] == nil)

        // 5. [Pack2 P2] `StageTopologyPlanner.clampCursorOutOfVirtualStage` clamps to nearest secondary monitor instead of warping to main:
        let mainRect = StageRect(x: 0, y: 0, width: 1920, height: 1080)
        let secondaryRect = StageRect(x: 1920, y: 0, width: 2560, height: 1440)
        let stageRect = StageRect(x: 4480, y: 1440, width: 1600, height: 1024)
        let clamped = StageTopologyPlanner.clampCursorOutOfVirtualStage(
            cursor: StagePoint(x: 4484, y: 1445),
            stageFrame: stageRect,
            mainFrame: mainRect,
            otherPhysicalFrames: [secondaryRect]
        )
        #expect(clamped == StagePoint(x: 4479, y: 1439))
    }
}
