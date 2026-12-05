import ApplicationServices
import Foundation
import GDDCore
@testable import GeminiAX
import os
import Testing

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

    @Test("Approval card detection strips shortcut suffixes and rejects Running/Continuing false positives")
    func approvalCardDetectionAndWordBoundaries() {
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

        // Regression: "Running..." / "Running tests" / "Continuing..." / "运行中..." must NEVER trigger approval!
        let runningStatusRows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXHeading", description: "Build project")
                    ])
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXButton", identifier: "tab_stop_tool_status", title: "Running...", enabled: true),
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
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXCell", children: [
                        AXNode(role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Something went wrong. Please try again.")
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
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 1 prompt")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Old network timeout")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 2 prompt")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXStaticText", value: "Fresh Turn 2 answer"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true),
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
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Turn 1 prompt")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Old network timeout")
                ]),
                AXNode(role: "AXRow", children: [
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

        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Prefix not in elided heading", elapsed: 4.0)
        guard case .done(let markdown, let steps) = state else {
            Issue.record("Expected .done, got \(state)")
            return
        }
        #expect(steps == ["Analyzed request"])
        #expect(markdown == longCode)
    }

    @Test("Mode, Chinese/English temp chat toolbar+placeholder, folder chip, and backoff helpers")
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

        // Ensure collapse_button with spoofed "Temporary chat" description is ignored in favor of tempChat_button.
        let toolbar = AXNode(
            role: "AXToolbar",
            children: [
                AXNode(role: "AXButton", identifier: "collapse_button", description: "Temporary chat"),
                AXNode(role: "AXButton", identifier: "tempChat_button", description: "Temporary chat"),
            ]
        )
        #expect(GeminiSelectors.findTempChatButton(in: toolbar)?.identifier == "tempChat_button")

        // Chinese & English temporary chat composer placeholders both recognized as composer AND active temp chat.
        let zhTempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "在临时对话中提问"),
            ]
        )
        #expect(GeminiSelectors.findComposerInput(in: zhTempPane)?.description == "在临时对话中提问")
        #expect(GeminiSelectors.isTempChatActive(in: zhTempPane) == true)

        let enTempPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXTextArea", description: "Ask questions in a temporary chat"),
            ]
        )
        #expect(GeminiSelectors.findComposerInput(in: enTempPane)?.description == "Ask questions in a temporary chat")
        #expect(GeminiSelectors.isTempChatActive(in: enTempPane) == true)

        #expect(TurnObserver.backoffDuration(attempt: 0) == 0.2)
        #expect(TurnObserver.backoffDuration(attempt: 1) == 0.4)
        #expect(TurnObserver.backoffDuration(attempt: 2) == 0.8)
        #expect(TurnObserver.backoffDuration(attempt: 3) == 1.6)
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
        let matched = try BookmarkReader.validateAuthorizedFolder(authorizedDir.path + "/", authorizedFolders: authorized)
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
            if case .unauthorizedFolder = err {} else {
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

    @Test("GeminiDriver doctor(includeModels:includeFolders:) v4.1.0 and unauthorized folder zero-UI guard")
    func driverDoctorAndZeroUIUnauthorizedGuard() async {
        let mockFolders = [
            AuthorizedFolderEntry(path: "/tmp/gdd-authorized-alpha", name: "gdd-authorized-alpha"),
        ]
        // Inject deterministic capability probe so headless tests never open live Gemini.app popovers.
        let driver = GeminiDriver(
            folderProvider: { mockFolders },
            capabilityProbeOverride: { _ in
                (
                    models: ["auto", "hydrogen", "neon", "carbon"],
                    levelsByModel: [
                        "auto": [],
                        "hydrogen": ["low", "medium", "high"],
                        "neon": ["low", "medium", "high"],
                        "carbon": ["low", "medium", "high"],
                    ]
                )
            }
        )

        #expect(GeminiDriver.driverVersion == "4.1.0")

        let reportWithFolders = await driver.doctor(includeModels: true, includeFolders: true)
        #expect(reportWithFolders.version == "4.1.0")
        #expect(reportWithFolders.focusPreserved == true)
        #expect(reportWithFolders.availableModels == ["auto", "hydrogen", "neon", "carbon"])
        #expect(reportWithFolders.authorizedFolders == mockFolders)

        let reportWithoutFolders = await driver.doctor(includeModels: false, includeFolders: false)
        #expect(reportWithoutFolders.version == "4.1.0")
        #expect(reportWithoutFolders.availableModels.isEmpty)
        #expect(reportWithoutFolders.authorizedFolders.isEmpty)

        // Submitting Task mode with unauthorized path throws immediately BEFORE touching UI or AX!
        do {
            _ = try await driver.submit(
                SubmitRequest(
                    prompt: "hello",
                    mode: .task,
                    folder: "/tmp/definitely-not-authorized/gdd-authorized-alpha"
                )
            )
            Issue.record("Expected DriverError.unauthorizedFolder")
        } catch let err as DriverError {
            #expect(err.errorCode == "FOLDER_NOT_AUTHORIZED")
            if case .unauthorizedFolder = err {} else {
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
                                        AXNode(role: "AXMenuItem", title: "Window", value: normReal, enabled: true),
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
                        AXNode(role: "AXMenuItem", identifier: "performAction", title: "Window", value: normReal, enabled: true),
                    ]
                ),
            ]
        )

        let items = GeminiSelectors.extractPopupMenuFolderItems(from: appTree)
        // Must contain ONLY the 2 valid folder items from the popup AXMenu (excluding AXMenuBar, Add new folder, performAction).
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
            .init(index: 0, size: CGSize(width: 1200, height: 800), isMinimized: true),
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
            #expect(failAttempts.withLock { $0 } == 4) // 1 initial + 3 retries
        }

        // 3. Non-transient errors do NOT retry.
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
            conversation: ConversationRef(id: "conv-1", title: "Demo", isTemporary: false),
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
        let baseRightPane = GeminiSelectors.findRightPane(in: window)
        #expect(GeminiSelectors.quickTurnProbe(in: baseRightPane) == .needsFullRead)

        // 2. Real response_turn fixture (completed with copy-button, no stop_button) -> .needsFullRead.
        let completedTurn = try loadFixture("response_turn")
        #expect(GeminiSelectors.quickTurnProbe(in: completedTurn) == .needsFullRead)

        // 3. Inject stop_button into window_skeleton rightPane -> short-circuits to .generating!
        var streamingPane = baseRightPane
        var streamingChildren = streamingPane.children ?? []
        streamingChildren.append(AXNode(role: "AXButton", identifier: "stop_button", description: "Stop generating", enabled: true))
        streamingPane.children = streamingChildren
        #expect(GeminiSelectors.quickTurnProbe(in: streamingPane) == .generating)

        // 4. Localized Chinese "停止生成" button without identifier also detects .generating.
        let zhStreamingPane = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXButton", description: "停止生成", enabled: true),
                AXNode(role: "AXGroup", children: [
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXHeading", description: "分析日志")
                    ]),
                    AXNode(role: "AXRow", children: [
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
                AXNode(role: "AXGroup", children: [
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXHeading", description: "Run local check")
                    ]),
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXStaticText", value: "Run command?"),
                        AXNode(role: "AXButton", title: "允许，键盘快捷键为 ⌘↩", enabled: true),
                        AXNode(role: "AXButton", title: "Always allow, keyboard shortcut ⇧⌘↩", enabled: true),
                    ]),
                ]),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: approvalInRowPane, expectedPromptPrefix: "Run local check") == .needsFullRead)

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
                AXNode(role: "AXGroup", children: [
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXHeading", description: "Turn 1 prompt")
                    ]),
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXButton", title: "Allow", enabled: true),
                        AXNode(role: "AXGroup", identifier: "chat.failedTurnErrorView", description: "Old error"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true),
                    ]),
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXHeading", description: "Turn 2 prompt")
                    ]),
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXStaticText", value: "Streaming Turn 2..."),
                    ]),
                ]),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: multiTurnStreamingPane, expectedPromptPrefix: "Turn 2 prompt") == .generating)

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
                AXNode(role: "AXGroup", children: [
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXHeading", description: "Turn 2 prompt")
                    ]),
                    AXNode(role: "AXRow", children: [
                        AXNode(role: "AXStaticText", value: "Done answer"),
                        AXNode(role: "AXButton", identifier: "copy-button", description: "Copy response", enabled: true),
                    ]),
                ]),
            ]
        )
        #expect(GeminiSelectors.quickTurnProbe(in: finishedWithCopyPane, expectedPromptPrefix: "Turn 2 prompt") == .needsFullRead)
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

    @Test("TurnObserver multi-element wait and GeminiDriver.waitForTurnSignal watch all 4 AX events and respect cancellation")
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
        let conv = ConversationRef(id: "ephemeral-cancel-test", isTemporary: true)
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
        #expect(GeminiSelectors.extractThinkingLevelOptions(from: zhKeywordOnlyPopover).map(\.canonical) == ["low", "medium", "high"])

        // 2. Chinese AI tool disclaimer "Gemini 是一款 AI 工具，其回答未必正确无误。" must be stripped cleanly.
        let zhDisclaimerRows = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "请只回复两个字母：OK")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXStaticText", value: "OK"),
                    AXNode(role: "AXStaticText", value: "Gemini 是一款 AI 工具，其回答未必正确无误。"),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXStaticText", value: "Gemini 是一款 AI 工具，其回答未必正确无误。"),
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
                        AXNode(role: "AXMenuBarItem", title: "Window", children: [
                            AXNode(role: "AXMenu", children: [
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
                                                                        AXNode(role: "AXMenuItem", title: "slot-1", value: slot1Raw, enabled: true),
                                                                        AXNode(role: "AXMenuItem", title: "slot-2", value: slot2Raw, enabled: true),
                                                                        AXNode(role: "AXMenuItem", identifier: "performAction", title: "slot-1", value: slot1Raw, enabled: true),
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

        let extracted = GeminiSelectors.extractPopupMenuFolderItems(from: windowWithNestedFolderMenu)
        #expect(extracted.count == 2)
        #expect(extracted.map(\.title) == ["slot-1", "slot-2"])
        #expect(GeminiSelectors.matchFolderMenuItem(extracted[0], normalizedTargetPath: normSlot1) == true)
        #expect(GeminiSelectors.matchFolderMenuItem(extracted[1], normalizedTargetPath: normSlot1) == false)
    }

    // MARK: - Regression Tests (Exact Approval, Shallow Probe, Banner & Inline Code Widget)

    @Test("matchesExactApprovalButton requires exact normalized equality and never clicks Always allow for Allow")
    func exactApprovalButtonMatching() {
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: "允许，键盘快捷键为 ⌘↩", requestedLabel: "允许") == true)
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: "Allow, keyboard shortcut ⌘↩", requestedLabel: "Allow") == true)
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: "始终允许，键盘快捷键为 ⇧⌘↩", requestedLabel: "始终允许") == true)

        // CRITICAL SAFETY: "允许" / "Allow" MUST NEVER match "始终允许" / "Always allow"!
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: "始终允许，键盘快捷键为 ⇧⌘↩", requestedLabel: "允许") == false)
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: "Always allow, keyboard shortcut ⇧⌘↩", requestedLabel: "Allow") == false)
        #expect(GeminiSelectors.matchesExactApprovalButton(candidateLabel: "Allow once", requestedLabel: "Allow") == false)
    }

    @Test("quickTurnProbe sees approval cards inside gdd.shallowTrailingRows even when AXScrollArea is empty")
    func shallowProbeWithEmptyScrollAreaDetectsApproval() {
        let shallowSnap = AXNode(
            role: "AXGroup",
            children: [
                AXNode(role: "AXScrollArea", children: []), // empty because skipMessageListRows: true!
                AXNode(role: "AXButton", identifier: "stop_button", description: "Stop generating", enabled: true),
                AXNode(
                    role: "AXGroup",
                    identifier: "gdd.shallowTrailingRows",
                    children: [
                        AXNode(role: "AXRow", children: [
                            AXNode(role: "AXHeading", description: "Run tests")
                        ]),
                        AXNode(role: "AXRow", children: [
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
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXHeading", description: "Show example")
                ]),
                AXNode(role: "AXRow", children: [
                    AXNode(role: "AXStaticText", value: "此任务的关联文件夹已备份。当你跟进任务或 24 小时后，备份将自动删除。"),
                    AXNode(role: "AXStaticText", value: "info"),
                    AXNode(role: "AXGroup", children: [
                        AXNode(role: "AXStaticText", value: "第一段说明：\n\u{FFFC}\n第二段结论。"),
                        AXNode(role: "AXButton", identifier: "code-widget", title: "```swift\nlet x = 1\n```", enabled: true),
                    ]),
                    AXNode(role: "AXButton", identifier: "copy-button", description: "复制回答", enabled: true),
                ]),
            ]
        )
        let state = GeminiSelectors.extractTurnState(from: rows, expectedPromptPrefix: "Show example", elapsed: 1.0)
        guard case .done(let markdown, _) = state else {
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

    @Test("FocusGuard restores frontmost app when Gemini steals focus, re-hides when previously hidden, and never hijacks a third app")
    func focusGuardRestorationDecisions() {
        let prevSnap = FocusSnapshot(
            previousAppPID: 1234,
            previousBundleIdentifier: "com.google.antigravity",
            previousWindow: nil,
            geminiWasHidden: true
        )

        // 1. Gemini stole focus -> restore frontmost + raise window + re-hide Gemini at end of submit.
        let stole = FocusGuard.restorationPlan(
            snapshot: prevSnap,
            currentFrontmostBundleID: AXClient.geminiBundleIdentifier,
            rehideIfWasHidden: true,
            autoHideEnabled: false
        )
        #expect(stole.shouldRestoreFrontmost == true)
        #expect(stole.shouldRaisePreviousWindow == true)
        #expect(stole.shouldHideGemini == true)

        // 2. User manually switched to a third app (e.g. Brave Browser) -> NEVER yank them back to Antigravity!
        let switchedThird = FocusGuard.restorationPlan(
            snapshot: prevSnap,
            currentFrontmostBundleID: "com.brave.Browser",
            rehideIfWasHidden: true,
            autoHideEnabled: false
        )
        #expect(switchedThird.shouldRestoreFrontmost == false)
        #expect(switchedThird.shouldRaisePreviousWindow == false)
        #expect(switchedThird.shouldHideGemini == true)

        // 3. User was already inside Gemini.app before dispatch -> do nothing.
        let alreadyInGemini = FocusSnapshot(
            previousAppPID: nil,
            previousBundleIdentifier: nil,
            previousWindow: nil,
            geminiWasHidden: false
        )
        let noop = FocusGuard.restorationPlan(
            snapshot: alreadyInGemini,
            currentFrontmostBundleID: AXClient.geminiBundleIdentifier,
            rehideIfWasHidden: true,
            autoHideEnabled: true
        )
        #expect(noop.shouldRestoreFrontmost == false)
        #expect(noop.shouldRaisePreviousWindow == false)
        #expect(noop.shouldHideGemini == false)

        // 4. Environment flag parsing for opt-in auto-hide.
        #expect(FocusGuard.isAutoHideEnabled(environment: [:]) == false)
        #expect(FocusGuard.isAutoHideEnabled(environment: ["GDD_BACKGROUND_HIDE": "1"]) == true)
        #expect(FocusGuard.isAutoHideEnabled(environment: ["GDD_AUTO_HIDE": "true"]) == true)
        #expect(FocusGuard.isAutoHideEnabled(environment: ["GDD_BACKGROUND_HIDE": "0"]) == false)
    }
}
