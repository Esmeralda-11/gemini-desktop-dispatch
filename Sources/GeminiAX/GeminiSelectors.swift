import Foundation
import GDDCore

/// Parsed sidebar conversation entry from Gemini's `AXOutline`.
public struct SidebarConversation: Sendable, Equatable {
    public let id: String
    public let title: String
    public let selected: Bool
    public let ready: Bool
    public let needsAttention: Bool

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
    public let canonical: String
    public let description: String
    public let selected: Bool

    public init(canonical: String, description: String, selected: Bool) {
        self.canonical = canonical
        self.description = description
        self.selected = selected
    }
}

/// Parsed thinking level option inside the nested `Thinking level` popover.
public struct ThinkingLevelOption: Sendable, Equatable {
    public let canonical: String
    public let description: String
    public let selected: Bool

    public init(canonical: String, description: String, selected: Bool) {
        self.canonical = canonical
        self.description = description
        self.selected = selected
    }
}

/// Pure functions over `AXNode` snapshots encoding `Gemini.app`'s macOS Accessibility tree.
public enum GeminiSelectors {
    private static let modelKeywords: [String] = [
        "choose model", "select model", "选择模型", "当前模式为", "current mode is",
    ]

    private static let thinkingLevelButtonLabels: Set<String> = [
        "thinking level", "思考等级",
    ]

    private static let pureUIButtonLabels: Set<String> = [
        "good response", "bad response", "regenerate", "copy response", "more actions",
        "copy code", "copy table", "share & export", "more", "redo",
        "好", "不好", "重做", "重新生成", "复制回答", "复制代码", "复制表格", "更多", "显示更多选项",
        "分享和导出",
    ]

    private static let disclaimerSubstrings: [String] = [
        "gemini is ai and can make mistakes",
        "gemini 可能会出错",
        "gemini can make mistakes",
    ]

    private static let composerPreferredNames: [String] = [
        "问问 gemini", "ask gemini", "ask questions in a temporary chat",
        "分配任务", "assign a task", "接下来做什么？", "what's next?",
        "向 gemini 输入提示", "为 gemini 输入提示",
    ]

    private static let approvalLabels: [String] = [
        "always allow", "allow", "approve", "continue", "run",
        "始终允许", "允许", "批准", "继续", "运行",
    ]

    // MARK: - Window Skeleton & Panes

    public static func findSplitGroup(in window: AXNode) -> AXNode? {
        window.firstDescendant { $0.role == "AXSplitGroup" }
    }

    /// Child immediately following `AXSplitter` in `AXSplitGroup`, or `window` if unsplit.
    public static func findRightPane(in window: AXNode) -> AXNode {
        guard let split = findSplitGroup(in: window), let children = split.children else {
            return window
        }
        for (idx, child) in children.enumerated() {
            if child.role == "AXSplitter", idx + 1 < children.count {
                return children[idx + 1]
            }
        }
        return window
    }

    public static func findSidebarOutline(in window: AXNode) -> AXNode? {
        window.firstDescendant { $0.role == "AXOutline" }
    }

    public static func findToggleSidebarButton(in window: AXNode) -> AXNode? {
        window.firstDescendant { node in
            guard node.role == "AXButton" else { return false }
            if node.identifier == "sidebar_toggle" { return true }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "toggle sidebar" || label == "open/close sidebar" || label == "打开/关闭边栏"
        }
    }

    public static func findScrollAreas(in rightPane: AXNode) -> [AXNode] {
        (rightPane.children ?? []).filter { $0.role == "AXScrollArea" }
    }

    // MARK: - Mode (`ask` / `task`)

    public static func detectMode(in rightPane: AXNode) -> GeminiMode? {
        if let assignBtn = findModeButton(in: rightPane, mode: .task), assignBtn.selected == true {
            return .task
        }
        if let askBtn = findModeButton(in: rightPane, mode: .ask), askBtn.selected == true {
            return .ask
        }
        return nil
    }

    public static func findModeButton(in rightPane: AXNode, mode: GeminiMode) -> AXNode? {
        let targetID = mode == .task ? "chat-input-mode-assign" : "chat-input-mode-ask"
        let fallbackNames: Set<String> = mode == .task ? ["任务", "task", "assign"] : ["对话", "ask", "chat"]
        return rightPane.firstDescendant { node in
            guard node.role == "AXButton" else { return false }
            if node.identifier == targetID { return true }
            let label = (node.primaryLabel ?? "").lowercased()
            return fallbackNames.contains(label)
        }
    }

    // MARK: - Model & Thinking Level

    public static func findModelSelectorButton(in rightPane: AXNode) -> AXNode? {
        if let byID = rightPane.firstDescendant(where: { $0.identifier == "tab_stop_model_selector" }) {
            return byID
        }
        return rightPane.firstDescendant { node in
            guard node.role == "AXButton" || node.role == "AXMenuButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return modelKeywords.contains { label.contains($0) }
        }
    }

    /// Parses `"Hydrogen High, Choose model"` -> `("hydrogen", "high")`,
    /// `"Auto, Choose model"` -> `("auto", nil)`.
    public static func parseModelSelectorDescription(_ raw: String) -> (model: String?, level: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }

        var prefix = trimmed
        for sep in [", Choose model", ", Select model", "，选择模型", ", select model"] {
            if let range = prefix.range(of: sep, options: .caseInsensitive) {
                prefix = String(prefix[..<range.lowerBound])
                break
            }
        }
        for lead in ["当前模式为", "current mode is"] {
            if prefix.lowercased().hasPrefix(lead) {
                prefix = String(prefix.dropFirst(lead.count))
            }
        }
        prefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)

        let tokens = prefix.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var detectedModel: String? = nil
        var detectedLevel: String? = nil

        for token in tokens {
            if detectedModel == nil, let normModel = Presets.normalizeModel(token) {
                detectedModel = normModel
                continue
            }
            if detectedLevel == nil, let normLevel = normalizeLocalizedLevel(token) {
                detectedLevel = normLevel
            }
        }
        if detectedModel == nil {
            detectedModel = Presets.normalizeModel(prefix)
        }
        return (detectedModel, detectedLevel)
    }

    public static func findModelPopover(in root: AXNode) -> AXNode? {
        root.firstDescendant { node in
            guard node.role == "AXPopover" else { return false }
            return !extractModelOptions(from: node).isEmpty
        }
    }

    public static func extractModelOptions(from popover: AXNode) -> [ModelOption] {
        let buttons = popover.descendants { node in
            node.role == "AXButton"
        }
        var options: [ModelOption] = []
        for btn in buttons {
            let desc = (btn.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !desc.isEmpty else { continue }
            if thinkingLevelButtonLabels.contains(desc.lowercased()) { continue }
            guard let canonical = matchModelCanonical(from: desc) else { continue }
            options.append(ModelOption(canonical: canonical, description: desc, selected: btn.selected == true))
        }
        return options
    }

    public static func findThinkingLevelButton(in modelPopover: AXNode) -> AXNode? {
        modelPopover.firstDescendant { node in
            guard node.role == "AXButton" else { return false }
            let label = (node.description ?? node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return thinkingLevelButtonLabels.contains(label)
        }
    }

    public static func findThinkingLevelPopover(in node: AXNode) -> AXNode? {
        node.firstDescendant { cand in
            guard cand.role == "AXPopover" else { return false }
            return !extractThinkingLevelOptions(from: cand).isEmpty
        }
    }

    public static func extractThinkingLevelOptions(from thinkingPopover: AXNode) -> [ThinkingLevelOption] {
        let buttons = thinkingPopover.descendants { $0.role == "AXButton" }
        var options: [ThinkingLevelOption] = []
        for btn in buttons {
            let desc = (btn.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !desc.isEmpty, let canonical = matchLevelCanonical(from: desc) else { continue }
            options.append(ThinkingLevelOption(canonical: canonical, description: desc, selected: btn.selected == true))
        }
        return options
    }

    public static func normalizeLocalizedLevel(_ raw: String) -> String? {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let norm = Presets.normalizeLevel(low) { return norm }
        switch low {
        case "低": return "low"
        case "中": return "medium"
        case "高": return "high"
        default: return nil
        }
    }

    private static func matchModelCanonical(from desc: String) -> String? {
        let lower = desc.lowercased()
        if lower.contains("auto") || lower.contains("自动") { return "auto" }
        if lower.contains("hydrogen") || lower.contains("日常帮助") { return "hydrogen" }
        if lower.contains("neon") || lower.contains("更深入的分析") { return "neon" }
        if lower.contains("carbon") || lower.contains("代码和复杂工作") { return "carbon" }
        return Presets.normalizeModel(desc)
    }

    private static func matchLevelCanonical(from desc: String) -> String? {
        let lower = desc.lowercased()
        let head = lower.split(separator: ",").first.map(String.init) ?? lower
        let cleanHead = head.split(separator: "，").first.map(String.init) ?? head
        if let norm = normalizeLocalizedLevel(cleanHead) { return norm }
        if lower.hasPrefix("low") || lower.contains("快速") { return "low" }
        if lower.hasPrefix("medium") || lower.contains("均衡") || lower.contains("中等") { return "medium" }
        if lower.hasPrefix("high") || lower.contains("彻底") || lower.contains("深入") { return "high" }
        return nil
    }

    // MARK: - New Chat, Temp Chat, Composer, Send/Stop

    public static func findNewChatButton(in root: AXNode) -> AXNode? {
        root.firstDescendant { node in
            guard node.role == "AXButton" || node.role == "AXLink" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "new chat" || label == "发起新对话"
        }
    }

    public static func findTempChatButton(in root: AXNode) -> AXNode? {
        if let byID = root.firstDescendant(where: { $0.identifier == "tempChat_button" }) {
            return byID
        }
        return root.firstDescendant { node in
            guard node.role == "AXButton", node.identifier != "collapse_button" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "temporary chat" || label == "exit temporary chat"
                || label == "开启临时对话" || label == "关闭临时对话"
        }
    }

    public static func isTempChatActive(in rightPane: AXNode) -> Bool {
        if let btn = findTempChatButton(in: rightPane) {
            if btn.selected == true { return true }
            let label = (btn.primaryLabel ?? "").lowercased()
            if label == "关闭临时对话" || label == "exit temporary chat" { return true }
        }
        return rightPane.firstDescendant { node in
            guard node.role == "AXStaticText" || node.role == "AXHeading" else { return false }
            let text = (node.primaryLabel ?? "").lowercased()
            return text == "临时对话" || text.contains("temporary chats")
                || text.contains("不会出现在近期对话") || text.contains("won't appear in recent chats")
        } != nil
    }

    public static func findComposerInput(in rightPane: AXNode) -> AXNode? {
        let inputs = rightPane.descendants { node in
            node.role == "AXTextArea" || node.role == "AXTextField"
        }
        if let preferred = inputs.first(where: { node in
            let label = (node.description ?? node.title ?? node.value ?? "").lowercased()
            return composerPreferredNames.contains { label.contains($0) }
        }) {
            return preferred
        }
        return inputs.first
    }

    public static func findSendButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant { node in
            if node.identifier == "send_button" { return true }
            guard node.role == "AXButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "send" || label == "submit" || label == "提交" || label == "发送"
        }
    }

    public static func findStopButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant { node in
            if node.identifier == "stop_button" { return true }
            guard node.role == "AXButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "stop" || label == "停止"
        }
    }

    public static func findFolderAttachButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant { node in
            guard node.role == "AXButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "folder" || label == "folders" || label == "文件夹"
        }
    }

    public static func detectAttachedFolderName(in rightPane: AXNode) -> String? {
        let buttons = rightPane.descendants { $0.role == "AXButton" }
        let excluded: Set<String> = [
            "移除", "remove", "共享屏幕", "share screen", "文件夹", "folder", "folders", "附加", "attach",
        ]
        for (idx, btn) in buttons.enumerated() {
            let label = (btn.primaryLabel ?? "").lowercased()
            if (label == "移除" || label == "remove"), idx + 1 < buttons.count {
                let nextLabel = (buttons[idx + 1].primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !nextLabel.isEmpty && !excluded.contains(nextLabel.lowercased()) {
                    return nextLabel
                }
            }
        }
        return nil
    }

    // MARK: - Sidebar Conversations

    public static func extractSidebarConversations(from outline: AXNode) -> [SidebarConversation] {
        let rows = outline.descendants { $0.role == "AXRow" }
        var out: [SidebarConversation] = []
        for row in rows {
            guard let btn = row.firstDescendant(where: {
                $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false)
            }) else {
                continue
            }
            guard let ident = btn.identifier else { continue }
            let convID = String(ident.dropFirst("sidebar.conversation.".count))
            let rawDesc = btn.description ?? btn.title ?? ""
            let selected = (btn.selected == true) || (row.selected == true)
            let lower = rawDesc.lowercased()
            let ready = lower.contains(", ready") || rawDesc.contains("，准备就绪")
            let needsAttention = lower.contains(", needs attention") || rawDesc.contains("，需要注意")
            out.append(SidebarConversation(
                id: convID,
                title: rawDesc,
                selected: selected,
                ready: ready,
                needsAttention: needsAttention
            ))
        }
        return out
    }

    // MARK: - Response Extraction, Completion & Approval Cards

    public static func extractTurnState(
        from root: AXNode,
        expectedPromptPrefix: String? = nil,
        elapsed: TimeInterval = 0
    ) -> TurnState {
        // Check explicit failure node anywhere in message area.
        if let errNode = root.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) {
            let reason = errNode.longestText ?? "Gemini reported a failed turn."
            return .failed(reason: reason)
        }

        let rows = collectMessageRows(from: root)
        guard !rows.isEmpty else {
            return .running(elapsed: elapsed)
        }

        // Partition rows after the matching user turn (or last user turn).
        let trailingRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix)
        let activeRows = trailingRows.filter { !isDisclaimerOrEmptyRow($0) }
        guard !activeRows.isEmpty else {
            return .running(elapsed: elapsed)
        }

        if let errNode = activeRows.lazy.compactMap({ $0.firstDescendant { $0.identifier == "chat.failedTurnErrorView" } }).first {
            return .failed(reason: errNode.longestText ?? "Gemini reported a failed turn.")
        }

        if hasResponseCopyButton(in: activeRows) {
            let (markdown, steps) = extractMarkdownAndSteps(from: activeRows)
            return .done(markdown: markdown, steps: steps)
        }

        if let approval = findApprovalInfo(in: activeRows) {
            return .needsApproval(prompt: approval.prompt, buttons: approval.buttons)
        }

        return .running(elapsed: elapsed)
    }

    private static func collectMessageRows(from root: AXNode) -> [AXNode] {
        // If `root` is already the container holding `AXRow`s directly (e.g. `response_turn.json`), use its rows.
        if let direct = root.children, direct.contains(where: { $0.role == "AXRow" }) {
            return direct.filter { $0.role == "AXRow" }
        }
        // If `root` is the right pane, jump to its last `AXScrollArea`.
        let scrollAreas = findScrollAreas(in: root)
        if let msgSA = scrollAreas.last {
            return msgSA.descendants { $0.role == "AXRow" }
        }
        return root.descendants { $0.role == "AXRow" }
    }

    private static func hasAssistantMarkers(in row: AXNode) -> Bool {
        row.firstDescendant { node in
            if let ident = node.identifier {
                if ident == "copy-button"
                    || ident.hasPrefix("thumb-up-")
                    || ident.hasPrefix("thumb-down-")
                    || ident == "thinkingBubbleHeader"
                    || ident.hasPrefix("task-step")
                    || ident == "chat.failedTurnErrorView" {
                    return true
                }
                // >64KB elided user heading can carry `copy-button-copy-button` on a non-button node;
                // match `code-widget` / `copy-button-*` ONLY when `role == "AXButton"`.
                if node.role == "AXButton" && (ident == "code-widget" || ident.hasPrefix("copy-button-")) {
                    return true
                }
            }
            if node.role == "AXButton" {
                let label = (node.primaryLabel ?? "").lowercased()
                if label == "copy response" || label == "复制回答" {
                    return true
                }
            }
            return false
        } != nil
    }

    private static func isUserRow(_ row: AXNode) -> Bool {
        !hasAssistantMarkers(in: row) && row.firstDescendant { $0.role == "AXHeading" } != nil
    }

    private static func sliceTrailingAssistantRows(from rows: [AXNode], expectedPromptPrefix: String?) -> [AXNode] {
        let userIndices = rows.indices.filter { isUserRow(rows[$0]) }
        guard !userIndices.isEmpty else {
            return rows
        }
        if let rawPrefix = expectedPromptPrefix?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPrefix.isEmpty {
            let needle = String(rawPrefix.prefix(24)).lowercased()
            if let matchedIdx = userIndices.last(where: { idx in
                let heading = rows[idx].firstDescendant { $0.role == "AXHeading" }
                let text = (heading?.primaryLabel ?? "").lowercased()
                return text.contains(needle)
            }) {
                return Array(rows[(matchedIdx + 1)...])
            }
        }
        let lastUser = userIndices.last!
        return Array(rows[(lastUser + 1)...])
    }

    private static func isDisclaimerOrEmptyRow(_ row: AXNode) -> Bool {
        let texts = row.descendants { !$0.textCandidates.isEmpty }.flatMap(\.textCandidates)
        if texts.isEmpty {
            return row.firstDescendant { $0.role == "AXButton" } == nil
        }
        return texts.allSatisfy { text in
            let lower = text.lowercased()
            return disclaimerSubstrings.contains { lower.contains($0) }
        }
    }

    /// Completion detector: `copy-button` or `"Copy response"`/`"复制回答"`,
    /// **excluding** embedded table copy buttons (`"Copy table"` / `"复制表格"`).
    public static func hasResponseCopyButton(in rows: [AXNode]) -> Bool {
        for row in rows {
            let hit = row.firstDescendant { node in
                guard node.role == "AXButton" else { return false }
                let titleLow = (node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let descLow = (node.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if titleLow == "copy table" || titleLow == "复制表格"
                    || descLow == "copy table" || descLow == "复制表格" {
                    return false
                }
                if node.identifier == "copy-button" {
                    return true
                }
                return titleLow == "copy response" || titleLow == "复制回答"
                    || descLow == "copy response" || descLow == "复制回答"
            }
            if hit != nil { return true }
        }
        return false
    }

    /// Detects pending tool/task approval cards in trailing assistant rows.
    public static func findApprovalInfo(in rows: [AXNode]) -> (prompt: String, buttons: [String])? {
        var buttons: [String] = []
        var promptParts: [String] = []
        var waitingTextFound = false

        for row in rows {
            let rowButtons = row.descendants { $0.role == "AXButton" && $0.enabled != false }
            for btn in rowButtons {
                let rawLabel = btn.title ?? btn.description ?? ""
                let stripped = stripShortcutSuffix(rawLabel)
                let lower = stripped.lowercased()
                let ident = btn.identifier ?? ""

                let isTabStopApproval = ident.hasPrefix("tab_stop_")
                    && ident != "tab_stop_model_selector"
                    && approvalLabels.contains(where: { lower.contains($0) })
                let isLabelApproval = approvalLabels.contains(where: { lower == $0 || lower.hasPrefix($0) })

                if (isTabStopApproval || isLabelApproval), !stripped.isEmpty {
                    if !buttons.contains(stripped) {
                        buttons.append(stripped)
                    }
                }
            }

            let texts = row.descendants { node in
                node.role == "AXStaticText" || node.role == "AXTextArea" || node.role == "AXHeading"
            }
            for t in texts {
                if let candidate = t.primaryLabel, !candidate.isEmpty {
                    let low = candidate.lowercased()
                    if low.contains("waiting for input") || candidate.contains("正在等待输入") {
                        waitingTextFound = true
                    }
                    if !promptParts.contains(candidate) {
                        promptParts.append(candidate)
                    }
                }
            }
        }

        if !buttons.isEmpty || waitingTextFound {
            let prompt = promptParts.isEmpty ? "Gemini is waiting for approval." : promptParts.joined(separator: "\n")
            return (prompt: prompt, buttons: buttons)
        }
        return nil
    }

    /// Strips `", keyboard shortcut..."` / `"，键盘快捷键为..."` from approval button titles.
    public static func stripShortcutSuffix(_ label: String) -> String {
        var out = label.trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["，键盘快捷键为", ", keyboard shortcut"] {
            if let range = out.range(of: marker, options: .caseInsensitive) {
                out = String(out[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return out
    }

    // MARK: - Markdown Extraction

    private static func isActionBarGroup(_ node: AXNode) -> Bool {
        guard node.role == "AXGroup", node.subrole != "AXHostingView" else { return false }
        let labelLen = (node.primaryLabel ?? "").count
        guard labelLen < 40 else { return false }
        let hasContent = node.firstDescendant { child in
            if child.role == "AXTextArea" || child.role == "AXTextField"
                || child.role == "AXStaticText" || child.role == "AXHeading" {
                return true
            }
            if child.role == "AXButton",
               let ident = child.identifier,
               ident == "code-widget" || ident.hasPrefix("copy-button-") {
                return true
            }
            return false
        } != nil
        guard !hasContent else { return false }

        let hasBarButton = node.firstDescendant { child in
            guard child.role == "AXButton" else { return false }
            let descLow = (child.description ?? child.title ?? "").lowercased()
            if descLow == "copy table" || descLow == "复制表格" { return false }
            if let ident = child.identifier {
                if ident == "copy-button" || ident.hasPrefix("thumb-up-") || ident.hasPrefix("thumb-down-") {
                    return true
                }
            }
            return descLow == "copy response" || descLow == "复制回答"
        } != nil
        return hasBarButton
    }

    private static func extractMarkdownAndSteps(from rows: [AXNode]) -> (markdown: String, steps: [String]) {
        var parts: [String] = []
        var steps: [String] = []

        func appendPart(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let low = trimmed.lowercased()
            if pureUIButtonLabels.contains(low) { return }
            if disclaimerSubstrings.contains(where: { low.contains($0) }) { return }
            if parts.last != trimmed {
                parts.append(trimmed)
            }
        }

        func walk(_ node: AXNode) {
            if isActionBarGroup(node) { return }

            if let ident = node.identifier,
               (ident == "thinkingBubbleHeader" || ident.hasPrefix("task-step")) {
                if let stepText = node.longestText, !stepText.isEmpty, !steps.contains(stepText) {
                    steps.append(stepText)
                }
                return
            }

            if node.role == "AXButton" {
                let ident = node.identifier ?? ""
                let best = node.longestText ?? ""
                let lowBest = best.lowercased()
                if pureUIButtonLabels.contains(lowBest) { return }
                if (ident == "code-widget" || ident.hasPrefix("copy-button-")), best.count >= 16 {
                    appendPart(best)
                    return
                }
                // Suggestion chips or other small UI buttons are ignored unless they carry substantive code/markdown.
                return
            }

            if node.role == "AXTextArea" || node.role == "AXTextField" || node.role == "AXStaticText" || node.role == "AXHeading" {
                if let text = node.longestText {
                    appendPart(text)
                }
                return
            }

            if let children = node.children, !children.isEmpty {
                for child in children {
                    walk(child)
                }
            } else if node.role == "AXGroup", let text = node.longestText {
                appendPart(text)
            }
        }

        for row in rows {
            walk(row)
        }
        return (parts.joined(separator: "\n\n"), steps)
    }
}
