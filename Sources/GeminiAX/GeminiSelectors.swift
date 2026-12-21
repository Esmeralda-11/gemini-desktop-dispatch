import Foundation
import GDDCore

/// Parsed sidebar conversation entry from Gemini's `AXOutline`.
public struct SidebarConversation: Sendable, Equatable {
    public let id, title: String
    public let selected, ready, needsAttention: Bool

    public init(id: String, title: String, selected: Bool, ready: Bool, needsAttention: Bool) {
        (self.id, self.title, self.selected, self.ready, self.needsAttention) =
            (id, title, selected, ready, needsAttention)
    }
}

/// Parsed model option inside the `tab_stop_model_selector` popover.
public struct ModelOption: Sendable, Equatable {
    public let canonical, description: String
    public let selected: Bool

    public init(canonical: String, description: String, selected: Bool) {
        (self.canonical, self.description, self.selected) = (canonical, description, selected)
    }
}

/// Parsed thinking level option inside the nested `Thinking level` popover.
public struct ThinkingLevelOption: Sendable, Equatable {
    public let canonical, description: String
    public let selected: Bool

    public init(canonical: String, description: String, selected: Bool) {
        (self.canonical, self.description, self.selected) = (canonical, description, selected)
    }
}

/// Result of a fast shallow accessibility probe on `rightPane`.
public enum QuickTurnProbeResult: Sendable, Equatable {
    case generating, needsFullRead
}

/// Pre-send snapshot signature used to prevent `readOnce` from returning a previous turn's
/// `.done` / `.failed` DOM state before SwiftUI mounts a follow-up turn's message row.
public struct FollowupMountGate: Sendable, Equatable {
    public let minRowCount, minUserRowCount: Int
    public let previousLastUserHeading: String?
    public let previousTrailingWasAssistant: Bool
    public let previousLastUserRowIndex: Int?

    public init(
        minRowCount: Int, minUserRowCount: Int, previousLastUserHeading: String?,
        previousTrailingWasAssistant: Bool, previousLastUserRowIndex: Int? = nil
    ) {
        (self.minRowCount, self.minUserRowCount, self.previousLastUserHeading) =
            (minRowCount, minUserRowCount, previousLastUserHeading)
        (self.previousTrailingWasAssistant, self.previousLastUserRowIndex) =
            (previousTrailingWasAssistant, previousLastUserRowIndex)
    }
}

/// Pure functions over `AXNode` snapshots encoding `Gemini.app`'s macOS Accessibility tree.
public enum GeminiSelectors {
    public static let richImageCardIdentifierPrefix = "tab_stop_rich_image_card_"
    internal static let modelKeywords = ["choose model", "select model", "选择模型", "当前模式为", "current mode is"]
    internal static let textContentRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXTextField", "AXHeading"]
    internal static let taskChromeLabels: Set<String> = ["info", "信息"]
    internal static let ignoredThinkingStepLabels: Set<String> = [
        "show thinking", "hide thinking", "显示思考过程", "隐藏思考过程",
    ]
    internal static let pureUIButtonLabels: Set<String> = [
        "good response", "bad response", "regenerate", "copy response", "more actions", "copy code", "copy table",
        "share & export", "more", "redo",
        "好", "不好", "重做", "重新生成", "复制回答", "复制代码", "复制表格", "更多", "显示更多选项", "分享和导出",
    ]
    private static let thinkingLevelButtonLabels: Set<String> = ["thinking level", "思考等级"]
    private static let taskModeButtonLabels: Set<String> = [
        "任务", "task", "assign", "任务模式", "task mode", "assign task", "分配任务",
    ]
    private static let askModeButtonLabels: Set<String> = ["对话", "ask", "chat", "提问", "对话模式", "ask mode"]
    private static let newChatIdentifiers: Set<String> = [
        "new_chat_button", "newchat_button", "sidebar_new_chat", "sidebar_header_new_chat", "toolbar_new_chat",
    ]
    private static let newChatLabels: Set<String> = ["new chat", "发起新对话", "新建对话", "新对话", "开始新对话"]
    private static let copyImageLabels: Set<String> = [
        "copy image", "复制图片", "复制图像", "复制照片", "複製圖片", "複製圖像", "拷貝圖片",
    ]
    private static let nonModeButtonIDs: Set<String> = [
        "copy-button", "code-widget", "stop_button", "send_button", "tab_stop_model_selector", "tempChat_button",
        "sidebar_toggle",
    ]
    private static let modeControlRoles: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXMenuButton"]
    private static let nonModeSearchSkipRoles: Set<String> = ["AXOutline", "AXMenuBar", "AXMenuBarItem", "AXScrollBar"]
    private static let disclaimerSubstrings: [String] = [
        "gemini is ai and can make mistakes", "gemini 可能会出错", "gemini can make mistakes", "gemini 是一款 ai 工具",
        "其回答未必正确无误", "此任务的关联文件夹已备份", "当你跟进任务或 24 小时后", "当你继续执行任务或 24 小时后",
        "the folder linked to this task has been backed up", "this task's linked folder has been backed up",
    ]
    private static let modelCanonicalRules: [(canonical: String, keywords: [String])] = [
        ("auto", ["auto", "自动"]), ("hydrogen", ["hydrogen", "日常帮助"]),
        ("neon", ["neon", "更深入的分析"]), ("carbon", ["carbon", "代码和复杂工作"]),
    ]
    private static let levelKeywordRules: [(canonical: String, prefix: String, keywords: [String])] = [
        ("low", "low", ["快速", "高效"]),
        ("medium", "medium", ["均衡", "中等", "深度适中", "适中"]),
        ("high", "high", ["彻底", "深入", "超级详尽", "详尽"]),
    ]

    // MARK: - Composable Tree & Text Helpers

    internal static func firstPrunedDescendant(
        in node: AXNode, skipRoles: Set<String>, where predicate: (AXNode) -> Bool
    ) -> AXNode? {
        guard !skipRoles.contains(node.role) else { return nil }
        if predicate(node) { return node }
        for child in node.children ?? [] {
            if let hit = firstPrunedDescendant(in: child, skipRoles: skipRoles, where: predicate) { return hit }
        }
        return nil
    }

    internal static func prunedDescendants(
        in node: AXNode, skipRoles: Set<String>, where predicate: (AXNode) -> Bool
    ) -> [AXNode] {
        guard !skipRoles.contains(node.role) else { return [] }
        return (predicate(node) ? [node] : [])
            + (node.children ?? []).flatMap { prunedDescendants(in: $0, skipRoles: skipRoles, where: predicate) }
    }

    internal static func cleanObjectText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    internal static func appendUnique(_ item: String, to list: inout [String]) {
        if !item.isEmpty && !list.contains(item) { list.append(item) }
    }

    internal static func hasDisclaimer(_ lower: String) -> Bool {
        disclaimerSubstrings.contains { lower.contains($0) }
    }

    internal static func isCodeWidgetButton(_ node: AXNode) -> Bool {
        node.role == "AXButton"
            && (node.identifier == "code-widget" || (node.identifier?.hasPrefix("copy-button-") ?? false))
    }

    internal static func isThinkingOrTaskStepNode(_ node: AXNode) -> Bool {
        node.identifier == "thinkingBubbleHeader" || (node.identifier?.hasPrefix("task-step") ?? false)
    }

    public static func buttonCandidateLabel(_ node: AXNode) -> String {
        if let t = node.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return node.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    public static func stripShortcutSuffix(_ label: String) -> String {
        UnreadSidebarInspector.stripTrailingShortcutSuffix(label)
    }

    public static func normalizeControlLabel(_ raw: String) -> String {
        var out = stripShortcutSuffix(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        for (openCh, closeCh) in [("(", ")"), ("（", "）")] {
            if out.hasSuffix(closeCh), let openRange = out.range(of: openCh, options: .backwards) {
                let inside = out[openRange.upperBound..<out.index(before: out.endIndex)]
                if inside.contains("⌘") || inside.contains("⇧") || inside.contains("⌥") || inside.contains("⌃") {
                    out = String(out[..<openRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return out.lowercased()
    }

    // MARK: - Window Skeleton, Mode & Model / Thinking Level

    public static func findScrollAreas(in rightPane: AXNode) -> [AXNode] {
        (rightPane.children ?? []).filter { $0.role == "AXScrollArea" }
    }

    public static func isModeButton(_ node: AXNode, mode: GeminiMode) -> Bool {
        let targetID = mode == .task ? "chat-input-mode-assign" : "chat-input-mode-ask"
        let otherID = mode == .task ? "chat-input-mode-ask" : "chat-input-mode-assign"
        if let ident = node.identifier {
            let isDisqualified =
                ident == otherID || ident.hasPrefix("sidebar.") || ident.hasPrefix("copy-button-")
                || nonModeButtonIDs.contains(ident)
            if isDisqualified { return false }
            if ident == targetID && modeControlRoles.contains(node.role) { return true }
        }
        guard node.role == "AXButton" || node.role == "AXRadioButton" else { return false }
        let labels = mode == .task ? taskModeButtonLabels : askModeButtonLabels
        return node.textCandidates.contains { labels.contains(normalizeControlLabel($0)) }
    }

    public static func isModeButtonSelected(_ node: AXNode) -> Bool {
        if node.selected == true { return true }
        guard node.role == "AXRadioButton" || node.role == "AXCheckBox" else { return false }
        let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return val == "1" || val == "true"
    }

    public static func detectMode(in rightPane: AXNode) -> GeminiMode? {
        let taskBtn = findModeButton(in: rightPane, mode: .task)
        let askBtn = findModeButton(in: rightPane, mode: .ask)
        if let taskBtn, isModeButtonSelected(taskBtn) { return .task }
        if let askBtn, isModeButtonSelected(askBtn) { return .ask }
        guard taskBtn == nil, askBtn == nil, !isUserOpenedTemporaryChatView(in: rightPane) else { return nil }
        let hasFolderControl =
            findFolderAttachButton(in: rightPane) != nil
            || detectAttachedFolderName(in: rightPane) != nil
        if hasFolderControl { return .task }
        let label = (findComposerInput(in: rightPane).flatMap { $0.description ?? $0.title ?? $0.value } ?? "")
            .lowercased()
        return (label.contains("分配任务") || label.contains("assign a task")) ? .task : nil
    }

    public static func findModeButton(in rightPane: AXNode, mode: GeminiMode) -> AXNode? {
        firstPrunedDescendant(in: rightPane, skipRoles: nonModeSearchSkipRoles) { isModeButton($0, mode: mode) }
    }

    public static func isBlankNewChatReady(in paneSnap: AXNode, for mode: GeminiMode) -> Bool {
        let isEmptyPersistent =
            collectMessageRows(from: paneSnap).isEmpty
            && !isUserOpenedTemporaryChatView(in: paneSnap)
        guard isEmptyPersistent else { return false }
        let detected = detectMode(in: paneSnap)
        if detected == mode || findModeButton(in: paneSnap, mode: mode) != nil { return true }
        return mode == .ask && detected == nil && findModeButton(in: paneSnap, mode: .task) == nil
            && findComposerInput(in: paneSnap) != nil
    }

    public static func summarizeModeDiagnostics(in paneSnap: AXNode, hidden: Bool, hasSplitGroup: Bool) -> String {
        let detected = detectMode(in: paneSnap)?.rawValue ?? "nil"
        let rowCount = collectMessageRows(from: paneSnap).count
        var buttonTokens: [String] = []
        for btn in paneSnap.descendants(where: { $0.role == "AXButton" || $0.role == "AXRadioButton" })
        where btn.identifier?.hasPrefix("sidebar.conversation.") != true {
            let clean = (btn.identifier ?? btn.primaryLabel ?? "").replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            appendUnique(clean.count > 28 ? String(clean.prefix(28)) + "…" : clean, to: &buttonTokens)
            if buttonTokens.count >= 8 { break }
        }
        let joined = buttonTokens.isEmpty ? "none" : buttonTokens.joined(separator: "|")
        return "diag: hidden=\(hidden), split=\(hasSplitGroup), rows=\(rowCount), "
            + "detected_mode=\(detected), buttons=[\(joined)]"
    }

    public static func parseModelSelectorDescription(_ raw: String) -> (model: String?, level: String?) {
        var prefix = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { return (nil, nil) }
        for sep in [", Choose model", ", Select model", "，选择模型", "、选择模型", ", select model"] {
            if let sepRange = prefix.range(of: sep, options: .caseInsensitive) {
                prefix = String(prefix[..<sepRange.lowerBound])
                break
            }
        }
        for lead in ["当前模式为", "current mode is"] where prefix.lowercased().hasPrefix(lead) {
            prefix = String(prefix.dropFirst(lead.count))
        }
        prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = prefix.split(whereSeparator: \.isWhitespace).map(String.init)
        var detectedModel: String?
        var detectedLevel: String?
        for token in tokens {
            if detectedModel == nil, let normModel = Presets.normalizeModel(token) {
                detectedModel = normModel
            } else if detectedLevel == nil, let normLevel = normalizeLocalizedLevel(token) {
                detectedLevel = normLevel
            }
        }
        if detectedModel == nil { detectedModel = Presets.normalizeModel(prefix) }
        if detectedModel == nil, detectedLevel == nil, tokens.count == 1, let lastChar = prefix.last,
            let normLevel = normalizeLocalizedLevel(String(lastChar)),
            let normModel = Presets.normalizeModel(
                String(prefix.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines))
        {
            return (normModel, normLevel)
        }
        return (detectedModel, detectedLevel)
    }

    private static func extractPopoverOptions<T>(
        from popover: AXNode, skipLabels: Set<String> = [], match: (String) -> String?,
        build: (String, String, Bool) -> T
    ) -> [T] {
        popover.descendants { $0.role == "AXButton" }.compactMap { btn in
            let desc = (btn.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !desc.isEmpty, !skipLabels.contains(desc.lowercased()), let canonical = match(desc) else {
                return nil
            }
            return build(canonical, desc, btn.selected == true)
        }
    }

    public static func extractModelOptions(from popover: AXNode) -> [ModelOption] {
        extractPopoverOptions(
            from: popover, skipLabels: thinkingLevelButtonLabels, match: matchModelCanonical, build: ModelOption.init)
    }

    public static func extractThinkingLevelOptions(from thinkingPopover: AXNode) -> [ThinkingLevelOption] {
        extractPopoverOptions(from: thinkingPopover, match: matchLevelCanonical, build: ThinkingLevelOption.init)
    }

    public static func normalizeLocalizedLevel(_ raw: String) -> String? {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Presets.normalizeLevel(low) ?? ["低": "low", "中": "medium", "高": "high"][low]
    }

    private static func matchModelCanonical(from desc: String) -> String? {
        let lower = desc.lowercased()
        return modelCanonicalRules.first { rule in rule.keywords.contains { lower.contains($0) } }?.canonical
            ?? Presets.normalizeModel(desc)
    }

    private static func matchLevelCanonical(from desc: String) -> String? {
        let lower = desc.lowercased()
        let head =
            lower.components(separatedBy: CharacterSet(charactersIn: ",，、")).first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? lower
        return normalizeLocalizedLevel(head)
            ?? levelKeywordRules.first { lower.hasPrefix($0.prefix) || $0.keywords.contains { lower.contains($0) } }?
            .canonical
    }

    // MARK: - New Chat, Temporary Chat & Sidebar

    public static func isPrimaryNewChatNode(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXLink", node.enabled != false else { return false }
        if let ident = node.identifier?.lowercased(), newChatIdentifiers.contains(ident) { return true }
        return node.textCandidates.contains { newChatLabels.contains(normalizeControlLabel($0)) }
    }

    public static func isFallbackNewChatHelpNode(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXLink", node.enabled != false,
            let help = node.help?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !help.isEmpty
        else { return false }
        return help.hasPrefix("new chat") || help.hasPrefix("发起新对话") || help.hasPrefix("新建对话")
    }

    /// Matches an already-active Exit Temporary Chat control (never matches unselected toggle buttons
    /// or sidebar conversation rows).
    internal static func isActiveExitTempChatButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton", node.identifier != "collapse_button",
            !(node.identifier?.hasPrefix("sidebar.") ?? false)
        else { return false }
        if node.identifier == "tempChat_button" && node.selected == true { return true }
        let normalized = normalizeControlLabel(node.primaryLabel ?? "")
        return normalized == "关闭临时对话" || normalized == "exit temporary chat"
    }

    internal static func isTemporaryChatComposerNode(_ node: AXNode) -> Bool {
        guard (node.role == "AXTextArea" || node.role == "AXTextField"),
            node.identifier != "code-widget"
        else { return false }
        let hint = (node.description ?? node.title ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !hint.isEmpty && (hint.contains("临时对话") || hint.contains("temporary chat"))
    }

    internal static func isTemporaryChatBannerNode(_ node: AXNode) -> Bool {
        guard node.role == "AXStaticText" || node.role == "AXHeading" else { return false }
        let text = (node.primaryLabel ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.contains("temporary chats") || text.contains("不会出现在近期对话")
            || text.contains("won't appear in recent chats")
            || text.contains("不会保存到近期对话")
            || text.contains("not saved to recent chats")
    }

    /// Detects a user-opened Temporary Chat screen strictly so `submitNewChat` and `readOnce` never
    /// false-positive on persistent conversations whose title or message prose contains `"临时对话"`.
    internal static func isUserOpenedTemporaryChatView(
        in root: AXNode, selectedSidebarConversationId: String? = nil
    ) -> Bool {
        if firstPrunedDescendant(
            in: root, skipRoles: nonModeSearchSkipRoles, where: isActiveExitTempChatButton) != nil
        {
            return true
        }
        if let sel = selectedSidebarConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
            sel.hasPrefix("c_")
        {
            return false
        }
        let nonMessageSkip = nonModeSearchSkipRoles.union(["AXRow", "AXTable"])
        if firstPrunedDescendant(
            in: root, skipRoles: nonMessageSkip, where: isTemporaryChatComposerNode) != nil
        {
            return true
        }
        guard collectMessageRows(from: root).isEmpty else { return false }
        return firstPrunedDescendant(
            in: root, skipRoles: nonMessageSkip, where: isTemporaryChatBannerNode) != nil
    }

    private static let runNoncePromptRegex = try? NSRegularExpression(
        pattern:
            "run_nonce[`\"'\\s:=]+[`\"']?"
            + "([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})",
        options: [.caseInsensitive]
    )

    public static func extractRunNonceFromPrompt(_ prompt: String) -> String? {
        guard !prompt.isEmpty, let regex = runNoncePromptRegex else { return nil }
        let nsRange = NSRange(prompt.startIndex..<prompt.endIndex, in: prompt)
        guard let lastMatch = regex.matches(in: prompt, range: nsRange).last,
            lastMatch.numberOfRanges >= 2,
            let range = Range(lastMatch.range(at: 1), in: prompt)
        else { return nil }
        let extracted = StatusBeacon.normalizeNonce(String(prompt[range]))
        return extracted.isEmpty ? nil : extracted
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func extractPromptTail(_ raw: String, maxNonWhitespaceChars: Int = 32) -> String? {
        guard maxNonWhitespaceChars > 0 else { return nil }
        let compact = String(raw.filter { !$0.isWhitespace }.suffix(maxNonWhitespaceChars))
        return compact.isEmpty ? nil : compact
    }

    /// Two-factor right-pane fingerprint check used strictly when `kAXSelectedRowsAttribute` reports
    /// zero selected sidebar conversations after pressing the target conversation row.
    public static func matchesRightPaneConversationFingerprint(
        in rightPane: AXNode, runNonce: String?, promptPrefix: String?, promptTail: String? = nil
    ) -> Bool {
        let cleanNonce = StatusBeacon.normalizeNonce(runNonce)
        let cleanPrefix = (promptPrefix ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNonce.isEmpty || cleanPrefix.count >= 24 else { return false }
        let texts = prunedDescendants(in: rightPane, skipRoles: nonModeSearchSkipRoles) {
            !$0.textCandidates.isEmpty
        }.flatMap(\.textCandidates)
        guard !texts.isEmpty else { return false }
        let joined = texts.joined(separator: "\n")
        let lowerJoined = joined.lowercased()
        if !cleanNonce.isEmpty {
            return lowerJoined.contains(cleanNonce)
                && !ExecutionPipeline.containsMismatchedRunNonce(in: joined, expectedNonce: cleanNonce)
        }
        let collapsedPrefix = collapseWhitespace(cleanPrefix.lowercased())
        guard collapsedPrefix.count >= 24,
            collapseWhitespace(lowerJoined).contains(collapsedPrefix)
        else { return false }
        if let rawTail = promptTail,
            let cleanTail = extractPromptTail(rawTail.lowercased(), maxNonWhitespaceChars: 32)
        {
            return String(lowerJoined.filter { !$0.isWhitespace }).contains(cleanTail)
        }
        return true
    }

    public static func extractSidebarConversations(from outline: AXNode) -> [SidebarConversation] {
        outline.descendants { $0.role == "AXRow" }.compactMap { row in
            guard
                let btn = row.firstDescendant(where: {
                    $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false)
                }),
                let ident = btn.identifier
            else { return nil }
            let convId = String(ident.dropFirst("sidebar.conversation.".count))
            guard !convId.isEmpty else { return nil }
            let rawDesc = btn.description ?? btn.title ?? ""
            return SidebarConversation(
                id: convId, title: rawDesc, selected: (btn.selected == true) || (row.selected == true),
                ready: UnreadSidebarInspector.hasUnreadReadySuffix(rawDesc),
                needsAttention: rawDesc.lowercased().contains(", needs attention")
                    || rawDesc.contains("，需要注意"))
        }
    }

    // MARK: - Turn Extraction, Follow-Up Mount Gate, Image Cards & Markdown

    public static func isRichImageCard(_ node: AXNode) -> Bool {
        node.identifier?.hasPrefix(richImageCardIdentifierPrefix) == true
    }

    public static func countImageCards(in rows: [AXNode]) -> Int {
        rows.reduce(0) { $0 + $1.descendants(where: isRichImageCard).count }
    }

    public static func countAllImageCards(in root: AXNode) -> Int {
        root.descendants(where: isRichImageCard).count
    }

    public static func countTrailingTurnImageCards(in root: AXNode, expectedPromptPrefix: String? = nil) -> Int {
        let rows = collectMessageRows(from: root)
        guard !rows.isEmpty else { return countAllImageCards(in: root) }
        let activeRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix)
            .filter { !isDisclaimerOrEmptyRow($0) }
        return countImageCards(in: activeRows)
    }

    public static func isCopyImageMenuItem(_ node: AXNode) -> Bool {
        guard node.role == "AXMenuItem" || node.role == "AXButton", node.enabled != false else { return false }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return copyImageLabels.contains { norm == $0 || norm.contains($0) }
        }
    }

    public static func extractTurnState(
        from root: AXNode, expectedPromptPrefix: String? = nil, elapsed: TimeInterval = 0
    ) -> TurnState {
        let rows = collectMessageRows(from: root)
        guard !rows.isEmpty else {
            guard let err = root.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) else {
                return .running(elapsed: elapsed)
            }
            return .failed(reason: extractFailedTurnReason(from: err, inRow: root, stageContext: "root_without_rows"))
        }
        let activeRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix)
            .filter { !isDisclaimerOrEmptyRow($0) }
        guard !activeRows.isEmpty else { return .running(elapsed: elapsed) }
        for (idx, activeRow) in activeRows.enumerated() {
            if let err = activeRow.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) {
                let trailing = idx + 1 < activeRows.count ? Array(activeRows[(idx + 1)...]) : []
                let reason = extractFailedTurnReason(
                    from: err, inRow: activeRow, siblingRows: trailing, stageContext: "latest_turn_row")
                return .failed(reason: reason)
            }
        }
        if hasResponseCopyButton(in: activeRows) {
            if let consent = findApprovalInfo(in: activeRows, requireCompactConsentContext: true) {
                return .needsApproval(prompt: consent.prompt, buttons: consent.buttons)
            }
            let (markdown, steps) = extractMarkdownAndSteps(from: activeRows)
            return .done(markdown: markdown, steps: steps, imageCardCount: countImageCards(in: activeRows))
        }
        return findApprovalInfo(in: activeRows).map { .needsApproval(prompt: $0.prompt, buttons: $0.buttons) }
            ?? .running(elapsed: elapsed)
    }

    internal static func collectMessageRows(from root: AXNode) -> [AXNode] {
        let shallow = root.children?.first { $0.identifier == "gdd.shallowTrailingRows" }?.children?
            .filter { $0.role == "AXRow" }
        if let shallow, !shallow.isEmpty { return shallow }
        if let direct = root.children, direct.contains(where: { $0.role == "AXRow" }) {
            return direct.filter { $0.role == "AXRow" }
        }
        let scrollRows = findScrollAreas(in: root).last?.descendants { $0.role == "AXRow" } ?? []
        return scrollRows.isEmpty ? root.descendants { $0.role == "AXRow" } : scrollRows
    }

    private static func hasAssistantMarkers(in row: AXNode) -> Bool {
        row.firstDescendant { node in
            let isRichNode =
                isThinkingOrTaskStepNode(node) || isCodeWidgetButton(node)
                || isResponseCopyButton(node) || isRichImageCard(node)
            guard !isRichNode, let ident = node.identifier else { return isRichNode }
            return ident == "copy-button" || ident == "chat.failedTurnErrorView"
                || ident.hasPrefix("thumb-up-") || ident.hasPrefix("thumb-down-")
        } != nil
    }

    public static func isUserMessageRow(_ row: AXNode) -> Bool {
        !hasAssistantMarkers(in: row) && row.firstDescendant { $0.role == "AXHeading" } != nil
    }

    public static func lastUserMessageHeading(in root: AXNode) -> String? {
        lastUserMessageHeading(in: collectMessageRows(from: root).filter { !isDisclaimerOrEmptyRow($0) })
    }

    private static func lastUserMessageHeading(in nonEmptyRows: [AXNode]) -> String? {
        guard let lastUser = nonEmptyRows.last(where: isUserMessageRow),
            let raw = lastUser.firstDescendant(where: { $0.role == "AXHeading" })?.primaryLabel
        else { return nil }
        let trimmed = cleanObjectText(raw)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Extracts the effective total row count for both full snapshots and incremental trailing-row windows
    /// (`gdd.trailingRowsWindow` encodes the full container's shallow `AXRow` count in `value`).
    private static func effectiveMessageRowCount(in root: AXNode, nonEmptyRows: [AXNode]) -> Int {
        guard root.identifier == "gdd.trailingRowsWindow",
            let raw = root.value, let total = Int(raw), total >= nonEmptyRows.count
        else { return nonEmptyRows.count }
        return total
    }

    private static func encodedLastUserRowIndex(in root: AXNode) -> Int? {
        guard root.identifier == "gdd.trailingRowsWindow",
            let help = root.help, help.hasPrefix("lastUserRowIndex="),
            let idx = Int(help.dropFirst("lastUserRowIndex=".count)), idx >= 0
        else { return nil }
        return idx
    }

    public static func makeFollowupMountGate(from preSendSnapshot: AXNode) -> FollowupMountGate? {
        let rows = collectMessageRows(from: preSendSnapshot).filter { !isDisclaimerOrEmptyRow($0) }
        guard !rows.isEmpty else { return nil }
        let effectiveCount = effectiveMessageRowCount(in: preSendSnapshot, nonEmptyRows: rows)
        return FollowupMountGate(
            minRowCount: effectiveCount + 1, minUserRowCount: rows.filter(isUserMessageRow).count + 1,
            previousLastUserHeading: lastUserMessageHeading(in: rows),
            previousTrailingWasAssistant: !isUserMessageRow(rows[rows.count - 1]),
            previousLastUserRowIndex: encodedLastUserRowIndex(in: preSendSnapshot))
    }

    public static func hasFollowupTurnMounted(in root: AXNode, gate: FollowupMountGate) -> Bool {
        let rows = collectMessageRows(from: root).filter { !isDisclaimerOrEmptyRow($0) }
        guard !rows.isEmpty else { return false }
        if effectiveMessageRowCount(in: root, nonEmptyRows: rows) >= gate.minRowCount { return true }
        if let prevIdx = gate.previousLastUserRowIndex, let curIdx = encodedLastUserRowIndex(in: root),
            curIdx > prevIdx
        {
            return true
        }
        // In a fixed-size trailing window (`gdd.trailingRowsWindow`), local `userCount` stays bounded;
        // check `userCount >= gate.minUserRowCount` only for full-tree snapshots.
        if root.identifier != "gdd.trailingRowsWindow" && rows.filter(isUserMessageRow).count >= gate.minUserRowCount {
            return true
        }
        if let prev = gate.previousLastUserHeading, let cur = lastUserMessageHeading(in: rows), cur != prev {
            return true
        }
        return gate.previousTrailingWasAssistant && (rows.last.map(isUserMessageRow) ?? false)
    }

    /// Single shared trailing-assistant row slicer used by turn extraction, quick probe,
    /// approval button lookup, and latest generated image card extraction.
    public static func sliceTrailingAssistantRowIndices(
        in rows: [AXNode], expectedPromptPrefix: String? = nil
    ) -> Range<Int> {
        let userIndices = rows.indices.filter { isUserMessageRow(rows[$0]) }
        guard let lastUser = userIndices.last else { return rows.startIndex..<rows.endIndex }
        if let rawPrefix = expectedPromptPrefix?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPrefix.isEmpty {
            let needle = String(rawPrefix.prefix(24)).lowercased()
            if let matchedIdx = userIndices.last(where: {
                (rows[$0].firstDescendant { $0.role == "AXHeading" }?.primaryLabel ?? "").lowercased().contains(needle)
            }) {
                return (matchedIdx + 1)..<rows.endIndex
            }
        }
        return (lastUser + 1)..<rows.endIndex
    }

    public static func sliceTrailingAssistantRows(
        from rows: [AXNode], expectedPromptPrefix: String? = nil
    ) -> [AXNode] {
        Array(rows[sliceTrailingAssistantRowIndices(in: rows, expectedPromptPrefix: expectedPromptPrefix)])
    }

    internal static func isDisclaimerOrEmptyRow(_ row: AXNode) -> Bool {
        if row.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) != nil { return false }
        let texts = row.descendants { !$0.textCandidates.isEmpty }.flatMap(\.textCandidates)
        return texts.isEmpty
            ? row.firstDescendant { $0.role == "AXButton" } == nil : texts.allSatisfy { hasDisclaimer($0.lowercased()) }
    }

    private static func extractMarkdownAndSteps(from rows: [AXNode]) -> (markdown: String, steps: [String]) {
        var parts: [String] = []
        var steps: [String] = []
        func appendPart(_ text: String) {
            let trimmed = cleanObjectText(text)
            let low = trimmed.lowercased()
            guard !trimmed.isEmpty, !pureUIButtonLabels.contains(low), !taskChromeLabels.contains(low),
                !hasDisclaimer(low)
            else { return }
            if parts.last != trimmed { parts.append(trimmed) }
        }

        func walk(_ node: AXNode) {
            if isActionBarGroup(node) { return }
            if isThinkingOrTaskStepNode(node) {
                let rawStep =
                    node.longestText
                    ?? node.descendants(where: { $0.role == "AXStaticText" || $0.role == "AXHeading" })
                    .compactMap(\.longestText).joined(separator: " ")
                let trimmedStep = cleanObjectText(rawStep)
                if !trimmedStep.isEmpty && !ignoredThinkingStepLabels.contains(trimmedStep.lowercased()) {
                    appendUnique(trimmedStep, to: &steps)
                }
                return
            }
            if let children = node.children, !children.isEmpty {
                let widgets = children.compactMap { child -> String? in
                    guard isCodeWidgetButton(child) else { return nil }
                    let best = cleanObjectText(child.longestText ?? "")
                    return (!best.isEmpty && !pureUIButtonLabels.contains(best.lowercased())) ? best : nil
                }
                let placeholders = children.reduce(0) { acc, child in
                    guard child.role == "AXTextArea" || child.role == "AXStaticText", let text = child.longestText
                    else { return acc }
                    return acc + text.filter { $0 == "\u{FFFC}" }.count
                }
                if !widgets.isEmpty && widgets.count == placeholders {
                    var widgetIdx = 0
                    for child in children where !isCodeWidgetButton(child) {
                        if child.role == "AXTextArea" || child.role == "AXStaticText",
                            let rawText = child.longestText, rawText.contains("\u{FFFC}")
                        {
                            let segments = rawText.split(separator: "\u{FFFC}", omittingEmptySubsequences: false)
                            var assembled = String(segments[0])
                            for seg in segments.dropFirst() {
                                assembled += "\n\n\(widgets[widgetIdx])\n\n" + seg
                                widgetIdx += 1
                            }
                            appendPart(assembled)
                        } else {
                            walk(child)
                        }
                    }
                    return
                }
            }
            if node.role == "AXButton" {
                if isCodeWidgetButton(node) { appendPart(node.longestText ?? "") }
                return
            }
            if textContentRoles.contains(node.role) {
                if let text = node.longestText { appendPart(text) }
                return
            }
            if let children = node.children, !children.isEmpty {
                for child in children { walk(child) }
            } else if node.role == "AXGroup", let text = node.longestText {
                appendPart(text)
            }
        }
        for row in rows { walk(row) }
        return (parts.joined(separator: "\n\n"), steps)
    }
}
