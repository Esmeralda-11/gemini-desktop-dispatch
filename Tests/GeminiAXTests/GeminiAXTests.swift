import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import Testing
import os

@testable import GeminiAX

@Suite("GeminiAX Fixtures, BookmarkReader, Selectors & Runtime Hardening")
struct GeminiAXTests {
    private func loadFixture(_ name: String) throws -> AXNode {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: name, withExtension: "json")
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AXNode.self, from: data)
    }

    private func makeProtobufField(_ fieldNumber: UInt64, string value: String) -> Data {
        var bytes: [UInt8] = []
        let tag = (fieldNumber << 3) | 2
        bytes.append(UInt8(tag & 0x7F))
        let utf8 = [UInt8](value.utf8)
        bytes.append(UInt8(utf8.count))
        bytes.append(contentsOf: utf8)
        return Data(bytes)
    }

    // MARK: - Existing Fixture & Selector Contracts

    private func rightPaneOf(_ window: AXNode) -> AXNode {
        guard let children = window.firstDescendant(where: { $0.role == "AXSplitGroup" })?.children,
            let idx = children.firstIndex(where: { $0.role == "AXSplitter" }), idx + 1 < children.count
        else { return window }
        return children[idx + 1]
    }

    @Test("Window skeleton fixture parses panes, sidebar, composer, and model selector")
    func windowSkeletonSelectors() throws {
        let window = try loadFixture("window_skeleton")

        let rightPane = rightPaneOf(window)
        let scrollAreas = GeminiSelectors.findScrollAreas(in: rightPane)
        #expect(scrollAreas.count == 2)

        let outline = try #require(window.firstDescendant { $0.role == "AXOutline" })
        let conversations = GeminiSelectors.extractSidebarConversations(from: outline)
        #expect(conversations.count == 1)
        #expect(conversations[0].id == "[REDACTED_ID]")
        #expect(conversations[0].selected == true)

        let newChat = try #require(window.firstDescendant(where: GeminiSelectors.isPrimaryNewChatNode))
        #expect(newChat.description == "New chat")

        let msBtn = try #require(rightPane.firstDescendant { $0.identifier == "tab_stop_model_selector" })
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
                        AXNode(
                            role: "AXButton", description: "Auto, Adapts to your needs", enabled: true, selected: true),
                        AXNode(role: "AXButton", description: "Everyday help, 4 Hydrogen", enabled: true),
                        AXNode(role: "AXButton", description: "Deeper analysis, 4 Neon", enabled: true),
                        AXNode(role: "AXButton", description: "Code & complex work, 4 Carbon", enabled: true),
                    ]
                )
            ]
        )
        #expect(GeminiSelectors.extractModelOptions(from: autoPopover).count == 4)
        let autoParsed = GeminiSelectors.parseModelSelectorDescription("Auto, Choose model")
        #expect(autoParsed.model == "auto")
        #expect(autoParsed.level == nil)
    }

    @Test("Chinese and English Thinking Level descriptions and nested popovers parse accurately")
    func localizedThinkingLevels() {
        #expect(GeminiSelectors.parseModelSelectorDescription("Neon 高，选择模型") == ("neon", "high"))
        #expect(GeminiSelectors.parseModelSelectorDescription("Carbon 中，选择模型") == ("carbon", "medium"))
        #expect(GeminiSelectors.parseModelSelectorDescription("Hydrogen 低，选择模型") == ("hydrogen", "low"))
        #expect(GeminiSelectors.parseModelSelectorDescription("Hydrogen高，选择模型") == ("hydrogen", "high"))
        #expect(GeminiSelectors.parseModelSelectorDescription("自动，选择模型") == ("auto", nil))

        let zhPopover = AXNode(
            role: "AXPopover",
            children: [
                AXNode(role: "AXButton", description: "低，快速高效", enabled: true),
                AXNode(role: "AXButton", description: "中，均衡深度", enabled: true, selected: true),
                AXNode(role: "AXButton", description: "高，更加深入", enabled: true),
            ]
        )
        let opts = GeminiSelectors.extractThinkingLevelOptions(from: zhPopover)
        #expect(opts.map(\.canonical) == ["low", "medium", "high"])
        #expect(opts.first(where: { $0.canonical == "medium" })?.selected == true)
    }

    @Test("Response turn fixture completes via copy-button and strips action bar & disclaimer")
    func responseTurnExtraction() throws {
        let turn = try loadFixture("response_turn")
        let state = GeminiSelectors.extractTurnState(from: turn, expectedPromptPrefix: nil, elapsed: 1.5)
        guard case .done(let markdown, let steps, _) = state else {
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
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(role: "AXHeading", description: "Compare A vs B")
                            ])
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(role: "AXStaticText", value: "Streaming partial table..."),
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", title: "Copy table",
                                    description: "Copy table", enabled: true),
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", title: "复制表格", description: "复制表格",
                                    enabled: true),
                            ])
                    ]),
            ]
        )
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Compare A vs B", elapsed: 2.0)
        #expect(state == .running(elapsed: 2.0))
    }

    @Test("Approval card detection strips shortcut suffixes and rejects Running/Continuing false positives")
    func approvalCardDetectionAndWordBoundaries() {
        let rows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(role: "AXHeading", description: "Run local check")
                            ])
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(role: "AXStaticText", value: "正在等待输入"),
                                AXNode(role: "AXStaticText", value: "Run `swift test` in workspace?"),
                                AXNode(
                                    role: "AXButton", identifier: "tab_stop_allow", title: "允许，键盘快捷键为 ⌘↩", enabled: true
                                ),
                                AXNode(
                                    role: "AXButton", identifier: "tab_stop_always_allow",
                                    title: "Always allow, keyboard shortcut ⇧⌘↩", enabled: true),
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

        // Regression: "Running..." / "Running tests" / "Continuing..." / "运行中..." must NEVER trigger approval!
        let runningStatusRows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(role: "AXHeading", description: "Build project")
                            ])
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(
                                    role: "AXButton", identifier: "tab_stop_tool_status", title: "Running...",
                                    enabled: true),
                                AXNode(role: "AXButton", title: "Running tests", enabled: true),
                                AXNode(role: "AXButton", title: "Continuing...", enabled: true),
                                AXNode(role: "AXButton", title: "运行中...", enabled: true),
                                AXNode(role: "AXButton", title: "正在运行", enabled: true),
                            ])
                    ]),
            ]
        )
        let runningState = GeminiSelectors.extractTurnState(
            from: runningStatusRows,
            expectedPromptPrefix: "Build project",
            elapsed: 4.5
        )
        #expect(runningState == .running(elapsed: 4.5))

        // Direct boundary assertions
        #expect(GeminiSelectors.matchesApprovalLabel("Run") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("Run command") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("Allow once") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("Always allow") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("Approve") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("Continue") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("允许") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("始终允许") == true)
        #expect(GeminiSelectors.matchesApprovalLabel("运行") == true)

        #expect(GeminiSelectors.matchesApprovalLabel("Running...") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("Running command") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("Continuing...") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("Allowed") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("Approved") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("Disallow") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("运行中...") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("正在运行") == false)
        #expect(GeminiSelectors.matchesApprovalLabel("不允许") == false)
    }

    @Test("Failed turn view is scoped strictly to latest turn and ignores historical failures")
    func failedTurnScopedToLatestTurn() {
        // Standalone failed turn still returns .failed.
        let singleFail = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(
                                    role: "AXGroup", identifier: "chat.failedTurnErrorView",
                                    description: "Something went wrong. Please try again.")
                            ])
                    ])
            ]
        )
        #expect(
            GeminiSelectors.extractTurnState(from: singleFail, expectedPromptPrefix: nil, elapsed: 1.0)
                == .failed(reason: "Something went wrong. Please try again.")
        )

        // Multi-turn: Turn 1 failed, Turn 2 succeeded -> MUST return .done (NOT historical .failed).
        let multiTurnRecovered = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 1 prompt")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Old network timeout")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 2 prompt")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Fresh Turn 2 answer"),
                        AXNode(
                            role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true),
                    ]),
            ]
        )
        let recoveredState = GeminiSelectors.extractTurnState(
            from: multiTurnRecovered,
            expectedPromptPrefix: "Turn 2 prompt",
            elapsed: 2.0
        )
        #expect(recoveredState == .done(markdown: "Fresh Turn 2 answer", steps: []))

        // Multi-turn: Turn 1 failed, Turn 2 still running (no assistant row yet) -> MUST return .running!
        let multiTurnStillRunning = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 1 prompt")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Old network timeout")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Turn 2 prompt")
                    ]),
            ]
        )
        let pendingState = GeminiSelectors.extractTurnState(
            from: multiTurnStillRunning,
            expectedPromptPrefix: "Turn 2 prompt",
            elapsed: 1.5
        )
        #expect(pendingState == .running(elapsed: 1.5))
    }

    @Test("Elided >64KB user heading guard and code widget extraction")
    func elidedUserHeadingAndCodeWidget() {
        let longCode = "```swift\nfunc answer() -> Int { return 42 }\n```"
        let rows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(
                                    role: "AXHeading", identifier: "copy-button-copy-button",
                                    description: "Very long prompt...")
                            ])
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXCell",
                            children: [
                                AXNode(
                                    role: "AXStaticText", identifier: "thinkingBubbleHeader", value: "Analyzed request"),
                                AXNode(
                                    role: "AXButton", identifier: "code-widget", title: longCode,
                                    description: "Copy code", enabled: true),
                                AXNode(
                                    role: "AXGroup",
                                    children: [
                                        AXNode(
                                            role: "AXButton", identifier: "copy-button", description: "Copy response",
                                            enabled: true)
                                    ]),
                            ])
                    ]),
            ]
        )

        let state = GeminiSelectors.extractTurnState(
            from: rows, expectedPromptPrefix: "Prefix not in elided heading", elapsed: 4.0)
        guard case .done(let markdown, let steps, _) = state else {
            Issue.record("Expected .done, got \(state)")
            return
        }
        #expect(steps == ["Analyzed request"])
        #expect(markdown == longCode)
    }

    @Test("Mode, persistent blank-chat guard against user-opened temp chat, folder chip, and backoff helpers")
    func modeTempChatFolderAndBackoff() {
        let pane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "chat-input-mode-assign", selected: true),
                AXNode(role: "AXButton", identifier: "chat-input-mode-ask", selected: false),
                AXNode(
                    role: "AXButton", identifier: "tempChat_button", description: "Exit temporary chat", selected: true),
                AXNode(role: "AXButton", description: "Remove", enabled: true),
                AXNode(role: "AXButton", description: "my-repo", enabled: true),
            ]
        )
        #expect(GeminiSelectors.detectMode(in: pane) == .task)
        #expect(GeminiSelectors.detectAttachedFolderName(in: pane) == "my-repo")
        // Active user-opened temporary chat toggle blocks blank persistent new-chat readiness until exited.
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: pane) == true)
        #expect(GeminiSelectors.isBlankNewChatReady(in: pane, for: .ask) == false)

        // Unselected tempChat_button and spoofed collapse_button never trigger non-persistent view guard.
        let normalToolbar = AXNode(
            role: "AXToolbar",
            children: [
                AXNode(role: "AXButton", identifier: "collapse_button", description: "Exit temporary chat"),
                AXNode(role: "AXButton", identifier: "tempChat_button", description: "Temporary chat", selected: false),
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: normalToolbar) == false)

        // Chinese & English user-opened temporary chat composers are NOT accepted as ready persistent blank chats.
        let zhTempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "在临时对话中提问")
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: zhTempPane) == true)
        #expect(GeminiSelectors.isBlankNewChatReady(in: zhTempPane, for: .ask) == false)

        let enTempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "Ask questions in a temporary chat")
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: enTempPane) == true)
        #expect(GeminiSelectors.isBlankNewChatReady(in: enTempPane, for: .ask) == false)

        let zhLivePostSendTempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "通过临时对话提问", value: "")
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: zhLivePostSendTempPane) == true)
        #expect(GeminiSelectors.isBlankNewChatReady(in: zhLivePostSendTempPane, for: .ask) == false)

        // Persistent chat composer whose user-typed draft text mentions "临时对话" must NOT false-positive!
        let persistentDraftPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "问问 Gemini", value: "请帮我写一个临时对话功能")
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: persistentDraftPane) == false)
        #expect(GeminiSelectors.isBlankNewChatReady(in: persistentDraftPane, for: .ask) == true)

        // [V5.1 Blind-Review P1-1 & P2-1] Exit button shortcut suffix stripping, sidebar AXOutline pruning,
        // static banner detection, and empty sidebar conversation ID filtering:
        let zhExitShortcutBtn = AXNode(role: "AXButton", identifier: "tempChat_button", description: "关闭临时对话，键盘快捷键为 ⌘T")
        let enExitShortcutBtn = AXNode(role: "AXButton", description: "Exit temporary chat (⇧⌘T)")
        let unselectedTempBtn = AXNode(
            role: "AXButton", identifier: "tempChat_button", description: "开启临时对话，键盘快捷键为 ⌘T", selected: false)
        let sidebarTitledExit = AXNode(
            role: "AXButton", identifier: "sidebar.conversation.c_fake", description: "关闭临时对话")
        #expect(GeminiSelectors.isActiveExitTempChatButton(zhExitShortcutBtn) == true)
        #expect(GeminiSelectors.isActiveExitTempChatButton(enExitShortcutBtn) == true)
        #expect(GeminiSelectors.isActiveExitTempChatButton(unselectedTempBtn) == false)
        #expect(GeminiSelectors.isActiveExitTempChatButton(sidebarTitledExit) == false)

        // Half-hydrated Task composer (no mode buttons yet, but Task folder button/placeholder present) must NOT be treated as blank Ask ready!
        let halfHydratedTaskPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "Folder", enabled: true),
                AXNode(role: "AXTextArea", description: "Assign a task"),
            ]
        )
        #expect(GeminiSelectors.detectMode(in: halfHydratedTaskPane) == .task)
        #expect(GeminiSelectors.isBlankNewChatReady(in: halfHydratedTaskPane, for: .ask) == false)

        let sidebarNamedTemp = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXOutline",
                    children: [
                        AXNode(role: "AXRow", children: [AXNode(role: "AXStaticText", title: "临时对话")]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXButton", identifier: "sidebar.conversation.", description: "Empty ID")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(
                                    role: "AXButton", identifier: "sidebar.conversation.c_valid_1",
                                    description: "Valid Chat")
                            ]),
                    ]
                ),
                AXNode(role: "AXTextArea", description: "问问 Gemini"),
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: sidebarNamedTemp) == false)
        #expect(GeminiSelectors.extractSidebarConversations(from: sidebarNamedTemp).map(\.id) == ["c_valid_1"])

        let bannerTempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXStaticText", value: "Temporary chats won't appear in recent chats")
            ]
        )
        #expect(GeminiSelectors.isUserOpenedTemporaryChatView(in: bannerTempPane) == true)
    }

    // MARK: - Zero-UI CoreFoundation BookmarkReader Tests

    @Test("BookmarkReader parses account_config protobuf field 4 and rejects invalid/corrupt payloads")
    func accountConfigProtobufParsing() {
        // Field 1 (varint = 7), Field 2 (string email ignored), Field 4 (active alias "user3")
        var payload = Data([0x08, 0x07])
        payload.append(makeProtobufField(2, string: "ignored@example.com"))
        payload.append(makeProtobufField(4, string: "user3"))
        #expect(BookmarkReader.parseAccountConfigActiveAlias(payload) == "user3")

        // Invalid alias format in field 4 must be rejected.
        let invalidAlias = makeProtobufField(4, string: "admin_user")
        #expect(BookmarkReader.parseAccountConfigActiveAlias(invalidAlias) == nil)

        // Truncated varint / length must return nil safely without trapping.
        #expect(BookmarkReader.parseAccountConfigActiveAlias(Data([0x22, 0xFF])) == nil)
        #expect(BookmarkReader.parseAccountConfigActiveAlias(Data()) == nil)
    }

    @Test("BookmarkReader decodes real macOS bookmarks zero-UI, honors active account, and deduplicates")
    func bookmarkReaderZeroUIPlistAndResolution() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-bm-test-\(UUID().uuidString)")
        let appSup = root.appendingPathComponent("AppSupport")
        let caches = root.appendingPathComponent("Caches")
        let dirAlpha = root.appendingPathComponent("alpha-repo")
        let dirBeta = root.appendingPathComponent("beta-repo")
        let dirOtherUser = root.appendingPathComponent("other-user-repo")
        defer { try? fm.removeItem(at: root) }

        try fm.createDirectory(at: appSup, withIntermediateDirectories: true)
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirAlpha, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirBeta, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirOtherUser, withIntermediateDirectories: true)

        let bmAlpha = try dirAlpha.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let bmBeta = try dirBeta.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let bmOther = try dirOtherUser.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)

        // Decode individual bookmark zero-UI and verify corrupt blobs never resolve to "/".
        let decodedAlpha = try #require(BookmarkReader.decodeBookmarkPath(bmAlpha))
        #expect(BookmarkReader.normalizePath(decodedAlpha) == BookmarkReader.normalizePath(dirAlpha.path))
        #expect(BookmarkReader.decodeBookmarkPath(Data([0x01, 0x02, 0x03])) == nil)
        #expect(BookmarkReader.decodeBookmarkPath(Data("book".utf8)) == nil)

        // Write synthetic plist with user1 (other) and user9 (active, with duplicate bookmark for alpha).
        let plistURL = root.appendingPathComponent("com.google.GeminiMacOS.plist")
        let plistDict: [String: Any] = [
            "user1_connected_folders_bookmarks": ["other": bmOther],
            "user9_connected_folders_bookmarks": [
                "alpha1": bmAlpha,
                "alphaDup": bmAlpha,
                "beta": bmBeta,
                "badBlob": Data([0x01, 0x02, 0x03]),
            ],
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0)
        try plistData.write(to: plistURL)

        // Tier 1: account_config selects user9.
        let acURL = appSup.appendingPathComponent("account_config")
        try makeProtobufField(4, string: "user9").write(to: acURL)

        let entries = BookmarkReader.readAuthorizedFolders(
            plistURL: plistURL,
            appSupportDir: appSup,
            cachesDir: caches
        )
        #expect(entries.count == 2)
        #expect(entries.map(\.name) == ["alpha-repo", "beta-repo"])
        #expect(entries[0].path == BookmarkReader.normalizePath(dirAlpha.path))
        #expect(entries[1].path == BookmarkReader.normalizePath(dirBeta.path))

        // Tier 3 fallback: Data/user*/auth stat-only mtime (never reads auth contents).
        try fm.removeItem(at: acURL)
        let authUser1 = appSup.appendingPathComponent("Data/user1/auth")
        let authUser4 = appSup.appendingPathComponent("Data/user4/auth")
        try fm.createDirectory(at: authUser1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: authUser4.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("opaque".utf8).write(to: authUser1)
        try Data("opaque".utf8).write(to: authUser4)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: authUser1.path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2000)], ofItemAtPath: authUser4.path)
        let (authAlias, authSource) = BookmarkReader.detectActiveUserAlias(
            plistDict: plistDict,
            appSupportDir: appSup,
            cachesDir: caches
        )
        #expect(authAlias == "user4")
        #expect(authSource == .authMtime)

        // Tier 2 fallback: Caches/user*/ChatInfo2.store-wal mtime outranks Tier 3.
        let storeUser3 = caches.appendingPathComponent("user3/ChatInfo2.store-wal")
        try fm.createDirectory(at: storeUser3.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: storeUser3)
        let (chatAlias, chatSource) = BookmarkReader.detectActiveUserAlias(
            plistDict: plistDict,
            appSupportDir: appSup,
            cachesDir: caches
        )
        #expect(chatAlias == "user3")
        #expect(chatSource == .chatStoreMtime)

        // Tier 4 fallback: remove Tier 2/3 artifacts; scanner picks user9 (highest non-empty userN).
        try fm.removeItem(at: caches.appendingPathComponent("user3"))
        try fm.removeItem(at: appSup.appendingPathComponent("Data"))
        let (fallbackAlias, fallbackSource) = BookmarkReader.detectActiveUserAlias(
            plistDict: plistDict,
            appSupportDir: appSup,
            cachesDir: caches
        )
        #expect(fallbackAlias == "user9")
        #expect(fallbackSource == .plistKeys)
    }

    @Test("BookmarkReader enforces exact normalized path matching and forbids basename matching")
    func exactAuthorizedFolderValidation() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-exact-\(UUID().uuidString)")
        let authorizedDir = root.appendingPathComponent("allowed/my-repo")
        let impostorDir = root.appendingPathComponent("untrusted/my-repo")
        let childDir = authorizedDir.appendingPathComponent("subpkg")
        defer { try? fm.removeItem(at: root) }

        try fm.createDirectory(at: childDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: impostorDir, withIntermediateDirectories: true)

        let authorized = [AuthorizedFolderEntry(path: BookmarkReader.normalizePath(authorizedDir.path))]

        // Exact path (including trailing slash) succeeds.
        let matched = try BookmarkReader.validateAuthorizedFolder(
            authorizedDir.path + "/", authorizedFolders: authorized)
        #expect(matched.path == BookmarkReader.normalizePath(authorizedDir.path))

        // Basename-only MUST throw DriverError.unauthorizedFolder.
        #expect(throws: DriverError.self) {
            _ = try BookmarkReader.validateAuthorizedFolder("my-repo", authorizedFolders: authorized)
        }

        // Same-basename DIFFERENT directory MUST throw DriverError.unauthorizedFolder!
        do {
            _ = try BookmarkReader.validateAuthorizedFolder(impostorDir.path, authorizedFolders: authorized)
            Issue.record("Expected unauthorizedFolder for same-basename impostor path")
        } catch let err as DriverError {
            #expect(err.errorCode == "FOLDER_NOT_AUTHORIZED")
            if case .unauthorizedFolder = err {
            } else {
                Issue.record("Wrong DriverError case: \(err)")
            }
        }

        // Child directory of authorized folder is rejected with helpful parent hint.
        do {
            _ = try BookmarkReader.validateAuthorizedFolder(childDir.path, authorizedFolders: authorized)
            Issue.record("Expected unauthorizedFolder for unauthorized child subpath")
        } catch let err as DriverError {
            #expect(err.errorCode == "FOLDER_NOT_AUTHORIZED")
            #expect(err.localizedDescription.contains("Hint: path is inside authorized folder"))
        }
    }

    @Test(
        "GeminiDriver doctor(includeModels:includeFolders:) v5.8.1 zero-popover passive report & unauthorized guard"
    )
    func driverDoctorAndZeroUIUnauthorizedGuard() async {
        let mockFolders = [
            AuthorizedFolderEntry(path: "/tmp/gdd-authorized-alpha", name: "gdd-authorized-alpha")
        ]
        #expect(GeminiDriver.driverVersion == "5.8.1")

        // Default zero-popover doctor(includeModels: true): on cold cache, never actively pops open
        // Gemini.app NSPopover / Thinking Level popover and never poisons the PID cache.
        let passiveDriver = GeminiDriver(folderProvider: { mockFolders })
        let seeded = await passiveDriver.resolveModelCapabilities(for: 9876) {
            (
                models: ["auto", "hydrogen", "carbon"],
                levelsByModel: ["auto": [], "hydrogen": ["low", "medium", "high"], "carbon": ["low", "high"]]
            )
        }
        #expect(seeded.models == ["auto", "hydrogen", "carbon"])
        await passiveDriver.clearCachedCapabilities()
        let passiveReport = await passiveDriver.doctor(includeModels: true, includeFolders: true)
        #expect(passiveReport.version == "5.8.1")
        #expect(passiveReport.focusPreserved == true)
        #expect(passiveReport.availableModels.contains("auto"))
        #expect(passiveReport.availableModels.contains("hydrogen"))
        #expect(passiveReport.availableModels.contains("neon"))
        #expect(passiveReport.availableModels.contains("carbon"))
        #expect(passiveReport.availableLevelsByModel["auto"] == [])
        #expect(passiveReport.availableLevelsByModel["carbon"] == ["low", "medium", "high"])
        #expect(passiveReport.authorizedFolders == mockFolders)
        if let runningPID = AXClient().runningApp()?.processIdentifier {
            // Cold passive doctor must NOT write synthetic static entries into the live PID capability cache.
            #expect(await passiveDriver.cachedCapabilities(for: runningPID) == nil)
        }

        let reportWithoutFolders = await passiveDriver.doctor(includeModels: false, includeFolders: false)
        #expect(reportWithoutFolders.version == "5.8.1")
        #expect(reportWithoutFolders.availableModels.isEmpty)
        #expect(reportWithoutFolders.authorizedFolders.isEmpty)

        // Submitting Task mode with unauthorized path throws immediately BEFORE touching UI or AX!
        do {
            _ = try await passiveDriver.submit(
                SubmitRequest(
                    prompt: "hello",
                    mode: .task,
                    folder: "/tmp/definitely-not-authorized/gdd-authorized-alpha"
                )
            )
            Issue.record("Expected DriverError.unauthorizedFolder")
        } catch let err as DriverError {
            #expect(err.errorCode == "FOLDER_NOT_AUTHORIZED")
            if case .unauthorizedFolder = err {
            } else {
                Issue.record("Expected .unauthorizedFolder, got \(err)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    // MARK: - Popup Menu Scoping, Folder Matching & Fast-Skip

    @Test("Popup menu scanner excludes top macOS AXMenuBar and matches folder items by exact path only")
    func popupMenuScopingAndExactMatching() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("gdd-menu-\(UUID().uuidString)")
        let realRepo = root.appendingPathComponent("work/Window")
        let otherRepo = root.appendingPathComponent("other/Window")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: realRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: otherRepo, withIntermediateDirectories: true)

        let normReal = BookmarkReader.normalizePath(realRepo.path)
        let normOther = BookmarkReader.normalizePath(otherRepo.path)

        let appTree = AXNode(
            role: "AXApplication",
            children: [
                // Top macOS menu bar MUST be completely ignored even if an item has title "Window".
                AXNode(
                    role: "AXMenuBar",
                    children: [
                        AXNode(
                            role: "AXMenuBarItem",
                            title: "Window",
                            children: [
                                AXNode(
                                    role: "AXMenu",
                                    children: [
                                        AXNode(role: "AXMenuItem", title: "Window", value: normReal, enabled: true)
                                    ]
                                )
                            ]
                        )
                    ]
                ),
                // Actual open ConnectedFolderNSMenu popup.
                AXNode(
                    role: "AXMenu",
                    children: [
                        AXNode(role: "AXMenuItem", title: "Window", value: normOther, enabled: true),
                        AXNode(role: "AXMenuItem", title: "Window", value: normReal, enabled: true),
                        AXNode(role: "AXMenuItem", title: "Add new folder...", enabled: true),
                        AXNode(
                            role: "AXMenuItem", identifier: "performAction", title: "Window", value: normReal,
                            enabled: true),
                    ]
                ),
            ]
        )

        let popupMenu = try #require(appTree.children?.first { $0.role == "AXMenu" })
        let items = popupMenu.descendants {
            $0.role == "AXMenuItem" && $0.identifier != "performAction" && $0.enabled != false
                && (($0.value ?? "").hasPrefix("/") || ($0.value ?? "").hasPrefix("~"))
        }
        // Must contain ONLY the 2 valid folder items (excluding Add new folder & performAction).
        #expect(items.count == 2)
        #expect(GeminiSelectors.matchFolderMenuItem(items[0], normalizedTargetPath: normReal) == false)
        #expect(GeminiSelectors.matchFolderMenuItem(items[1], normalizedTargetPath: normReal) == true)

        // Fast-skip must NOT trigger when two authorized folders share the same basename "Window"!
        let duplicateNameAuth = [
            AuthorizedFolderEntry(path: normReal, name: "Window"),
            AuthorizedFolderEntry(path: normOther, name: "Window"),
        ]
        #expect(
            GeminiSelectors.canFastSkipAttachedFolder(
                currentAttachedName: "Window",
                targetFolder: duplicateNameAuth[0],
                authorizedFolders: duplicateNameAuth
            ) == false
        )

        // Fast-skip DOES trigger (0 menu opens!) when name is unique and matches target path.
        let uniqueAuth = [AuthorizedFolderEntry(path: normReal, name: "Window")]
        #expect(
            GeminiSelectors.canFastSkipAttachedFolder(
                currentAttachedName: "Window",
                targetFolder: uniqueAuth[0],
                authorizedFolders: uniqueAuth
            ) == true
        )
    }

    // MARK: - Window Minimized Selection & Non-Blocking Process Helper

    @Test("Window selection skips minimized windows and prefers non-minimized >= 400x300 windows")
    func minimizedWindowSelection() {
        let candidates: [AXClient.WindowCandidate] = [
            .init(index: 0, size: CGSize(width: 1200, height: 800), isMinimized: true),
            .init(index: 1, size: CGSize(width: 200, height: 100), isMinimized: false),
            .init(index: 2, size: CGSize(width: 900, height: 700), isMinimized: false),
        ]
        #expect(AXClient.selectBestWindowIndex(from: candidates) == 2)

        let allMinimized: [AXClient.WindowCandidate] = [
            .init(index: 0, size: CGSize(width: 1200, height: 800), isMinimized: true)
        ]
        #expect(AXClient.selectBestWindowIndex(from: allMinimized) == nil)
    }

    @Test("runProcessAsync finishes asynchronously without blocking and responds to task cancellation")
    func runProcessAsyncAndCancellation() async throws {
        try await AXClient.runProcessAsync(executablePath: "/usr/bin/true", arguments: [])

        let sleeper = Task {
            try await AXClient.runProcessAsync(executablePath: "/bin/sleep", arguments: ["5"])
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        sleeper.cancel()
        // Should exit well before 5s because onCancel terminates the subprocess.
        let start = Date()
        _ = try? await sleeper.value
        #expect(Date().timeIntervalSince(start) < 1.5)
    }

    // MARK: - 3x Transient WINDOW_NOT_FOUND Reconnect Tests

    @Test("Transient read reconnect retries up to 3 times and throws transientWindowLost on exhaustion")
    func transientReadReconnectBehavior() async throws {
        #expect(GeminiDriver.transientReadBackoffNanoseconds == [150_000_000, 300_000_000, 500_000_000])

        // 1. Succeeds on retry #2 after 2 transient errors.
        let attemptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let retryCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let recovered: TurnState = try await GeminiDriver.executeReadWithTransientReconnect(
            backoffNanoseconds: [1_000_000, 1_000_000, 1_000_000],
            onBeforeRetry: { _ in
                retryCounter.withLock { $0 += 1 }
            },
            operation: {
                let n = attemptCounter.withLock { c -> Int in
                    c += 1
                    return c
                }
                if n <= 2 {
                    throw DriverError.unavailable("window transiently hidden")
                }
                return .done(markdown: "ok", steps: [])
            }
        )
        #expect(recovered == .done(markdown: "ok", steps: []))
        #expect(attemptCounter.withLock { $0 } == 3)
        #expect(retryCounter.withLock { $0 } == 2)

        // 2. Exhausting all 3 retries throws DriverError.transientWindowLost (WINDOW_NOT_FOUND).
        let failAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            let _: TurnState = try await GeminiDriver.executeReadWithTransientReconnect(
                backoffNanoseconds: [1_000_000, 1_000_000, 1_000_000],
                operation: {
                    failAttempts.withLock { $0 += 1 }
                    throw DriverError.unavailable("window missing")
                }
            )
            Issue.record("Expected DriverError.transientWindowLost")
        } catch let err as DriverError {
            #expect(err.errorCode == "WINDOW_NOT_FOUND")
            #expect(err.isRecoverableTransient == true)
            #expect(failAttempts.withLock { $0 } == 4)  // 1 initial + 3 retries
        }

        // 3. Ordinary transientWindowLost (not hidden) retries 3 times before throwing.
        let lostAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            let _: TurnState = try await GeminiDriver.executeReadWithTransientReconnect(
                backoffNanoseconds: [1_000_000, 1_000_000, 1_000_000],
                operation: {
                    lostAttempts.withLock { $0 += 1 }
                    throw DriverError.transientWindowLost("window momentarily lost")
                }
            )
            Issue.record("Expected DriverError.transientWindowLost after retries")
        } catch let err as DriverError {
            #expect(err.errorCode == "WINDOW_NOT_FOUND")
            #expect(lostAttempts.withLock { $0 } == 4)
        }

        // 4. Non-transient errors do NOT retry.
        let nonTransientAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            let _: TurnState = try await GeminiDriver.executeReadWithTransientReconnect(
                backoffNanoseconds: [1_000_000, 1_000_000, 1_000_000],
                operation: {
                    nonTransientAttempts.withLock { $0 += 1 }
                    throw DriverError.unauthorizedFolder("denied")
                }
            )
            Issue.record("Expected immediate unauthorizedFolder")
        } catch let err as DriverError {
            #expect(err.errorCode == "FOLDER_NOT_AUTHORIZED")
            #expect(nonTransientAttempts.withLock { $0 } == 1)
        }
    }

    // MARK: - TurnObserver WaitGate Race & Cancellation Tests

    @Test("TurnObserver.WaitGate preserves real resolution boolean across all install/finish orderings")
    func turnObserverWaitGateRaceFix() async {
        // finish(false) BEFORE install MUST return false (never hardcoded true!).
        let gateEarlyFalse = TurnObserver.WaitGate()
        gateEarlyFalse.finish(changed: false)
        let resEarlyFalse = await withCheckedContinuation { cont in
            gateEarlyFalse.install(cont)
        }
        #expect(resEarlyFalse == false)

        // finish(true) BEFORE install returns true, ignoring subsequent finish(false).
        let gateEarlyTrue = TurnObserver.WaitGate()
        gateEarlyTrue.finish(changed: true)
        gateEarlyTrue.finish(changed: false)
        let resEarlyTrue = await withCheckedContinuation { cont in
            gateEarlyTrue.install(cont)
        }
        #expect(resEarlyTrue == true)

        // install BEFORE finish(false) returns false cleanly.
        let gateNormalFalse = TurnObserver.WaitGate()
        let resNormalFalse = await withCheckedContinuation { cont in
            gateNormalFalse.install(cont)
            DispatchQueue.global().async {
                gateNormalFalse.finish(changed: false)
            }
        }
        #expect(resNormalFalse == false)

        // Invalid PID (-1) causes AXObserverCreate failure and MUST return false (not true).
        let dummyEl = AXUIElementCreateSystemWide()
        let invalidPidResult = await TurnObserver.waitForChange(pid: -1, element: dummyEl, timeout: 0.1)
        #expect(invalidPidResult == false)

        // Pre-cancelled Task returns false immediately without waiting.
        let cancelledTask = Task { () -> Bool in
            withUnsafeCurrentTask { _ in }
            await Task.yield()
            return await TurnObserver.waitForChange(pid: -1, element: dummyEl, timeout: 5.0)
        }
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult == false)
    }

    @Test("SubmitResult populates appliedMode and appliedFolder cleanly")
    func submitResultAppliedFields() {
        let res = SubmitResult(
            conversation: ConversationRef(id: "conv-1", title: "Demo"),
            appliedModel: "carbon",
            appliedLevel: nil,
            appliedMode: .task,
            appliedFolder: "/tmp/work-repo"
        )
        #expect(res.appliedMode == .task)
        #expect(res.appliedFolder == "/tmp/work-repo")
        #expect(res.appliedModel == "carbon")
        #expect(res.appliedLevel == nil)
    }

    // MARK: - v3.0.0 State Machine, Shallow Probe, PID Cache & Event Wakeup Tests

    @Test("Strict Ask vs Task model/level state machine forces level=nil in Task mode and preserves level in Ask mode")
    func taskVsAskEffectiveTargetLevelStateMachine() {
        // Task mode with requested level MUST force nil + clean skip note (0 secondary popovers).
        let taskHigh = GeminiDriver.effectiveTargetLevel(mode: .task, model: "carbon", requestedLevel: "high")
        #expect(taskHigh.level == nil)
        #expect(taskHigh.note == "Task mode selects model only; thinking level 'high' skipped")

        let taskLocalized = GeminiDriver.effectiveTargetLevel(mode: .task, model: "neon", requestedLevel: "中")
        #expect(taskLocalized.level == nil)
        #expect(taskLocalized.note == "Task mode selects model only; thinking level 'medium' skipped")

        let taskAlias = GeminiDriver.effectiveTargetLevel(mode: .task, model: "hydrogen", requestedLevel: "lo")
        #expect(taskAlias.level == nil)
        #expect(taskAlias.note == "Task mode selects model only; thinking level 'low' skipped")

        // Task mode with nil or whitespace requestedLevel returns (nil, nil) with 0 spurious warnings.
        let taskNil = GeminiDriver.effectiveTargetLevel(mode: .task, model: "carbon", requestedLevel: nil)
        #expect(taskNil.level == nil)
        #expect(taskNil.note == nil)

        let taskBlank = GeminiDriver.effectiveTargetLevel(mode: .task, model: "carbon", requestedLevel: "   ")
        #expect(taskBlank.level == nil)
        #expect(taskBlank.note == nil)

        // Ask mode preserves normalized thinking level for non-auto models.
        let askHigh = GeminiDriver.effectiveTargetLevel(mode: .ask, model: "carbon", requestedLevel: "high")
        #expect(askHigh.level == "high")
        #expect(askHigh.note == nil)

        let askMediumZh = GeminiDriver.effectiveTargetLevel(mode: .ask, model: "neon", requestedLevel: "中")
        #expect(askMediumZh.level == "medium")
        #expect(askMediumZh.note == nil)

        let askLowAlias = GeminiDriver.effectiveTargetLevel(mode: .ask, model: "hydrogen", requestedLevel: "lo")
        #expect(askLowAlias.level == "low")
        #expect(askLowAlias.note == nil)

        let askNoLevel = GeminiDriver.effectiveTargetLevel(mode: .ask, model: "hydrogen", requestedLevel: nil)
        #expect(askNoLevel.level == nil)
        #expect(askNoLevel.note == nil)

        // Ask mode skips thinking level when model is "auto".
        let askAuto = GeminiDriver.effectiveTargetLevel(mode: .ask, model: "auto", requestedLevel: "high")
        #expect(askAuto.level == nil)
        #expect(askAuto.note == nil)
    }

    @Test("quickTurnProbe short-circuits .generating and triggers .needsFullRead on stop absence or approval buttons")
    func quickTurnProbeShortCircuitAndApprovalTriggers() throws {
        // 1. Real window_skeleton fixture has NO stop_button -> .needsFullRead.
        let window = try loadFixture("window_skeleton")
        let baseRightPane = rightPaneOf(window)
        #expect(GeminiSelectors.quickTurnProbe(in: baseRightPane) == .needsFullRead)

        // 2. Real response_turn fixture (completed with copy-button, no stop_button) -> .needsFullRead.
        let completedTurn = try loadFixture("response_turn")
        #expect(GeminiSelectors.quickTurnProbe(in: completedTurn) == .needsFullRead)

        // 3. Inject stop_button into window_skeleton rightPane -> short-circuits to .generating!
        var streamingPane = baseRightPane
        var streamingChildren = streamingPane.children ?? []
        streamingChildren.append(
            AXNode(role: "AXButton", identifier: "stop_button", description: "Stop generating", enabled: true))
        streamingPane.children = streamingChildren
        #expect(GeminiSelectors.quickTurnProbe(in: streamingPane) == .generating)

        // 4. Localized Chinese "停止生成" button without identifier also detects .generating.
        let zhStreamingPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "停止生成", enabled: true),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXHeading", description: "分析日志")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXStaticText", value: "正在分析中..."),
                                AXNode(role: "AXButton", title: "Running...", enabled: true),
                                AXNode(role: "AXButton", title: "Continuing...", enabled: true),
                                AXNode(role: "AXButton", title: "运行中...", enabled: true),
                            ]),
                    ]),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: zhStreamingPane, expectedPromptPrefix: "分析日志") == .generating)

        // 5. Stop button present + approval button in trailing AXRow -> MUST return .needsFullRead!
        let approvalInRowPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXHeading", description: "Run local check")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXStaticText", value: "Run command?"),
                                AXNode(role: "AXButton", title: "允许，键盘快捷键为 ⌘↩", enabled: true),
                                AXNode(role: "AXButton", title: "Always allow, keyboard shortcut ⇧⌘↩", enabled: true),
                            ]),
                    ]),
            ]
        )
        #expect(
            GeminiSelectors.quickTurnProbe(in: approvalInRowPane, expectedPromptPrefix: "Run local check")
                == .needsFullRead)

        // 6. Stop button present + direct approval button (row-less shallow snap) -> .needsFullRead!
        let approvalDirectPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(role: "AXButton", title: "Approve", enabled: true),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: approvalDirectPane) == .needsFullRead)

        // 7. Stop button present + "正在等待输入" prompt without buttons -> .needsFullRead!
        let waitingPromptPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(role: "AXStaticText", value: "正在等待输入"),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: waitingPromptPane) == .needsFullRead)

        // 8. Multi-turn isolation: Turn 1 had historical Allow + copy-button + error, Turn 2 is actively streaming -> .generating!
        let multiTurnStreamingPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXHeading", description: "Turn 1 prompt")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXButton", title: "Allow", enabled: true),
                                AXNode(
                                    role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Old error"),
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", description: "Copy response",
                                    enabled: true),
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXHeading", description: "Turn 2 prompt")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXStaticText", value: "Streaming Turn 2...")
                            ]),
                    ]),
            ]
        )
        #expect(
            GeminiSelectors.quickTurnProbe(in: multiTurnStreamingPane, expectedPromptPrefix: "Turn 2 prompt")
                == .generating)

        // 9. Attached Task-mode folder literally named "Run" (after Remove button) must NOT defeat .generating!
        let runFolderChipPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(role: "AXButton", description: "Remove", enabled: true),
                AXNode(role: "AXButton", description: "Run", enabled: true),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: runFolderChipPane) == .generating)

        // 10. Copy-button or error appearing in trailing Turn 2 row even before stop_button fades -> .needsFullRead!
        let finishedWithCopyPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop", enabled: true),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXHeading", description: "Turn 2 prompt")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXStaticText", value: "Done answer"),
                                AXNode(
                                    role: "AXButton", identifier: "copy-button", description: "Copy response",
                                    enabled: true),
                            ]),
                    ]),
            ]
        )
        #expect(
            GeminiSelectors.quickTurnProbe(in: finishedWithCopyPane, expectedPromptPrefix: "Turn 2 prompt")
                == .needsFullRead)
    }

    @Test("PID-scoped model capability cache hits within 600s TTL and invalidates on PID change or TTL expiry")
    func pidScopedCapabilityCacheHitAndInvalidation() async {
        #expect(GeminiDriver.capabilityCacheTTL == 600.0)

        let driver = GeminiDriver()
        let probeCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Initial call for PID 1001 -> cache miss, runs probe once and caches result.
        let first = await driver.resolveModelCapabilities(for: 1001, now: t0) {
            probeCount.withLock { $0 += 1 }
            return (
                models: ["auto", "hydrogen", "carbon"],
                levelsByModel: [
                    "auto": [],
                    "hydrogen": ["low", "medium", "high"],
                    "carbon": ["low", "high"],
                ]
            )
        }
        #expect(first.fromCache == false)
        #expect(first.models == ["auto", "hydrogen", "carbon"])
        #expect(first.levelsByModel["carbon"] == ["low", "high"])
        #expect(probeCount.withLock { $0 } == 1)

        // 2. Subsequent call for same PID 1001 at t0 + 599s -> cache HIT (0 extra probes!).
        let second = await driver.resolveModelCapabilities(for: 1001, now: t0.addingTimeInterval(599)) {
            probeCount.withLock { $0 += 1 }
            return (models: ["unexpected"], levelsByModel: [:])
        }
        #expect(second.fromCache == true)
        #expect(second.models == ["auto", "hydrogen", "carbon"])
        #expect(second.levelsByModel["carbon"] == ["low", "high"])
        #expect(probeCount.withLock { $0 } == 1)

        // 3. PID changes to 2002 (Gemini.app restarted) at t0 + 10s -> auto-invalidated, re-probes!
        let pidChanged = await driver.resolveModelCapabilities(for: 2002, now: t0.addingTimeInterval(10)) {
            probeCount.withLock { $0 += 1 }
            return (
                models: ["auto", "hydrogen", "neon", "carbon"],
                levelsByModel: [
                    "auto": [],
                    "hydrogen": ["low", "medium", "high"],
                    "neon": ["low", "medium", "high"],
                    "carbon": ["low", "medium", "high"],
                ]
            )
        }
        #expect(pidChanged.fromCache == false)
        #expect(pidChanged.models == ["auto", "hydrogen", "neon", "carbon"])
        #expect(probeCount.withLock { $0 } == 2)

        // 4. TTL expires at exactly +600s for PID 2002 -> auto-invalidated, re-probes!
        let ttlExpired = await driver.resolveModelCapabilities(for: 2002, now: t0.addingTimeInterval(610)) {
            probeCount.withLock { $0 += 1 }
            return (
                models: ["auto", "hydrogen"],
                levelsByModel: ["auto": [], "hydrogen": ["low", "medium"]]
            )
        }
        #expect(ttlExpired.fromCache == false)
        #expect(ttlExpired.models == ["auto", "hydrogen"])
        #expect(probeCount.withLock { $0 } == 3)

        // 5. Failed/nil probe falls back cleanly to default supportedModels without poisoning cache.
        await driver.clearCachedCapabilities()
        let fallback = await driver.resolveModelCapabilities(for: 3003, now: t0) {
            probeCount.withLock { $0 += 1 }
            return nil
        }
        #expect(fallback.fromCache == false)
        #expect(fallback.models == ["auto", "hydrogen", "neon", "carbon"])
        #expect(await driver.cachedCapabilities(for: 3003, now: t0) == nil)
        #expect(probeCount.withLock { $0 } == 4)
    }

    @Test(
        "TurnObserver multi-element wait and GeminiDriver.waitForTurnSignal watch all 4 AX events and respect cancellation"
    )
    func turnObserverMultiElementAndWaitForTurnSignal() async {
        // Verify GeminiDriver watches all 4 required AX notifications for event-driven wakeup.
        #expect(GeminiDriver.turnSignalNotifications.contains(kAXUIElementDestroyedNotification))
        #expect(GeminiDriver.turnSignalNotifications.contains(kAXLayoutChangedNotification))
        #expect(GeminiDriver.turnSignalNotifications.contains(kAXValueChangedNotification))
        #expect(GeminiDriver.turnSignalNotifications.contains(kAXTitleChangedNotification))

        // Empty element list returns false immediately without spawning an observer thread.
        let emptyRes = await TurnObserver.waitForChange(pid: 1, elements: [], timeout: 1.0)
        #expect(emptyRes == false)

        // Multi-element invalid PID fails cleanly with false.
        let sys = AXUIElementCreateSystemWide()
        let multiRes = await TurnObserver.waitForChange(
            pid: -1,
            elements: [sys, sys],
            notifications: GeminiDriver.turnSignalNotifications,
            timeout: 0.05
        )
        #expect(multiRes == false)

        // GeminiDriver.waitForTurnSignal respects Task cancellation immediately.
        let driver = GeminiDriver()
        let conv = ConversationRef(id: "c_cancel_test")
        let start = Date()
        let waitTask = Task {
            await driver.waitForTurnSignal(conv, maxWait: 5.0)
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        waitTask.cancel()
        await waitTask.value
        #expect(Date().timeIntervalSince(start) < 1.5)
    }

    // MARK: - Real Chinese Gemini.app AX Regression Tests (v3.0.0 Live Audit)

    @Test("Chinese enumeration-comma Thinking Level popover, AI tool disclaimer, and nested scrollable folder AXMenu")
    func realChineseGeminiAppAXShapes() {
        // 1. Live Chinese Thinking Level popover uses U+3001 '、': "低、快速、高效", "中、深度适中", "高、超级详尽".
        let zhDunhaoPopover = AXNode(
            role: "AXPopover",
            children: [
                AXNode(role: "AXButton", description: "低、快速、高效", enabled: true),
                AXNode(role: "AXButton", description: "中、深度适中", enabled: true, selected: true),
                AXNode(role: "AXButton", description: "高、超级详尽", enabled: true),
            ]
        )
        let levels = GeminiSelectors.extractThinkingLevelOptions(from: zhDunhaoPopover)
        #expect(levels.map(\.canonical) == ["low", "medium", "high"])
        #expect(levels.first(where: { $0.canonical == "medium" })?.selected == true)
        #expect(GeminiSelectors.parseModelSelectorDescription("Carbon 中、选择模型") == ("carbon", "medium"))

        // Fallback keyword matching even without explicit 低/中/高 head.
        let zhKeywordOnlyPopover = AXNode(
            role: "AXPopover",
            children: [
                AXNode(role: "AXButton", description: "高效", enabled: true),
                AXNode(role: "AXButton", description: "深度适中", enabled: true),
                AXNode(role: "AXButton", description: "超级详尽", enabled: true),
            ]
        )
        #expect(
            GeminiSelectors.extractThinkingLevelOptions(from: zhKeywordOnlyPopover).map(\.canonical) == [
                "low", "medium", "high",
            ])

        // 2. Chinese AI tool disclaimer "Gemini 是一款 AI 工具，其回答未必正确无误。" must be stripped cleanly.
        let zhDisclaimerRows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "请只回复两个字母：OK")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "OK"),
                        AXNode(role: "AXStaticText", value: "Gemini 是一款 AI 工具，其回答未必正确无误。"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "Gemini 是一款 AI 工具，其回答未必正确无误。")
                    ]),
            ]
        )
        let zhState = GeminiSelectors.extractTurnState(
            from: zhDisclaimerRows,
            expectedPromptPrefix: "请只回复两个字母：OK",
            elapsed: 1.2
        )
        #expect(zhState == .done(markdown: "OK", steps: []))

        // 3. Live ConnectedFolderNSMenu at depth 5 with wrapper AXMenuItem -> AXScrollArea -> folder AXMenuItems.
        let slot1Raw = "~/gemini-slots/slot-1"
        let slot2Raw = "~/gemini-slots/slot-2"
        let normSlot1 = BookmarkReader.normalizePath(slot1Raw)
        let windowWithNestedFolderMenu = AXNode(
            role: "AXWindow",
            children: [
                AXNode(
                    role: "AXMenuBar",
                    children: [
                        AXNode(
                            role: "AXMenuBarItem", title: "Window",
                            children: [
                                AXNode(
                                    role: "AXMenu",
                                    children: [
                                        AXNode(role: "AXMenuItem", title: "slot-1", value: slot1Raw, enabled: true)
                                    ])
                            ])
                    ]
                ),
                AXNode(
                    role: "AXGroup",
                    children: [
                        AXNode(
                            role: "AXSplitGroup",
                            children: [
                                AXNode(
                                    role: "AXGroup",
                                    children: [
                                        AXNode(
                                            role: "AXScrollArea",
                                            children: [
                                                AXNode(
                                                    role: "AXMenu",
                                                    children: [
                                                        // Empty wrapper AXMenuItem hosting AXScrollArea (must NOT prune!)
                                                        AXNode(
                                                            role: "AXMenuItem",
                                                            enabled: true,
                                                            children: [
                                                                AXNode(
                                                                    role: "AXScrollArea",
                                                                    children: [
                                                                        AXNode(
                                                                            role: "AXMenuItem", title: "slot-1",
                                                                            value: slot1Raw, enabled: true),
                                                                        AXNode(
                                                                            role: "AXMenuItem", title: "slot-2",
                                                                            value: slot2Raw, enabled: true),
                                                                        AXNode(
                                                                            role: "AXMenuItem",
                                                                            identifier: "performAction",
                                                                            title: "slot-1", value: slot1Raw,
                                                                            enabled: true),
                                                                    ]
                                                                )
                                                            ]
                                                        ),
                                                        AXNode(role: "AXMenuItem", title: "添加新文件夹...", enabled: true),
                                                    ]
                                                )
                                            ]
                                        )
                                    ]
                                )
                            ]
                        )
                    ]
                ),
            ]
        )

        let extracted =
            windowWithNestedFolderMenu.children?.first { $0.role == "AXGroup" }?.descendants {
                $0.role == "AXMenuItem" && $0.identifier != "performAction" && $0.enabled != false
                    && (($0.value ?? "").hasPrefix("/") || ($0.value ?? "").hasPrefix("~"))
            } ?? []
        #expect(extracted.count == 2)
        #expect(extracted.map(\.title) == ["slot-1", "slot-2"])
        #expect(GeminiSelectors.matchFolderMenuItem(extracted[0], normalizedTargetPath: normSlot1) == true)
        #expect(GeminiSelectors.matchFolderMenuItem(extracted[1], normalizedTargetPath: normSlot1) == false)
    }

    // MARK: - Regression Tests (Exact Approval, Shallow Probe, Banner & Inline Code Widget)

    @Test("matchesExactApprovalButton requires exact normalized equality and never clicks Always allow for Allow")
    func exactApprovalButtonMatching() {
        #expect(
            GeminiSelectors.matchesExactApprovalButton(candidateLabel: "允许，键盘快捷键为 ⌘↩", requestedLabel: "允许") == true)
        #expect(
            GeminiSelectors.matchesExactApprovalButton(
                candidateLabel: "Allow, keyboard shortcut ⌘↩", requestedLabel: "Allow") == true)
        #expect(
            GeminiSelectors.matchesExactApprovalButton(candidateLabel: "始终允许，键盘快捷键为 ⇧⌘↩", requestedLabel: "始终允许")
                == true)

        // CRITICAL SAFETY: "允许" / "Allow" MUST NEVER match "始终允许" / "Always allow"!
        #expect(
            GeminiSelectors.matchesExactApprovalButton(candidateLabel: "始终允许，键盘快捷键为 ⇧⌘↩", requestedLabel: "允许") == false
        )
        #expect(
            GeminiSelectors.matchesExactApprovalButton(
                candidateLabel: "Always allow, keyboard shortcut ⇧⌘↩", requestedLabel: "Allow") == false)
        #expect(
            GeminiSelectors.matchesExactApprovalButton(candidateLabel: "Allow once", requestedLabel: "Allow") == false)
    }

    @Test("quickTurnProbe sees approval cards inside gdd.shallowTrailingRows even when AXScrollArea is empty")
    func shallowProbeWithEmptyScrollAreaDetectsApproval() {
        let shallowSnap = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXScrollArea", children: []),  // empty because skipMessageListRows: true!
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop generating", enabled: true),
                AXNode(
                    role: "AXGroup",
                    identifier: "gdd.shallowTrailingRows",
                    children: [
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXHeading", description: "Run tests")
                            ]),
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(role: "AXStaticText", value: "Run `swift test`?"),
                                AXNode(role: "AXButton", title: "允许，键盘快捷键为 ⌘↩", enabled: true),
                            ]),
                    ]
                ),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: shallowSnap, expectedPromptPrefix: "Run tests") == .needsFullRead)
    }

    @Test("extractMarkdownAndSteps strips Task folder backup banner and splices code-widgets inline at U+FFFC")
    func bannerStripAndInlineCodeWidgetSplicing() {
        let rows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXHeading", description: "Show example")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "此任务的关联文件夹已备份。当你跟进任务或 24 小时后，备份将自动删除。"),
                        AXNode(role: "AXStaticText", value: "info"),
                        AXNode(
                            role: "AXGroup",
                            children: [
                                AXNode(role: "AXStaticText", value: "第一段说明：\n\u{FFFC}\n第二段结论。"),
                                AXNode(
                                    role: "AXButton", identifier: "code-widget", title: "```swift\nlet x = 1\n```",
                                    enabled: true),
                            ]),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                    ]),
            ]
        )
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Show example", elapsed: 1.0)
        guard case .done(let markdown, _, _) = state else {
            Issue.record("Expected .done, got \(state)")
            return
        }
        #expect(!markdown.contains("关联文件夹已备份"))
        #expect(!markdown.contains("\u{FFFC}"))
        let p1Idx = markdown.range(of: "第一段说明")?.lowerBound
        let codeIdx = markdown.range(of: "let x = 1")?.lowerBound
        let p2Idx = markdown.range(of: "第二段结论")?.lowerBound
        #expect(p1Idx != nil && codeIdx != nil && p2Idx != nil)
        if let p1Idx, let codeIdx, let p2Idx {
            #expect(p1Idx < codeIdx && codeIdx < p2Idx)
        }
    }

    @Test("FocusGuard pure-fallback keepBehind, original hidden-state restore, spectator guard, and third-app guard")
    func focusGuardRestorationDecisions() {
        let prevSnap = FocusSnapshot(
            previousAppPID: 1234,
            previousBundleIdentifier: "com.google.antigravity",
            previousWindow: nil,
            geminiWasHidden: false
        )
        let originallyHiddenSnap = FocusSnapshot(
            previousAppPID: 1234,
            previousBundleIdentifier: "com.google.antigravity",
            previousWindow: nil,
            geminiWasHidden: true
        )
        let rehideOriginalHidden = FocusGuard.restorationPlan(
            snapshot: originallyHiddenSnap,
            currentFrontmostBundleID: AXClient.geminiBundleIdentifier,
            currentFrontmostPID: 9999,
            geminiPID: 9999,
            rehideIfWasHidden: true
        )
        #expect(rehideOriginalHidden.shouldRestoreFrontmost == true)
        #expect(rehideOriginalHidden.shouldRaisePreviousWindow == true)
        #expect(rehideOriginalHidden.shouldHideGemini == true)

        let quietBehind = FocusGuard.restorationPlan(
            snapshot: prevSnap,
            currentFrontmostBundleID: "com.google.antigravity",
            currentFrontmostPID: 1234,
            geminiPID: 9999,
            rehideIfWasHidden: true
        )
        #expect(quietBehind.shouldRestoreFrontmost == false)
        #expect(quietBehind.shouldRaisePreviousWindow == false)
        #expect(quietBehind.shouldHideGemini == false)

        let stoleKeepBehind = FocusGuard.restorationPlan(
            snapshot: prevSnap,
            currentFrontmostBundleID: AXClient.geminiBundleIdentifier,
            currentFrontmostPID: 9999,
            geminiPID: 9999,
            rehideIfWasHidden: true
        )
        #expect(stoleKeepBehind.shouldRestoreFrontmost == true)
        #expect(stoleKeepBehind.shouldRaisePreviousWindow == true)
        #expect(stoleKeepBehind.shouldHideGemini == false)

        let switchedThirdKeepBehind = FocusGuard.restorationPlan(
            snapshot: prevSnap,
            currentFrontmostBundleID: "com.brave.Browser",
            currentFrontmostPID: 5678,
            geminiPID: 9999,
            rehideIfWasHidden: true
        )
        #expect(switchedThirdKeepBehind.shouldRestoreFrontmost == false)
        #expect(switchedThirdKeepBehind.shouldRaisePreviousWindow == false)
        #expect(switchedThirdKeepBehind.shouldHideGemini == false)

        let switchedThirdOriginallyHidden = FocusGuard.restorationPlan(
            snapshot: originallyHiddenSnap,
            currentFrontmostBundleID: "com.brave.Browser",
            currentFrontmostPID: 5678,
            geminiPID: 9999,
            rehideIfWasHidden: true
        )
        #expect(switchedThirdOriginallyHidden.shouldRestoreFrontmost == false)
        #expect(switchedThirdOriginallyHidden.shouldRaisePreviousWindow == false)
        #expect(switchedThirdOriginallyHidden.shouldHideGemini == true)

        let alreadyInGemini = FocusSnapshot(
            previousAppPID: nil,
            previousBundleIdentifier: nil,
            previousWindow: nil,
            geminiWasHidden: false
        )
        let noop = FocusGuard.restorationPlan(
            snapshot: alreadyInGemini,
            currentFrontmostBundleID: AXClient.geminiBundleIdentifier,
            currentFrontmostPID: 9999,
            rehideIfWasHidden: true
        )
        #expect(noop.shouldRestoreFrontmost == false)
        #expect(noop.shouldRaisePreviousWindow == false)
        #expect(noop.shouldHideGemini == false)

        #expect(
            FocusGuard.extractWindowFrame(from: ["X": 40, "Y": 50, "Width": 1280, "Height": 800])
                == CGRect(x: 40, y: 50, width: 1280, height: 800))
        if let liveFront = FocusGuard.liveFrontmostApp() {
            #expect(liveFront.processIdentifier > 0)
        }
    }

    @Test(
        "FocusGuard runtime keepBehind zero-raise, batch scope reuse, spectator guard, and original hidden-state anti-bounce"
    )
    func focusGuardBatchScopeAndAntiBounceRuntime() async {
        struct SimState {
            var frontmost: FocusGuard.AppIdentity?
            var geminiHidden: Bool
            var hideCount: Int = 0
            var restoredFrontmostPIDs: [pid_t] = []
            var raisedPIDs: [pid_t] = []
            var simulateBounceOnFirstHide: Bool = false
            var bouncedOnce: Bool = false
        }

        let antigravity = FocusGuard.AppIdentity(pid: 4242, bundleIdentifier: "com.google.antigravity")
        let gemini = FocusGuard.AppIdentity(pid: 9999, bundleIdentifier: AXClient.geminiBundleIdentifier)
        let safari = FocusGuard.AppIdentity(pid: 7777, bundleIdentifier: "com.apple.Safari")

        let sim = OSAllocatedUnfairLock<SimState>(initialState: SimState(frontmost: antigravity, geminiHidden: false))

        let hooks = FocusGuard.RuntimeHooks(
            frontmostApp: { sim.withLock { $0.frontmost } },
            captureFocusedWindow: { _ in nil },
            isGeminiHidden: { _ in sim.withLock { $0.geminiHidden } },
            hideGemini: { _ in
                sim.withLock { s in
                    s.hideCount += 1
                    s.geminiHidden = true
                    if s.simulateBounceOnFirstHide && !s.bouncedOnce {
                        s.bouncedOnce = true
                        s.geminiHidden = false
                        s.frontmost = gemini
                    }
                }
            },
            restorePreviousApp: { pid, _, shouldRestoreFront, shouldRaise in
                sim.withLock { s in
                    if shouldRestoreFront {
                        s.restoredFrontmostPIDs.append(pid)
                        if !(s.simulateBounceOnFirstHide && s.hideCount == 1) {
                            s.frontmost = FocusGuard.AppIdentity(pid: pid, bundleIdentifier: "com.google.antigravity")
                        }
                    }
                    if shouldRaise {
                        s.raisedPIDs.append(pid)
                    }
                }
            },
            geminiPIDOverride: { 9999 }
        )

        await FocusGuard.$testHooks.withValue(hooks) {
            let snap = FocusGuard.capture(geminiApp: nil)
            #expect(snap.previousAppPID == 4242)
            await FocusGuard.restoreIfStolenAsync(
                snap, geminiApp: nil, rehideIfWasHidden: true, verifyDelayNanoseconds: 5_000_000)
            let quietState = sim.withLock { $0 }
            #expect(quietState.hideCount == 0)
            #expect(quietState.restoredFrontmostPIDs.isEmpty)
            #expect(quietState.raisedPIDs.isEmpty)
        }

        sim.withLock { $0 = SimState(frontmost: antigravity, geminiHidden: false) }
        await FocusGuard.$testHooks.withValue(hooks) {
            #expect(FocusGuard.isBatchScopeActive == false)
            await FocusGuard.withBatchScope(geminiApp: nil, verifyDelayNanoseconds: 10_000_000) {
                #expect(FocusGuard.isBatchScopeActive == true)
                let slot1Snap = FocusGuard.capture(geminiApp: nil)
                #expect(slot1Snap.previousAppPID == 4242)
                sim.withLock { $0.frontmost = gemini }
                await FocusGuard.restoreIfStolenAsync(
                    slot1Snap, geminiApp: nil, rehideIfWasHidden: true, verifyDelayNanoseconds: 5_000_000)
                #expect(sim.withLock { $0.hideCount } == 0)

                sim.withLock { $0.frontmost = gemini }
                let slot2Snap = FocusGuard.capture(geminiApp: nil)
                #expect(slot2Snap.previousAppPID == 4242)
                #expect(slot2Snap.previousBundleIdentifier == "com.google.antigravity")

                await FocusGuard.withBatchScope(geminiApp: nil, verifyDelayNanoseconds: 0) {
                    #expect(FocusGuard.capture(geminiApp: nil).previousAppPID == 4242)
                }
                #expect(FocusGuard.isBatchScopeActive == true)
                #expect(sim.withLock { $0.hideCount } == 0)
            }
            #expect(FocusGuard.isBatchScopeActive == false)
            let afterBatch = sim.withLock { $0 }
            #expect(afterBatch.geminiHidden == false)
            #expect(afterBatch.hideCount == 0)
            #expect(afterBatch.frontmost == antigravity)
            #expect(afterBatch.restoredFrontmostPIDs.contains(4242))
        }

        sim.withLock { $0 = SimState(frontmost: gemini, geminiHidden: false) }
        await FocusGuard.$testHooks.withValue(hooks) {
            let spectatorSnap = FocusGuard.capture(geminiApp: nil)
            #expect(spectatorSnap.previousAppPID == nil)
            await FocusGuard.restoreIfStolenAsync(
                spectatorSnap, geminiApp: nil, rehideIfWasHidden: true, verifyDelayNanoseconds: 5_000_000)
            let state = sim.withLock { $0 }
            #expect(state.hideCount == 0)
            #expect(state.geminiHidden == false)
            #expect(state.restoredFrontmostPIDs.isEmpty)
            #expect(state.frontmost == gemini)
        }

        sim.withLock { $0 = SimState(frontmost: antigravity, geminiHidden: true) }
        await FocusGuard.$testHooks.withValue(hooks) {
            let snap = FocusGuard.capture(geminiApp: nil)
            #expect(snap.previousAppPID == 4242)
            #expect(snap.geminiWasHidden == true)
            sim.withLock {
                $0.geminiHidden = false
                $0.frontmost = safari
            }
            await FocusGuard.restoreIfStolenAsync(
                snap, geminiApp: nil, rehideIfWasHidden: true, verifyDelayNanoseconds: 5_000_000)
            let state = sim.withLock { $0 }
            #expect(state.geminiHidden == true)
            #expect(state.hideCount == 1)
            #expect(state.restoredFrontmostPIDs.isEmpty)
            #expect(state.raisedPIDs.isEmpty)
            #expect(state.frontmost == safari)
        }

        sim.withLock {
            $0 = SimState(frontmost: antigravity, geminiHidden: true, simulateBounceOnFirstHide: true)
        }
        await FocusGuard.$testHooks.withValue(hooks) {
            let snap = FocusGuard.capture(geminiApp: nil)
            sim.withLock {
                $0.geminiHidden = false
                $0.frontmost = gemini
            }
            await FocusGuard.restoreIfStolenAsync(
                snap, geminiApp: nil, rehideIfWasHidden: true, verifyDelayNanoseconds: 10_000_000)
            let state = sim.withLock { $0 }
            #expect(state.bouncedOnce == true)
            #expect(state.hideCount == 2)
            #expect(state.geminiHidden == true)
            #expect(state.frontmost == antigravity)
            #expect(state.restoredFrontmostPIDs == [4242, 4242])
        }
    }

    @Test(
        "chat.failedTurnErrorView ignores pure warning/error icon labels and extracts real Chinese/English failure text + retry button"
    )
    func failedTurnWarningIconFilteredAndRealReasonExtracted() throws {
        // 1. Real Gemini.app shape: chat.failedTurnErrorView description is "warning", child AXStaticText holds Chinese error.
        let zhChildErrorRows = [
            AXNode(
                role: "AXRow",
                children: [
                    AXNode(role: "AXHeading", description: "执行重构任务")
                ]),
            AXNode(
                role: "AXRow",
                children: [
                    AXNode(
                        role: "AXCell",
                        children: [
                            AXNode(
                                role: "AXGroup",
                                identifier: "chat.failedTurnErrorView",
                                description: "warning",
                                children: [
                                    AXNode(role: "AXImage", description: "警告"),
                                    AXNode(role: "AXStaticText", value: "出了点问题，系统暂时无法响应该请求。"),
                                    AXNode(role: "AXButton", title: "重试", enabled: true),
                                ]
                            )
                        ])
                ]),
        ]
        let zhTree = AXNode(role: "AXGroup", children: zhChildErrorRows)
        #expect(
            GeminiSelectors.extractTurnState(from: zhTree, expectedPromptPrefix: "执行重构任务", elapsed: 2.0)
                == .failed(reason: "出了点问题，系统暂时无法响应该请求。")
        )
        #expect(GeminiSelectors.hasRetryButton(in: [zhChildErrorRows[1]]) == true)

        // 2. English child AXTextArea inside chat.failedTurnErrorView with description == "error" and "Try again" button.
        let enChildErrorRows = [
            AXNode(
                role: "AXRow",
                children: [
                    AXNode(role: "AXHeading", description: "Analyze architecture")
                ]),
            AXNode(
                role: "AXRow",
                children: [
                    AXNode(
                        role: "AXGroup",
                        identifier: "chat.failedTurnErrorView",
                        description: "error",
                        children: [
                            AXNode(role: "AXImage", description: "warning"),
                            AXNode(
                                role: "AXTextArea",
                                value: "You've reached your usage limit for Carbon. Try again at 2:15 PM."),
                            AXNode(role: "AXButton", description: "Try again", enabled: true),
                        ]
                    )
                ]),
        ]
        let enTree = AXNode(role: "AXGroup", children: enChildErrorRows)
        #expect(
            GeminiSelectors.extractTurnState(from: enTree, expectedPromptPrefix: "Analyze architecture", elapsed: 1.0)
                == .failed(reason: "You've reached your usage limit for Carbon. Try again at 2:15 PM.")
        )
        #expect(GeminiSelectors.hasRetryButton(in: [enChildErrorRows[1]]) == true)

        // 3. Fallback to same AXRow sibling text when chat.failedTurnErrorView subtree only carries icon word "warning".
        let iconOnlyErrNode = AXNode(
            role: "AXGroup",
            identifier: "chat.failedTurnErrorView",
            description: "warning",
            children: [
                AXNode(role: "AXImage", description: "错误")
            ]
        )
        let rowWithSiblingError = AXNode(
            role: "AXRow",
            children: [
                AXNode(
                    role: "AXCell",
                    children: [
                        iconOnlyErrNode,
                        AXNode(role: "AXStaticText", value: "Network connection lost while streaming."),
                        AXNode(role: "AXStaticText", value: "Network connection lost while streaming."),  // duplicate filtered
                        AXNode(role: "AXStaticText", value: "错误代码：ERR_NETWORK_CHANGED"),
                        AXNode(role: "AXButton", title: "Retry, keyboard shortcut ⌘R", enabled: true),
                    ])
            ]
        )
        let rowFallbackReason = GeminiSelectors.extractFailedTurnReason(
            from: iconOnlyErrNode, inRow: rowWithSiblingError)
        #expect(rowFallbackReason == "Network connection lost while streaming.\n错误代码：ERR_NETWORK_CHANGED")
        #expect(GeminiSelectors.hasRetryButton(in: [rowWithSiblingError]) == true)

        let siblingFallbackTree = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Ping")]),
                rowWithSiblingError,
            ]
        )
        #expect(
            GeminiSelectors.extractTurnState(from: siblingFallbackTree, expectedPromptPrefix: "Ping", elapsed: 0.5)
                == .failed(reason: "Network connection lost while streaming.\n错误代码：ERR_NETWORK_CHANGED")
        )

        // 4. Icon-only error view with zero substantive text anywhere falls back with rich diagnostic context (never "warning" / "警告").
        let emptyIconErr = AXNode(role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "警告")
        let emptyFallback = GeminiSelectors.extractFailedTurnReason(from: emptyIconErr, inRow: nil)
        #expect(emptyFallback.contains("桌面端错误视图无可读文案"))
        #expect(emptyFallback.contains("id=chat.failedTurnErrorView"))
        #expect(emptyFallback.contains("role=AXGroup"))
        #expect(!FailureReasonSanitizer.isVagueOrIconOnly(emptyFallback))

        // 5. Normal completed turn (with Regenerate button in action bar) must NOT report hasRetryButton == true.
        let completedFixture = try loadFixture("response_turn")
        let completedRows = completedFixture.children?.filter { $0.role == "AXRow" } ?? []
        #expect(GeminiSelectors.hasRetryButton(in: completedRows) == false)
    }

    @Test(
        "Sidebar supports 30+ conversations (up to 50 outlineRowLimit) for 6-slot high concurrency extraction and lookup"
    )
    func sidebarHighConcurrencyThirtyPlusConversationsExtractionAndLookup() throws {
        #expect(GeminiDriver.sidebarOutlineRowLimit == 50)
        #expect(
            AXClient.cappedChildCount(
                forRole: kAXOutlineRole,
                totalChildren: 38,
                outlineRowLimit: GeminiDriver.sidebarOutlineRowLimit
            ) == 38
        )
        #expect(
            AXClient.cappedChildCount(
                forRole: kAXOutlineRole,
                totalChildren: 64,
                outlineRowLimit: GeminiDriver.sidebarOutlineRowLimit
            ) == 50
        )

        let totalRows = 38
        let rows: [AXNode] = (1...totalRows).map { idx in
            let id = String(format: "conv-slot-%03d", idx)
            let statusSuffix: String
            if idx == 22 {
                statusSuffix = "，需要注意"
            } else if idx == 35 {
                statusSuffix = ", Ready"
            } else if idx % 2 == 0 {
                statusSuffix = "，准备就绪"
            } else {
                statusSuffix = ""
            }
            let isSelected = (idx == 35)
            return AXNode(
                role: "AXRow",
                selected: isSelected,
                children: [
                    AXNode(
                        role: "AXCell",
                        children: [
                            AXNode(
                                role: "AXButton",
                                identifier: "sidebar.conversation.\(id)",
                                description: "Slot Task #\(idx)\(statusSuffix)",
                                enabled: true,
                                selected: isSelected
                            )
                        ])
                ]
            )
        }

        let window = AXNode(
            role: "AXWindow",
            children: [
                AXNode(
                    role: "AXSplitGroup",
                    children: [
                        AXNode(
                            role: "AXScrollArea",
                            children: [
                                AXNode(role: "AXOutline", children: rows)
                            ]
                        ),
                        AXNode(role: "AXSplitter"),
                        AXNode(role: "AXGroup"),
                    ]
                )
            ]
        )

        let outline = try #require(window.firstDescendant { $0.role == "AXOutline" })
        let extracted = GeminiSelectors.extractSidebarConversations(from: outline)
        #expect(extracted.count == 38)
        #expect(extracted.first?.id == "conv-slot-001")
        #expect(extracted.last?.id == "conv-slot-038")

        // Locate conversation #35 (well beyond old 16-row truncation limit) and #22 (needs attention).
        let conv35 = try #require(extracted.first { $0.id == "conv-slot-035" })
        #expect(conv35.selected == true)
        #expect(conv35.ready == true)
        #expect(conv35.needsAttention == false)

        let conv22 = try #require(extracted.first { $0.id == "conv-slot-022" })
        #expect(conv22.selected == false)
        #expect(conv22.needsAttention == true)
        #expect(extracted.first { $0.id == "conv-slot-999" } == nil)
    }

    @Test(
        "BookmarkReader masks non-slot personal authorized folders in error messages and hidden-mode read skips 950ms retry sleep"
    )
    func privacyMaskingAndHiddenFastTransientReturn() async throws {
        let authList = [
            AuthorizedFolderEntry(path: "/tmp/gemini-slots/slot-1", name: "slot-1"),
            AuthorizedFolderEntry(path: "/tmp/personal-tax-docs-2026", name: "personal-tax-docs-2026"),
            AuthorizedFolderEntry(path: "/tmp/private-client-vault", name: "private-client-vault"),
        ]
        do {
            _ = try BookmarkReader.validateAuthorizedFolder("/tmp/unregistered-proj", authorizedFolders: authList)
            Issue.record("Expected unauthorizedFolder")
        } catch let err as DriverError {
            let msg = err.localizedDescription
            #expect(msg.contains("slot-1"))
            #expect(!msg.contains("personal-tax-docs-2026"))
            #expect(!msg.contains("private-client-vault"))
            #expect(msg.contains("2 other authorized folder(s) omitted for privacy"))
            #expect(msg.contains("run 'gdd doctor --list-folders --include-private-folders' to inspect locally"))
        }

        // Hidden-mode `.transientWindowLost("... while hidden")` returns immediately without sleeping 3x retries.
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        do {
            _ = try await GeminiDriver.executeReadWithTransientReconnect(
                backoffNanoseconds: [500_000_000, 500_000_000],
                operation: {
                    attempts.withLock { $0 += 1 }
                    throw DriverError.transientWindowLost("Gemini.app sidebar unavailable while hidden.")
                }
            )
            Issue.record("Expected transientWindowLost")
        } catch let err as DriverError {
            #expect(err.isRecoverableTransient == true)
            #expect(attempts.withLock { $0 } == 1)
        }
    }

    // MARK: - Defect A & B Regression Tests (Task Mode New-Chat Relay + Zero Bare "warning" Guarantee)

    @Test(
        "driveModeTransition recovers from locked existing conversation rows & delayed SwiftUI refresh, switches to Task mode, and records diagnostics on failure"
    )
    func driveModeTransitionDelayedRefreshAndBlankChatRecovery() async throws {
        // 1. Simulates New Chat relay when window initially stays on an existing conversation (hasExistingMessageRows=true,
        //    no mode button), triggers recoverBlankChat, waits for delayed SwiftUI blank composer mount, drops 1st press
        //    during animation, and succeeds on 2nd press!
        struct SimUI {
            var tick: Int = 0
            var blankChatRecovered: Int = 0
            var pressCount: Int = 0
            var modeSelected: GeminiMode? = nil
        }
        let sim = OSAllocatedUnfairLock<SimUI>(initialState: SimUI())

        try await GeminiDriver.driveModeTransition(
            targetMode: .task,
            maxDiscoveryPolls: 12,
            maxActivationPollsPerPress: 3,
            maxPressAttempts: 3,
            pollDelayNanoseconds: 1_000_000,
            inspect: {
                sim.withLock { s -> GeminiDriver.ModeInspectionSnapshot in
                    s.tick += 1
                    if s.blankChatRecovered == 0 {
                        // Stranded on existing locked conversation: rows present, zero mode toggle buttons.
                        return .init(
                            detectedMode: nil,
                            targetButtonAvailable: false,
                            anyModeToggleAvailable: false,
                            hasExistingMessageRows: true
                        )
                    }
                    // After blank-chat recovery, SwiftUI takes 2 more polls to mount `chat-input-mode-assign`.
                    let buttonMounted = (s.tick >= 5)
                    return .init(
                        detectedMode: s.modeSelected ?? (buttonMounted ? .ask : nil),
                        targetButtonAvailable: buttonMounted,
                        anyModeToggleAvailable: buttonMounted,
                        hasExistingMessageRows: false
                    )
                }
            },
            recoverBlankChat: {
                sim.withLock { $0.blankChatRecovered += 1 }
            },
            pressTargetButton: {
                sim.withLock { s -> Bool in
                    s.pressCount += 1
                    // First click swallowed while window wakes from hidden state; second click activates Task mode!
                    if s.pressCount >= 2 {
                        s.modeSelected = .task
                    }
                    return true
                }
            },
            diagnostics: {
                "diag: hidden=false, split=true, rows=0, detected_mode=ask, buttons=[chat-input-mode-assign]"
            }
        )

        let finalState = sim.withLock { $0 }
        #expect(finalState.blankChatRecovered >= 1)
        #expect(finalState.pressCount == 2)
        #expect(finalState.modeSelected == .task)

        // 2. Selector coverage: `AXRadioButton` segmented mode control, shortcut-suffixed labels, New Chat help fallback,
        //    and already-mounted Task surface (Folder button / Task composer placeholder without toggle pills).
        let radioTaskPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(
                    role: "AXRadioGroup",
                    children: [
                        AXNode(role: "AXRadioButton", title: "对话 (⇧⌘A)", value: "0", enabled: true),
                        AXNode(role: "AXRadioButton", title: "任务模式 (⇧⌘T)", value: "1", enabled: true),
                    ]),
                AXNode(role: "AXTextArea", description: "分配任务"),
            ]
        )
        #expect(GeminiSelectors.findModeButton(in: radioTaskPane, mode: .task) != nil)
        #expect(GeminiSelectors.detectMode(in: radioTaskPane) == .task)
        #expect(GeminiSelectors.isBlankNewChatReady(in: radioTaskPane, for: .task) == true)

        let pilllessTaskPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "文件夹", enabled: true),
                AXNode(role: "AXTextArea", description: "分配任务"),
            ]
        )
        #expect(GeminiSelectors.detectMode(in: pilllessTaskPane) == .task)
        #expect(GeminiSelectors.isBlankNewChatReady(in: pilllessTaskPane, for: .task) == true)

        // Old Task conversation (no mode pills, has Folder button + existing message rows) MUST NOT pass as blank New Chat!
        let oldTaskConvPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "文件夹", enabled: true),
                AXNode(role: "AXTextArea", description: "分配任务"),
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Previous slot task turn")]),
            ]
        )
        #expect(GeminiSelectors.detectMode(in: oldTaskConvPane) == .task)
        #expect(GeminiSelectors.isBlankNewChatReady(in: oldTaskConvPane, for: .task) == false)

        // driveModeTransition MUST NOT early-return on an old Task conversation with existing message rows; it must trigger blank-chat recovery!
        let oldTaskRecovered = OSAllocatedUnfairLock<Int>(initialState: 0)
        try await GeminiDriver.driveModeTransition(
            targetMode: .task,
            maxDiscoveryPolls: 8,
            maxActivationPollsPerPress: 2,
            maxPressAttempts: 2,
            pollDelayNanoseconds: 1_000_000,
            inspect: {
                let rec = oldTaskRecovered.withLock { $0 }
                if rec == 0 {
                    // Stranded on old Task conversation: detectedMode == .task, but hasExistingMessageRows == true!
                    return .init(
                        detectedMode: .task, targetButtonAvailable: false, anyModeToggleAvailable: false,
                        hasExistingMessageRows: true)
                }
                return .init(
                    detectedMode: .task, targetButtonAvailable: true, anyModeToggleAvailable: true,
                    hasExistingMessageRows: false)
            },
            recoverBlankChat: {
                oldTaskRecovered.withLock { $0 += 1 }
            },
            pressTargetButton: { true },
            diagnostics: { "diag: old_task_recovery_test" }
        )
        #expect(oldTaskRecovered.withLock { $0 } >= 1)

        // Locked existing Ask conversation (from window_skeleton) is NOT ready for `.task` mode until New Chat clears it!
        let skeleton = try loadFixture("window_skeleton")
        var lockedConvPane = rightPaneOf(skeleton)
        var lockedChildren = lockedConvPane.children ?? []
        lockedChildren.append(AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Old turn")]))
        lockedConvPane.children = lockedChildren
        #expect(GeminiSelectors.isBlankNewChatReady(in: lockedConvPane, for: .task) == false)

        // Collapsed header with only "Gemini" button carrying `help: "New chat (⇧⌘O)"` resolves cleanly via fallback.
        let collapsedHeader = AXNode(
            role: "AXWindow",
            children: [
                AXNode(role: "AXButton", identifier: "sidebar_toggle", description: "Toggle Sidebar", enabled: true),
                AXNode(role: "AXButton", description: "Gemini", enabled: true, help: "New chat (⇧⌘O)"),
            ]
        )
        #expect(
            collapsedHeader.firstDescendant(where: GeminiSelectors.isFallbackNewChatHelpNode)?.description == "Gemini")

        // Sidebar conversation literally titled "Task" inside AXOutline MUST NEVER be mistaken for mode toggle button!
        let outlineWithTaskTitle = AXNode(
            role: "AXWindow",
            children: [
                AXNode(
                    role: "AXOutline",
                    children: [
                        AXNode(
                            role: "AXRow",
                            children: [
                                AXNode(
                                    role: "AXButton", identifier: "sidebar.conversation.c_1", title: "Task",
                                    enabled: true)
                            ])
                    ])
            ]
        )
        #expect(GeminiSelectors.findModeButton(in: outlineWithTaskTitle, mode: .task) == nil)

        let lockedConvPaneSnapshot = lockedConvPane
        // 3. Permanent missing button embeds structured `[diag: ...]` snapshot summary in DriverError.
        do {
            try await GeminiDriver.driveModeTransition(
                targetMode: .task,
                maxDiscoveryPolls: 3,
                maxActivationPollsPerPress: 1,
                maxPressAttempts: 1,
                pollDelayNanoseconds: 0,
                inspect: {
                    .init(
                        detectedMode: nil, targetButtonAvailable: false, anyModeToggleAvailable: false,
                        hasExistingMessageRows: true)
                },
                recoverBlankChat: {},
                pressTargetButton: { false },
                diagnostics: {
                    GeminiSelectors.summarizeModeDiagnostics(
                        in: lockedConvPaneSnapshot, hidden: false, hasSplitGroup: true)
                }
            )
            Issue.record("Expected DriverError.unavailable")
        } catch let err as DriverError {
            let msg = err.localizedDescription
            #expect(msg.contains("Could not find Gemini mode button for 'task'."))
            #expect(msg.contains("diag: hidden=false, split=true"))
            #expect(msg.contains("rows=1"))
        }
    }

    @Test(
        "All AX failure extraction & sanitizer paths block bare warning/error/SF-Symbol tokens and recover multi-row or diagnostic context"
    )
    func exhaustiveWarningTokenBlockingAndSiblingRowExtraction() {
        let forbiddenBareOutputs: Set<String> = [
            "", "warning", "warnings", "warn", "error", "errors", "err", "alert", "info", "caution",
            "failed", "failure", "fail", "retry", "try again", "regenerate",
            "警告", "错误", "信息", "提示", "注意", "失败", "异常", "未知", "重试", "再试一次",
            "⚠️", "⚠", "!", "?",
            "exclamationmark.triangle", "exclamationmark.triangle.fill", "xmark.circle.fill",
        ]

        let noisyInputs: [String] = [
            "", "   ", "\u{FFFC}", "warning", "Warning!", "⚠️ warning", "[warning]", "(ERROR)", "error:",
            "警告", "⚠️ 警告！", "【错误】", "错误：", "alert", "info", "failed", "失败", "异常",
            "exclamationmark.triangle.fill", "xmark.octagon.fill", "info.circle", "!", "?", "×",
            "Retry, keyboard shortcut ⌘R", "重试",
        ]

        for sample in noisyInputs {
            // 1. Direct sanitizer check
            let sanitized = FailureReasonSanitizer.sanitize(
                sample, stage: "unit_audit", runId: "job-audit1", slotId: "slot-2", conversationId: "c_audit")
            #expect(
                !forbiddenBareOutputs.contains(sanitized.lowercased()),
                "Sanitizer leaked bare token for \(sample): \(sanitized)")
            #expect(sanitized.contains("桌面端错误视图无可读文案"))
            #expect(sanitized.contains("stage=unit_audit"))
            #expect(sanitized.contains("slot=slot-2"))

            // 2. AX error view carrying `sample` across description / title / value / child AXStaticText
            let iconErrNode = AXNode(
                role: "AXGroup",
                identifier: "chat.failedTurnErrorView",
                title: sample,
                description: sample,
                value: sample,
                children: [
                    AXNode(role: "AXImage", description: sample),
                    AXNode(role: "AXStaticText", title: sample, description: sample, value: sample),
                    AXNode(role: "AXButton", title: "重试", enabled: true),
                ]
            )
            let row = AXNode(role: "AXRow", children: [iconErrNode])
            let turnTree = AXNode(
                role: "AXGroup",
                children: [
                    AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Audit prompt")]),
                    row,
                ]
            )
            let state = GeminiSelectors.extractTurnState(
                from: turnTree, expectedPromptPrefix: "Audit prompt", elapsed: 1.0)
            guard case .failed(let extracted) = state else {
                Issue.record("Expected .failed for sample '\(sample)', got \(state)")
                continue
            }
            #expect(
                !forbiddenBareOutputs.contains(extracted.lowercased()),
                "extractTurnState leaked '\(extracted)' for input '\(sample)'")
            #expect(extracted.contains("桌面端错误视图无可读文案"))
            #expect(extracted.contains("id=chat.failedTurnErrorView"))
            #expect(extracted.contains("retry_button=true"))
            #expect(extracted.contains("stage=latest_turn_row"))
        }

        // 3. Multi-row latest turn: Row 1 has icon-only `chat.failedTurnErrorView` ("warning"), Row 2 has real failure prose!
        let multiRowFailedTurn = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Run multi-row check")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "warning",
                            children: [
                                AXNode(role: "AXImage", description: "exclamationmark.triangle.fill")
                            ])
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "会话异常结束。请重试。可从之前的消息重新开始对话。")
                    ]),
            ]
        )
        #expect(
            GeminiSelectors.extractTurnState(
                from: multiRowFailedTurn, expectedPromptPrefix: "Run multi-row check", elapsed: 2.0)
                == .failed(reason: "会话异常结束。请重试。可从之前的消息重新开始对话。")
        )

        // 4. Preceding partial assistant text row BEFORE an icon-only error row MUST NOT be misattributed as error reason!
        let partialStreamBeforeIconError = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", description: "Stream then fail")]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(role: "AXStaticText", value: "这是报错前已经流式输出的一段正常回复正文，不应被误当成报错原因。")
                    ]),
                AXNode(
                    role: "AXRow",
                    children: [
                        AXNode(
                            role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "warning",
                            children: [
                                AXNode(role: "AXImage", description: "exclamationmark.triangle.fill")
                            ])
                    ]),
            ]
        )
        let streamFailState = GeminiSelectors.extractTurnState(
            from: partialStreamBeforeIconError,
            expectedPromptPrefix: "Stream then fail",
            elapsed: 3.0
        )
        guard case .failed(let streamFailReason) = streamFailState else {
            Issue.record("Expected .failed for partialStreamBeforeIconError, got \(streamFailState)")
            return
        }
        #expect(!streamFailReason.contains("正常回复正文"))
        #expect(streamFailReason.contains("桌面端错误视图无可读文案"))
    }

    // MARK: - Folder Popup Pre-Press Whole-Window Clamping & Empty-Menu Single Retry

    private final class FolderMenuPositionHarness: SystemDisplayControlling, GeminiWindowPositioning, Sendable {
        struct State {
            var displays: [DisplayInfo]
            var windowFrame: StageRect?
            var setOriginHistory: [StagePoint] = []
        }

        let state: OSAllocatedUnfairLock<State>

        init(displays: [DisplayInfo], windowFrame: StageRect?) {
            self.state = OSAllocatedUnfairLock(initialState: State(displays: displays, windowFrame: windowFrame))
        }

        var isVirtualDisplayAvailable: Bool { false }
        func onlineDisplays() -> [DisplayInfo] { state.withLock { $0.displays } }
        func mainDisplayID() -> UInt32 { state.withLock { $0.displays.first(where: \.isMain)?.id ?? 1 } }
        func createVirtualDisplay(_ spec: VirtualDisplaySpec) throws -> VirtualDisplayAllocation {
            throw VirtualStageError.virtualDisplayUnavailable("stub")
        }
        func reconfigureVirtualDisplay(token: UUID, width: Int, height: Int, refreshRate: Double, hiDPI: Bool) throws {}
        func destroyVirtualDisplay(token: UUID) {}
        func configureDisplayOrigins(_ origins: [(displayID: UInt32, origin: StagePoint)]) throws {}

        func readGeminiWindowFrame() -> StageRect? { state.withLock { $0.windowFrame } }
        @discardableResult
        func setGeminiWindowOrigin(_ origin: StagePoint) -> Bool {
            state.withLock { s in
                s.setOriginHistory.append(origin)
                s.windowFrame?.x = origin.x
                s.windowFrame?.y = origin.y
                return true
            }
        }
        @discardableResult
        func setGeminiWindowSize(_ size: StageSize) -> Bool {
            state.withLock { s in
                s.windowFrame?.width = size.width
                s.windowFrame?.height = size.height
                return true
            }
        }
        func visibleMainDisplayFrame() -> StageRect? { nil }
        func isGeminiFrontmost() -> Bool { false }
        @discardableResult
        func revealAndRaiseGeminiWindow() -> Bool { true }
    }

    @Test(
        "selectFolderFromPopupMenu coordinator clamps x=1498 & <24px secondary-stage windows before AXPress and retries once on empty swallowed menu"
    )
    func folderPopupPreClampsOutOfBoundsWindowAndRetriesOnceOnEmptyMenu() async throws {
        let mainDisplay = DisplayInfo(
            id: 1,
            frame: StageRect(x: 0, y: 0, width: 1920, height: 1080),
            isMain: true,
            isBuiltin: true,
            vendorNumber: 0x0610,
            name: "Main"
        )
        let stageDisplay = DisplayInfo(
            id: 22,
            frame: StageRect(x: 1920, y: 1080, width: 1440, height: 900),
            isMain: false,
            isBuiltin: false,
            vendorNumber: StageDisplayConstants.gddVendorID,
            name: "GDD Virtual Stage"
        )

        // 1. Half-hanging x=1498 window: MUST clamp to x=1944 (24px safe inset on stageDisplay) and refresh button BEFORE 1st AXPress!
        let harness1498 = FolderMenuPositionHarness(
            displays: [mainDisplay, stageDisplay],
            windowFrame: StageRect(x: 1498, y: 1154, width: 1286, height: 752)
        )
        let driver1498 = GeminiDriver(displayController: harness1498, windowPositioner: harness1498)
        let openedButtons1 = OSAllocatedUnfairLock<[(btn: String, frameAtPress: StageRect?)]>(initialState: [])

        let res1 = try await driver1498.driveFolderPopupSelection(
            initialButton: "folder-btn-stale",
            pollIntervalsNanoseconds: [0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            refreshButton: { "folder-btn-refreshed" },
            openMenu: { btn in
                let liveFrame = harness1498.readGeminiWindowFrame()
                openedButtons1.withLock { $0.append((btn, liveFrame)) }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (menuCount: 1, matchedItem: "slot-2-item") },
            cleanupFailedAttempt: { _, _ in }
        )
        #expect(res1.matchedItem == "slot-2-item")
        #expect(res1.finalButton == "folder-btn-refreshed")
        #expect(harness1498.state.withLock { $0.setOriginHistory } == [StagePoint(x: 1944, y: 1154)])
        let recordedPress1 = try #require(openedButtons1.withLock { $0.first })
        #expect(recordedPress1.btn == "folder-btn-refreshed")
        #expect(recordedPress1.frameAtPress?.origin == StagePoint(x: 1944, y: 1154))

        // 2. Secondary-stage window violating 24px safe inset (x=1925, y=1086) also pre-clamps to (1944, 1104) before menu open.
        let harnessEdge = FolderMenuPositionHarness(
            displays: [mainDisplay, stageDisplay],
            windowFrame: StageRect(x: 1925, y: 1086, width: 1286, height: 752)
        )
        let driverEdge = GeminiDriver(displayController: harnessEdge, windowPositioner: harnessEdge)
        let clampedEdge = await driverEdge.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 0)
        #expect(clampedEdge == true)
        #expect(harnessEdge.readGeminiWindowFrame()?.origin == StagePoint(x: 1944, y: 1104))

        // 3. First menu open swallowed by WindowServer (`popupMenus.isEmpty` / `menuCount == 0`):
        //    cleans up attempt 1, runs forced clamp + settle, refreshes button, retries 1 time, and succeeds on attempt 2!
        let harnessEmptyRetry = FolderMenuPositionHarness(
            displays: [mainDisplay, stageDisplay],
            windowFrame: StageRect(x: 1997, y: 1154, width: 1286, height: 752)
        )
        let driverEmptyRetry = GeminiDriver(displayController: harnessEmptyRetry, windowPositioner: harnessEmptyRetry)
        let openAttempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cleanupCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let resRetry = try await driverEmptyRetry.driveFolderPopupSelection(
            initialButton: "btn-attempt-1",
            pollIntervalsNanoseconds: [0, 0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            refreshButton: { "btn-attempt-2" },
            openMenu: { _ in
                openAttempts.withLock { $0 += 1 }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in
                let attempt = openAttempts.withLock { $0 }
                if attempt == 1 {
                    return (menuCount: 0, matchedItem: nil as String?)
                }
                return (menuCount: 1, matchedItem: "slot-2-recovered")
            },
            cleanupFailedAttempt: { _, _ in
                cleanupCount.withLock { $0 += 1 }
            }
        )
        #expect(resRetry.matchedItem == "slot-2-recovered")
        #expect(resRetry.finalButton == "btn-attempt-2")
        #expect(openAttempts.withLock { $0 } == 2)
        #expect(cleanupCount.withLock { $0 } == 1)
        // Pre-open skipped (already at 1997,1154 inside 24px inset), retry forced exactly 1 clamp write.
        #expect(harnessEmptyRetry.state.withLock { $0.setOriginHistory.count } == 1)

        // 4. Non-empty menu (`menuCount == 1`) without target folder does NOT trigger empty-menu retry (only 1 open).
        let nonEmptyOpens = OSAllocatedUnfairLock<Int>(initialState: 0)
        let resMissing = try await driverEmptyRetry.driveFolderPopupSelection(
            initialButton: "btn-only-once",
            pollIntervalsNanoseconds: [0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            refreshButton: { "btn-refreshed" },
            openMenu: { _ in
                nonEmptyOpens.withLock { $0 += 1 }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (menuCount: 1, matchedItem: nil as String?) },
            cleanupFailedAttempt: { _, _ in }
        )
        #expect(resMissing.matchedItem == nil)
        #expect(nonEmptyOpens.withLock { $0 } == 1)

        // 5. Persistent empty menu across both attempts stops after 1 retry (total 2 opens) and returns nil so caller throws unauthorizedFolder.
        let persistentEmptyOpens = OSAllocatedUnfairLock<Int>(initialState: 0)
        let resBothEmpty = try await driverEmptyRetry.driveFolderPopupSelection(
            initialButton: "btn-empty",
            pollIntervalsNanoseconds: [0, 0],
            preOpenSettleNanoseconds: 0,
            retrySettleNanoseconds: 0,
            refreshButton: { "btn-empty-2" },
            openMenu: { _ in
                persistentEmptyOpens.withLock { $0 += 1 }
                let tok = AXAsyncPressToken()
                tok.complete(with: .success)
                return tok
            },
            pollMenu: { _ in (menuCount: 0, matchedItem: nil as String?) },
            cleanupFailedAttempt: { _, _ in }
        )
        #expect(resBothEmpty.matchedItem == nil)
        #expect(persistentEmptyOpens.withLock { $0 } == 2)
    }

    @Test(
        "V5.1 FollowupMountGate blocks stale Turn-1 done/failed before Turn-2 mounts and stripShortcutSuffix handles all 4 comma variants"
    )
    func v51FollowupMountGateAndShortcutSuffix() throws {
        func makeUserRow(_ heading: String) -> AXNode {
            AXNode(role: "AXRow", children: [AXNode(role: "AXHeading", title: heading)])
        }
        func makeAssistantRow(_ text: String, completed: Bool = true, failed: Bool = false) -> AXNode {
            var children: [AXNode] = [AXNode(role: "AXStaticText", value: text)]
            if failed {
                children.append(
                    AXNode(
                        role: "AXGroup", identifier: "chat.failedTurnErrorView",
                        children: [AXNode(role: "AXStaticText", value: "Network error on turn 1")]
                    ))
            }
            if completed {
                children.append(AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response"))
            }
            return AXNode(role: "AXRow", children: children)
        }
        func makeList(_ rows: [AXNode]) -> AXNode {
            AXNode(role: "AXScrollArea", children: rows)
        }

        // 1. Pre-send snapshot of completed Turn 1 produces a mount gate expecting >= 3 rows or >= 2 user rows.
        let turn1DoneSnap = makeList([makeUserRow("问题1"), makeAssistantRow("旧回答1", completed: true)])
        let gate = try #require(GeminiSelectors.makeFollowupMountGate(from: turn1DoneSnap))
        #expect(gate.minRowCount == 3)
        #expect(gate.minUserRowCount == 2)
        #expect(gate.previousLastUserHeading == "问题1")
        #expect(gate.previousTrailingWasAssistant == true)

        // Before Turn 2 mounts (even with a different OR identical prompt), read MUST return `.running` and keep gate armed!
        let unmountedDiff = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: turn1DoneSnap, expectedPromptPrefix: "问题2", elapsed: 0.2, gate: gate)
        #expect(unmountedDiff.shouldClearGate == false)
        if case .running = unmountedDiff.turn {} else { Issue.record("Expected .running before Turn 2 mounts") }

        let unmountedSame = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: turn1DoneSnap, expectedPromptPrefix: "问题1", elapsed: 0.4, gate: gate)
        #expect(unmountedSame.shouldClearGate == false)
        if case .running = unmountedSame.turn {
        } else {
            Issue.record("Expected .running for identical repeat prompt before mount")
        }

        // Adding only a disclaimer footer row does NOT falsely trip the mount gate.
        let withDisclaimer = makeList([
            makeUserRow("问题1"),
            makeAssistantRow("旧回答1", completed: true),
            AXNode(
                role: "AXRow",
                children: [AXNode(role: "AXStaticText", value: "Gemini can make mistakes, so double-check it.")]),
        ])
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: withDisclaimer, gate: gate) == false)

        // Failed Turn 1 is also blocked before Turn 2 mounts (never prematurely fails Turn 2 with Turn 1's error).
        let turn1FailedSnap = makeList([makeUserRow("问题1"), makeAssistantRow("", completed: false, failed: true)])
        let failedGate = try #require(GeminiSelectors.makeFollowupMountGate(from: turn1FailedSnap))
        let unmountedFailed = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: turn1FailedSnap, expectedPromptPrefix: "请重试", elapsed: 0.3, gate: failedGate)
        #expect(unmountedFailed.shouldClearGate == false)
        if case .running = unmountedFailed.turn {
        } else {
            Issue.record("Expected .running while failed Turn 1 is still mounted")
        }

        // 2. Once Turn 2 user row mounts (same OR different prompt), gate clears and returns `.running` (not Turn 1).
        let turn2UserMounted = makeList([
            makeUserRow("问题1"), makeAssistantRow("旧回答1", completed: true), makeUserRow("问题1"),
        ])
        let mountedPending = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: turn2UserMounted, expectedPromptPrefix: "问题1", elapsed: 0.6, gate: gate)
        #expect(mountedPending.shouldClearGate == true)
        if case .running = mountedPending.turn {
        } else {
            Issue.record("Expected .running once Turn 2 user row mounted")
        }

        // 3. Once Turn 2 assistant completes, gate clears and extracts Turn 2's fresh answer.
        let turn2DoneSnap = makeList([
            makeUserRow("问题1"),
            makeAssistantRow("旧回答1", completed: true),
            makeUserRow("问题1"),
            makeAssistantRow("新回答2", completed: true),
        ])
        let mountedDone = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: turn2DoneSnap, expectedPromptPrefix: "问题1", elapsed: 1.2, gate: gate)
        #expect(mountedDone.shouldClearGate == true)
        #expect(mountedDone.turn == .done(markdown: "新回答2", steps: []))

        // 4. Virtualized list (row count stays at 2): heading change OR trailing user row unlocks the gate.
        let virtualizedDiffHeading = makeList([makeUserRow("问题2"), makeAssistantRow("虚拟化新答", completed: true)])
        let virtDone = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: virtualizedDiffHeading, expectedPromptPrefix: "问题2", elapsed: 1.0, gate: gate)
        #expect(virtDone.shouldClearGate == true)
        #expect(virtDone.turn == .done(markdown: "虚拟化新答", steps: []))

        let virtualizedSameHeading = makeList([makeAssistantRow("旧回答1", completed: true), makeUserRow("问题1")])
        #expect(GeminiSelectors.hasFollowupTurnMounted(in: virtualizedSameHeading, gate: gate) == true)

        // 5. Gate fails closed after `followupMountGateWindowSeconds` (30s) rather than reading stale Turn-1 DOM.
        #expect(GeminiDriver.followupMountGateWindowSeconds == 30.0)
        let expired = GeminiDriver.evaluateTurnStateWithMountGate(
            snapshot: turn1DoneSnap, expectedPromptPrefix: "问题2",
            elapsed: GeminiDriver.followupMountGateWindowSeconds, gate: gate)
        #expect(expired.shouldClearGate == true)
        if case .failed(let reason) = expired.turn {
            #expect(reason.contains("30s"))
        } else {
            Issue.record("Expected .failed on FollowupMountGate expiry, got \(expired.turn)")
        }

        // 6. `stripShortcutSuffix` covers all 4 full/half-width comma markers.
        #expect(GeminiSelectors.stripShortcutSuffix("退出临时对话，键盘快捷键为 ⌘J") == "退出临时对话")
        #expect(GeminiSelectors.stripShortcutSuffix("退出临时对话, 键盘快捷键为 ⌘J") == "退出临时对话")
        #expect(
            GeminiSelectors.stripShortcutSuffix("Exit Temporary Chat, keyboard shortcut ⌘J") == "Exit Temporary Chat")
        #expect(
            GeminiSelectors.stripShortcutSuffix("Exit Temporary Chat，keyboard shortcut ⌘J") == "Exit Temporary Chat")
        #expect(GeminiSelectors.stripShortcutSuffix("New Chat\u{FFFC}, keyboard shortcut ⌘N") == "New Chat")
    }

    @Test(
        "v5.7.0 executeSidebarSweep: multi-page scroll, defer reset to 0.0, no false missing, and fine-grained draft guard"
    )
    func v570SidebarSweepScrollResetNoFalseMissingAndDraftProtection() async {
        // 1. Fine-grained draft disposition truth table:
        #expect(
            GeminiDriver.evaluateSidebarDraftDisposition(hasUnsentDraft: false, selectedConversationId: nil) == .clear)
        #expect(
            GeminiDriver.evaluateSidebarDraftDisposition(hasUnsentDraft: true, selectedConversationId: nil)
                == .yieldAllWithoutEscape)
        #expect(
            GeminiDriver.evaluateSidebarDraftDisposition(hasUnsentDraft: true, selectedConversationId: "  ")
                == .yieldAllWithoutEscape)
        #expect(
            GeminiDriver.evaluateSidebarDraftDisposition(hasUnsentDraft: true, selectedConversationId: "c_sel_1")
                == .skipConversation("c_sel_1"))

        // 2. Abolish false `missing`: even when `totalRowCount <= 50`, `allowScroll == false` or `maxDeletes != nil`
        //    MUST report unseen IDs as `notVisibleInSidebarIds` (NEVER `alreadyMissingIds`)!
        let noScrollOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_vis_1", "c_unseen_1"], allowScroll: false, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_vis_1", "c_personal"], totalRowCount: 12, scrollValue: 0.0,
                    hasVerticalScrollBar: false, draftDisposition: .clear)
            },
            scrollTo: { _ in false }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in cid == "c_vis_1" })
        #expect(noScrollOut.deletedIds == ["c_vis_1"])
        #expect(noScrollOut.alreadyMissingIds.isEmpty)
        #expect(noScrollOut.notVisibleInSidebarIds == ["c_unseen_1"])

        // When `maxDeletes` is NOT hit (`hitDeleteLimit == false`) on a complete top-to-bottom scan,
        // genuinely absent targets converge cleanly to `alreadyMissingIds`; when `maxDeletes` IS hit,
        // remaining unseen targets stay in `notVisibleInSidebarIds`.
        let uncappedHitOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_unseen_2"], allowScroll: true, maxDeletes: 8,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_personal"], totalRowCount: 1, scrollValue: 0.0,
                    hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { _ in false }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in true })
        #expect(uncappedHitOut.alreadyMissingIds == ["c_unseen_2"])
        #expect(uncappedHitOut.notVisibleInSidebarIds.isEmpty)

        let cappedHitOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_vis_hit", "c_unseen_after_cap"], allowScroll: true, maxDeletes: 1,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_vis_hit", "c_personal"], totalRowCount: 2, scrollValue: nil,
                    hasVerticalScrollBar: false, draftDisposition: .clear)
            },
            scrollTo: { _ in false }, resetScrollToTop: {}, canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in cid == "c_vis_hit" })
        #expect(cappedHitOut.deletedIds == ["c_vis_hit"])
        #expect(cappedHitOut.alreadyMissingIds.isEmpty)
        #expect(cappedHitOut.notVisibleInSidebarIds == ["c_unseen_after_cap"])

        // 3. Full multi-page scroll sweep: skips draft-selected `c_draft_sel` (passing `forbidEscape == true` on
        //    other deletes), scrolls across pages to delete `c_page_3`, confirms stable bottom (`>= 0.99` twice),
        //    marks truly absent `c_gone_forever` as `alreadyMissingIds`, and resets scrollbar back to `0.0`!
        let scrollPos = OSAllocatedUnfairLock(initialState: 0.0)
        let resetCount = OSAllocatedUnfairLock(initialState: 0)
        let aliveRows = OSAllocatedUnfairLock(initialState: [
            "c_draft_sel", "c_page_1", "c_user_a", "c_user_b", "c_user_c",
            "c_user_d", "c_user_e", "c_user_f", "c_page_3", "c_tail_anchor",
        ])
        let recordedForbidEscape = OSAllocatedUnfairLock(initialState: [Bool]())

        let fullOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_draft_sel", "c_page_1", "c_page_3", "c_gone_forever", "conv-not-managed"],
            allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let rows = aliveRows.withLock { $0 }
                let pos = scrollPos.withLock { $0 }
                let windowSize = 4
                let maxStart = max(0, rows.count - windowSize)
                let start = min(maxStart, Int((pos * Double(maxStart)).rounded()))
                let visible = Array(rows[start..<min(rows.count, start + windowSize)])
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: visible, totalRowCount: rows.count, scrollValue: pos,
                    hasVerticalScrollBar: true, draftDisposition: .skipConversation("c_draft_sel"))
            },
            scrollTo: { next in
                scrollPos.withLock { $0 = next }
                return true
            },
            resetScrollToTop: {
                scrollPos.withLock { $0 = 0.0 }
                resetCount.withLock { $0 += 1 }
            },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, forbidEsc in
                recordedForbidEscape.withLock { $0.append(forbidEsc) }
                aliveRows.withLock { $0.removeAll { $0 == cid } }
                return true
            })
        #expect(fullOut.deletedIds == ["c_page_1", "c_page_3"])
        #expect(fullOut.alreadyMissingIds == ["c_gone_forever"])
        #expect(fullOut.notVisibleInSidebarIds.isEmpty)
        #expect(Set(fullOut.failedOrYieldedIds) == Set(["conv-not-managed", "c_draft_sel"]))
        #expect(recordedForbidEscape.withLock { $0 } == [true, true])
        #expect(resetCount.withLock { $0 } == 1)
        #expect(scrollPos.withLock { $0 } == 0.0)

        // 4. Mid-scroll abort / global draft yield (`yieldAllWithoutEscape`) MUST still trigger `defer` scroll reset
        //    to `0.0` and NEVER mark unseen targets as `alreadyMissingIds`!
        let abortScrollPos = OSAllocatedUnfairLock(initialState: 0.0)
        let abortResetCount = OSAllocatedUnfairLock(initialState: 0)
        let abortedOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_deep_target"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let pos = abortScrollPos.withLock { $0 }
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_other_1", "c_other_2", "c_other_3", "c_other_4"],
                    totalRowCount: 20, scrollValue: pos, hasVerticalScrollBar: true,
                    draftDisposition: pos > 0 ? .yieldAllWithoutEscape : .clear)
            },
            scrollTo: { next in
                abortScrollPos.withLock { $0 = next }
                return true
            },
            resetScrollToTop: {
                abortScrollPos.withLock { $0 = 0.0 }
                abortResetCount.withLock { $0 += 1 }
            },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in true })
        #expect(abortedOut.alreadyMissingIds.isEmpty)
        #expect(abortedOut.failedOrYieldedIds == ["c_deep_target"])
        #expect(abortResetCount.withLock { $0 } == 1)
        #expect(abortScrollPos.withLock { $0 } == 0.0)
    }

    @Test(
        "v5.7.0 blind-review P0/P1/P2 regressions: initial non-top scroll reset, 220-row no-skip step, static fallback, and live mid-page draft"
    )
    func v570BlindReviewSweepRegressions() async {
        // 1. P0-1: Starting at bottom (`scrollValue == 1.0`) MUST reset to `0.0` before sweeping so top rows are found
        //    and NEVER falsely marked `alreadyMissing`.
        let rows20 = (0..<20).map { "c_row_\($0)" }
        let startAtBottomPos = OSAllocatedUnfairLock(initialState: 1.0)
        let startAtBottomRows = OSAllocatedUnfairLock(initialState: rows20)
        let bottomStartOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_row_0", "c_row_19", "c_truly_gone"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let rows = startAtBottomRows.withLock { $0 }
                let pos = startAtBottomPos.withLock { $0 }
                let maxStart = max(0, rows.count - 5)
                let start = min(maxStart, Int((pos * Double(maxStart)).rounded()))
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: Array(rows[start..<min(rows.count, start + 5)]),
                    totalRowCount: rows.count, scrollValue: pos, hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { next in
                startAtBottomPos.withLock { $0 = next }
                return true
            },
            resetScrollToTop: { startAtBottomPos.withLock { $0 = 0.0 } },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in
                startAtBottomRows.withLock { $0.removeAll { $0 == cid } }
                return true
            })
        #expect(bottomStartOut.deletedIds == ["c_row_0", "c_row_19"])
        #expect(bottomStartOut.alreadyMissingIds == ["c_truly_gone"])
        #expect(startAtBottomPos.withLock { $0 } == 0.0)

        // 2. P0-2: 220-row sidebar with 12-row viewport MUST step below 0.10 so middle rows are never skipped!
        let rows220 = (0..<220).map { "c_long_\($0)" }
        let longPos = OSAllocatedUnfairLock(initialState: 0.0)
        let longRows = OSAllocatedUnfairLock(initialState: rows220)
        let longTargets = ["c_long_15", "c_long_87", "c_long_143", "c_long_205", "c_long_missing"]
        let longOut = await GeminiDriver.executeSidebarSweep(
            targetIds: longTargets, allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let rows = longRows.withLock { $0 }
                let pos = longPos.withLock { $0 }
                let maxStart = max(0, rows.count - 12)
                let start = min(maxStart, Int((pos * Double(maxStart)).rounded()))
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: Array(rows[start..<min(rows.count, start + 12)]),
                    totalRowCount: rows.count, scrollValue: pos, hasVerticalScrollBar: true, draftDisposition: .clear)
            },
            scrollTo: { next in
                longPos.withLock { $0 = next }
                return true
            },
            resetScrollToTop: { longPos.withLock { $0 = 0.0 } },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in
                longRows.withLock { $0.removeAll { $0 == cid } }
                return true
            })
        #expect(Set(longOut.deletedIds) == Set(["c_long_15", "c_long_87", "c_long_143", "c_long_205"]))
        #expect(longOut.alreadyMissingIds == ["c_long_missing"])
        #expect(longPos.withLock { $0 } == 0.0)

        // 3. P1-1: Static fallback (`usedNativeVisibleRows: false`) exits after 2 stagnant steps and NEVER fakes missing!
        let staticPos = OSAllocatedUnfairLock(initialState: 0.0)
        let staticScrollCalls = OSAllocatedUnfairLock(initialState: 0)
        let staticOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_deep_hidden"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_top_1", "c_top_2", "c_top_3"], totalRowCount: 120,
                    scrollValue: staticPos.withLock { $0 }, hasVerticalScrollBar: true,
                    draftDisposition: .clear, usedNativeVisibleRows: false)
            },
            scrollTo: { next in
                staticPos.withLock { $0 = next }
                staticScrollCalls.withLock { $0 += 1 }
                return true
            },
            resetScrollToTop: { staticPos.withLock { $0 = 0.0 } },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in false })
        #expect(staticScrollCalls.withLock { $0 } <= 2)
        #expect(staticOut.alreadyMissingIds.isEmpty)
        #expect(staticOut.notVisibleInSidebarIds == ["c_deep_hidden"])

        // 4. P1-5: Per-row `checkLiveDraft` catches a draft appearing mid-page between row 1 and row 2!
        let deleteCount = OSAllocatedUnfairLock(initialState: 0)
        let liveDraftOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_m1", "c_m2"], allowScroll: false, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                GeminiDriver.SidebarPageSnapshot(
                    visibleIds: ["c_m1", "c_m2"], totalRowCount: 2, scrollValue: 0.0,
                    hasVerticalScrollBar: false, draftDisposition: .clear)
            },
            scrollTo: { _ in false }, resetScrollToTop: {},
            checkLiveDraft: {
                deleteCount.withLock { $0 } >= 1 ? .skipConversation("c_m2") : .clear
            },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { _, _ in
                deleteCount.withLock { $0 += 1 }
                return true
            })
        #expect(liveDraftOut.deletedIds == ["c_m1"])
        #expect(liveDraftOut.failedOrYieldedIds == ["c_m2"])

        // 5. Real-hardware perf regression: `executeSidebarSweep` reuses post-scroll snapshots (no duplicate
        //    `inspectPage()` per scroll step) and sizes steps from `visibleRowCount` even when header rows occupy
        //    the top of the sidebar (`visibleIds.count < visibleRowCount`).
        let rows300 = (0..<8).map { "header_\($0)" } + (0..<292).map { "c_deep_\($0)" }
        let perfPos = OSAllocatedUnfairLock(initialState: 0.0)
        let perfRows = OSAllocatedUnfairLock(initialState: rows300)
        let inspectCalls = OSAllocatedUnfairLock(initialState: 0)
        let scrollCalls = OSAllocatedUnfairLock(initialState: 0)
        let perfOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_deep_130", "c_deep_250", "c_deep_absent"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                inspectCalls.withLock { $0 += 1 }
                let rows = perfRows.withLock { $0 }
                let pos = perfPos.withLock { $0 }
                let windowSize = 15
                let maxStart = max(0, rows.count - windowSize)
                let start = min(maxStart, Int((pos * Double(maxStart)).rounded()))
                let slice = Array(rows[start..<min(rows.count, start + windowSize)])
                let convIds = slice.filter { $0.hasPrefix("c_") }
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: convIds, totalRowCount: rows.count, scrollValue: pos, hasVerticalScrollBar: true,
                    draftDisposition: .clear, usedNativeVisibleRows: true, visibleRowCount: slice.count)
            },
            scrollTo: { next in
                scrollCalls.withLock { $0 += 1 }
                perfPos.withLock { $0 = next }
                return true
            },
            resetScrollToTop: { perfPos.withLock { $0 = 0.0 } },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, _ in
                perfRows.withLock { $0.removeAll { $0 == cid } }
                return true
            })
        #expect(perfOut.deletedIds == ["c_deep_130", "c_deep_250"])
        #expect(perfOut.alreadyMissingIds == ["c_deep_absent"])
        #expect(scrollCalls.withLock { $0 } <= 26)
        // Single inspect per page (1 initial + scrollCalls + 2 post-delete re-reads + 1 bottom confirm).
        #expect(inspectCalls.withLock { $0 } <= scrollCalls.withLock { $0 } + 6)

        // 6. Real-hardware virtualization regression: when the selected conversation (`c_top_draft`) scrolls offscreen
        //    and AppKit virtualizes its row (so live visible selection returns nil), retaining `knownSelectedId`
        //    preserves `.skipConversation("c_top_draft")` + `forbidEscape == true` instead of falsely aborting deep deletes!
        let virtRows = ["c_top_draft"] + (1..<40).map { "c_v_\($0)" }
        let virtPos = OSAllocatedUnfairLock(initialState: 0.0)
        let virtList = OSAllocatedUnfairLock(initialState: virtRows)
        let virtForbid = OSAllocatedUnfairLock(initialState: [Bool]())
        let knownSelected = "c_top_draft"
        let virtOut = await GeminiDriver.executeSidebarSweep(
            targetIds: ["c_top_draft", "c_v_35"], allowScroll: true, maxDeletes: nil,
            scrollSettleNanoseconds: 0, bottomConfirmDelayNanoseconds: 0,
            inspectPage: {
                let rows = virtList.withLock { $0 }
                let pos = virtPos.withLock { $0 }
                let windowSize = 6
                let maxStart = max(0, rows.count - windowSize)
                let start = min(maxStart, Int((pos * Double(maxStart)).rounded()))
                return GeminiDriver.SidebarPageSnapshot(
                    visibleIds: Array(rows[start..<min(rows.count, start + windowSize)]),
                    totalRowCount: rows.count, scrollValue: pos, hasVerticalScrollBar: true,
                    draftDisposition: .clear, usedNativeVisibleRows: true, visibleRowCount: windowSize)
            },
            scrollTo: { next in
                virtPos.withLock { $0 = next }
                return true
            },
            resetScrollToTop: { virtPos.withLock { $0 = 0.0 } },
            checkLiveDraft: {
                let liveVisibleSelection: String? = virtPos.withLock { $0 } <= 0.05 ? knownSelected : nil
                return GeminiDriver.evaluateSidebarDraftDisposition(
                    hasUnsentDraft: true, selectedConversationId: liveVisibleSelection ?? knownSelected)
            },
            canDelete: nil, shouldAbort: nil,
            deleteVisibleRow: { cid, forbidEsc in
                virtForbid.withLock { $0.append(forbidEsc) }
                virtList.withLock { $0.removeAll { $0 == cid } }
                return true
            })
        #expect(virtOut.deletedIds == ["c_v_35"])
        #expect(virtOut.failedOrYieldedIds == ["c_top_draft"])
        #expect(virtForbid.withLock { $0 } == [true])
    }
}
