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

/// Result of a fast shallow accessibility probe on `rightPane`.
public enum QuickTurnProbeResult: Sendable, Equatable {
    /// Generation is actively running (`stop_button` present) with no approval buttons or
    /// terminal markers detected; caller can return `.running` without a 25-deep message read.
    case generating
    /// Generation is not active, or approval buttons / waiting text / terminal markers appeared;
    /// caller must perform the full 25-deep tree extraction.
    case needsFullRead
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

    private static let ignoredThinkingStepLabels: Set<String> = [
        "show thinking", "hide thinking", "显示思考过程", "隐藏思考过程",
    ]

    private static let disclaimerSubstrings: [String] = [
        "gemini is ai and can make mistakes",
        "gemini 可能会出错",
        "gemini can make mistakes",
        "gemini 是一款 ai 工具",
        "其回答未必正确无误",
        "此任务的关联文件夹已备份",
        "当你跟进任务或 24 小时后",
        "当你继续执行任务或 24 小时后",
        "the folder linked to this task has been backed up",
        "this task's linked folder has been backed up",
    ]

    private static let taskChromeLabels: Set<String> = [
        "info", "信息",
    ]

    private static let pureErrorIconLabels: Set<String> = [
        "warning", "error", "警告", "错误",
        "info", "信息", "alert",
        "⚠", "⚠️", "!",
        "exclamationmark.triangle", "exclamationmark.triangle.fill",
        "exclamationmark.circle", "exclamationmark.circle.fill",
    ]

    private static let explicitRetryButtonLabels: Set<String> = [
        "retry", "try again", "重试", "再试一次", "请重试",
    ]

    private static let permanentApprovalLabels: Set<String> = [
        "always allow", "始终允许", "始终允许此操作", "始终允许此工具",
    ]

    internal static let composerPreferredNames: [String] = [
        "问问 gemini", "ask gemini",
        "在临时对话中提问", "ask questions in a temporary chat",
        "分配任务", "assign a task", "接下来做什么？", "what's next?",
        "向 gemini 输入提示", "为 gemini 输入提示",
    ]

    private static let englishApprovalLabels: [String] = [
        "always allow", "allow", "approve", "continue", "run",
    ]

    private static let chineseApprovalLabels: [String] = [
        "始终允许", "允许", "批准", "继续", "运行",
        "允许一次", "允许此操作", "始终允许此操作", "允许此工具", "始终允许此工具",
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

    private static let taskModeButtonLabels: Set<String> = [
        "任务", "task", "assign", "任务模式", "task mode", "assign task", "分配任务",
    ]

    private static let askModeButtonLabels: Set<String> = [
        "对话", "ask", "chat", "提问", "对话模式", "ask mode",
    ]

    private static func normalizeControlLabel(_ raw: String) -> String {
        var out = stripShortcutSuffix(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip trailing parenthetical shortcut hints like " (⇧⌘O)" or "（⇧⌘T）".
        for (openCh, closeCh) in [("(", ")"), ("（", "）")] {
            if out.hasSuffix(closeCh),
               let openRange = out.range(of: openCh, options: .backwards) {
                let inside = out[openRange.upperBound..<out.index(before: out.endIndex)]
                if inside.contains("⌘") || inside.contains("⇧") || inside.contains("⌥") || inside.contains("⌃") {
                    out = String(out[..<openRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return out.lowercased()
    }

    public static func isModeButton(_ node: AXNode, mode: GeminiMode) -> Bool {
        if let ident = node.identifier {
            if ident.hasPrefix("sidebar.")
                || ident == "copy-button"
                || ident.hasPrefix("copy-button-")
                || ident == "code-widget"
                || ident == "stop_button"
                || ident == "send_button"
                || ident == "tab_stop_model_selector"
                || ident == "tempChat_button"
                || ident == "sidebar_toggle" {
                return false
            }
        }
        let targetID = mode == .task ? "chat-input-mode-assign" : "chat-input-mode-ask"
        let otherID = mode == .task ? "chat-input-mode-ask" : "chat-input-mode-assign"
        let idAllowedRoles: Set<String> = ["AXButton", "AXRadioButton", "AXCheckBox", "AXMenuButton"]
        if let ident = node.identifier {
            if ident == otherID {
                return false
            }
            if ident == targetID, idAllowedRoles.contains(node.role) {
                return true
            }
        }
        guard node.role == "AXButton" || node.role == "AXRadioButton" else {
            return false
        }
        let fallbackNames = mode == .task ? taskModeButtonLabels : askModeButtonLabels
        for cand in node.textCandidates {
            if fallbackNames.contains(normalizeControlLabel(cand)) {
                return true
            }
        }
        return false
    }

    public static func isModeButtonSelected(_ node: AXNode) -> Bool {
        if node.selected == true {
            return true
        }
        if node.role == "AXRadioButton" || node.role == "AXCheckBox" {
            let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if val == "1" || val == "true" {
                return true
            }
        }
        return false
    }

    public static func detectMode(in rightPane: AXNode) -> GeminiMode? {
        let taskBtn = findModeButton(in: rightPane, mode: .task)
        let askBtn = findModeButton(in: rightPane, mode: .ask)
        if let taskBtn, isModeButtonSelected(taskBtn) {
            return .task
        }
        if let askBtn, isModeButtonSelected(askBtn) {
            return .ask
        }
        // Fallback ONLY when mode toggle pills are omitted (e.g. already-mounted Task surface):
        // recognize Task-exclusive folder attachment controls or Task-only composer placeholder.
        if taskBtn == nil && askBtn == nil && !isTempChatActive(in: rightPane) {
            if findFolderAttachButton(in: rightPane) != nil || detectAttachedFolderName(in: rightPane) != nil {
                return .task
            }
            if let composer = findComposerInput(in: rightPane) {
                let label = (composer.description ?? composer.title ?? composer.value ?? "").lowercased()
                if label.contains("分配任务") || label.contains("assign a task") {
                    return .task
                }
            }
        }
        return nil
    }

    public static func findModeButton(in rightPane: AXNode, mode: GeminiMode) -> AXNode? {
        func search(_ node: AXNode) -> AXNode? {
            if node.role == "AXOutline"
                || node.role == "AXMenuBar"
                || node.role == "AXMenuBarItem"
                || node.role == "AXScrollBar" {
                return nil
            }
            if isModeButton(node, mode: mode) {
                return node
            }
            guard let children = node.children else { return nil }
            for child in children {
                if let hit = search(child) {
                    return hit
                }
            }
            return nil
        }
        return search(rightPane)
    }

    /// Returns `true` when `paneSnap` has transitioned away from an existing locked conversation
    /// onto a blank New Chat surface capable of switching into `mode`.
    public static func isBlankNewChatReady(in paneSnap: AXNode, for mode: GeminiMode) -> Bool {
        guard collectMessageRows(from: paneSnap).isEmpty else {
            return false
        }
        if detectMode(in: paneSnap) == mode {
            return true
        }
        if findModeButton(in: paneSnap, mode: mode) != nil {
            return true
        }
        if mode == .ask,
           findModeButton(in: paneSnap, mode: .task) == nil,
           findComposerInput(in: paneSnap) != nil {
            return true
        }
        return false
    }

    public static func hasActiveConversationRows(in paneSnap: AXNode) -> Bool {
        !collectMessageRows(from: paneSnap).isEmpty
    }

    /// Compact, secret-safe diagnostic snapshot of the current window/pane when mode switching fails.
    public static func summarizeModeDiagnostics(
        in paneSnap: AXNode,
        hidden: Bool,
        hasSplitGroup: Bool
    ) -> String {
        let detected = detectMode(in: paneSnap)?.rawValue ?? "nil"
        let rowCount = collectMessageRows(from: paneSnap).count
        var buttonTokens: [String] = []
        for btn in paneSnap.descendants(where: { $0.role == "AXButton" || $0.role == "AXRadioButton" }) {
            if let ident = btn.identifier, ident.hasPrefix("sidebar.conversation.") {
                continue
            }
            let label = btn.identifier ?? btn.primaryLabel ?? ""
            let clean = label.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let clipped = clean.count > 28 ? String(clean.prefix(28)) + "…" : clean
            if !buttonTokens.contains(clipped) {
                buttonTokens.append(clipped)
            }
            if buttonTokens.count >= 8 { break }
        }
        let buttonsSummary = buttonTokens.isEmpty ? "none" : buttonTokens.joined(separator: "|")
        return "diag: hidden=\(hidden), split=\(hasSplitGroup), rows=\(rowCount), detected_mode=\(detected), buttons=[\(buttonsSummary)]"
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
    /// `"Neon 高，选择模型"` -> `("neon", "high")`, `"Auto, Choose model"` -> `("auto", nil)`.
    public static func parseModelSelectorDescription(_ raw: String) -> (model: String?, level: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }

        var prefix = trimmed
        for sep in [", Choose model", ", Select model", "，选择模型", "、选择模型", ", select model"] {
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
        // Handle unspaced Chinese level suffix like "Hydrogen高" or "Neon低".
        if detectedModel == nil && detectedLevel == nil && tokens.count == 1, let lastChar = prefix.last {
            let suffix = String(lastChar)
            if let normLevel = normalizeLocalizedLevel(suffix) {
                let head = String(prefix.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if let normModel = Presets.normalizeModel(head) {
                    detectedModel = normModel
                    detectedLevel = normLevel
                }
            }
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
        let cleanHead = lower
            .components(separatedBy: CharacterSet(charactersIn: ",，、"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? lower
        if let norm = normalizeLocalizedLevel(cleanHead) { return norm }
        if lower.hasPrefix("low") || lower.contains("快速") || lower.contains("高效") { return "low" }
        if lower.hasPrefix("medium") || lower.contains("均衡") || lower.contains("中等")
            || lower.contains("深度适中") || lower.contains("适中") {
            return "medium"
        }
        if lower.hasPrefix("high") || lower.contains("彻底") || lower.contains("深入")
            || lower.contains("超级详尽") || lower.contains("详尽") {
            return "high"
        }
        return nil
    }

    // MARK: - New Chat, Temp Chat, Composer, Send/Stop

    private static let newChatIdentifiers: Set<String> = [
        "new_chat_button", "newchat_button", "sidebar_new_chat", "sidebar_header_new_chat", "toolbar_new_chat",
    ]

    private static let newChatLabels: Set<String> = [
        "new chat", "发起新对话", "新建对话", "新对话", "开始新对话",
    ]

    public static func isPrimaryNewChatNode(_ node: AXNode) -> Bool {
        guard (node.role == "AXButton" || node.role == "AXLink"), node.enabled != false else {
            return false
        }
        if let ident = node.identifier?.lowercased(), newChatIdentifiers.contains(ident) {
            return true
        }
        for cand in node.textCandidates {
            if newChatLabels.contains(normalizeControlLabel(cand)) {
                return true
            }
        }
        return false
    }

    public static func isFallbackNewChatHelpNode(_ node: AXNode) -> Bool {
        guard (node.role == "AXButton" || node.role == "AXLink"), node.enabled != false else {
            return false
        }
        guard let help = node.help?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !help.isEmpty else {
            return false
        }
        return help.hasPrefix("new chat") || help.hasPrefix("发起新对话") || help.hasPrefix("新建对话")
    }

    public static func findNewChatButton(in root: AXNode) -> AXNode? {
        func search(_ node: AXNode, predicate: (AXNode) -> Bool) -> AXNode? {
            if node.role == "AXOutline" || node.role == "AXScrollBar" {
                return nil
            }
            if predicate(node) {
                return node
            }
            guard let children = node.children else { return nil }
            for child in children {
                if let hit = search(child, predicate: predicate) {
                    return hit
                }
            }
            return nil
        }
        if let primary = search(root, predicate: { isPrimaryNewChatNode($0) }) {
            return primary
        }
        return search(root, predicate: { isFallbackNewChatHelpNode($0) })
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

    public static func isTempChatActive(in root: AXNode) -> Bool {
        if let btn = findTempChatButton(in: root) {
            if btn.selected == true { return true }
            let label = (btn.primaryLabel ?? "").lowercased()
            if label == "关闭临时对话" || label == "exit temporary chat" { return true }
        }
        // Check composer placeholder for Chinese & English temporary chat prompts.
        if root.firstDescendant(where: { node in
            guard node.role == "AXTextArea" || node.role == "AXTextField" else { return false }
            let label = (node.description ?? node.title ?? node.value ?? "").lowercased()
            return label.contains("在临时对话中提问") || label.contains("ask questions in a temporary chat")
        }) != nil {
            return true
        }
        return root.firstDescendant { node in
            guard node.role == "AXStaticText" || node.role == "AXHeading" else { return false }
            let text = (node.primaryLabel ?? "").lowercased()
            return text == "临时对话" || text == "temporary chat" || text.contains("temporary chats")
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

    /// Returns `true` when `composerNode` contains non-empty user-typed draft text rather than a placeholder label.
    public static func hasUnsentComposerDraft(_ composerNode: AXNode) -> Bool {
        let raw = (composerNode.value ?? "")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        if composerPreferredNames.contains(lower) {
            return false
        }
        if let desc = composerNode.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !desc.isEmpty,
           desc.caseInsensitiveCompare(raw) == .orderedSame,
           composerPreferredNames.contains(where: { desc.lowercased().contains($0) }) {
            return false
        }
        return true
    }

    public static func findSendButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant { node in
            if node.identifier == "send_button" { return true }
            guard node.role == "AXButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "send" || label == "submit" || label == "提交" || label == "发送"
        }
    }

    private static let stopGeneratingLabels: Set<String> = [
        "stop", "stop generating", "stop response", "cancel generating",
        "停止", "停止生成", "取消生成",
    ]

    public static func isStopGeneratingButton(_ node: AXNode) -> Bool {
        guard node.enabled != false else { return false }
        if node.identifier == "stop_button" { return true }
        guard node.role == "AXButton" else { return false }
        let label = stripShortcutSuffix(node.primaryLabel ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return stopGeneratingLabels.contains(label)
    }

    public static func findStopButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant { isStopGeneratingButton($0) }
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

    /// Returns `true` iff the currently attached folder chip uniquely and unambiguously identifies `targetFolder`
    /// among all authorized folders (allowing a 0-menu-open fast skip).
    public static func canFastSkipAttachedFolder(
        currentAttachedName: String?,
        targetFolder: AuthorizedFolderEntry,
        authorizedFolders: [AuthorizedFolderEntry]
    ) -> Bool {
        guard let attached = currentAttachedName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !attached.isEmpty else {
            return false
        }
        let targetNorm = BookmarkReader.normalizePath(targetFolder.path)
        let sameNameEntries = authorizedFolders.filter {
            $0.name.caseInsensitiveCompare(attached) == .orderedSame
        }
        return sameNameEntries.count == 1
            && BookmarkReader.normalizePath(sameNameEntries[0].path) == targetNorm
    }

    /// Extracts `AXMenuItem` nodes belonging ONLY to popup `AXMenu` subtrees, strictly skipping
    /// top-level `AXMenuBar` and `AXMenuBarItem` subtrees so the global macOS menu bar is never touched.
    public static func extractPopupMenuFolderItems(from root: AXNode) -> [AXNode] {
        var results: [AXNode] = []

        func walk(_ node: AXNode, insidePopupMenu: Bool) {
            if node.role == "AXMenuBar" || node.role == "AXMenuBarItem" {
                return
            }
            if insidePopupMenu && node.role == "AXMenuItem" {
                let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if val.hasPrefix("/") || val.hasPrefix("~") {
                    if node.identifier != "performAction" && node.enabled != false {
                        results.append(node)
                    }
                    return
                }
                // Non-path wrapper `AXMenuItem` (e.g. containing `AXScrollArea` -> folder `AXMenuItem`s):
                // keep descending into its children so nested scrollable items are never pruned.
            }
            let nowInMenu = insidePopupMenu || node.role == "AXMenu"
            guard let children = node.children else { return }
            for child in children {
                walk(child, insidePopupMenu: nowInMenu)
            }
        }

        walk(root, insidePopupMenu: false)
        return results
    }

    /// Matches a popup `AXMenuItem` strictly by exact normalized path (NEVER basename).
    public static func matchFolderMenuItem(_ node: AXNode, normalizedTargetPath: String) -> Bool {
        guard node.role == "AXMenuItem",
              node.identifier != "performAction",
              node.enabled != false else {
            return false
        }
        let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard val.hasPrefix("/") || val.hasPrefix("~") else {
            return false
        }
        return BookmarkReader.normalizePath(val) == normalizedTargetPath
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

    /// Locates a specific `SidebarConversation` by conversation ID inside a window or outline snapshot.
    public static func findSidebarConversation(id: String, in root: AXNode) -> SidebarConversation? {
        let outline = (root.role == "AXOutline") ? root : (findSidebarOutline(in: root) ?? root)
        return extractSidebarConversations(from: outline).first { $0.id == id }
    }

    /// Locates the `sidebar.conversation.<id>` `AXButton` node inside a window or outline snapshot.
    public static func findSidebarConversationButton(id: String, in root: AXNode) -> AXNode? {
        let targetIdent = "sidebar.conversation.\(id)"
        return root.firstDescendant {
            $0.role == "AXButton" && $0.identifier == targetIdent
        }
    }

    // MARK: - Response Extraction, Completion & Approval Cards

    /// Fast shallow probe over `rightPane` (and optionally trailing `AXRow`s) to decide whether
    /// generation is actively streaming without needing a full 25-deep message tree traversal.
    ///
    /// Returns `.generating` ONLY when a Stop/Cancel Generating button is present AND no approval
    /// action buttons, waiting-for-input prompts, completion copy buttons, or latest-turn error
    /// views are detected. Otherwise returns `.needsFullRead`.
    public static func quickTurnProbe(
        in shallowSnap: AXNode,
        expectedPromptPrefix: String? = nil
    ) -> QuickTurnProbeResult {
        guard findStopButton(in: shallowSnap) != nil else {
            return .needsFullRead
        }

        let rows = collectMessageRows(from: shallowSnap)
        if !rows.isEmpty {
            let trailingRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix)
            let activeRows = trailingRows.filter { !isDisclaimerOrEmptyRow($0) }
            if !activeRows.isEmpty {
                if activeRows.contains(where: { $0.firstDescendant { $0.identifier == "chat.failedTurnErrorView" } != nil }) {
                    return .needsFullRead
                }
                if hasResponseCopyButton(in: activeRows) {
                    return .needsFullRead
                }
                if findApprovalInfo(in: activeRows) != nil {
                    return .needsFullRead
                }
            }
        }

        // Also inspect non-row controls in `shallowSnap` (catches floating approval overlays and
        // row-less shallow snapshots while skipping historical `AXRow`s and attached folder chips).
        if hasNonRowInterruptionSignal(in: shallowSnap, checkCopyButton: rows.isEmpty) {
            return .needsFullRead
        }

        return .generating
    }

    private static func hasNonRowInterruptionSignal(in root: AXNode, checkCopyButton: Bool) -> Bool {
        let attachedFolderLower = detectNonRowAttachedFolderName(in: root)?.lowercased()

        func walk(_ node: AXNode) -> Bool {
            if node.role == "AXRow" {
                return false
            }
            if node.identifier == "chat.failedTurnErrorView" {
                return true
            }
            if node.role == "AXButton", node.enabled != false {
                let ident = node.identifier ?? ""
                if ident != "tab_stop_model_selector" && !isStopGeneratingButton(node) {
                    let rawLabel = node.title ?? node.description ?? ""
                    let stripped = stripShortcutSuffix(rawLabel)
                    let strippedLow = stripped.lowercased()
                    if let folderLow = attachedFolderLower, strippedLow == folderLow {
                        // Attached Task-mode folder chip (e.g. a directory literally named "Run") is not an approval button.
                    } else if matchesApprovalLabel(stripped) {
                        return true
                    }
                    if checkCopyButton {
                        let titleLow = (node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let descLow = (node.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let isTableCopy = titleLow == "copy table" || titleLow == "复制表格"
                            || descLow == "copy table" || descLow == "复制表格"
                        if !isTableCopy && (ident == "copy-button"
                            || titleLow == "copy response" || titleLow == "复制回答"
                            || descLow == "copy response" || descLow == "复制回答") {
                            return true
                        }
                    }
                }
            }
            if node.role == "AXStaticText" || node.role == "AXHeading" {
                if let text = node.primaryLabel {
                    let low = text.lowercased()
                    if low.contains("waiting for input") || text.contains("正在等待输入") {
                        return true
                    }
                }
            }
            guard let children = node.children else { return false }
            for child in children where walk(child) {
                return true
            }
            return false
        }

        return walk(root)
    }

    private static func detectNonRowAttachedFolderName(in root: AXNode) -> String? {
        var buttons: [AXNode] = []
        func collect(_ node: AXNode) {
            if node.role == "AXRow" { return }
            if node.role == "AXButton" {
                buttons.append(node)
            }
            guard let children = node.children else { return }
            for child in children {
                collect(child)
            }
        }
        collect(root)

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

    /// Extracts the real failure message from `chat.failedTurnErrorView`, filtering pure icon descriptions
    /// (`"warning"`, `"error"`, `"警告"`, `"错误"`, SF Symbols, or 1-char noise) and falling back to
    /// sibling text in the same `AXRow` or adjacent trailing `AXRow`s of the latest turn.
    public static func extractFailedTurnReason(
        from errNode: AXNode,
        inRow row: AXNode? = nil,
        siblingRows: [AXNode] = [],
        stageContext: String? = nil
    ) -> String {
        func cleanCandidate(_ raw: String) -> String? {
            let cleaned = raw
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            if FailureReasonSanitizer.isVagueOrIconOnly(cleaned) {
                return nil
            }
            let low = cleaned.lowercased()
            let strippedLow = stripShortcutSuffix(cleaned).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if pureErrorIconLabels.contains(low)
                || pureUIButtonLabels.contains(low)
                || pureUIButtonLabels.contains(strippedLow)
                || explicitRetryButtonLabels.contains(low)
                || explicitRetryButtonLabels.contains(strippedLow)
                || ignoredThinkingStepLabels.contains(low)
                || taskChromeLabels.contains(low) {
                return nil
            }
            if disclaimerSubstrings.contains(where: { low.contains($0) }) {
                return nil
            }
            return cleaned
        }

        func appendUnique(_ text: String, into list: inout [String]) {
            guard let valid = cleanCandidate(text) else { return }
            if !list.contains(valid) {
                list.append(valid)
            }
        }

        func collectTexts(from rootNode: AXNode, skipping skippedSubtree: AXNode? = nil) -> [String] {
            var explicitTexts: [String] = []
            var fallbackLabels: [String] = []
            var helpTexts: [String] = []

            func walk(_ node: AXNode) {
                if let skippedSubtree, node == skippedSubtree {
                    return
                }
                if node.role == "AXButton" || node.role == "AXImage" || isActionBarGroup(node) {
                    return
                }
                if let ident = node.identifier,
                   ident == "thinkingBubbleHeader" || ident.hasPrefix("task-step") {
                    return
                }

                if node.role == "AXStaticText"
                    || node.role == "AXTextArea"
                    || node.role == "AXTextField"
                    || node.role == "AXHeading" {
                    for cand in [node.value, node.description, node.title].compactMap({ $0 }) {
                        appendUnique(cand, into: &explicitTexts)
                    }
                    if let help = node.help {
                        appendUnique(help, into: &helpTexts)
                    }
                    return
                }

                let childList = node.children ?? []
                let countBefore = explicitTexts.count
                for child in childList {
                    walk(child)
                }
                if explicitTexts.count == countBefore {
                    for cand in [node.value, node.description, node.title].compactMap({ $0 }) {
                        appendUnique(cand, into: &fallbackLabels)
                    }
                    if let help = node.help {
                        appendUnique(help, into: &helpTexts)
                    }
                }
            }

            walk(rootNode)
            if !explicitTexts.isEmpty { return explicitTexts }
            if !fallbackLabels.isEmpty { return fallbackLabels }
            return helpTexts
        }

        let fromErrNode = collectTexts(from: errNode)
        if !fromErrNode.isEmpty {
            return fromErrNode.joined(separator: "\n")
        }

        if let row {
            let fromRow = collectTexts(from: row, skipping: errNode)
            if !fromRow.isEmpty {
                return fromRow.joined(separator: "\n")
            }
        }

        if !siblingRows.isEmpty {
            var siblingCollected: [String] = []
            for sib in siblingRows where sib != row {
                for line in collectTexts(from: sib, skipping: errNode) where !siblingCollected.contains(line) {
                    siblingCollected.append(line)
                }
            }
            if !siblingCollected.isEmpty {
                return siblingCollected.joined(separator: "\n")
            }
        }

        let ident = errNode.identifier ?? "none"
        let role = errNode.role.isEmpty ? "unknown" : errNode.role
        let rowRole = row.map { $0.role.isEmpty ? "unknown" : $0.role } ?? "none"
        let childRoles = (errNode.children ?? []).map { $0.role.isEmpty ? "unknown" : $0.role }
        let childSummary = childRoles.isEmpty ? "0" : childRoles.prefix(5).joined(separator: "+")
        let retryScope = row.map { [$0] } ?? [errNode]
        let retryPresent = hasRetryButton(in: retryScope)
        let stagePart = stageContext.map { ", stage=\($0)" } ?? ""
        return "Gemini.app failed turn error view has no readable message (桌面端错误视图无可读文案; id=\(ident), role=\(role), row_role=\(rowRole), children=\(childSummary), retry_button=\(retryPresent)\(stagePart))."
    }

    /// Detects whether a failed turn retry button (`"Retry"`, `"Try again"`, `"重试"`, etc.) is present
    /// in `rows`, excluding normal completed-turn action bar `"Regenerate"` buttons.
    public static func hasRetryButton(in rows: [AXNode]) -> Bool {
        let hasCompletedCopy = hasResponseCopyButton(in: rows)

        func check(_ node: AXNode, insideErrorView: Bool) -> Bool {
            if isActionBarGroup(node) {
                return false
            }
            let nowInErrorView = insideErrorView || (node.identifier == "chat.failedTurnErrorView")
            if node.role == "AXButton", node.enabled != false {
                let identLow = (node.identifier ?? "").lowercased()
                if identLow.contains("retry") {
                    return true
                }
                for raw in [node.title, node.description].compactMap({ $0 }) {
                    let stripped = stripShortcutSuffix(raw)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    if explicitRetryButtonLabels.contains(stripped) {
                        return true
                    }
                    if !hasCompletedCopy && nowInErrorView && (stripped == "regenerate" || stripped == "重新生成") {
                        return true
                    }
                }
            }
            guard let children = node.children else { return false }
            for child in children where check(child, insideErrorView: nowInErrorView) {
                return true
            }
            return false
        }

        return rows.contains { check($0, insideErrorView: false) }
    }

    public static func extractTurnState(
        from root: AXNode,
        expectedPromptPrefix: String? = nil,
        elapsed: TimeInterval = 0
    ) -> TurnState {
        let rows = collectMessageRows(from: root)
        guard !rows.isEmpty else {
            // Only fall back to root-level failure view when there are zero message rows.
            if let errNode = root.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) {
                return .failed(
                    reason: extractFailedTurnReason(
                        from: errNode,
                        inRow: root,
                        stageContext: "root_without_rows"
                    )
                )
            }
            return .running(elapsed: elapsed)
        }

        // Partition rows strictly after the matching user turn (or last user turn).
        let trailingRows = sliceTrailingAssistantRows(from: rows, expectedPromptPrefix: expectedPromptPrefix)
        let activeRows = trailingRows.filter { !isDisclaimerOrEmptyRow($0) }
        guard !activeRows.isEmpty else {
            return .running(elapsed: elapsed)
        }

        // Scope `chat.failedTurnErrorView` strictly to the latest turn (ignore historical failed turns).
        for (idx, activeRow) in activeRows.enumerated() {
            if let errNode = activeRow.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) {
                // Only inspect trailing sibling rows AFTER the error row so preceding partial assistant text
                // is never misattributed as the error reason.
                let trailingSiblings = (idx + 1 < activeRows.count) ? Array(activeRows[(idx + 1)...]) : []
                return .failed(
                    reason: extractFailedTurnReason(
                        from: errNode,
                        inRow: activeRow,
                        siblingRows: trailingSiblings,
                        stageContext: "latest_turn_row"
                    )
                )
            }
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
        // Shallow turn probes append trailing rows under `gdd.shallowTrailingRows`
        // outside an empty `AXScrollArea` (`skipMessageListRows: true`). Check this group first.
        if let shallowGroup = root.children?.first(where: { $0.identifier == "gdd.shallowTrailingRows" }),
           let shallowRows = shallowGroup.children?.filter({ $0.role == "AXRow" }),
           !shallowRows.isEmpty {
            return shallowRows
        }
        // If `root` is already the container holding `AXRow`s directly (e.g. `response_turn.json`), use its rows.
        if let direct = root.children, direct.contains(where: { $0.role == "AXRow" }) {
            return direct.filter { $0.role == "AXRow" }
        }
        // If `root` is the right pane, jump to its last `AXScrollArea` — fall through if it was skipped/empty.
        let scrollAreas = findScrollAreas(in: root)
        if let msgSA = scrollAreas.last {
            let rows = msgSA.descendants { $0.role == "AXRow" }
            if !rows.isEmpty { return rows }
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

    public static func isUserMessageRow(_ row: AXNode) -> Bool {
        isUserRow(row)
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
        if row.firstDescendant(where: { $0.identifier == "chat.failedTurnErrorView" }) != nil {
            return false
        }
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

    /// Exact or start-anchored word-boundary match for approval action labels.
    /// Prevents false positives like `"Running..."`, `"Continuing..."`, `"Allowed"`, or `"运行中..."`.
    public static func matchesApprovalLabel(_ rawLabel: String) -> Bool {
        let lower = stripShortcutSuffix(rawLabel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !lower.isEmpty else { return false }

        for kw in englishApprovalLabels {
            if lower == kw || lower.hasPrefix(kw + " ") {
                return true
            }
        }
        for kw in chineseApprovalLabels {
            if lower == kw || lower.hasPrefix(kw + " ") {
                return true
            }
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
                let ident = btn.identifier ?? ""
                if ident == "tab_stop_model_selector" {
                    continue
                }

                if matchesApprovalLabel(stripped), !stripped.isEmpty {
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

    /// Strict exact normalized equality for human-confirmed approval button clicks.
    /// Rejects substring matching so `"Allow"` / `"允许"` can NEVER click `"Always allow"` / `"始终允许"`.
    public static func matchesExactApprovalButton(candidateLabel: String, requestedLabel: String) -> Bool {
        let candidate = stripShortcutSuffix(candidateLabel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let target = stripShortcutSuffix(requestedLabel)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !candidate.isEmpty, !target.isEmpty else { return false }
        if permanentApprovalLabels.contains(candidate) && candidate != target {
            return false
        }
        return candidate == target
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

        func cleanExtractedText(_ text: String) -> String {
            let withoutObjChar = text.replacingOccurrences(of: "\u{FFFC}", with: "")
            return withoutObjChar.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func appendPart(_ text: String) {
            let trimmed = cleanExtractedText(text)
            guard !trimmed.isEmpty else { return }
            let low = trimmed.lowercased()
            if pureUIButtonLabels.contains(low) || taskChromeLabels.contains(low) { return }
            if disclaimerSubstrings.contains(where: { low.contains($0) }) { return }
            if parts.last != trimmed {
                parts.append(trimmed)
            }
        }

        func collectCodeWidgets(in children: [AXNode]) -> [String] {
            var widgets: [String] = []
            for child in children {
                if child.role == "AXButton" {
                    let ident = child.identifier ?? ""
                    if ident == "code-widget" || ident.hasPrefix("copy-button-") {
                        let best = cleanExtractedText(child.longestText ?? "")
                        if !best.isEmpty && !pureUIButtonLabels.contains(best.lowercased()) {
                            widgets.append(best)
                        }
                    }
                }
            }
            return widgets
        }

        func walk(_ node: AXNode) {
            if isActionBarGroup(node) { return }

            if let ident = node.identifier,
               (ident == "thinkingBubbleHeader" || ident.hasPrefix("task-step")) {
                let rawStep = node.longestText
                    ?? node.descendants(where: { $0.role == "AXStaticText" || $0.role == "AXHeading" })
                        .compactMap(\.longestText)
                        .joined(separator: " ")
                let trimmedStep = cleanExtractedText(rawStep)
                if !trimmedStep.isEmpty,
                   !ignoredThinkingStepLabels.contains(trimmedStep.lowercased()),
                   !steps.contains(trimmedStep) {
                    steps.append(trimmedStep)
                }
                return
            }

            // When a container holds prose with U+FFFC (`￼`) inline attachment placeholders
            // alongside sibling `code-widget` buttons, splice them in exact positional order so code
            // blocks never detach out-of-order to the bottom of the reply.
            if let children = node.children, !children.isEmpty {
                let hasPlaceholderText = children.contains {
                    ($0.role == "AXTextArea" || $0.role == "AXStaticText") && ($0.longestText?.contains("\u{FFFC}") ?? false)
                }
                if hasPlaceholderText {
                    let widgets = collectCodeWidgets(in: children)
                    let totalPlaceholders = children.reduce(0) { acc, c in
                        guard c.role == "AXTextArea" || c.role == "AXStaticText", let t = c.longestText else { return acc }
                        return acc + t.filter { $0 == "\u{FFFC}" }.count
                    }
                    if !widgets.isEmpty && widgets.count == totalPlaceholders {
                        var widgetIdx = 0
                        for child in children {
                            if child.role == "AXButton",
                               let ident = child.identifier,
                               (ident == "code-widget" || ident.hasPrefix("copy-button-")) {
                                continue
                            }
                            if (child.role == "AXTextArea" || child.role == "AXStaticText"),
                               let rawText = child.longestText, rawText.contains("\u{FFFC}") {
                                var assembled = ""
                                for ch in rawText {
                                    if ch == "\u{FFFC}", widgetIdx < widgets.count {
                                        assembled += "\n\n" + widgets[widgetIdx] + "\n\n"
                                        widgetIdx += 1
                                    } else {
                                        assembled.append(ch)
                                    }
                                }
                                appendPart(assembled)
                            } else {
                                walk(child)
                            }
                        }
                        return
                    }
                }
            }

            if node.role == "AXButton" {
                let ident = node.identifier ?? ""
                let best = cleanExtractedText(node.longestText ?? "")
                let lowBest = best.lowercased()
                if best.isEmpty || pureUIButtonLabels.contains(lowBest) { return }
                if ident == "code-widget" || ident.hasPrefix("copy-button-") {
                    appendPart(best)
                    return
                }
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
