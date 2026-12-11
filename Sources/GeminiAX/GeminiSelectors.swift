import Foundation
import GDDCore

/// Parsed sidebar conversation entry from Gemini's `AXOutline`.
public struct SidebarConversation: Sendable, Equatable {
    public let id, title: String
    public let selected, ready, needsAttention: Bool
    public init(id: String, title: String, selected: Bool, ready: Bool, needsAttention: Bool) {
        self.id = id
        self.title = title
        self.selected = selected
        self.ready = ready
        self.needsAttention = needsAttention
    }
}

/// Parsed model option inside the `tab_stop_model_selector` popover.
public struct ModelOption: Sendable, Equatable {
    public let canonical, description: String
    public let selected: Bool
    public init(canonical: String, description: String, selected: Bool) {
        self.canonical = canonical
        self.description = description
        self.selected = selected
    }
}

/// Parsed thinking level option inside the nested `Thinking level` popover.
public struct ThinkingLevelOption: Sendable, Equatable {
    public let canonical, description: String
    public let selected: Bool
    public init(canonical: String, description: String, selected: Bool) {
        self.canonical = canonical
        self.description = description
        self.selected = selected
    }
}

/// Result of a fast shallow accessibility probe on `rightPane`.
public enum QuickTurnProbeResult: Sendable, Equatable {
    case generating, needsFullRead
}

/// Pre-send snapshot signature used to prevent `readOnce` from returning a previous turn's
/// `.done` / `.failed` DOM state before SwiftUI mounts a follow-up turn's message row.
public struct FollowupMountGate: Sendable, Equatable {
    public let minRowCount: Int
    public let minUserRowCount: Int
    public let previousLastUserHeading: String?
    public let previousTrailingWasAssistant: Bool
    public let previousLastUserRowIndex: Int?

    public init(
        minRowCount: Int, minUserRowCount: Int, previousLastUserHeading: String?,
        previousTrailingWasAssistant: Bool, previousLastUserRowIndex: Int? = nil
    ) {
        self.minRowCount = minRowCount
        self.minUserRowCount = minUserRowCount
        self.previousLastUserHeading = previousLastUserHeading
        self.previousTrailingWasAssistant = previousTrailingWasAssistant
        self.previousLastUserRowIndex = previousLastUserRowIndex
    }
}

/// Pure functions over `AXNode` snapshots encoding `Gemini.app`'s macOS Accessibility tree.
public enum GeminiSelectors {
    internal static let modelKeywords = ["choose model", "select model", "选择模型", "当前模式为", "current mode is"]
    private static let thinkingLevelButtonLabels: Set<String> = ["thinking level", "思考等级"]
    private static let ignoredThinkingStepLabels: Set<String> = ["show thinking", "hide thinking", "显示思考过程", "隐藏思考过程"]
    private static let taskChromeLabels: Set<String> = ["info", "信息"]
    private static let explicitRetryButtonLabels: Set<String> = ["retry", "try again", "重试", "再试一次", "请重试"]
    private static let permanentApprovalLabels: Set<String> = ["always allow", "始终允许", "始终允许此操作", "始终允许此工具"]
    private static let taskModeButtonLabels: Set<String> = [
        "任务", "task", "assign", "任务模式", "task mode", "assign task", "分配任务",
    ]
    private static let askModeButtonLabels: Set<String> = ["对话", "ask", "chat", "提问", "对话模式", "ask mode"]
    private static let newChatIdentifiers: Set<String> = [
        "new_chat_button", "newchat_button", "sidebar_new_chat", "sidebar_header_new_chat", "toolbar_new_chat",
    ]
    private static let newChatLabels: Set<String> = ["new chat", "发起新对话", "新建对话", "新对话", "开始新对话"]
    private static let stopGeneratingLabels: Set<String> = [
        "stop", "stop generating", "stop response", "cancel generating", "停止", "停止生成", "取消生成",
    ]
    private static let tableCopyLabels: Set<String> = ["copy table", "复制表格"]
    private static let responseCopyLabels: Set<String> = ["copy response", "复制回答"]
    private static let attachedChipExcludedLabels: Set<String> = [
        "移除", "remove", "共享屏幕", "share screen", "文件夹", "folder", "folders", "附加", "attach",
    ]
    private static let nonModeButtonIDs: Set<String> = [
        "copy-button", "code-widget", "stop_button", "send_button", "tab_stop_model_selector", "tempChat_button",
        "sidebar_toggle",
    ]
    private static let modeControlRoles: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXMenuButton"]
    private static let nonModeSearchSkipRoles: Set<String> = ["AXOutline", "AXMenuBar", "AXMenuBarItem", "AXScrollBar"]
    private static let textContentRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXTextField", "AXHeading"]
    private static let pureUIButtonLabels: Set<String> = [
        "good response", "bad response", "regenerate", "copy response", "more actions", "copy code", "copy table",
        "share & export", "more", "redo",
        "好", "不好", "重做", "重新生成", "复制回答", "复制代码", "复制表格", "更多", "显示更多选项", "分享和导出",
    ]
    private static let disclaimerSubstrings: [String] = [
        "gemini is ai and can make mistakes", "gemini 可能会出错", "gemini can make mistakes", "gemini 是一款 ai 工具",
        "其回答未必正确无误",
        "此任务的关联文件夹已备份", "当你跟进任务或 24 小时后", "当你继续执行任务或 24 小时后",
        "the folder linked to this task has been backed up", "this task's linked folder has been backed up",
    ]
    private static let pureErrorIconLabels: Set<String> = [
        "warning", "error", "警告", "错误", "info", "信息", "alert", "⚠", "⚠️", "!",
        "exclamationmark.triangle", "exclamationmark.triangle.fill", "exclamationmark.circle",
        "exclamationmark.circle.fill",
    ]
    private static let blockedFailureTokens: Set<String> =
        pureErrorIconLabels
        .union(pureUIButtonLabels).union(explicitRetryButtonLabels).union(ignoredThinkingStepLabels).union(
            taskChromeLabels)
    internal static let composerPreferredNames: [String] = [
        "问问 gemini", "ask gemini", "分配任务", "assign a task", "接下来做什么？", "what's next?",
        "向 gemini 输入提示", "为 gemini 输入提示",
    ]
    private static let approvalKeywords: [String] = [
        "always allow", "allow", "approve", "continue", "run",
        "始终允许", "允许", "批准", "继续", "运行", "允许一次", "允许此操作", "始终允许此操作", "允许此工具", "始终允许此工具",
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

    private static func firstPrunedDescendant(
        in node: AXNode, skipRoles: Set<String>, where predicate: (AXNode) -> Bool
    ) -> AXNode? {
        guard !skipRoles.contains(node.role) else { return nil }
        if predicate(node) { return node }
        for child in node.children ?? [] {
            if let hit = firstPrunedDescendant(in: child, skipRoles: skipRoles, where: predicate) { return hit }
        }
        return nil
    }

    private static func prunedDescendants(in node: AXNode, skipRoles: Set<String>, where predicate: (AXNode) -> Bool)
        -> [AXNode]
    {
        guard !skipRoles.contains(node.role) else { return [] }
        return (predicate(node) ? [node] : [])
            + (node.children ?? []).flatMap { prunedDescendants(in: $0, skipRoles: skipRoles, where: predicate) }
    }

    private static func cleanObjectText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendUnique(_ item: String, to list: inout [String]) {
        if !item.isEmpty && !list.contains(item) { list.append(item) }
    }

    private static func hasDisclaimer(_ lower: String) -> Bool { disclaimerSubstrings.contains { lower.contains($0) } }

    private static func isWaitingForInputText(_ text: String) -> Bool {
        text.lowercased().contains("waiting for input") || text.contains("正在等待输入")
    }

    private static func isCodeWidgetButton(_ node: AXNode) -> Bool {
        node.role == "AXButton"
            && (node.identifier == "code-widget" || (node.identifier?.hasPrefix("copy-button-") ?? false))
    }

    private static func isThinkingOrTaskStepNode(_ node: AXNode) -> Bool {
        node.identifier == "thinkingBubbleHeader" || (node.identifier?.hasPrefix("task-step") ?? false)
    }

    public static func buttonCandidateLabel(_ node: AXNode) -> String {
        if let t = node.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return node.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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

    private static func isResponseCopyButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" else { return false }
        let titleLow = (node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let descLow = (node.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if tableCopyLabels.contains(titleLow) || tableCopyLabels.contains(descLow) { return false }
        return node.identifier == "copy-button" || responseCopyLabels.contains(titleLow)
            || responseCopyLabels.contains(descLow)
    }

    private static func attachedFolderChipName(in buttons: [AXNode]) -> String? {
        for (idx, btn) in buttons.enumerated() where idx + 1 < buttons.count {
            let label = (btn.primaryLabel ?? "").lowercased()
            if label == "移除" || label == "remove" {
                let nextLabel = (buttons[idx + 1].primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !nextLabel.isEmpty && !attachedChipExcludedLabels.contains(nextLabel.lowercased()) {
                    return nextLabel
                }
            }
        }
        return nil
    }

    // MARK: - Window Skeleton & Panes

    public static func findSplitGroup(in window: AXNode) -> AXNode? {
        window.firstDescendant { $0.role == "AXSplitGroup" }
    }

    public static func findSidebarOutline(in window: AXNode) -> AXNode? {
        window.firstDescendant { $0.role == "AXOutline" }
    }

    public static func findScrollAreas(in rightPane: AXNode) -> [AXNode] {
        (rightPane.children ?? []).filter { $0.role == "AXScrollArea" }
    }

    public static func findRightPane(in window: AXNode) -> AXNode {
        guard let children = findSplitGroup(in: window)?.children,
            let idx = children.firstIndex(where: { $0.role == "AXSplitter" }), idx + 1 < children.count
        else { return window }
        return children[idx + 1]
    }

    public static func findToggleSidebarButton(in window: AXNode) -> AXNode? {
        window.firstDescendant {
            $0.role == "AXButton"
                && ($0.identifier == "sidebar_toggle"
                    || ["toggle sidebar", "open/close sidebar", "打开/关闭边栏"].contains(
                        ($0.primaryLabel ?? "").lowercased()))
        }
    }

    // MARK: - Mode (`ask` / `task`)

    public static func isModeButton(_ node: AXNode, mode: GeminiMode) -> Bool {
        let targetID = mode == .task ? "chat-input-mode-assign" : "chat-input-mode-ask"
        let otherID = mode == .task ? "chat-input-mode-ask" : "chat-input-mode-assign"
        if let ident = node.identifier {
            if ident == otherID || ident.hasPrefix("sidebar.") || ident.hasPrefix("copy-button-")
                || nonModeButtonIDs.contains(ident)
            {
                return false
            }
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
        if findFolderAttachButton(in: rightPane) != nil || detectAttachedFolderName(in: rightPane) != nil {
            return .task
        }
        let label = (findComposerInput(in: rightPane).flatMap { $0.description ?? $0.title ?? $0.value } ?? "")
            .lowercased()
        return (label.contains("分配任务") || label.contains("assign a task")) ? .task : nil
    }

    public static func findModeButton(in rightPane: AXNode, mode: GeminiMode) -> AXNode? {
        firstPrunedDescendant(in: rightPane, skipRoles: nonModeSearchSkipRoles) { isModeButton($0, mode: mode) }
    }

    public static func isBlankNewChatReady(in paneSnap: AXNode, for mode: GeminiMode) -> Bool {
        guard collectMessageRows(from: paneSnap).isEmpty, !isUserOpenedTemporaryChatView(in: paneSnap) else {
            return false
        }
        let detected = detectMode(in: paneSnap)
        if detected == mode || findModeButton(in: paneSnap, mode: mode) != nil { return true }
        return mode == .ask && detected == nil && findModeButton(in: paneSnap, mode: .task) == nil
            && findComposerInput(in: paneSnap) != nil
    }

    public static func hasActiveConversationRows(in paneSnap: AXNode) -> Bool {
        !collectMessageRows(from: paneSnap).isEmpty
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
        return
            "diag: hidden=\(hidden), split=\(hasSplitGroup), rows=\(rowCount), detected_mode=\(detected), buttons=[\(buttonTokens.isEmpty ? "none" : buttonTokens.joined(separator: "|"))]"
    }

    // MARK: - Model & Thinking Level

    public static func findModelSelectorButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant(where: { $0.identifier == "tab_stop_model_selector" })
            ?? rightPane.firstDescendant { node in
                (node.role == "AXButton" || node.role == "AXMenuButton")
                    && modelKeywords.contains { (node.primaryLabel ?? "").lowercased().contains($0) }
            }
    }

    public static func parseModelSelectorDescription(_ raw: String) -> (model: String?, level: String?) {
        var prefix = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { return (nil, nil) }
        for sep in [", Choose model", ", Select model", "，选择模型", "、选择模型", ", select model"] {
            if let range = prefix.range(of: sep, options: .caseInsensitive) {
                prefix = String(prefix[..<range.lowerBound])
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

    public static func findModelPopover(in root: AXNode) -> AXNode? {
        root.firstDescendant { $0.role == "AXPopover" && !extractModelOptions(from: $0).isEmpty }
    }

    public static func findThinkingLevelPopover(in node: AXNode) -> AXNode? {
        node.firstDescendant { $0.role == "AXPopover" && !extractThinkingLevelOptions(from: $0).isEmpty }
    }

    public static func extractModelOptions(from popover: AXNode) -> [ModelOption] {
        extractPopoverOptions(
            from: popover, skipLabels: thinkingLevelButtonLabels, match: matchModelCanonical, build: ModelOption.init)
    }

    public static func extractThinkingLevelOptions(from thinkingPopover: AXNode) -> [ThinkingLevelOption] {
        extractPopoverOptions(from: thinkingPopover, match: matchLevelCanonical, build: ThinkingLevelOption.init)
    }

    public static func findThinkingLevelButton(in modelPopover: AXNode) -> AXNode? {
        modelPopover.firstDescendant {
            $0.role == "AXButton"
                && (thinkingLevelButtonLabels.contains(buttonCandidateLabel($0).lowercased())
                    || thinkingLevelButtonLabels.contains(
                        ($0.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()))
        }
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
            lower.components(separatedBy: CharacterSet(charactersIn: ",，、")).first?.trimmingCharacters(
                in: .whitespacesAndNewlines) ?? lower
        return normalizeLocalizedLevel(head)
            ?? levelKeywordRules.first { lower.hasPrefix($0.prefix) || $0.keywords.contains { lower.contains($0) } }?
            .canonical
    }

    // MARK: - New Chat, Composer, Send/Stop & Folder Menu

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

    public static func findNewChatButton(in root: AXNode) -> AXNode? {
        let skip: Set<String> = ["AXOutline", "AXScrollBar"]
        return firstPrunedDescendant(in: root, skipRoles: skip, where: isPrimaryNewChatNode)
            ?? firstPrunedDescendant(in: root, skipRoles: skip, where: isFallbackNewChatHelpNode)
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

    /// Matches a single AX node indicating a user-opened Temporary Chat surface (active exit control,
    /// temporary-chat composer description/title — never `AXValue` — or temporary-chat banner text).
    internal static func isTemporaryChatNode(_ node: AXNode) -> Bool {
        if isActiveExitTempChatButton(node) { return true }
        if node.role == "AXTextArea" || node.role == "AXTextField" {
            let hint = (node.description ?? node.title ?? "").lowercased()
            return hint.contains("临时对话") || hint.contains("temporary chat")
        }
        if node.role == "AXStaticText" || node.role == "AXHeading" {
            let text = (node.primaryLabel ?? "").lowercased()
            return text == "临时对话" || text == "temporary chat" || text.contains("temporary chats")
                || text.contains("不会出现在近期对话") || text.contains("won't appear in recent chats")
        }
        return false
    }

    /// Detects a user-opened Temporary Chat screen strictly so `submitNewChat` refuses to mistake it for a
    /// persistent blank composer and retries New Chat recovery back to persistent chat.
    /// Prunes sidebar `AXOutline` and never inspects user-typed draft text inside `AXValue`.
    internal static func isUserOpenedTemporaryChatView(in root: AXNode) -> Bool {
        firstPrunedDescendant(in: root, skipRoles: nonModeSearchSkipRoles, where: isTemporaryChatNode) != nil
    }

    public static func findComposerInput(in rightPane: AXNode) -> AXNode? {
        let inputs = rightPane.descendants { $0.role == "AXTextArea" || $0.role == "AXTextField" }
        return inputs.first { node in
            let label = (node.description ?? node.title ?? node.value ?? "").lowercased()
            return composerPreferredNames.contains { label.contains($0) }
        } ?? inputs.first
    }

    public static func hasUnsentComposerDraft(_ composerNode: AXNode) -> Bool {
        let raw = cleanObjectText(composerNode.value ?? "")
        guard !raw.isEmpty, !composerPreferredNames.contains(raw.lowercased()) else { return false }
        if let desc = composerNode.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty,
            desc.caseInsensitiveCompare(raw) == .orderedSame,
            composerPreferredNames.contains(where: { desc.lowercased().contains($0) })
        {
            return false
        }
        return true
    }

    public static func findSendButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant {
            $0.identifier == "send_button"
                || ($0.role == "AXButton"
                    && ["send", "submit", "提交", "发送"].contains(normalizeControlLabel($0.primaryLabel ?? "")))
        }
    }

    public static func isStopGeneratingButton(_ node: AXNode) -> Bool {
        guard node.enabled != false else { return false }
        if node.identifier == "stop_button" { return true }
        return node.role == "AXButton"
            && stopGeneratingLabels.contains(
                stripShortcutSuffix(node.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased())
    }

    public static func findStopButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant(where: isStopGeneratingButton)
    }

    public static func findFolderAttachButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant {
            $0.role == "AXButton" && ["folder", "folders", "文件夹"].contains(($0.primaryLabel ?? "").lowercased())
        }
    }

    public static func detectAttachedFolderName(in rightPane: AXNode) -> String? {
        attachedFolderChipName(in: rightPane.descendants { $0.role == "AXButton" })
    }

    public static func canFastSkipAttachedFolder(
        currentAttachedName: String?, targetFolder: AuthorizedFolderEntry, authorizedFolders: [AuthorizedFolderEntry]
    ) -> Bool {
        guard let attached = currentAttachedName?.trimmingCharacters(in: .whitespacesAndNewlines), !attached.isEmpty
        else { return false }
        let matches = authorizedFolders.filter { $0.name.caseInsensitiveCompare(attached) == .orderedSame }
        return matches.count == 1
            && BookmarkReader.normalizePath(matches[0].path) == BookmarkReader.normalizePath(targetFolder.path)
    }

    public static func extractPopupMenuFolderItems(from root: AXNode) -> [AXNode] {
        var results: [AXNode] = []
        func walk(_ node: AXNode, insidePopupMenu: Bool) {
            if node.role == "AXMenuBar" || node.role == "AXMenuBarItem" { return }
            if insidePopupMenu, node.role == "AXMenuItem" {
                let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if val.hasPrefix("/") || val.hasPrefix("~") {
                    if node.identifier != "performAction" && node.enabled != false { results.append(node) }
                    return
                }
            }
            let nowInMenu = insidePopupMenu || node.role == "AXMenu"
            for child in node.children ?? [] { walk(child, insidePopupMenu: nowInMenu) }
        }
        walk(root, insidePopupMenu: false)
        return results
    }

    public static func matchFolderMenuItem(_ node: AXNode, normalizedTargetPath: String) -> Bool {
        guard node.role == "AXMenuItem", node.identifier != "performAction", node.enabled != false else { return false }
        let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (val.hasPrefix("/") || val.hasPrefix("~")) && BookmarkReader.normalizePath(val) == normalizedTargetPath
    }

    // MARK: - Sidebar Conversations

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
                id: convId,
                title: rawDesc,
                selected: (btn.selected == true) || (row.selected == true),
                ready: UnreadSidebarInspector.hasUnreadReadySuffix(rawDesc),
                needsAttention: rawDesc.lowercased().contains(", needs attention") || rawDesc.contains("，需要注意")
            )
        }
    }

    public static func findSidebarConversation(id: String, in root: AXNode) -> SidebarConversation? {
        extractSidebarConversations(from: root.role == "AXOutline" ? root : (findSidebarOutline(in: root) ?? root))
            .first { $0.id == id }
    }

    public static func findSidebarConversationButton(id: String, in root: AXNode) -> AXNode? {
        root.firstDescendant { $0.role == "AXButton" && $0.identifier == "sidebar.conversation.\(id)" }
    }

    // MARK: - Response Extraction, Completion & Approval Cards

    public static func quickTurnProbe(in shallowSnap: AXNode, expectedPromptPrefix: String? = nil)
        -> QuickTurnProbeResult
    {
        guard findStopButton(in: shallowSnap) != nil else { return .needsFullRead }
        let rows = collectMessageRows(from: shallowSnap)
        if !rows.isEmpty {
            let active = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix).filter {
                !isDisclaimerOrEmptyRow($0)
            }
            if !active.isEmpty,
                active.contains(where: { $0.firstDescendant { $0.identifier == "chat.failedTurnErrorView" } != nil })
                    || hasResponseCopyButton(in: active) || findApprovalInfo(in: active) != nil
            {
                return .needsFullRead
            }
        }
        return hasNonRowInterruptionSignal(in: shallowSnap, checkCopyButton: rows.isEmpty)
            ? .needsFullRead : .generating
    }

    private static func hasNonRowInterruptionSignal(in root: AXNode, checkCopyButton: Bool) -> Bool {
        let attachedFolderLower = attachedFolderChipName(
            in: prunedDescendants(in: root, skipRoles: ["AXRow"]) { $0.role == "AXButton" })?.lowercased()
        return firstPrunedDescendant(in: root, skipRoles: ["AXRow"]) { node in
            if node.identifier == "chat.failedTurnErrorView" { return true }
            if node.role == "AXButton", node.enabled != false, node.identifier != "tab_stop_model_selector",
                !isStopGeneratingButton(node)
            {
                let stripped = stripShortcutSuffix(buttonCandidateLabel(node))
                if stripped.lowercased() != attachedFolderLower && matchesApprovalLabel(stripped) { return true }
                if checkCopyButton && isResponseCopyButton(node) { return true }
            }
            return (node.role == "AXStaticText" || node.role == "AXHeading")
                && (node.primaryLabel.map(isWaitingForInputText) ?? false)
        } != nil
    }

    public static func extractFailedTurnReason(
        from errNode: AXNode, inRow row: AXNode? = nil, siblingRows: [AXNode] = [], stageContext: String? = nil
    ) -> String {
        func cleanCandidate(_ raw: String) -> String? {
            let cleaned = cleanObjectText(raw)
            guard !cleaned.isEmpty, !FailureReasonSanitizer.isVagueOrIconOnly(cleaned) else { return nil }
            let low = cleaned.lowercased()
            let strippedLow = stripShortcutSuffix(cleaned).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !blockedFailureTokens.contains(low), !blockedFailureTokens.contains(strippedLow), !hasDisclaimer(low)
            else { return nil }
            return cleaned
        }

        func collectTexts(from rootNode: AXNode, skipping skippedSubtree: AXNode? = nil) -> [String] {
            var explicitTexts: [String] = []
            var fallbackLabels: [String] = []
            var helpTexts: [String] = []
            func walk(_ node: AXNode) {
                if node == skippedSubtree || node.role == "AXButton" || node.role == "AXImage" || isActionBarGroup(node)
                    || isThinkingOrTaskStepNode(node)
                {
                    return
                }
                if textContentRoles.contains(node.role) {
                    for cand in [node.value, node.description, node.title].compactMap({ $0 }).compactMap(cleanCandidate)
                    { appendUnique(cand, to: &explicitTexts) }
                    if let help = node.help.flatMap(cleanCandidate) { appendUnique(help, to: &helpTexts) }
                    return
                }
                let before = explicitTexts.count
                for child in node.children ?? [] { walk(child) }
                if explicitTexts.count == before {
                    for cand in [node.value, node.description, node.title].compactMap({ $0 }).compactMap(cleanCandidate)
                    { appendUnique(cand, to: &fallbackLabels) }
                    if let help = node.help.flatMap(cleanCandidate) { appendUnique(help, to: &helpTexts) }
                }
            }
            walk(rootNode)
            return !explicitTexts.isEmpty ? explicitTexts : (!fallbackLabels.isEmpty ? fallbackLabels : helpTexts)
        }

        let siblingLines = siblingRows.filter { $0 != row }.reduce(into: [String]()) { acc, sib in
            for line in collectTexts(from: sib, skipping: errNode) { appendUnique(line, to: &acc) }
        }
        if let hit = [
            collectTexts(from: errNode), row.map { collectTexts(from: $0, skipping: errNode) } ?? [], siblingLines,
        ].first(where: { !$0.isEmpty }) {
            return hit.joined(separator: "\n")
        }
        let ident = errNode.identifier ?? "none"
        let role = errNode.role.isEmpty ? "unknown" : errNode.role
        let rowRole = row.map { $0.role.isEmpty ? "unknown" : $0.role } ?? "none"
        let childRoles = (errNode.children ?? []).map { $0.role.isEmpty ? "unknown" : $0.role }
        let childSummary = childRoles.isEmpty ? "0" : childRoles.prefix(5).joined(separator: "+")
        let retryPresent = hasRetryButton(in: row.map { [$0] } ?? [errNode])
        let stagePart = stageContext.map { ", stage=\($0)" } ?? ""
        return
            "Gemini.app failed turn error view has no readable message (桌面端错误视图无可读文案; id=\(ident), role=\(role), row_role=\(rowRole), children=\(childSummary), retry_button=\(retryPresent)\(stagePart))."
    }

    public static func hasRetryButton(in rows: [AXNode]) -> Bool {
        let hasCompletedCopy = hasResponseCopyButton(in: rows)
        func check(_ node: AXNode, insideErrorView: Bool) -> Bool {
            if isActionBarGroup(node) { return false }
            let nowInErr = insideErrorView || node.identifier == "chat.failedTurnErrorView"
            if node.role == "AXButton", node.enabled != false {
                if (node.identifier ?? "").lowercased().contains("retry") { return true }
                for raw in [node.title, node.description].compactMap({ $0 }) {
                    let stripped = stripShortcutSuffix(raw).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if explicitRetryButtonLabels.contains(stripped)
                        || (!hasCompletedCopy && nowInErr && (stripped == "regenerate" || stripped == "重新生成"))
                    {
                        return true
                    }
                }
            }
            return (node.children ?? []).contains { check($0, insideErrorView: nowInErr) }
        }
        return rows.contains { check($0, insideErrorView: false) }
    }

    public static func extractTurnState(
        from root: AXNode, expectedPromptPrefix: String? = nil, elapsed: TimeInterval = 0
    ) -> TurnState {
        let rows = collectMessageRows(from: root)
        guard !rows.isEmpty else {
            if let errNode = root.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) {
                return .failed(
                    reason: extractFailedTurnReason(from: errNode, inRow: root, stageContext: "root_without_rows"))
            }
            return .running(elapsed: elapsed)
        }
        let activeRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix).filter {
            !isDisclaimerOrEmptyRow($0)
        }
        guard !activeRows.isEmpty else { return .running(elapsed: elapsed) }
        for (idx, activeRow) in activeRows.enumerated() {
            if let errNode = activeRow.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) {
                let trailing = idx + 1 < activeRows.count ? Array(activeRows[(idx + 1)...]) : []
                return .failed(
                    reason: extractFailedTurnReason(
                        from: errNode, inRow: activeRow, siblingRows: trailing, stageContext: "latest_turn_row"))
            }
        }
        if hasResponseCopyButton(in: activeRows) {
            let (markdown, steps) = extractMarkdownAndSteps(from: activeRows)
            let imageCardCount = countImageCards(in: activeRows)
            return .done(markdown: markdown, steps: steps, imageCardCount: imageCardCount)
        }
        return findApprovalInfo(in: activeRows).map { .needsApproval(prompt: $0.prompt, buttons: $0.buttons) }
            ?? .running(elapsed: elapsed)
    }

    private static func collectMessageRows(from root: AXNode) -> [AXNode] {
        if let shallowRows = root.children?.first(where: { $0.identifier == "gdd.shallowTrailingRows" })?.children?
            .filter({ $0.role == "AXRow" }), !shallowRows.isEmpty
        {
            return shallowRows
        }
        if let direct = root.children, direct.contains(where: { $0.role == "AXRow" }) {
            return direct.filter { $0.role == "AXRow" }
        }
        if let rows = findScrollAreas(in: root).last?.descendants(where: { $0.role == "AXRow" }), !rows.isEmpty {
            return rows
        }
        return root.descendants { $0.role == "AXRow" }
    }

    private static func hasAssistantMarkers(in row: AXNode) -> Bool {
        row.firstDescendant { node in
            if isThinkingOrTaskStepNode(node) || isCodeWidgetButton(node) || isResponseCopyButton(node)
                || isRichImageCard(node)
            {
                return true
            }
            guard let ident = node.identifier else { return false }
            return ident == "copy-button" || ident == "chat.failedTurnErrorView" || ident.hasPrefix("thumb-up-")
                || ident.hasPrefix("thumb-down-")
        } != nil
    }

    public static func isUserMessageRow(_ row: AXNode) -> Bool {
        !hasAssistantMarkers(in: row) && row.firstDescendant { $0.role == "AXHeading" } != nil
    }

    public static func messageRowCounts(in root: AXNode) -> (total: Int, user: Int) {
        let rows = collectMessageRows(from: root).filter { !isDisclaimerOrEmptyRow($0) }
        return (total: rows.count, user: rows.filter(isUserMessageRow).count)
    }

    public static func lastUserMessageHeading(in root: AXNode) -> String? {
        let rows = collectMessageRows(from: root).filter { !isDisclaimerOrEmptyRow($0) }
        return lastUserMessageHeading(in: rows)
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
        if root.identifier == "gdd.trailingRowsWindow",
            let raw = root.value, let total = Int(raw), total >= nonEmptyRows.count
        {
            return total
        }
        return nonEmptyRows.count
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
        let userCount = rows.filter(isUserMessageRow).count
        let lastRowIsAssistant = !isUserMessageRow(rows[rows.count - 1])
        return FollowupMountGate(
            minRowCount: effectiveCount + 1, minUserRowCount: userCount + 1,
            previousLastUserHeading: lastUserMessageHeading(in: rows),
            previousTrailingWasAssistant: lastRowIsAssistant,
            previousLastUserRowIndex: encodedLastUserRowIndex(in: preSendSnapshot))
    }

    public static func hasFollowupTurnMounted(in root: AXNode, gate: FollowupMountGate) -> Bool {
        let rows = collectMessageRows(from: root).filter { !isDisclaimerOrEmptyRow($0) }
        guard !rows.isEmpty else { return false }
        let effectiveCount = effectiveMessageRowCount(in: root, nonEmptyRows: rows)
        let userCount = rows.filter(isUserMessageRow).count
        if effectiveCount >= gate.minRowCount { return true }
        if let prevUserIdx = gate.previousLastUserRowIndex,
            let curUserIdx = encodedLastUserRowIndex(in: root),
            curUserIdx > prevUserIdx
        {
            return true
        }
        // In a fixed-size trailing window (`gdd.trailingRowsWindow`), local `userCount` stays bounded;
        // check `userCount >= gate.minUserRowCount` only for full-tree snapshots.
        if root.identifier != "gdd.trailingRowsWindow" && userCount >= gate.minUserRowCount { return true }
        if let prevHeading = gate.previousLastUserHeading,
            let currentHeading = lastUserMessageHeading(in: rows),
            currentHeading != prevHeading
        {
            return true
        }
        if gate.previousTrailingWasAssistant, let lastRow = rows.last, isUserMessageRow(lastRow) {
            return true
        }
        return false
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

    private static func isDisclaimerOrEmptyRow(_ row: AXNode) -> Bool {
        if row.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) != nil { return false }
        let texts = row.descendants { !$0.textCandidates.isEmpty }.flatMap(\.textCandidates)
        return texts.isEmpty
            ? row.firstDescendant { $0.role == "AXButton" } == nil : texts.allSatisfy { hasDisclaimer($0.lowercased()) }
    }

    public static func hasResponseCopyButton(in rows: [AXNode]) -> Bool {
        rows.contains { $0.firstDescendant(where: isResponseCopyButton) != nil }
    }

    public static func matchesApprovalLabel(_ rawLabel: String) -> Bool {
        let lower = stripShortcutSuffix(rawLabel).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !lower.isEmpty && approvalKeywords.contains { lower == $0 || lower.hasPrefix($0 + " ") }
    }

    public static func findApprovalInfo(in rows: [AXNode]) -> (prompt: String, buttons: [String])? {
        var buttons: [String] = []
        var promptParts: [String] = []
        var waitingTextFound = false
        for row in rows {
            for btn in row.descendants(where: { $0.role == "AXButton" && $0.enabled != false })
            where btn.identifier != "tab_stop_model_selector" {
                let stripped = stripShortcutSuffix(buttonCandidateLabel(btn))
                if matchesApprovalLabel(stripped) { appendUnique(stripped, to: &buttons) }
            }
            for textNode in row.descendants(where: {
                $0.role == "AXStaticText" || $0.role == "AXTextArea" || $0.role == "AXHeading"
            }) {
                if let candidate = textNode.primaryLabel, !candidate.isEmpty {
                    if isWaitingForInputText(candidate) { waitingTextFound = true }
                    appendUnique(candidate, to: &promptParts)
                }
            }
        }
        guard !buttons.isEmpty || waitingTextFound else { return nil }
        return (promptParts.isEmpty ? "Gemini is waiting for approval." : promptParts.joined(separator: "\n"), buttons)
    }

    public static func matchesExactApprovalButton(candidateLabel: String, requestedLabel: String) -> Bool {
        let candidate = stripShortcutSuffix(candidateLabel).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let target = stripShortcutSuffix(requestedLabel).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !candidate.isEmpty && !target.isEmpty
            && (!permanentApprovalLabels.contains(candidate) || candidate == target) && candidate == target
    }

    public static func stripShortcutSuffix(_ label: String) -> String {
        UnreadSidebarInspector.stripTrailingShortcutSuffix(label)
    }

    // MARK: - Markdown Extraction

    private static func isActionBarGroup(_ node: AXNode) -> Bool {
        guard node.role == "AXGroup", node.subrole != "AXHostingView", (node.primaryLabel ?? "").count < 40,
            node.firstDescendant(where: { textContentRoles.contains($0.role) || isCodeWidgetButton($0) }) == nil
        else { return false }
        return node.firstDescendant { child in
            if isResponseCopyButton(child) { return true }
            guard child.role == "AXButton", !tableCopyLabels.contains(buttonCandidateLabel(child).lowercased()) else {
                return false
            }
            return (child.identifier ?? "").hasPrefix("thumb-up-") || (child.identifier ?? "").hasPrefix("thumb-down-")
        } != nil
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
                    ?? node.descendants(where: { $0.role == "AXStaticText" || $0.role == "AXHeading" }).compactMap(
                        \.longestText
                    ).joined(separator: " ")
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

    // MARK: - Image Generation & Reference Attachment Selectors

    public static let richImageCardIdentifierPrefix = "tab_stop_rich_image_card_"

    private static let toolsMenuLabels: Set<String> = [
        "tools", "tool", "more tools", "工具", "更多工具", "add", "attach", "添加", "附加",
    ]
    private static let generateImageLabels: Set<String> = [
        "generate image", "create image", "image generation", "imagen",
        "生成图片", "生成图像", "创建图片", "创建图像", "生成圖片", "生成圖像",
    ]
    private static let aspectRatioLabels: Set<String> = [
        "aspect ratio", "image ratio", "宽高比", "图片宽高比", "纵横比", "图片比例", "画面比例", "長寬比",
    ]
    private static let copyImageLabels: Set<String> = [
        "copy image", "复制图片", "复制图像", "复制照片", "複製圖片", "複製圖像", "拷貝圖片",
    ]
    private static let pasteMenuLabels: Set<String> = ["paste", "粘贴", "貼上"]
    private static let knownAspectRatios: Set<String> = [
        "1:1", "16:9", "9:16", "4:3", "3:4", "3:2", "2:3", "4:5", "5:4", "21:9",
    ]
    private static let uploadingKeywords: [String] = [
        "uploading", "processing image", "正在上传", "上传中", "正在处理", "處理中",
    ]
    private static let attachmentSkipRoles: Set<String> = [
        "AXRow", "AXOutline", "AXMenuBar", "AXMenuBarItem", "AXScrollBar",
    ]

    public static func isRichImageCard(_ node: AXNode) -> Bool {
        guard let ident = node.identifier else { return false }
        return ident.hasPrefix(richImageCardIdentifierPrefix)
    }

    public static func countImageCards(in rows: [AXNode]) -> Int {
        rows.reduce(0) { acc, row in
            acc + row.descendants(where: isRichImageCard).count
        }
    }

    public static func countAllImageCards(in root: AXNode) -> Int {
        root.descendants(where: isRichImageCard).count
    }

    public static func countTrailingTurnImageCards(
        in root: AXNode,
        expectedPromptPrefix: String? = nil
    ) -> Int {
        let rows = collectMessageRows(from: root)
        guard !rows.isEmpty else { return countAllImageCards(in: root) }
        let activeRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix)
            .filter { !isDisclaimerOrEmptyRow($0) }
        return countImageCards(in: activeRows)
    }

    public static func isSidebarImagesButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton", node.enabled != false else { return false }
        if let ident = node.identifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !ident.isEmpty {
            if ident.hasPrefix("sidebar.conversation.") || ident.contains("conversation")
                || ident.contains("notebook")
            {
                return false
            }
        }
        for cand in node.textCandidates {
            let lower = cand.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("键盘快捷键") || lower.contains("keyboard shortcut")
                || lower.contains("未读") || lower.contains("unread")
            {
                return false
            }
        }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return ["图片", "圖片", "images"].contains(norm)
        }
    }

    public static func isToolsMenuButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXMenuButton" || node.role == "AXPopUpButton",
            node.enabled != false
        else { return false }
        if let ident = node.identifier?.lowercased(),
            ident.contains("tools") || ident.contains("tool_picker") || ident.contains("attach")
        {
            return true
        }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return toolsMenuLabels.contains(norm) || norm.hasPrefix("添加文件和工具")
                || norm.hasPrefix("add files and tools")
        }
    }

    public static func isGenerateImageMenuItem(_ node: AXNode) -> Bool {
        guard node.role == "AXMenuItem" || node.role == "AXButton" || node.role == "AXCheckBox",
            node.enabled != false
        else { return false }
        if let ident = node.identifier?.lowercased(),
            ident.contains("image_gen") || ident.contains("generate_image") || ident.contains("imagen")
        {
            return true
        }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return generateImageLabels.contains { norm == $0 || norm.contains($0) }
        }
    }

    private static let chipRemoveOrSelectedMarkers: [String] = [
        "取消", "移除", "关闭", "已选", "remove", "cancel", "deselect", "clear", "close", "selected",
    ]

    public static func isGenerateImageActiveChip(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXCheckBox" else {
            return false
        }
        if let ident = node.identifier?.lowercased(),
            ident.contains("image_gen") || ident.contains("generate_image")
        {
            return true
        }
        let matchesLabel = node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return generateImageLabels.contains { norm == $0 || norm.contains($0) }
        }
        guard matchesLabel else { return false }
        if node.role == "AXCheckBox" {
            let v = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return v == "1" || v == "true" || v == "on"
        }
        return node.textCandidates.contains { cand in
            let lower = cand.lowercased()
            return chipRemoveOrSelectedMarkers.contains { lower.contains($0) }
        }
    }

    public static func findComposerToolbarScope(in root: AXNode) -> AXNode {
        func findTightest(_ node: AXNode) -> AXNode? {
            guard node.firstDescendant(where: { $0.role == "AXTextArea" || $0.role == "AXTextField" }) != nil else {
                return nil
            }
            for child in node.children ?? [] {
                if let deeper = findTightest(child) {
                    if deeper.firstDescendant(where: isToolsMenuButton) != nil
                        || deeper.firstDescendant(where: isGenerateImageActiveChip) != nil
                        || deeper.firstDescendant(where: isRemoveImageToolButton) != nil
                        || deeper.firstDescendant(where: isAspectRatioButton) != nil
                    {
                        return deeper
                    }
                    if node.firstDescendant(where: isToolsMenuButton) != nil
                        || node.firstDescendant(where: isGenerateImageActiveChip) != nil
                        || node.firstDescendant(where: isRemoveImageToolButton) != nil
                        || node.firstDescendant(where: isAspectRatioButton) != nil
                    {
                        return node
                    }
                    return deeper
                }
            }
            return node
        }
        return findTightest(root) ?? root
    }

    private static func isRemoveImageToolLabel(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXCheckBox" else { return false }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return norm == "移除工具" || norm == "remove tool" || norm.hasPrefix("移除工具")
                || norm.hasPrefix("remove tool") || norm.contains("移除生成图片") || norm.contains("remove create image")
        }
    }

    public static func isRemoveImageToolButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXCheckBox", node.enabled != false else { return false }
        return isGenerateImageActiveChip(node) || isRemoveImageToolLabel(node)
    }

    public static func isImageGenComposerInput(_ node: AXNode) -> Bool {
        guard node.role == "AXTextArea" || node.role == "AXTextField" else { return false }
        return node.textCandidates.contains { cand in
            let low = cand.lowercased()
            return low.contains("描述要创作的图片") || low.contains("创作的图片")
                || low.contains("describe the image") || low.contains("describe an image")
                || low.contains("describe your image") || low.contains("image you want to create")
        }
    }

    private static func isImageToolChipLabel(_ node: AXNode) -> Bool {
        guard node.role == "AXStaticText" || node.role == "AXButton" || node.role == "AXGroup" else {
            return false
        }
        let help = (node.help ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["图片", "图像", "圖片", "圖像", "image", "create image", "generate image"].contains(help) {
            return true
        }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return ["图片", "图像", "圖片", "圖像", "image"].contains(norm)
        }
    }

    public static func hasActiveGenerateImageChip(in root: AXNode) -> Bool {
        let scope = findComposerToolbarScope(in: root)
        if scope.firstDescendant(where: isGenerateImageActiveChip) != nil { return true }
        if scope.firstDescendant(where: isAspectRatioButton) != nil { return true }
        if scope.firstDescendant(where: isRemoveImageToolButton) != nil,
            scope.firstDescendant(where: isImageGenComposerInput) != nil
                || scope.firstDescendant(where: isImageToolChipLabel) != nil
        {
            return true
        }
        return false
    }

    private static let knownAspectRatioRegex = try? NSRegularExpression(
        pattern: "(?<!\\d)(16:9|9:16|21:9|1:1|4:3|3:4|3:2|2:3|4:5|5:4)(?!\\d)"
    )

    public static func normalizeAspectRatio(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: "：", with: ":")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        let nsRange = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        if let match = knownAspectRatioRegex?.firstMatch(in: normalized, range: nsRange),
            let r = Range(match.range(at: 1), in: normalized)
        {
            return String(normalized[r])
        }
        return nil
    }

    private static func isCompactAspectRatioLabel(_ raw: String) -> Bool {
        let norm = normalizeControlLabel(raw)
        guard norm.count <= 16, let ratio = normalizeAspectRatio(norm) else { return false }
        let cleaned = norm.replacingOccurrences(of: ratio, with: "")
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: "（", with: "")
            .replacingOccurrences(of: "）", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty
            || ["方形", "square", "横向", "纵向", "landscape", "portrait", "宽屏", "竖屏"].contains(cleaned)
    }

    public static func isAspectRatioButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXMenuButton" || node.role == "AXPopUpButton",
            node.enabled != false
        else { return false }
        if let ident = node.identifier?.lowercased(), ident.contains("aspect") || ident.contains("ratio") {
            return true
        }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            if aspectRatioLabels.contains(where: { norm == $0 || norm.contains($0) }) { return true }
            return isCompactAspectRatioLabel(cand)
        }
    }

    public static func matchesAspectRatioOption(_ node: AXNode, targetRatio: String) -> Bool {
        guard node.role == "AXMenuItem" || node.role == "AXButton" || node.role == "AXRadioButton",
            node.enabled != false
        else { return false }
        guard let canonicalTarget = normalizeAspectRatio(targetRatio) else { return false }
        return node.textCandidates.contains { cand in
            normalizeAspectRatio(cand) == canonicalTarget
        }
    }

    public static func isCopyImageMenuItem(_ node: AXNode) -> Bool {
        guard node.role == "AXMenuItem" || node.role == "AXButton", node.enabled != false else { return false }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return copyImageLabels.contains { norm == $0 || norm.contains($0) }
        }
    }

    public static func isPasteMenuItem(_ node: AXNode) -> Bool {
        guard node.role == "AXMenuItem" || node.role == "AXButton", node.enabled != false else { return false }
        return node.textCandidates.contains { pasteMenuLabels.contains(normalizeControlLabel($0)) }
    }

    /// Counts reference-image attachment chips currently mounted in the composer area
    /// (skips message rows, sidebar outline, and the task-mode attached folder chip).
    public static func countComposerImageAttachments(in rightPane: AXNode) -> Int {
        let folderChipName = detectAttachedFolderName(in: rightPane)?.lowercased()
        let composerButtons = prunedDescendants(in: rightPane, skipRoles: attachmentSkipRoles) {
            $0.role == "AXButton"
        }
        var removeCount = 0
        var previewAttachmentCount = 0
        let imageHelpExts = [".png", ".jpg", ".jpeg", ".heic", ".tiff", ".tif", ".gif", ".bmp"]
        for (idx, btn) in composerButtons.enumerated() {
            if isRemoveImageToolLabel(btn) || isGenerateImageActiveChip(btn) { continue }
            let norm = normalizeControlLabel(btn.primaryLabel ?? "")
            let ident = (btn.identifier ?? "").lowercased()
            let helpLow = (btn.help ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isPreviewAttachment =
                norm == "preview attachment" || norm.contains("preview attachment")
                || norm == "预览附件" || norm.contains("预览附件")
                || norm == "預覽附件" || norm.contains("預覽附件")
                || imageHelpExts.contains(where: { helpLow.hasSuffix($0) })
            if isPreviewAttachment {
                previewAttachmentCount += 1
                continue
            }
            let isRemoveBtn = norm == "remove" || norm == "移除" || norm.hasPrefix("remove ")
                || norm.hasPrefix("移除") || ident.contains("remove_attachment")
                || ident.contains("attachment_remove")
            guard isRemoveBtn else { continue }
            if let folderChipName, idx + 1 < composerButtons.count {
                let nextLabel = (composerButtons[idx + 1].primaryLabel ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if nextLabel == folderChipName { continue }
            }
            removeCount += 1
        }
        if previewAttachmentCount > 0 || removeCount > 0 {
            return max(previewAttachmentCount, removeCount)
        }
        let attachmentImages = prunedDescendants(in: rightPane, skipRoles: attachmentSkipRoles) { node in
            guard node.role == "AXImage" else { return false }
            let ident = (node.identifier ?? "").lowercased()
            let desc = (node.description ?? node.title ?? "").lowercased()
            return ident.contains("attachment") || ident.contains("thumbnail")
                || desc.contains("attachment") || desc.contains("image")
                || desc.contains("图片") || desc.contains("附件")
        }
        return attachmentImages.count
    }

    /// Detects active upload/processing spinners inside the composer area before clicking Send.
    public static func hasAttachmentUploadingIndicator(in rightPane: AXNode) -> Bool {
        firstPrunedDescendant(in: rightPane, skipRoles: attachmentSkipRoles) { node in
            if node.role == "AXProgressIndicator" || node.role == "AXBusyIndicator" { return true }
            guard textContentRoles.contains(node.role) else { return false }
            let low = (node.primaryLabel ?? "").lowercased()
            return uploadingKeywords.contains { low.contains($0) }
        } != nil
    }
}
