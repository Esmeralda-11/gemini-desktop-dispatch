import ApplicationServices
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

@Suite("Connected Apps '@' Mention Selectors, Mention Driver & Consent Hard-Stop")
struct ConnectedAppsSelectorAndDriverTests {
    // MARK: - Popover Fixtures (Live ZH & EN Multi-Section Trees)

    private func makeChineseMultiSectionPopover() -> AXNode {
        AXNode(
            role: "AXPopover",
            identifier: "borderlessPopoverWindow",
            children: [
                AXNode(role: "AXHeading", description: "桌面版 Gemini"),
                AXNode(
                    role: "AXButton",
                    description: "共享屏幕, 桌面版 Gemini",
                    enabled: true
                ),
                AXNode(role: "AXHeading", description: "技能"),
                AXNode(
                    role: "AXButton",
                    description: "team-writing-guide, 技能",
                    enabled: true
                ),
                AXNode(
                    role: "AXButton",
                    description: "查看所有 skill",
                    enabled: true
                ),
                AXNode(role: "AXHeading", description: "关联的应用"),
                AXNode(
                    role: "AXButton",
                    description: "Gemini Notebook, 关联的应用",
                    enabled: true,
                    selected: true
                ),
                AXNode(
                    role: "AXButton",
                    description: "YouTube Music, 关联的应用",
                    enabled: true
                ),
                AXNode(
                    role: "AXButton",
                    description: "Google Workspace, 关联, 关联的应用",
                    enabled: true
                ),
                AXNode(
                    role: "AXButton",
                    description: "查看所有关联应用",
                    enabled: true
                ),
            ]
        )
    }

    private func makeEnglishMultiSectionPopover() -> AXNode {
        AXNode(
            role: "AXPopover",
            identifier: "borderlessPopoverWindow",
            children: [
                AXNode(role: "AXHeading", children: [AXNode(role: "AXStaticText", value: "Gemini Desktop")]),
                AXNode(role: "AXButton", title: "Share screen, Gemini Desktop", enabled: true),
                AXNode(role: "AXStaticText", value: "Skills"),
                AXNode(role: "AXButton", title: "slot-coding-factory, Skills", enabled: true),
                AXNode(role: "AXButton", title: "View all skills", enabled: true),
                AXNode(role: "AXStaticText", value: "Connected Apps"),
                AXNode(role: "AXButton", title: "Google Docs", enabled: true),
                AXNode(role: "AXButton", title: "Verify AI", enabled: true),
                AXNode(role: "AXButton", title: "Spotify, Connect, Connected Apps", enabled: true),
                AXNode(role: "AXButton", title: "View all connected apps", enabled: true),
            ]
        )
    }

    // MARK: - 1. parseMentionPopover & matchConnectedAppOption

    @Test(
        "parseMentionPopover parses ZH/EN sections, filters directory actions, and flags connect & mode banners"
    )
    func parseMentionPopoverChineseEnglishAndUnsupportedMode() {
        // 1. Live Chinese multi-section popover.
        let zhParsed = GeminiSelectors.parseMentionPopover(from: makeChineseMultiSectionPopover())
        #expect(zhParsed.unsupportedInCurrentModeMessage == nil)
        #expect(
            zhParsed.options.map(\.name) == [
                "共享屏幕",
                "team-writing-guide",
                "Gemini Notebook",
                "YouTube Music",
                "Google Workspace",
            ])
        #expect(zhParsed.options[0].section == .desktop)
        #expect(zhParsed.options[1].section == .skills)
        #expect(zhParsed.options[2].section == .connectedApps)
        #expect(zhParsed.options[2].requiresConnection == false)
        #expect(zhParsed.options[2].selected == true)
        #expect(zhParsed.options[4].name == "Google Workspace")
        #expect(zhParsed.options[4].section == .connectedApps)
        #expect(zhParsed.options[4].requiresConnection == true)

        // 2. English multi-section popover (including nested AXHeading->AXStaticText & AXStaticText section headers).
        let enParsed = GeminiSelectors.parseMentionPopover(from: makeEnglishMultiSectionPopover())
        #expect(enParsed.unsupportedInCurrentModeMessage == nil)
        #expect(
            enParsed.options.map(\.name) == [
                "Share screen",
                "slot-coding-factory",
                "Google Docs",
                "Verify AI",
                "Spotify",
            ])
        #expect(enParsed.options[0].section == .desktop)
        #expect(enParsed.options[1].section == .skills)
        #expect(enParsed.options[2].section == .connectedApps)
        #expect(enParsed.options[2].requiresConnection == false)
        #expect(enParsed.options[4].section == .connectedApps)
        #expect(enParsed.options[4].requiresConnection == true)

        // 3. Image-generation mode restriction banner in Chinese & English.
        let zhUnsupportedPopover = AXNode(
            role: "AXPopover",
            identifier: "borderlessPopoverWindow",
            children: [
                AXNode(role: "AXStaticText", value: "在此模式下，无法使用 skill 和关联的应用。")
            ]
        )
        let zhUnsupported = GeminiSelectors.parseMentionPopover(from: zhUnsupportedPopover)
        #expect(zhUnsupported.options.isEmpty)
        #expect(zhUnsupported.unsupportedInCurrentModeMessage == "在此模式下，无法使用 skill 和关联的应用。")

        let enUnsupportedPopover = AXNode(
            role: "AXPopover",
            identifier: "borderlessPopoverWindow",
            children: [
                AXNode(role: "AXStaticText", value: "Cannot use skills and connected apps in this mode.")
            ]
        )
        let enUnsupported = GeminiSelectors.parseMentionPopover(from: enUnsupportedPopover)
        #expect(enUnsupported.options.isEmpty)
        #expect(enUnsupported.unsupportedInCurrentModeMessage == "Cannot use skills and connected apps in this mode.")
    }

    @Test(
        "matchConnectedAppOption matches Connected Apps only and rejects skills, desktop items, and absent apps"
    )
    func matchConnectedAppOptionPrecisionAndIsolation() {
        let zhParsed = GeminiSelectors.parseMentionPopover(from: makeChineseMultiSectionPopover())
        let enParsed = GeminiSelectors.parseMentionPopover(from: makeEnglishMultiSectionPopover())

        // Exact & case/whitespace/@ insensitive match.
        #expect(
            GeminiSelectors.matchConnectedAppOption(named: "@gemini notebook", in: zhParsed)?.name == "Gemini Notebook")
        #expect(
            GeminiSelectors.matchConnectedAppOption(named: "  YouTube   Music ", in: zhParsed)?.name == "YouTube Music")
        #expect(GeminiSelectors.matchConnectedAppOption(named: "youtubemusic", in: zhParsed)?.name == "YouTube Music")

        // Unique match stripping "Google " prefix in either direction.
        let wsMatch = GeminiSelectors.matchConnectedAppOption(named: "Workspace", in: zhParsed)
        #expect(wsMatch?.name == "Google Workspace")
        #expect(wsMatch?.requiresConnection == true)
        #expect(GeminiSelectors.matchConnectedAppOption(named: "Docs", in: enParsed)?.name == "Google Docs")
        #expect(GeminiSelectors.matchConnectedAppOption(named: "Google Verify AI", in: enParsed)?.name == "Verify AI")

        // Never matches items in Skills or Desktop sections!
        #expect(GeminiSelectors.matchConnectedAppOption(named: "team-writing-guide", in: zhParsed) == nil)
        #expect(GeminiSelectors.matchConnectedAppOption(named: "共享屏幕", in: zhParsed) == nil)
        #expect(GeminiSelectors.matchConnectedAppOption(named: "slot-coding-factory", in: enParsed) == nil)
        #expect(GeminiSelectors.matchConnectedAppOption(named: "Share screen", in: enParsed) == nil)

        // Unreleased / absent desktop apps strictly return nil (never fuzzy-guessed).
        #expect(GeminiSelectors.matchConnectedAppOption(named: "Google Pomelli", in: zhParsed) == nil)
        #expect(GeminiSelectors.matchConnectedAppOption(named: "Google Flow", in: zhParsed) == nil)
        #expect(GeminiSelectors.matchConnectedAppOption(named: "Pomelli", in: enParsed) == nil)

        // matchesMentionOptionButton checks exact rawDescription and enabled != false.
        let notebookOpt = MentionPopoverOption(
            name: "Gemini Notebook",
            section: .connectedApps,
            rawDescription: "Gemini Notebook, 关联的应用"
        )
        #expect(
            GeminiSelectors.matchesMentionOptionButton(
                AXNode(role: "AXButton", description: "Gemini Notebook, 关联的应用", enabled: true),
                option: notebookOpt
            ) == true)
        #expect(
            GeminiSelectors.matchesMentionOptionButton(
                AXNode(role: "AXButton", description: "Gemini Notebook, 关联的应用", enabled: false),
                option: notebookOpt
            ) == false)
    }

    // MARK: - 2. stripLeadingConnectedAppMention

    @Test(
        "stripLeadingConnectedAppMention deduplicates @App and @MatchedName prefixes while keeping body intact"
    )
    func stripLeadingConnectedAppMentionCases() {
        #expect(
            GeminiSelectors.stripLeadingConnectedAppMention(
                from: "@Gemini Notebook 帮我总结第三章的核心结论",
                requestedApp: "Gemini Notebook",
                matchedDisplayName: "Gemini Notebook"
            ) == "帮我总结第三章的核心结论"
        )
        #expect(
            GeminiSelectors.stripLeadingConnectedAppMention(
                from: "@Workspace：列出今天未读邮件",
                requestedApp: "Workspace",
                matchedDisplayName: "Google Workspace"
            ) == "列出今天未读邮件"
        )
        #expect(
            GeminiSelectors.stripLeadingConnectedAppMention(
                from: "@Google Workspace, list unread threads",
                requestedApp: "Workspace",
                matchedDisplayName: "Google Workspace"
            ) == "list unread threads"
        )
        #expect(
            GeminiSelectors.stripLeadingConnectedAppMention(
                from: "  @Gemini Notebook  ",
                requestedApp: "Gemini Notebook",
                matchedDisplayName: "Gemini Notebook"
            ) == ""
        )
        // Prompt without leading @ mention is preserved untouched.
        let plain = "总结知识库里的 Q4 路线图"
        #expect(
            GeminiSelectors.stripLeadingConnectedAppMention(
                from: plain,
                requestedApp: "Gemini Notebook",
                matchedDisplayName: "Gemini Notebook"
            ) == plain
        )
        // Leading @ for a different token (e.g. decorator / handle) is preserved untouched.
        let otherHandle = "@MainActor func run() 为什么会报错？"
        #expect(
            GeminiSelectors.stripLeadingConnectedAppMention(
                from: otherHandle,
                requestedApp: "Gemini Notebook",
                matchedDisplayName: "Gemini Notebook"
            ) == otherHandle
        )
    }

    // MARK: - 3. driveConnectedAppMentionSelection & performSendGateComposerNudge

    private final class MockMentionHarness: @unchecked Sendable {
        var clearCalls: Int = 0
        var typedQueries: [String] = []
        var appendedBodies: [String] = []
        var pressedButtons: [String] = []
        var dismissedPopovers: [String] = []
        var composerDraft: String = "stale draft"
        var openPopoverId: String?
        var popoversByQuery: [String: (id: String, tree: AXNode)] = [:]
        var unexpectedModalAfterPress: Bool = false
        var closePopoverOnPress: Bool = true
        var pressResult: AXError = .success
        var pressUpdatesDraft: Bool = true
        var appendError: Error?
        var clock: TimeInterval = 0.0

        func run(rawApp: String, prompt: String) async throws -> GeminiDriver.ConnectedAppMentionSelectionOutcome {
            try await GeminiDriver.driveConnectedAppMentionSelection(
                rawConnectedApp: rawApp,
                prompt: prompt,
                initialTimeout: 0.6,
                closeTimeout: 0.8,
                pollNanoseconds: 100_000_000,
                ops: GeminiDriver.MentionSelectionOps(
                    now: { self.clock },
                    sleep: { ns in self.clock += Double(ns) / 1_000_000_000.0 },
                    focusAndClearComposer: {
                        self.clearCalls += 1
                        self.composerDraft = ""
                    },
                    typeMentionQuery: { query in
                        self.typedQueries.append(query)
                        self.composerDraft = query
                        self.openPopoverId = self.popoversByQuery[query]?.id
                    },
                    findOpenPopover: {
                        self.openPopoverId
                    },
                    snapshotPopover: { popId in
                        for (_, entry) in self.popoversByQuery where entry.id == popId {
                            return entry.tree
                        }
                        return AXNode(role: "AXPopover")
                    },
                    dismissPopover: { popId in
                        if let popId {
                            self.dismissedPopovers.append(popId)
                            if self.openPopoverId == popId {
                                self.openPopoverId = nil
                            }
                        }
                    },
                    findMatchingOptionButton: { (popId: String, option: MentionPopoverOption) -> String? in
                        guard let tree = self.popoversByQuery.values.first(where: { $0.id == popId })?.tree else {
                            return nil
                        }
                        return tree.firstDescendant {
                            GeminiSelectors.matchesMentionOptionButton($0, option: option)
                        }?.primaryLabel
                    },
                    pressOptionButton: { (btnLabel: String) -> AXError in
                        self.pressedButtons.append(btnLabel)
                        if self.pressUpdatesDraft { self.composerDraft = "@SelectedSpan " }
                        if self.closePopoverOnPress {
                            self.openPopoverId = nil
                        }
                        return self.pressResult
                    },
                    readComposerValue: { self.composerDraft },
                    dismissUnexpectedModalsIfPresent: {
                        self.unexpectedModalAfterPress
                    },
                    appendPromptBodyAtCaret: { body in
                        if let err = self.appendError { throw err }
                        self.appendedBodies.append(body)
                        self.composerDraft += body
                    }
                )
            )
        }
    }

    @Test(
        "driveConnectedAppMentionSelection scans single bare '@', resolves aliases, and lists full available apps"
    )
    func driveConnectedAppMentionSelectionAllFlows() async throws {
        // 1. Single bare '@' query deduplicates '@Gemini Notebook' and appends remaining body at caret.
        let h1 = MockMentionHarness()
        h1.popoversByQuery["@"] = ("pop-zh-full", makeChineseMultiSectionPopover())
        let out1 = try await h1.run(
            rawApp: "@Gemini Notebook",
            prompt: "@Gemini Notebook 请梳理这份项目的风险清单"
        )
        #expect(out1.matchedOption.name == "Gemini Notebook")
        #expect(out1.appendedBody == "请梳理这份项目的风险清单")
        #expect(h1.typedQueries == ["@"])
        #expect(h1.pressedButtons == ["Gemini Notebook, 关联的应用"])
        #expect(h1.appendedBodies == ["请梳理这份项目的风险清单"])
        #expect(h1.composerDraft == "@SelectedSpan 请梳理这份项目的风险清单")

        // 2a. Short alias 'Workspace' matches 'Google Workspace' on unfiltered bare '@' popover.
        let h2 = MockMentionHarness()
        let connectedWorkspacePopover = AXNode(
            role: "AXPopover",
            identifier: "borderlessPopoverWindow",
            children: [
                AXNode(role: "AXHeading", description: "关联的应用"),
                AXNode(role: "AXButton", description: "Google Workspace, 关联的应用", enabled: true),
            ]
        )
        h2.popoversByQuery["@"] = ("pop-ws", connectedWorkspacePopover)
        let out2 = try await h2.run(
            rawApp: "Workspace",
            prompt: "查找最近的周报文档"
        )
        #expect(out2.matchedOption.name == "Google Workspace")
        #expect(h2.typedQueries == ["@"])
        #expect(h2.pressedButtons == ["Google Workspace, 关联的应用"])
        #expect(h2.appendedBodies == ["查找最近的周报文档"])

        // 2b. Bidirectional 'Google ' prefix stripping: 'Google Verify AI' -> 'Verify AI' via bare '@' scan.
        let hVerify = MockMentionHarness()
        hVerify.popoversByQuery["@"] = ("pop-en-full", makeEnglishMultiSectionPopover())
        let outVerify = try await hVerify.run(
            rawApp: "Google Verify AI",
            prompt: "@Google Verify AI check watermark provenance"
        )
        #expect(outVerify.matchedOption.name == "Verify AI")
        #expect(outVerify.appendedBody == "check watermark provenance")
        #expect(hVerify.typedQueries == ["@"])
        #expect(hVerify.pressedButtons == ["Verify AI"])

        // 2c. Compact space-stripped matching: 'youtubemusic' -> 'YouTube Music' via bare '@' scan.
        let hMusic = MockMentionHarness()
        hMusic.popoversByQuery["@"] = ("pop-zh-music", makeChineseMultiSectionPopover())
        let outMusic = try await hMusic.run(
            rawApp: "youtubemusic",
            prompt: "@YouTube Music 播放轻音乐歌单"
        )
        #expect(outMusic.matchedOption.name == "YouTube Music")
        #expect(outMusic.appendedBody == "播放轻音乐歌单")
        #expect(hMusic.typedQueries == ["@"])
        #expect(hMusic.pressedButtons == ["YouTube Music, 关联的应用"])

        // 3. Missing app ('Google Pomelli') fails fast on single bare '@' scan, lists full real available apps.
        let h3 = MockMentionHarness()
        h3.popoversByQuery["@"] = ("pop-full", makeChineseMultiSectionPopover())
        do {
            _ = try await h3.run(rawApp: "Google Pomelli", prompt: "Generate brand campaign")
            Issue.record("Expected connectedAppUnavailable for missing app")
        } catch let DriverError.connectedAppUnavailable(msg) {
            #expect(msg.contains("Google Pomelli"))
            #expect(
                msg.contains("available: Gemini Notebook, YouTube Music, Google Workspace [not connected]"))
            #expect(!msg.contains("team-writing-guide"))
            #expect(!msg.contains("共享屏幕"))
        }
        #expect(h3.typedQueries == ["@"])
        #expect(h3.pressedButtons.isEmpty)
        #expect(h3.appendedBodies.isEmpty)

        // 4. Non-success -25200 press that closes popover while leaving bare '@' or empty draft MUST throw.
        let hDegraded = MockMentionHarness()
        hDegraded.popoversByQuery["@"] = ("pop-degraded", makeChineseMultiSectionPopover())
        hDegraded.pressResult = .cannotComplete
        hDegraded.pressUpdatesDraft = false
        do {
            _ = try await hDegraded.run(rawApp: "Gemini Notebook", prompt: "分析方案")
            Issue.record("Expected DriverError.submissionFailed when mention draft stays bare '@'")
        } catch let DriverError.submissionFailed(msg) {
            #expect(msg.contains("Gemini Notebook"))
        }
        #expect(hDegraded.composerDraft.isEmpty)
        #expect(hDegraded.appendedBodies.isEmpty)
        #expect(h3.openPopoverId == nil)
        #expect(h3.composerDraft.isEmpty)

        // 3b. When bare '@' fails to open any popover at all, fails fast and clears draft.
        let hNoPop = MockMentionHarness()
        await #expect(throws: DriverError.self) {
            _ = try await hNoPop.run(rawApp: "Google Flow", prompt: "Generate clip")
        }
        #expect(hNoPop.typedQueries == ["@"])
        #expect(hNoPop.composerDraft.isEmpty)

        // 4. Unconnected app (requiresConnection == true) never presses connect, dismisses popover, clears draft.
        let h4 = MockMentionHarness()
        h4.popoversByQuery["@"] = ("pop-unconn", makeChineseMultiSectionPopover())
        do {
            _ = try await h4.run(rawApp: "Google Workspace", prompt: "Read inbox")
            Issue.record("Expected connectedAppUnavailable for unconnected app")
        } catch let DriverError.connectedAppUnavailable(msg) {
            #expect(msg.contains("not connected yet"))
            #expect(msg.contains("Google Workspace"))
        }
        #expect(h4.typedQueries == ["@"])
        #expect(h4.pressedButtons.isEmpty)
        #expect(h4.appendedBodies.isEmpty)
        #expect(h4.openPopoverId == nil)
        #expect(h4.composerDraft.isEmpty)

        // 5. Mode-incompatible popover rejects immediately, closes popover, and clears composer draft.
        let h5 = MockMentionHarness()
        h5.popoversByQuery["@"] = (
            "pop-mode-blocked",
            AXNode(
                role: "AXPopover",
                identifier: "borderlessPopoverWindow",
                children: [AXNode(role: "AXStaticText", value: "在此模式下，无法使用 skill 和关联的应用。")]
            )
        )
        do {
            _ = try await h5.run(rawApp: "Gemini Notebook", prompt: "Summarize")
            Issue.record("Expected connectedAppUnavailable for unsupported mode")
        } catch let DriverError.connectedAppUnavailable(msg) {
            #expect(msg.contains("在此模式下"))
        }
        #expect(h5.typedQueries == ["@"])
        #expect(h5.pressedButtons.isEmpty)
        #expect(h5.openPopoverId == nil)
        #expect(h5.composerDraft.isEmpty)

        // 6. Unexpected authorization modal refuses automatic consent, clears draft, throws connectedAppUnavailable.
        let h6 = MockMentionHarness()
        h6.popoversByQuery["@"] = ("pop-modal", makeChineseMultiSectionPopover())
        h6.unexpectedModalAfterPress = true
        do {
            _ = try await h6.run(rawApp: "Gemini Notebook", prompt: "Summarize")
            Issue.record("Expected connectedAppUnavailable when unexpected auth dialog appears")
        } catch let DriverError.connectedAppUnavailable(msg) {
            #expect(msg.contains("authorization dialog"))
        }
        #expect(h6.appendedBodies.isEmpty)
        #expect(h6.composerDraft.isEmpty)

        // 7. insertSelectedText failure propagates directly without overwriting ToolMentionSpan via setValue!
        let h7 = MockMentionHarness()
        h7.popoversByQuery["@"] = ("pop-ins-err", makeChineseMultiSectionPopover())
        h7.appendError = DriverError.submissionFailed("Failed to insert AXSelectedText")
        await #expect(throws: DriverError.self) {
            _ = try await h7.run(rawApp: "Gemini Notebook", prompt: "Body text")
        }
        #expect(h7.composerDraft == "@SelectedSpan ")

        // 8. performSendGateComposerNudge NEVER calls overwriteValue (setValue) when connectedApp != nil!
        var focusCount = 0
        var overwrites: [String] = []
        var caretInserts: [String] = []
        await GeminiDriver.performSendGateComposerNudge(
            prompt: "Summarize",
            connectedApp: "Gemini Notebook",
            hasUnsentDraft: false,
            focusComposer: { focusCount += 1 },
            overwriteValue: { overwrites.append($0) },
            insertAtCaret: { caretInserts.append($0) }
        )
        #expect(focusCount == 1)
        #expect(overwrites.isEmpty)
        #expect(caretInserts.isEmpty)

        await GeminiDriver.performSendGateComposerNudge(
            prompt: "Summarize",
            connectedApp: "Gemini Notebook",
            hasUnsentDraft: true,
            focusComposer: { focusCount += 1 },
            overwriteValue: { overwrites.append($0) },
            insertAtCaret: { caretInserts.append($0) }
        )
        #expect(focusCount == 2)
        #expect(overwrites.isEmpty)
        #expect(caretInserts == [" "])
    }

    // MARK: - 4. Approval Hard-Stop Regressions (Consent, Browser Punt, Write Confirm & No False Positives)

    @Test(
        "Approval hard-stop intercepts connect, browser punt, and write confirm without false-flagging send_button"
    )
    func approvalHardStopAndNonRowInterruptionRegressions() {
        // 1. First-time Connect Account card WITH trailing Copy response -> .needsApproval!
        let connectWithCopyTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow", children: [AXNode(role: "AXHeading", description: "@Google Workspace check mail")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Connect your Google Workspace account to continue."),
                        AXNode(role: "AXButton", title: "Connect account", enabled: true),
                        AXNode(
                            role: "AXGroup",
                            children: [
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", description: "Copy response",
                                    enabled: true),
                                AXNode(
                                    role: "AXButton", identifier: "thumb-up-1", description: "Good response",
                                    enabled: true),
                            ]
                        ),
                    ]
                ),
            ]
        )
        let stateConnect = GeminiSelectors.extractTurnState(from: connectWithCopyTurn)
        if case .needsApproval(let prompt, let buttons) = stateConnect {
            #expect(prompt.contains("Connect your Google Workspace"))
            #expect(buttons == ["Connect account"])
        } else {
            Issue.record("Expected .needsApproval for connect card with Copy response, got \(stateConnect)")
        }

        // 2. Desktop web-browser punt card ('Open in browser' / '在浏览器中打开') WITH Copy response -> .needsApproval!
        let browserPuntTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "@YouTube Music play jazz")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "此关联应用暂不支持桌面端，请在浏览器中打开以继续操作。"),
                        AXNode(role: "AXButton", description: "在浏览器中打开", enabled: true),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                    ]
                ),
            ]
        )
        let statePunt = GeminiSelectors.extractTurnState(from: browserPuntTurn)
        if case .needsApproval(_, let buttons) = statePunt {
            #expect(buttons == ["在浏览器中打开"])
        } else {
            Issue.record("Expected .needsApproval for browser redirect card, got \(statePunt)")
        }

        // 3. Connected App write-confirmation card (without and with trailing Copy response button).
        let writeConfirmNoCopy = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "@Google Workspace 发邮件")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "请确认是否发送以下草稿邮件"),
                        AXNode(role: "AXButton", title: "确认", enabled: true),
                        AXNode(role: "AXButton", title: "取消", enabled: true),
                    ]
                ),
            ]
        )
        if case .needsApproval(_, let btnsNoCopy) = GeminiSelectors.extractTurnState(from: writeConfirmNoCopy) {
            #expect(btnsNoCopy == ["确认"])
        } else {
            Issue.record("Expected .needsApproval for write confirmation without Copy response")
        }

        let writeConfirmWithCopy = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "@Google Workspace 上传报告")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "需要你的确认：请确认上传文件至云端硬盘。"),
                        AXNode(role: "AXButton", title: "上传", enabled: true),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                    ]
                ),
            ]
        )
        if case .needsApproval(_, let btnsWithCopy) = GeminiSelectors.extractTurnState(from: writeConfirmWithCopy) {
            #expect(btnsWithCopy == ["上传"])
        } else {
            Issue.record("Expected .needsApproval for write confirmation alongside Copy response")
        }

        // 4. Normal completed turn with Copy response + Good/Bad response + multi-word follow-up chip stays .done!
        let normalDoneTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "@Gemini Notebook 总结要点")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "该笔记本共包含三项季度目标，需要确认排期细节。"),
                        AXNode(role: "AXButton", title: "Confirm Q4 schedule milestones", enabled: true),
                        AXNode(
                            role: "AXGroup",
                            children: [
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", description: "Copy response",
                                    enabled: true),
                                AXNode(
                                    role: "AXButton", identifier: "thumb-up-2", description: "Good response",
                                    enabled: true),
                                AXNode(
                                    role: "AXButton", identifier: "thumb-down-2", description: "Bad response",
                                    enabled: true),
                            ]
                        ),
                    ]
                ),
            ]
        )
        #expect(
            GeminiSelectors.extractTurnState(from: normalDoneTurn)
                == .done(markdown: "该笔记本共包含三项季度目标，需要确认排期细节。", steps: [], imageCardCount: 0)
        )

        // 5. quickTurnProbe / hasNonRowInterruptionSignal MUST NOT mistake bottom send_button ('提交') or
        //    prior turn's Copy response / Good response for an approval interruption while streaming!
        let streamingWithSendButton = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXGroup",
                    identifier: "gdd.shallowTrailingRows",
                    children: [
                        AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 1")]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXStaticText", value: "Turn 1 done"),
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", description: "Copy response",
                                    enabled: true),
                                AXNode(
                                    role: "AXButton", identifier: "thumb-up-0", description: "Good response",
                                    enabled: true),
                            ]
                        ),
                        AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Turn 2")]),
                        AXNode(
                            role: "AXRow",
                            children: [AXNode(role: "AXStaticText", value: "Streaming partial answer...")]),
                    ]
                ),
                AXNode(role: "AXTextArea", description: "问问 Gemini"),
                AXNode(role: "AXButton", identifier: "stop_button", description: "停止生成", enabled: true),
                AXNode(role: "AXButton", identifier: "send_button", description: "提交", enabled: true),
                AXNode(role: "AXButton", description: "提交，键盘快捷键为 ⌘↩", enabled: true),
            ]
        )
        #expect(
            GeminiSelectors.quickTurnProbe(in: streamingWithSendButton, expectedPromptPrefix: "Turn 2") == .generating)

        // True non-row approval button outside AXRow while streaming triggers .needsFullRead immediately.
        let streamingWithRealNonRowApproval = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(role: "AXButton", description: "授权", enabled: true),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: streamingWithRealNonRowApproval) == .needsFullRead)
    }

    @Test("Blind-review P0/P1/P2: modal hard-stop, long-reply anti-FP, AXLink punt, caret collapse & prefix strip")
    func blindReviewModalHardStopAntiFalsePositiveCaretCollapseAndPrefixStrip() async throws {
        // 1. [P0-B2/P0-B3] Open AXSheet / AXDialog modal container hard-stops via modalApprovalTurnState!
        let oauthSheet = AXNode(
            role: "AXSheet",
            title: "Connect Google Workspace",
            children: [
                AXNode(role: "AXStaticText", value: "Allow Gemini to access your Workspace account?"),
                AXNode(role: "AXButton", title: "Allow", enabled: true),
                AXNode(role: "AXButton", title: "Cancel", enabled: true),
            ]
        )
        let modalState = GeminiDriver.modalApprovalTurnState(from: [oauthSheet])
        if case .needsApproval(let prompt, let buttons) = modalState {
            #expect(prompt.contains("Allow Gemini to access"))
            #expect(buttons == ["Allow", "Cancel"])
        } else {
            Issue.record("Expected .needsApproval for AXSheet modal, got \(String(describing: modalState))")
        }

        // 2. [P0-B2 / P1-B4] Long normal Markdown reply (>600 chars) with '请确认'/'授权'/'暂不支持' +
        //    multi-word suggestion chips or plain '确认' MUST stay .done (zero false positive!).
        let longBody = String(
            repeating: "这是正常的技术架构方案说明，包含授权流程与暂不支持的场景请确认细节。", count: 25)
        let longReplyWithSuggestionChip = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Explain OAuth setup")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: longBody),
                        AXNode(role: "AXButton", title: "Connect to PostgreSQL with SSL", enabled: true),
                        AXNode(role: "AXButton", title: "Allow guest access in config", enabled: true),
                        AXNode(role: "AXButton", title: "确认", enabled: true),
                        AXNode(
                            role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true),
                    ]
                ),
            ]
        )
        if case .done(let md, _, _) = GeminiSelectors.extractTurnState(from: longReplyWithSuggestionChip) {
            #expect(md.contains("正常的技术架构方案说明"))
        } else {
            Issue.record("Long normal reply must stay .done without false-triggering needsApproval")
        }

        // 3. [P0-B2 / P1-B4] Compact write-confirm ('发送'/'删除'), Chinese non-space connect ('关联Google账号'),
        //    and AXLink browser-handoff ('在浏览器中打开') all hard-stop into .needsApproval!
        let emailSendCard = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "@Google Workspace 发邮件")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "请确认发送这封邮件给项目组？"),
                        AXNode(role: "AXButton", title: "发送", enabled: true),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                    ]
                ),
            ]
        )
        if case .needsApproval(_, let sendBtns) = GeminiSelectors.extractTurnState(from: emailSendCard) {
            #expect(sendBtns == ["发送"])
        } else {
            Issue.record("Expected .needsApproval for email '发送' confirmation card")
        }

        let axLinkBrowserPunt = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "@Google Flow video")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "此功能暂不支持桌面端，请在浏览器中打开继续。"),
                        AXNode(role: "AXLink", title: "在浏览器中打开", enabled: true),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                    ]
                ),
            ]
        )
        if case .needsApproval(_, let linkBtns) = GeminiSelectors.extractTurnState(from: axLinkBrowserPunt) {
            #expect(linkBtns == ["在浏览器中打开"])
        } else {
            Issue.record("Expected .needsApproval for AXLink browser handoff card")
        }

        // 4. [P0-B2 Neon] appendConnectedAppBodyAtCaret collapses selection to end before inserting and
        //    throws submissionFailed if AXSelectedText silently drops the body (never overwrites AXValue).
        var collapseCalled = false
        var buffer = "@Gemini Notebook"
        try await GeminiDriver.appendConnectedAppBodyAtCaret(
            remainingBody: "List all notebooks",
            focus: {},
            collapseSelectionToEnd: {
                collapseCalled = true
                return true
            },
            readValue: { buffer },
            insertSelectedText: { payload in
                buffer += payload
                return .ok
            },
            sleepNanoseconds: { _ in }
        )
        #expect(collapseCalled == true)
        #expect(buffer == "@Gemini Notebook List all notebooks")

        let silentBuffer = "@Gemini Notebook "
        do {
            try await GeminiDriver.appendConnectedAppBodyAtCaret(
                remainingBody: "Dropped body text",
                focus: {},
                collapseSelectionToEnd: { true },
                readValue: { silentBuffer },
                insertSelectedText: { _ in .deliveredUnverified(.cannotComplete) },
                sleepNanoseconds: { _ in }
            )
            Issue.record("Expected submissionFailed when AXSelectedText silently drops prompt body")
        } catch DriverError.submissionFailed(let msg) {
            #expect(msg.contains("AXSelectedText"))
        }
        #expect(silentBuffer == "@Gemini Notebook ")

        // 5. [P1-B3/P1-B5] effectivePromptPrefixSource strips matched display name, and
        //    hasUnsentComposerDraft recognizes bare mention chip '\u{FFFC}'.
        let stripped = GeminiDriver.effectivePromptPrefixSource(
            for: "@Google Workspace：列出今天未读邮件",
            connectedApp: "Workspace",
            matchedDisplayName: "Google Workspace"
        )
        #expect(stripped == "列出今天未读邮件")
        #expect(GeminiSelectors.hasUnsentComposerDraft(AXNode(role: "AXTextArea", value: "\u{FFFC} ")) == true)
    }
}
