import Foundation
import GDDCore
@testable import GeminiAX
import Testing

@Suite("GeminiAX Fixtures and Selectors")
struct GeminiAXTests {
    private func loadFixture(_ name: String) throws -> AXNode {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: name, withExtension: "json")
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AXNode.self, from: data)
    }

    @Test("Window skeleton fixture parses panes, sidebar, composer, and model selector")
    func windowSkeletonSelectors() throws {
        let window = try loadFixture("window_skeleton")

        let split = try #require(GeminiSelectors.findSplitGroup(in: window))
        #expect(split.role == "AXSplitGroup")

        let rightPane = GeminiSelectors.findRightPane(in: window)
        let scrollAreas = GeminiSelectors.findScrollAreas(in: rightPane)
        #expect(scrollAreas.count == 2)

        let outline = try #require(GeminiSelectors.findSidebarOutline(in: window))
        let conversations = GeminiSelectors.extractSidebarConversations(from: outline)
        #expect(conversations.count == 1)
        #expect(conversations[0].id == "[REDACTED_ID]")
        #expect(conversations[0].selected == true)

        let toggle = try #require(GeminiSelectors.findToggleSidebarButton(in: window))
        #expect(toggle.identifier == "sidebar_toggle")

        let newChat = try #require(GeminiSelectors.findNewChatButton(in: window))
        #expect(newChat.description == "New chat")

        let msBtn = try #require(GeminiSelectors.findModelSelectorButton(in: rightPane))
        #expect(msBtn.identifier == "tab_stop_model_selector")

        let parsed = GeminiSelectors.parseModelSelectorDescription(msBtn.description ?? "")
        #expect(parsed.model == "hydrogen")
        #expect(parsed.level == "high")

        let composer = try #require(GeminiSelectors.findComposerInput(in: rightPane))
        #expect(composer.role == "AXTextArea")
        #expect(composer.description == "Ask Gemini")
    }

    @Test("Model and Thinking Level popover fixtures extract real options and handle Auto absence")
    func modelAndThinkingPopovers() throws {
        let modelPopover = try loadFixture("model_popover")
        let modelOptions = GeminiSelectors.extractModelOptions(from: modelPopover)
        #expect(modelOptions.map(\.canonical) == ["auto", "hydrogen", "neon", "carbon"])
        #expect(modelOptions.first(where: { $0.canonical == "hydrogen" })?.selected == true)
        #expect(modelOptions.first(where: { $0.canonical == "neon" })?.selected == false)

        let tlBtn = try #require(GeminiSelectors.findThinkingLevelButton(in: modelPopover))
        #expect(tlBtn.description == "Thinking level")
        #expect(tlBtn.value == "High")

        let tlPopover = try loadFixture("thinking_level_popover")
        let levelOptions = GeminiSelectors.extractThinkingLevelOptions(from: tlPopover)
        #expect(levelOptions.map(\.canonical) == ["low", "medium", "high"])
        #expect(levelOptions.first(where: { $0.canonical == "high" })?.selected == true)
        #expect(levelOptions[0].description == "Low, Fast and efficient")
        #expect(levelOptions[1].description == "Medium, Balanced depth")
        #expect(levelOptions[2].description == "High, Extra thorough")

        // Auto popover has 4 model buttons only and NO Thinking level button.
        let autoPopover = AXNode(
            role: "AXPopover",
            children: [
                AXNode(
                    role: "AXGroup",
                    subrole: "AXHostingView",
                    children: [
                        AXNode(role: "AXButton", description: "Auto, Adapts to your needs", enabled: true, selected: true),
                        AXNode(role: "AXButton", description: "Everyday help, 4 Hydrogen", enabled: true),
                        AXNode(role: "AXButton", description: "Deeper analysis, 4 Neon", enabled: true),
                        AXNode(role: "AXButton", description: "Code & complex work, 4 Carbon", enabled: true),
                    ]
                )
            ]
        )
        #expect(GeminiSelectors.extractModelOptions(from: autoPopover).count == 4)
        #expect(GeminiSelectors.findThinkingLevelButton(in: autoPopover) == nil)
        let autoParsed = GeminiSelectors.parseModelSelectorDescription("Auto, Choose model")
        #expect(autoParsed.model == "auto")
        #expect(autoParsed.level == nil)
    }

    @Test("Response turn fixture completes via copy-button and strips action bar & disclaimer")
    func responseTurnExtraction() throws {
        let turn = try loadFixture("response_turn")
        let state = GeminiSelectors.extractTurnState(from: turn, expectedPromptPrefix: nil, elapsed: 1.5)
        guard case .done(let markdown, let steps) = state else {
            Issue.record("Expected .done, got \(state)")
            return
        }
        #expect(steps.isEmpty)
        #expect(markdown.contains("[REDACTED_TEXT]"))
        #expect(!markdown.contains("Good response"))
        #expect(!markdown.contains("Copy response"))
        #expect(!markdown.contains("Gemini is AI and can make mistakes."))
    }

    @Test("Embedded table Copy table button does not prematurely mark turn done")
    func tableCopyButtonExcluded() {
        let rows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXHeading", description: "Compare A vs B")
                    ])
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXStaticText", value: "Streaming partial table..."),
                        AXNode(role: "AXButton", identifier: "copy-button", title: "Copy table", description: "Copy table", enabled: true),
                        AXNode(role: "AXButton", identifier: "copy-button", title: "复制表格", description: "复制表格", enabled: true),
                    ])
                ]),
            ]
        )
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Compare A vs B", elapsed: 2.0)
        #expect(state == .running(elapsed: 2.0))
    }

    @Test("Approval card detection strips shortcut suffixes and surfaces buttons")
    func approvalCardDetection() {
        let rows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXHeading", description: "Run local check")
                    ])
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXStaticText", value: "正在等待输入"),
                        AXNode(role: "AXStaticText", value: "Run `swift test` in workspace?"),
                        AXNode(role: "AXButton", identifier: "tab_stop_allow", title: "允许，键盘快捷键为 ⌘↩", enabled: true),
                        AXNode(role: "AXButton", identifier: "tab_stop_always_allow", title: "Always allow, keyboard shortcut ⇧⌘↩", enabled: true),
                    ])
                ]),
            ]
        )
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Run local check", elapsed: 3.0)
        guard case .needsApproval(let prompt, let buttons) = state else {
            Issue.record("Expected .needsApproval, got \(state)")
            return
        }
        #expect(prompt.contains("Run `swift test`"))
        #expect(buttons == ["允许", "Always allow"])
    }

    @Test("Failed turn view returns .failed with error reason")
    func failedTurnDetection() {
        let rows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Something went wrong. Please try again.")
                    ])
                ])
            ]
        )
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: nil, elapsed: 1.0)
        #expect(state == .failed(reason: "Something went wrong. Please try again."))
    }

    @Test("Elided >64KB user heading guard and longest-text code widget extraction")
    func elidedUserHeadingAndCodeWidget() {
        let longCode = "```swift\nfunc answer() -> Int { return 42 }\n```"
        let rows = AXNode(
            role: "AXGroup",
            children: [
                // User row carrying misleading non-button `copy-button-copy-button` identifier on heading
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXHeading", identifier: "copy-button-copy-button", description: "Very long prompt...")
                    ])
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXStaticText", identifier: "thinkingBubbleHeader", value: "Analyzed request"),
                        AXNode(role: "AXButton", identifier: "code-widget", title: longCode, description: "Copy code", enabled: true),
                        AXNode(role: "AXGroup", children: [
                            AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true)
                        ]),
                    ])
                ]),
            ]
        )

        // Even with non-matching expectedPromptPrefix (elided >64KB), falls back to last user row cleanly.
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Prefix not in elided heading", elapsed: 4.0)
        guard case .done(let markdown, let steps) = state else {
            Issue.record("Expected .done, got \(state)")
            return
        }
        #expect(steps == ["Analyzed request"])
        #expect(markdown == longCode)
    }

    @Test("Mode, temp chat, folder chip, and TurnObserver backoff helpers")
    func modeTempChatFolderAndBackoff() {
        let pane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "chat-input-mode-assign", selected: true),
                AXNode(role: "AXButton", identifier: "chat-input-mode-ask", selected: false),
                AXNode(role: "AXButton", identifier: "tempChat_button", description: "Exit temporary chat", selected: true),
                AXNode(role: "AXButton", description: "Remove", enabled: true),
                AXNode(role: "AXButton", description: "my-repo", enabled: true),
            ]
        )
        #expect(GeminiSelectors.detectMode(in: pane) == .task)
        #expect(GeminiSelectors.isTempChatActive(in: pane) == true)
        #expect(GeminiSelectors.detectAttachedFolderName(in: pane) == "my-repo")

        // Ensure collapse_button with "Temporary chat" description is ignored in favor of tempChat_button.
        let toolbar = AXNode(
            role: "AXToolbar",
            children: [
                AXNode(role: "AXButton", identifier: "collapse_button", description: "Temporary chat"),
                AXNode(role: "AXButton", identifier: "tempChat_button", description: "Temporary chat"),
            ]
        )
        #expect(GeminiSelectors.findTempChatButton(in: toolbar)?.identifier == "tempChat_button")
        let tempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "Ask questions in a temporary chat"),
            ]
        )
        #expect(GeminiSelectors.findComposerInput(in: tempPane)?.description == "Ask questions in a temporary chat")

        #expect(TurnObserver.backoffDuration(attempt: 0) == 0.2)
        #expect(TurnObserver.backoffDuration(attempt: 1) == 0.4)
        #expect(TurnObserver.backoffDuration(attempt: 2) == 0.8)
        #expect(TurnObserver.backoffDuration(attempt: 3) == 1.6)
    }
}
