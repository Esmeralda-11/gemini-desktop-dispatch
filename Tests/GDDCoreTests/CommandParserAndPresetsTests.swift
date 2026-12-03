import Foundation
import Testing
@testable import GDDCore

@Suite("CommandParser and Presets")
struct CommandParserAndPresetsTests {
    @Test("Default @g2 unknown first word keeps full prompt")
    func defaultUnknownFirstWord() throws {
        let cmd = try CommandParser.parse("@g2 fast food near me")
        guard case .ask(let ask) = cmd else {
            Issue.record("Expected .ask command")
            return
        }
        #expect(ask.preset == .default)
        #expect(ask.model == "hydrogen")
        #expect(ask.level == "low")
        #expect(ask.strictLevel == false)
        #expect(ask.prompt == "fast food near me")
        #expect(ask.tasks == ["fast food near me"])
        #expect(ask.diff == nil)
    }

    @Test("Legacy @g without 2 is not matched as v2 trigger")
    func legacyPrefixIgnored() throws {
        let cmd1 = try CommandParser.parse("@g think why is the sky blue")
        guard case .ask(let ask1) = cmd1 else {
            Issue.record("Expected .ask command")
            return
        }
        #expect(ask1.preset == .default)
        #expect(ask1.model == "hydrogen")
        #expect(ask1.level == "low")
        #expect(ask1.prompt == "@g think why is the sky blue")

        let cmd2 = try CommandParser.parse("@g[neon high] hello")
        guard case .ask(let ask2) = cmd2 else {
            Issue.record("Expected .ask command")
            return
        }
        #expect(ask2.preset == .default)
        #expect(ask2.strictLevel == false)
        #expect(ask2.prompt == "@g[neon high] hello")
    }

    @Test("Bracket overrides set strictLevel and resolve aliases")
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

        let cmd2 = try CommandParser.parse("@g2[carbon] refactor this")
        guard case .ask(let ask2) = cmd2 else {
            Issue.record("Expected .ask")
            return
        }
        #expect(ask2.model == "carbon")
        #expect(ask2.level == nil)
        #expect(ask2.strictModel == true)
        #expect(ask2.strictLevel == false)
        #expect(ask2.prompt == "refactor this")

        let cmd3 = try CommandParser.parse("@g2[deep hi] why")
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
            #expect(think.prompt == "why does cache drop?")
        } else {
            Issue.record("Expected think .ask")
        }

        if case .ask(let code) = try CommandParser.parse("@g2 code write binary search") {
            #expect(code.preset == .code)
            #expect(code.model == "carbon")
            #expect(code.level == "medium")
        } else {
            Issue.record("Expected code .ask")
        }

        if case .ask(let rev1) = try CommandParser.parse("@g2 review") {
            #expect(rev1.preset == .review)
            #expect(rev1.model == "carbon")
            #expect(rev1.level == "high")
            #expect(rev1.diff == "working")
        } else {
            Issue.record("Expected review .ask")
        }

        if case .ask(let rev2) = try CommandParser.parse("@g2 review staged") {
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
        if case .ask(let cmp) = try CommandParser.parse("@g2 compare Redis vs SQLite versus Memcached") {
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
        // Non-strict preset degrades gracefully with note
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

        // Strict manual throws English error listing available options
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

    @Test("All presets default to Task mode")
    func allPresetsDefaultToTaskMode() {
        for preset in IntentPreset.allCases {
            #expect(preset.mode == .task)
        }
    }
}
