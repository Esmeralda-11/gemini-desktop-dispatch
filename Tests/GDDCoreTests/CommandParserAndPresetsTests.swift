import Foundation
import Testing
@testable import GDDCore

@Suite("CommandParser and Presets")
struct CommandParserAndPresetsTests {
    @Test("Default @g and @g2 unknown first word keeps full prompt")
    func defaultUnknownFirstWord() throws {
        for input in ["@g fast food near me", "@g2 fast food near me", "@G fast food near me", "@G2 fast food near me"] {
            let cmd = try CommandParser.parse(input)
            guard case .ask(let ask) = cmd else {
                Issue.record("Expected .ask command for \(input)")
                return
            }
            #expect(ask.preset == .default)
            #expect(ask.model == "hydrogen")
            #expect(ask.level == "low")
            #expect(ask.strictModel == false)
            #expect(ask.strictLevel == false)
            #expect(ask.hasExplicitIntent == false)
            #expect(ask.prompt == "fast food near me")
            #expect(ask.tasks == ["fast food near me"])
            #expect(ask.diff == nil)
        }
    }

    @Test("Dual @g and @g2 prefixes work identically for intents, brackets, and status")
    func dualPrefixesWorkIdentically() throws {
        let gThink = try CommandParser.parse("@g think why is the sky blue")
        let g2Think = try CommandParser.parse("@g2 think why is the sky blue")
        #expect(gThink == g2Think)
        if case .ask(let ask) = gThink {
            #expect(ask.preset == .think)
            #expect(ask.model == "neon")
            #expect(ask.level == "high")
            #expect(ask.hasExplicitIntent == true)
            #expect(ask.prompt == "why is the sky blue")
        } else {
            Issue.record("Expected .ask")
        }

        let gBracket = try CommandParser.parse("@g[neon high] hello world")
        let g2Bracket = try CommandParser.parse("@g2[neon high] hello world")
        #expect(gBracket == g2Bracket)
        if case .ask(let ask) = gBracket {
            #expect(ask.model == "neon")
            #expect(ask.level == "high")
            #expect(ask.strictModel == true)
            #expect(ask.strictLevel == true)
            #expect(ask.prompt == "hello world")
        } else {
            Issue.record("Expected .ask")
        }

        let gStatus = try CommandParser.parse("@g status --models")
        let g2Status = try CommandParser.parse("@g2 status --models")
        #expect(gStatus == .status(includeModels: true))
        #expect(g2Status == .status(includeModels: true))

        // Bare prefixes throw emptyPrompt
        #expect(throws: CommandParseError.emptyPrompt) {
            _ = try CommandParser.parse("@g")
        }
        #expect(throws: CommandParseError.emptyPrompt) {
            _ = try CommandParser.parse("@g2")
        }

        // Non-triggers like @github, @google, @g3 pass through as plain text
        for nonTrigger in ["@github check PR", "@google search docs", "@g3 hello"] {
            if case .ask(let ask) = try CommandParser.parse(nonTrigger) {
                #expect(ask.preset == .default)
                #expect(ask.hasExplicitIntent == false)
                #expect(ask.prompt == nonTrigger)
            } else {
                Issue.record("Expected plain text .ask for \(nonTrigger)")
            }
        }
    }

    @Test("Bracket overrides set strictModel/strictLevel and resolve aliases for @g and @g2")
    func bracketOverrides() throws {
        let cmd1 = try CommandParser.parse("@g2[neon high] explain actor reentrancy")
        guard case .ask(let ask1) = cmd1 else {
            Issue.record("Expected .ask")
            return
        }
        #expect(ask1.model == "neon")
        #expect(ask1.level == "high")
        #expect(ask1.strictModel == true)
        #expect(ask1.strictLevel == true)
        #expect(ask1.prompt == "explain actor reentrancy")

        let cmd2 = try CommandParser.parse("@g[carbon] refactor this")
        guard case .ask(let ask2) = cmd2 else {
            Issue.record("Expected .ask")
            return
        }
        #expect(ask2.model == "carbon")
        #expect(ask2.level == nil)
        #expect(ask2.strictModel == true)
        #expect(ask2.strictLevel == false)
        #expect(ask2.prompt == "refactor this")

        let cmd3 = try CommandParser.parse("@G[deep hi] why")
        guard case .ask(let ask3) = cmd3 else {
            Issue.record("Expected .ask")
            return
        }
        #expect(ask3.model == "neon")
        #expect(ask3.level == "high")
        #expect(ask3.strictLevel == true)
    }

    @Test("First-word intents route to expected presets and diff specs")
    func intentRouting() throws {
        if case .ask(let think) = try CommandParser.parse("@g2 think why does cache drop?") {
            #expect(think.preset == .think)
            #expect(think.model == "neon")
            #expect(think.level == "high")
            #expect(think.strictLevel == false)
            #expect(think.hasExplicitIntent == true)
            #expect(think.prompt == "why does cache drop?")
        } else {
            Issue.record("Expected think .ask")
        }

        if case .ask(let code) = try CommandParser.parse("@g code write binary search") {
            #expect(code.preset == .code)
            #expect(code.model == "carbon")
            #expect(code.level == "medium")
            #expect(code.hasExplicitIntent == true)
        } else {
            Issue.record("Expected code .ask")
        }

        if case .ask(let rev1) = try CommandParser.parse("@g2 review") {
            #expect(rev1.preset == .review)
            #expect(rev1.model == "carbon")
            #expect(rev1.level == "high")
            #expect(rev1.diff == "working")
            #expect(rev1.hasExplicitIntent == true)
        } else {
            Issue.record("Expected review .ask")
        }

        if case .ask(let rev2) = try CommandParser.parse("@g review staged") {
            #expect(rev2.diff == "staged")
        } else {
            Issue.record("Expected review staged")
        }

        if case .ask(let rev3) = try CommandParser.parse("@g2 review HEAD~1..HEAD check leaks") {
            #expect(rev3.diff == "HEAD~1..HEAD")
            #expect(rev3.prompt == "check leaks")
        } else {
            Issue.record("Expected review range")
        }

        if case .status(let incModels) = try CommandParser.parse("@g2 status --models") {
            #expect(incModels == true)
        } else {
            Issue.record("Expected .status")
        }
    }

    @Test("Compare splits vs/versus up to 4 tasks and rejects >4")
    func compareSplitting() throws {
        if case .ask(let cmp) = try CommandParser.parse("@g compare Redis vs SQLite versus Memcached") {
            #expect(cmp.preset == .compare)
            #expect(cmp.model == "neon")
            #expect(cmp.level == "medium")
            #expect(cmp.tasks == ["Redis", "SQLite", "Memcached"])
        } else {
            Issue.record("Expected compare .ask")
        }

        #expect(throws: CommandParseError.tooManyCompareTasks(5)) {
            _ = try CommandParser.parse("@g2 compare A vs B vs C vs D vs E")
        }
    }

    @Test("Preset degradation vs strict manual error on unavailable level")
    func levelResolution() throws {
        let degraded = try Presets.resolveLevel(
            requested: "high",
            available: ["low", "medium"],
            strict: false
        )
        #expect(degraded.chosen == "medium")
        #expect(degraded.note == "high unavailable → medium")

        let degradedEmpty = try Presets.resolveLevel(
            requested: "high",
            available: [],
            strict: false
        )
        #expect(degradedEmpty.chosen == nil)
        #expect(degradedEmpty.note == "high unavailable → none")

        do {
            _ = try Presets.resolveLevel(
                requested: "high",
                available: ["low", "medium"],
                strict: true
            )
            Issue.record("Expected strict unavailableLevel error")
        } catch let err as PresetError {
            let msg = err.localizedDescription
            #expect(msg.contains("high"))
            #expect(msg.contains("low, medium"))
        }
    }

    @Test("All 5 presets default to Ask mode (reverts a002161 Task-by-default regression)")
    func allPresetsDefaultToAskMode() {
        #expect(IntentPreset.allCases.count == 5)
        for preset in IntentPreset.allCases {
            #expect(preset.mode == .ask)
        }
    }
}
