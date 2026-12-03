import Foundation
import Testing
@testable import GDDCore

@Suite("SmartRouter and ProfileStore")
struct SmartRouterTests {
    private static let fullModels = ["auto", "hydrogen", "neon", "carbon"]
    private static let fullLevels: [String: [String]] = [
        "auto": [],
        "hydrogen": ["low", "medium", "high"],
        "neon": ["low", "medium", "high"],
        "carbon": ["low", "medium", "high"],
    ]

    private func makeTempStateDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gdd-smartrouter-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - (a) ProfileStore

    @Test("ProfileStore defaults to .balanced, saves atomically with 0600, handles corrupt JSON, and honors GDD_PROFILE")
    func profileStorePersistenceAndEnvOverride() throws {
        let stateDir = try makeTempStateDir()
        defer { try? FileManager.default.removeItem(at: stateDir) }

        // Missing file -> graceful .balanced default
        #expect(ProfileStore.load(stateDir: stateDir, environment: [:]) == .balanced)

        // Save .power and verify atomic 0600 permissions + reload
        try ProfileStore.save(.power, stateDir: stateDir)
        let profileURL = ProfileStore.profileFileURL(stateDir: stateDir)
        #expect(FileManager.default.fileExists(atPath: profileURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: profileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((perms & 0o777) == 0o600)
        #expect(ProfileStore.load(stateDir: stateDir, environment: [:]) == .power)

        // Env override takes precedence without mutating disk state
        #expect(ProfileStore.load(stateDir: stateDir, environment: ["GDD_PROFILE": "fast"]) == .fast)
        #expect(ProfileStore.load(stateDir: stateDir, environment: ["GDD_PROFILE": "  BALANCED \n"]) == .balanced)
        #expect(ProfileStore.load(stateDir: stateDir, environment: [:]) == .power)

        // Invalid GDD_PROFILE gracefully falls through to persisted file
        #expect(ProfileStore.load(stateDir: stateDir, environment: ["GDD_PROFILE": "turbo-invalid"]) == .power)

        // Corrupt JSON gracefully falls back to .balanced
        try Data("{corrupt json".utf8).write(to: profileURL)
        #expect(ProfileStore.load(stateDir: stateDir, environment: [:]) == .balanced)

        // Invalid profile enum value in valid JSON falls back to .balanced
        try Data(#"{"profile":"unknown"}"#.utf8).write(to: profileURL)
        #expect(ProfileStore.load(stateDir: stateDir, environment: [:]) == .balanced)

        // Concurrency & desktop model defaults per profile
        #expect(ProfileStore.defaultConcurrency(for: .balanced) == 2)
        #expect(ProfileStore.defaultConcurrency(for: .power) == 3)
        #expect(ProfileStore.defaultConcurrency(for: .fast) == 2)
        #expect(ProfileStore.defaultDesktopModel(for: .balanced) == "carbon")
        #expect(ProfileStore.defaultDesktopModel(for: .power) == "carbon")
        #expect(ProfileStore.defaultDesktopModel(for: .fast) == "hydrogen")
    }

    // MARK: - (b) Bilingual classifyIntent

    @Test("classifyIntent handles all 5 concrete intents in Chinese and English plus structural flags")
    func bilingualClassifyIntent() {
        // Structural overrides
        #expect(SmartRouter.classifyIntent(prompt: "看看这个", hasFolder: true) == .build)
        #expect(SmartRouter.classifyIntent(prompt: "check this", hasSourceRepo: true) == .build)
        #expect(SmartRouter.classifyIntent(prompt: "看看改动", hasDiff: true) == .review)

        // .build (ZH + EN)
        #expect(SmartRouter.classifyIntent(prompt: "帮我改代码，把重试逻辑补上") == .build)
        #expect(SmartRouter.classifyIntent(prompt: "帮我开发一个本地静态网页") == .build)
        #expect(SmartRouter.classifyIntent(prompt: "Implement a token bucket rate limiter in Swift") == .build)
        #expect(SmartRouter.classifyIntent(prompt: "Build a static landing page for the release") == .build)
        #expect(SmartRouter.classifyIntent(prompt: "Do a code-edit to fix the crash") == .build)

        // .review (ZH + EN)
        #expect(SmartRouter.classifyIntent(prompt: "帮我挑刺审查一下这段代码的漏洞") == .review)
        #expect(SmartRouter.classifyIntent(prompt: "请评审这个接口方案") == .review)
        #expect(SmartRouter.classifyIntent(prompt: "Review this pull request for regressions") == .review)
        #expect(SmartRouter.classifyIntent(prompt: "Audit the auth flow for security vulnerabilities") == .review)

        // .brainstorm (ZH + EN)
        #expect(SmartRouter.classifyIntent(prompt: "给我多方案对比一下 Redis 和 SQLite 选型") == .brainstorm)
        #expect(SmartRouter.classifyIntent(prompt: "这个产品改版有哪些思路和几个方向？") == .brainstorm)
        #expect(SmartRouter.classifyIntent(prompt: "Brainstorm three architecture alternatives for sync") == .brainstorm)
        #expect(SmartRouter.classifyIntent(prompt: "Compare actor isolation vs lock-based state") == .brainstorm)

        // .deep (ZH + EN + >600 chars)
        #expect(SmartRouter.classifyIntent(prompt: "请写一篇关于本地 Agent 路由架构的深度分析报告") == .deep)
        #expect(SmartRouter.classifyIntent(prompt: "做一份今年行业调研长文") == .deep)
        #expect(SmartRouter.classifyIntent(prompt: "Write a deep research essay on consensus algorithms") == .deep)
        let longPrompt = String(repeating: "Swift concurrency details. ", count: 30)
        #expect(longPrompt.count > 600)
        #expect(SmartRouter.classifyIntent(prompt: longPrompt) == .deep)
        let mediumWithFiles = String(repeating: "Inspect attached spec. ", count: 16)
        #expect(mediumWithFiles.count > 300 && mediumWithFiles.count < 600)
        #expect(SmartRouter.classifyIntent(prompt: mediumWithFiles, hasFiles: true) == .deep)

        // .quick (ZH + EN + word-boundary guard against false positives like "preview")
        #expect(SmartRouter.classifyIntent(prompt: "Swift 里 actor 和 class 的主要区别是什么？") == .quick)
        #expect(SmartRouter.classifyIntent(prompt: "What is a mutex?") == .quick)
        #expect(SmartRouter.classifyIntent(prompt: "How do I open a preview in Safari?") == .quick)

        // Cross-cue disambiguation
        #expect(SmartRouter.classifyIntent(prompt: "帮我审查这个网页有没有漏洞，顺便挑刺") == .review)
        #expect(SmartRouter.classifyIntent(prompt: "对比几个网页开发方案，给几个方向做选型") == .brainstorm)
        #expect(SmartRouter.classifyIntent(prompt: "帮我改代码修复这个安全漏洞") == .build)
    }

    // MARK: - (c) Strict Task Mode Boundary

    @Test("Task mode ALWAYS forces level == nil and attaches clean skip note without throwing")
    func strictTaskModeBoundary() throws {
        // 1. hasFolder + power profile + explicit strict high level -> level == nil, NO error, clear note
        let folderPlan = try SmartRouter.resolvePlan(
            prompt: "重构设置页面并运行测试",
            requestedIntent: .deep,
            profile: .power,
            explicitLevel: "high",
            strictLevel: true,
            hasFolder: true,
            availableModels: Self.fullModels,
            availableLevelsByModel: ["carbon": ["low"], "neon": ["low"]]
        )
        #expect(folderPlan.mode == .task)
        #expect(folderPlan.tracks.count == 1)
        #expect(folderPlan.tracks[0].level == nil)
        #expect(folderPlan.tracks[0].keepHistory == true)
        #expect(folderPlan.tracks[0].usesSlot == false)
        #expect(folderPlan.tracks[0].note == "Task mode selects model only; thinking level 'high' skipped")

        // 2. explicitMode == .task + alias level "hi" + strictLevel == true -> level == nil, normalized note
        let explicitTaskPlan = try SmartRouter.resolvePlan(
            prompt: "Analyze project structure",
            requestedIntent: .quick,
            profile: .power,
            explicitMode: .task,
            explicitLevel: "hi",
            strictLevel: true,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(explicitTaskPlan.mode == .task)
        #expect(explicitTaskPlan.tracks[0].level == nil)
        #expect(explicitTaskPlan.tracks[0].note == "Task mode selects model only; thinking level 'high' skipped")

        // 3. Slot-backed .build + explicit level -> level == nil + usesSlot == true + clean note
        let buildPlan = try SmartRouter.resolvePlan(
            prompt: "Build a responsive portfolio page",
            requestedIntent: .build,
            profile: .balanced,
            explicitLevel: "medium",
            strictLevel: true,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(buildPlan.mode == .task)
        #expect(buildPlan.usesSlot == true)
        #expect(buildPlan.tracks[0].model == "carbon")
        #expect(buildPlan.tracks[0].level == nil)
        #expect(buildPlan.tracks[0].note == "Task mode selects model only; thinking level 'medium' skipped")

        // 4. Task mode WITHOUT explicit level -> level == nil and NO spurious skip note
        let silentTaskPlan = try SmartRouter.resolvePlan(
            prompt: "Implement dark mode",
            requestedIntent: .deep,
            profile: .power,
            hasFolder: true,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(silentTaskPlan.mode == .task)
        #expect(silentTaskPlan.tracks[0].level == nil)
        #expect(silentTaskPlan.tracks[0].note == nil)
    }

    // MARK: - (d) Dynamic Local-Model & Level Adaptation

    @Test("Dynamic fallback adapts smoothly to limited or unfamiliar local availableModels without crashing")
    func dynamicModelAndLevelFallbacks() throws {
        // carbon -> neon -> auto -> firstAvailable (on ["auto", "hydrogen"], carbon -> auto, level -> nil)
        let limitedReview = try SmartRouter.resolvePlan(
            prompt: "Audit this module",
            requestedIntent: .review,
            profile: .balanced,
            parallel: false,
            availableModels: ["auto", "hydrogen"],
            availableLevelsByModel: ["auto": [], "hydrogen": ["low", "medium"]]
        )
        #expect(limitedReview.mode == .ask)
        #expect(limitedReview.tracks.count == 1)
        #expect(limitedReview.tracks[0].model == "auto")
        #expect(limitedReview.tracks[0].level == nil)
        #expect(limitedReview.tracks[0].note == "carbon unavailable → auto")

        // neon -> carbon when carbon is present
        let neonToCarbon = try SmartRouter.resolvePlan(
            prompt: "Write a deep research report",
            requestedIntent: .deep,
            profile: .balanced,
            availableModels: ["hydrogen", "carbon"],
            availableLevelsByModel: ["hydrogen": ["low"], "carbon": ["low", "medium"]]
        )
        #expect(neonToCarbon.tracks[0].model == "carbon")
        #expect(neonToCarbon.tracks[0].level == "medium")
        #expect(neonToCarbon.tracks[0].note == "neon unavailable → carbon; high unavailable → medium")

        // Unfamiliar model subset ["pro"] with empty level map -> falls back cleanly, no crash
        let unfamiliarPlan = try SmartRouter.resolvePlan(
            prompt: "Deep analysis of cache coherence",
            requestedIntent: .deep,
            profile: .power,
            availableModels: ["pro"],
            availableLevelsByModel: [:]
        )
        #expect(unfamiliarPlan.tracks[0].model == "pro")
        #expect(unfamiliarPlan.tracks[0].level == nil)
        #expect(unfamiliarPlan.tracks[0].note?.contains("neon unavailable → pro") == true)

        // Level fallback chains: medium -> high -> low -> nil
        let medToHigh = try SmartRouter.resolvePlan(
            prompt: "Quick question",
            requestedIntent: .quick,
            profile: .balanced,
            availableModels: ["hydrogen"],
            availableLevelsByModel: ["hydrogen": ["low", "high"]]
        )
        #expect(medToHigh.tracks[0].model == "hydrogen")
        #expect(medToHigh.tracks[0].level == "high")
        #expect(medToHigh.tracks[0].note == "medium unavailable → high")

        // Level fallback chain: low -> medium -> high -> nil
        let lowToMed = try SmartRouter.resolvePlan(
            prompt: "Quick question",
            requestedIntent: .quick,
            profile: .fast,
            availableModels: ["hydrogen"],
            availableLevelsByModel: ["hydrogen": ["medium", "high"]]
        )
        #expect(lowToMed.tracks[0].model == "hydrogen")
        #expect(lowToMed.tracks[0].level == "medium")
        #expect(lowToMed.tracks[0].note == "low unavailable → medium")

        // Level fallback when available levels are empty -> nil without crashing
        let emptyLevels = try SmartRouter.resolvePlan(
            prompt: "Quick question",
            requestedIntent: .quick,
            profile: .balanced,
            availableModels: ["pro"],
            availableLevelsByModel: ["pro": []]
        )
        #expect(emptyLevels.tracks[0].model == "pro")
        #expect(emptyLevels.tracks[0].level == nil)
        #expect(emptyLevels.tracks[0].note == "hydrogen unavailable → pro; medium unavailable → none")
    }

    // MARK: - (e) Strict @g[model level] Errors & Manual Precedence

    @Test("Strict model/level errors are preserved in Ask mode and manual overrides win over defaults")
    func strictErrorsAndManualOverrides() throws {
        // Strict unavailable model throws
        #expect(throws: PresetError.unavailableModel(requested: "carbon", available: ["auto", "hydrogen"])) {
            _ = try SmartRouter.resolvePlan(
                prompt: "Hello",
                requestedIntent: .quick,
                profile: .balanced,
                explicitModel: "carbon",
                strictModel: true,
                availableModels: ["auto", "hydrogen"],
                availableLevelsByModel: ["auto": [], "hydrogen": ["low", "medium"]]
            )
        }

        // Strict unavailable level throws in Ask mode
        #expect(throws: PresetError.unavailableLevel(requested: "high", available: ["low", "medium"])) {
            _ = try SmartRouter.resolvePlan(
                prompt: "Hello",
                requestedIntent: .quick,
                profile: .balanced,
                explicitModel: "hydrogen",
                explicitLevel: "high",
                strictModel: true,
                strictLevel: true,
                availableModels: ["hydrogen"],
                availableLevelsByModel: ["hydrogen": ["low", "medium"]]
            )
        }

        // Strict unknown model / level throws
        #expect(throws: PresetError.unknownModel("mystery-model")) {
            _ = try SmartRouter.resolvePlan(
                prompt: "Hello",
                explicitModel: "mystery-model",
                strictModel: true,
                availableModels: Self.fullModels,
                availableLevelsByModel: Self.fullLevels
            )
        }
        #expect(throws: PresetError.unknownLevel("ultra")) {
            _ = try SmartRouter.resolvePlan(
                prompt: "Hello",
                explicitLevel: "ultra",
                strictLevel: true,
                availableModels: Self.fullModels,
                availableLevelsByModel: Self.fullLevels
            )
        }

        // Strict @g[auto high] in Ask mode throws unavailableLevel
        #expect(throws: PresetError.unavailableLevel(requested: "high", available: [])) {
            _ = try SmartRouter.resolvePlan(
                prompt: "Hello",
                explicitModel: "auto",
                explicitLevel: "high",
                strictModel: true,
                strictLevel: true,
                availableModels: Self.fullModels,
                availableLevelsByModel: Self.fullLevels
            )
        }

        // Manual explicit model/level/mode ALWAYS override profile/intent defaults
        let overridden = try SmartRouter.resolvePlan(
            prompt: "帮我多方案对比一下",
            requestedIntent: .build,
            profile: .fast,
            explicitMode: .ask,
            explicitModel: "neon",
            explicitLevel: "high",
            strictModel: true,
            strictLevel: true,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(overridden.mode == .ask)
        #expect(overridden.usesSlot == false)
        #expect(overridden.tracks.count == 1)
        #expect(overridden.tracks[0].model == "neon")
        #expect(overridden.tracks[0].level == "high")
    }

    // MARK: - (f) Heterogeneous Multi-Perspective Expansion & Opt-Out

    @Test("Brainstorm and review expand bilingually and respect parallel=false, hasFolder, and explicit tasks")
    func heterogeneousExpansionAndOptOuts() throws {
        // 1. Chinese 3-way brainstorm under .balanced
        let zhBrainstorm = try SmartRouter.resolvePlan(
            prompt: "给本地离线笔记软件出几个增长方案",
            requestedIntent: .brainstorm,
            profile: .balanced,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(zhBrainstorm.mode == .ask)
        #expect(zhBrainstorm.isParallel == true)
        #expect(zhBrainstorm.tracks.count == 3)
        #expect(zhBrainstorm.tracks.map(\.roleLabel) == [
            "① 最小成本稳妥落地派",
            "② 体验与架构天花板派",
            "③ 反方挑刺与避坑派",
        ])
        #expect(zhBrainstorm.tracks.allSatisfy { $0.model == "neon" && $0.level == "high" && $0.keepHistory })
        #expect(zhBrainstorm.tracks.allSatisfy { $0.prompt.contains("给本地离线笔记软件出几个增长方案") })

        // 2. English 3-way brainstorm under .power (carbon/high + neon/high + carbon/high)
        let enBrainstorm = try SmartRouter.resolvePlan(
            prompt: "Explore pricing models for a developer CLI",
            requestedIntent: .brainstorm,
            profile: .power,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(enBrainstorm.tracks.count == 3)
        #expect(enBrainstorm.tracks.map(\.roleLabel) == [
            "Pragmatic MVP",
            "Ambitious Craft",
            "Devil's Advocate",
        ])
        #expect(enBrainstorm.tracks.map(\.model) == ["carbon", "neon", "carbon"])
        #expect(enBrainstorm.tracks.allSatisfy { $0.level == "high" && $0.keepHistory })

        // 3. Chinese & English 2-way complementary review (carbon/high + neon/high)
        let zhReview = try SmartRouter.resolvePlan(
            prompt: "审查这个订单取消状态机",
            requestedIntent: .review,
            profile: .balanced,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(zhReview.tracks.count == 2)
        #expect(zhReview.tracks.map(\.roleLabel) == [
            "① 逻辑、体验与业务边界盲审",
            "② 安全、性能与隐性风险盲审",
        ])
        #expect(zhReview.tracks.map(\.model) == ["carbon", "neon"])
        #expect(zhReview.tracks.allSatisfy { $0.level == "high" && $0.attachDiff && $0.keepHistory })

        let enReview = try SmartRouter.resolvePlan(
            prompt: "Review the session refresh handler",
            requestedIntent: .review,
            profile: .power,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(enReview.tracks.count == 2)
        #expect(enReview.tracks.map(\.roleLabel) == [
            "Logic, UX & Edge Cases",
            "Security, Performance & Hidden Risks",
        ])
        #expect(enReview.tracks.map(\.model) == ["carbon", "neon"])

        // 4. parallel: false collapses to 1 track without role prefix
        let noParallelBrainstorm = try SmartRouter.resolvePlan(
            prompt: "Compare Redis vs SQLite",
            requestedIntent: .brainstorm,
            profile: .balanced,
            parallel: false,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(noParallelBrainstorm.tracks.count == 1)
        #expect(noParallelBrainstorm.tracks[0].roleLabel == nil)
        #expect(noParallelBrainstorm.tracks[0].prompt == "Compare Redis vs SQLite")
        #expect(noParallelBrainstorm.tracks[0].keepHistory == false)

        // 5. hasFolder keeps 1:1 without multiplying tracks (and Task mode level == nil)
        let folderReview = try SmartRouter.resolvePlan(
            prompt: "Review workspace",
            requestedIntent: .review,
            profile: .balanced,
            hasFolder: true,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels
        )
        #expect(folderReview.mode == .task)
        #expect(folderReview.tracks.count == 1)
        #expect(folderReview.tracks[0].level == nil)

        // 6. Explicit tasks array stays 1:1 without multiplying
        let explicitTasks = try SmartRouter.resolvePlan(
            prompt: "",
            requestedIntent: .brainstorm,
            profile: .balanced,
            availableModels: Self.fullModels,
            availableLevelsByModel: Self.fullLevels,
            tasks: ["Evaluate Option A", "Evaluate Option B"]
        )
        #expect(explicitTasks.tracks.count == 2)
        #expect(explicitTasks.tracks.map(\.prompt) == ["Evaluate Option A", "Evaluate Option B"])
        #expect(explicitTasks.tracks.allSatisfy { $0.roleLabel == nil && $0.keepHistory })
    }

    // MARK: - (g) Profile Matrix Verification (balanced / power / fast)

    @Test("All 3 profiles produce expected concurrency, models, levels, and track counts across all 5 intents")
    func profileRoutingMatrix() throws {
        // Balanced
        let balQuick = try SmartRouter.resolvePlan(prompt: "hi", requestedIntent: .quick, profile: .balanced, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(balQuick.recommendedConcurrency == 2)
        #expect(balQuick.tracks[0].model == "hydrogen" && balQuick.tracks[0].level == "medium" && balQuick.tracks[0].keepHistory == false)

        let balDeep = try SmartRouter.resolvePlan(prompt: "research", requestedIntent: .deep, profile: .balanced, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(balDeep.tracks[0].model == "neon" && balDeep.tracks[0].level == "high")

        let balBuild = try SmartRouter.resolvePlan(prompt: "build it", requestedIntent: .build, profile: .balanced, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(balBuild.mode == .task && balBuild.tracks[0].model == "carbon" && balBuild.tracks[0].level == nil && balBuild.usesSlot)

        // Power
        let pwrQuick = try SmartRouter.resolvePlan(prompt: "hi", requestedIntent: .quick, profile: .power, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(pwrQuick.recommendedConcurrency == 3)
        #expect(pwrQuick.tracks[0].model == "carbon" && pwrQuick.tracks[0].level == "medium")

        let pwrDeep = try SmartRouter.resolvePlan(prompt: "research", requestedIntent: .deep, profile: .power, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(pwrDeep.tracks[0].model == "neon" && pwrDeep.tracks[0].level == "high")

        let pwrBuild = try SmartRouter.resolvePlan(prompt: "build it", requestedIntent: .build, profile: .power, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(pwrBuild.mode == .task && pwrBuild.recommendedConcurrency == 3 && pwrBuild.tracks[0].model == "carbon" && pwrBuild.tracks[0].level == nil)

        // Fast
        let fastQuick = try SmartRouter.resolvePlan(prompt: "hi", requestedIntent: .quick, profile: .fast, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(fastQuick.recommendedConcurrency == 2)
        #expect(fastQuick.tracks[0].model == "hydrogen" && fastQuick.tracks[0].level == "low")

        let fastDeep = try SmartRouter.resolvePlan(prompt: "research", requestedIntent: .deep, profile: .fast, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(fastDeep.tracks[0].model == "hydrogen" && fastDeep.tracks[0].level == "medium")

        let fastBrainstorm = try SmartRouter.resolvePlan(prompt: "Compare ideas", requestedIntent: .brainstorm, profile: .fast, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(fastBrainstorm.tracks.count == 2)
        #expect(fastBrainstorm.tracks.allSatisfy { $0.model == "hydrogen" && $0.level == "medium" })

        let fastReviewDefault = try SmartRouter.resolvePlan(prompt: "Review diff", requestedIntent: .review, profile: .fast, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(fastReviewDefault.tracks.count == 1)
        #expect(fastReviewDefault.tracks[0].model == "carbon" && fastReviewDefault.tracks[0].level == "medium" && fastReviewDefault.tracks[0].attachDiff)

        let fastReviewParallel = try SmartRouter.resolvePlan(prompt: "Review diff", requestedIntent: .review, profile: .fast, parallel: true, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(fastReviewParallel.tracks.count == 2)
        #expect(fastReviewParallel.tracks.map(\.model) == ["carbon", "neon"])
        #expect(fastReviewParallel.tracks.allSatisfy { $0.level == "medium" })

        let fastBuild = try SmartRouter.resolvePlan(prompt: "build it", requestedIntent: .build, profile: .fast, availableModels: Self.fullModels, availableLevelsByModel: Self.fullLevels)
        #expect(fastBuild.mode == .task && fastBuild.tracks[0].model == "hydrogen" && fastBuild.tracks[0].level == nil && fastBuild.usesSlot)
    }
}
