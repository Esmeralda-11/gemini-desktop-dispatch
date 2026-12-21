import Foundation
import GDDCore

extension GeminiSelectors {
    // MARK: - Turn Interruption Probes, Failed-Turn Diagnostics & Single Tiered Approval Lexicon

    private enum ApprovalControlTier {
        case permanent
        case singleAction
        case browserHandoff
    }

    private static let tableCopyLabels: Set<String> = ["copy table", "复制表格"]
    private static let responseCopyLabels: Set<String> = ["copy response", "复制回答"]
    private static let explicitRetryButtonLabels: Set<String> = [
        "retry", "try again", "重试", "再试一次", "请重试",
    ]
    private static let stopGeneratingLabels: Set<String> = [
        "stop", "stop generating", "stop response", "cancel generating", "停止", "停止生成", "取消生成",
    ]
    private static let pureErrorIconLabels: Set<String> = [
        "warning", "error", "警告", "错误", "info", "信息", "alert", "⚠", "⚠️", "!",
        "exclamationmark.triangle", "exclamationmark.triangle.fill", "exclamationmark.circle",
        "exclamationmark.circle.fill",
    ]
    private static let blockedFailureTokens: Set<String> =
        pureErrorIconLabels.union(pureUIButtonLabels).union(explicitRetryButtonLabels)
        .union(ignoredThinkingStepLabels).union(taskChromeLabels)
    private static let approvalTextRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXHeading"]
    private static let modalWindowChromeSubroles: Set<String> = [
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton",
    ]

    // Tier 1: Permanent grant buttons (never auto-matched when a single-use approval is requested).
    private static let permanentApprovalLabels: Set<String> = [
        "always allow", "始终允许", "始终允许此操作", "始终允许此工具",
    ]
    // Tier 2: Single-use confirmation & account-connection buttons (unified across tool & Connected App cards).
    private static let singleActionApprovalLabels: Set<String> = [
        "allow", "allow once", "approve", "continue", "run",
        "connect", "connect account", "link account", "authorize", "grant access",
        "confirm", "submit", "upload", "send", "delete",
        "允许", "允许一次", "允许此操作", "允许此工具", "批准", "继续", "运行",
        "关联", "关联账号", "连接", "连接账号", "授权",
        "确认", "提交", "上传", "发送", "发送邮件", "确认发送", "删除", "确认删除",
    ]
    private static let shortTwoWordApprovalVerbs: Set<String> = [
        "run", "continue", "confirm", "submit", "upload", "send", "delete",
    ]
    private static let threeWordApprovalVerbs: Set<String> = [
        "allow", "approve", "connect", "authorize", "link", "grant",
    ]
    private static let chineseConnectPrefixes: [String] = ["关联", "连接", "授权"]
    private static let sidebarDeleteModalTextCues: [String] = [
        "delete chat", "delete this chat", "delete conversation", "delete this conversation",
        "删除对话", "删除此对话", "删除此聊天", "删除聊天",
        "刪除對話", "刪除此對話", "刪除此聊天", "刪除聊天",
    ]
    private static let sidebarDeleteModalExplicitButtons: Set<String> = [
        "delete chat", "delete conversation",
        "删除对话", "删除聊天", "刪除對話", "刪除聊天",
    ]
    private static let sidebarDeleteModalCancelLabels: Set<String> = ["cancel", "取消"]
    private static let sidebarDeleteModalConfirmLabels: Set<String> = [
        "delete", "delete chat", "delete conversation",
        "删除", "确认删除", "删除对话", "删除聊天",
        "刪除", "確認刪除", "刪除對話", "刪除聊天",
    ]
    private static let browserHandoffContextCues: [String] = [
        "open this chat in your browser", "only supported on the web",
        "aren’t available in the app", "aren't available in the app",
        "open in browser", "open in your browser",
        "在浏览器中打开", "仅支持网页", "暂不支持", "在应用内不可用", "前往网页版",
    ]
    private static let inlineConsentContextCues: [String] =
        browserHandoffContextCues + [
            "connect to", "connect your", "link your", "link account", "authorize",
            "please confirm", "confirm before", "confirm that", "requires confirmation",
            "allow gemini to", "grant permission",
            "关联到", "关联你的", "关联账号", "授权",
            "请确认", "需要确认", "需要你的确认", "确认执行", "确认发送", "确认上传", "确认提交", "确认删除",
            "允许 gemini",
        ]

    public static func isStopGeneratingButton(_ node: AXNode) -> Bool {
        guard node.enabled != false else { return false }
        if node.identifier == "stop_button" { return true }
        let label = stripShortcutSuffix(node.primaryLabel ?? "").trimmingCharacters(
            in: .whitespacesAndNewlines)
        return node.role == "AXButton" && stopGeneratingLabels.contains(label.lowercased())
    }

    public static func findStopButton(in rightPane: AXNode) -> AXNode? {
        rightPane.firstDescendant(where: isStopGeneratingButton)
    }

    internal static func isResponseCopyButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" else { return false }
        let titleLow = (node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let descLow = (node.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if tableCopyLabels.contains(titleLow) || tableCopyLabels.contains(descLow) { return false }
        return node.identifier == "copy-button" || responseCopyLabels.contains(titleLow)
            || responseCopyLabels.contains(descLow)
    }

    public static func hasResponseCopyButton(in rows: [AXNode]) -> Bool {
        rows.contains { $0.firstDescendant(where: isResponseCopyButton) != nil }
    }

    internal static func isActionBarGroup(_ node: AXNode) -> Bool {
        guard node.role == "AXGroup", node.subrole != "AXHostingView",
            (node.primaryLabel ?? "").count < 40,
            node.firstDescendant(where: { textContentRoles.contains($0.role) || isCodeWidgetButton($0) })
                == nil
        else { return false }
        return node.firstDescendant { child in
            if isResponseCopyButton(child) { return true }
            guard child.role == "AXButton",
                !tableCopyLabels.contains(buttonCandidateLabel(child).lowercased())
            else {
                return false
            }
            return (child.identifier ?? "").hasPrefix("thumb-up-")
                || (child.identifier ?? "").hasPrefix("thumb-down-")
        } != nil
    }

    // MARK: - Quick Interruption Probe & Failed-Turn Extraction

    public static func quickTurnProbe(
        in shallowSnap: AXNode, expectedPromptPrefix: String? = nil
    ) -> QuickTurnProbeResult {
        guard findStopButton(in: shallowSnap) != nil else { return .needsFullRead }
        let rows = collectMessageRows(from: shallowSnap)
        if !rows.isEmpty {
            let active = sliceTrailingAssistantRows(
                from: rows, expectedPromptPrefix: expectedPromptPrefix
            ).filter {
                !isDisclaimerOrEmptyRow($0)
            }
            if !active.isEmpty,
                active.contains(where: {
                    $0.firstDescendant { $0.identifier == "chat.failedTurnErrorView" } != nil
                })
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
            if node.role == "AXButton", node.enabled != false,
                node.identifier != "tab_stop_model_selector",
                !isStopGeneratingButton(node), !isComposerControlNode(node)
            {
                let stripped = stripShortcutSuffix(buttonCandidateLabel(node))
                if stripped.lowercased() != attachedFolderLower && matchesApprovalLabel(stripped) {
                    return true
                }
                if checkCopyButton && isResponseCopyButton(node) { return true }
            }
            return (node.role == "AXStaticText" || node.role == "AXHeading")
                && (node.primaryLabel.map(isWaitingForInputText) ?? false)
        } != nil
    }

    public static func extractFailedTurnReason(
        from errNode: AXNode, inRow row: AXNode? = nil, siblingRows: [AXNode] = [],
        stageContext: String? = nil
    ) -> String {
        func cleanCandidate(_ raw: String) -> String? {
            let cleaned = cleanObjectText(raw)
            guard !cleaned.isEmpty, !FailureReasonSanitizer.isVagueOrIconOnly(cleaned) else { return nil }
            let low = cleaned.lowercased()
            let strippedLow = stripShortcutSuffix(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return
                (!blockedFailureTokens.contains(low) && !blockedFailureTokens.contains(strippedLow)
                && !hasDisclaimer(low)) ? cleaned : nil
        }

        func collectNodeLabels(
            _ node: AXNode, into primary: inout [String], helpInto helpTexts: inout [String]
        ) {
            for cand in [node.value, node.description, node.title].compactMap({ $0 }).compactMap(
                cleanCandidate)
            {
                appendUnique(cand, to: &primary)
            }
            if let help = node.help.flatMap(cleanCandidate) { appendUnique(help, to: &helpTexts) }
        }

        func collectTexts(from rootNode: AXNode, skipping skippedSubtree: AXNode? = nil) -> [String] {
            var explicitTexts: [String] = []
            var fallbackLabels: [String] = []
            var helpTexts: [String] = []
            func walk(_ node: AXNode) {
                if node == skippedSubtree || node.role == "AXButton" || node.role == "AXImage"
                    || isActionBarGroup(node)
                    || isThinkingOrTaskStepNode(node)
                {
                    return
                }
                if textContentRoles.contains(node.role) {
                    collectNodeLabels(node, into: &explicitTexts, helpInto: &helpTexts)
                    return
                }
                let before = explicitTexts.count
                for child in node.children ?? [] { walk(child) }
                if explicitTexts.count == before {
                    collectNodeLabels(node, into: &fallbackLabels, helpInto: &helpTexts)
                }
            }
            walk(rootNode)
            return !explicitTexts.isEmpty
                ? explicitTexts : (!fallbackLabels.isEmpty ? fallbackLabels : helpTexts)
        }

        let siblingLines = siblingRows.filter { $0 != row }.reduce(into: [String]()) { acc, sib in
            for line in collectTexts(from: sib, skipping: errNode) { appendUnique(line, to: &acc) }
        }
        if let hit = [
            collectTexts(from: errNode), row.map { collectTexts(from: $0, skipping: errNode) } ?? [],
            siblingLines,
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
        return "Gemini.app failed turn error view has no readable message "
            + "(桌面端错误视图无可读文案; id=\(ident), role=\(role), row_role=\(rowRole), "
            + "children=\(childSummary), retry_button=\(retryPresent)\(stagePart))."
    }

    public static func hasRetryButton(in rows: [AXNode]) -> Bool {
        let hasCompletedCopy = hasResponseCopyButton(in: rows)
        func check(_ node: AXNode, insideErrorView: Bool) -> Bool {
            if isActionBarGroup(node) { return false }
            let nowInErr = insideErrorView || node.identifier == "chat.failedTurnErrorView"
            if node.role == "AXButton", node.enabled != false {
                if (node.identifier ?? "").lowercased().contains("retry") { return true }
                for raw in [node.title, node.description].compactMap({ $0 }) {
                    let stripped = stripShortcutSuffix(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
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

    // MARK: - Unified Approval Classifier & Inline / Modal Card Scanners

    private static func isWaitingForInputText(_ text: String) -> Bool {
        text.lowercased().contains("waiting for input") || text.contains("正在等待输入")
    }

    private static func isInlineApprovalCandidateControl(_ node: AXNode) -> Bool {
        (node.role == "AXButton" || node.role == "AXLink") && node.enabled != false
            && node.identifier != "tab_stop_model_selector" && !isActionBarGroup(node)
            && !isComposerControlNode(node)
            && !isResponseCopyButton(node) && !isCodeWidgetButton(node) && !isRichImageCard(node)
    }

    private static func collectApprovalPromptTexts(
        in container: AXNode, includeContainerTitle: Bool = false
    ) -> [String] {
        var texts: [String] = []
        if includeContainerTitle,
            let title = container.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
        {
            appendUnique(title, to: &texts)
        }
        for textNode in container.descendants(where: { approvalTextRoles.contains($0.role) }) {
            if let candidate = textNode.primaryLabel, !candidate.isEmpty {
                appendUnique(candidate, to: &texts)
            }
        }
        return texts
    }

    private static func classifyApprovalLabel(_ rawLabel: String, role: String = "AXButton")
        -> ApprovalControlTier?
    {
        let stripped = stripShortcutSuffix(rawLabel).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = stripped.lowercased()
        guard !lower.isEmpty else { return nil }
        // Tier 3: External browser handoff (valid on both AXButton and AXLink).
        if Security.isExternalBrowserHandoffButton(lower) { return .browserHandoff }
        guard role == "AXButton" else { return nil }
        if permanentApprovalLabels.contains(lower) { return .permanent }
        if singleActionApprovalLabels.contains(lower) { return .singleAction }
        guard stripped.count <= 28 else { return nil }
        let words = lower.split(whereSeparator: \.isWhitespace)
        if lower.hasPrefix("always allow ") && words.count <= 3 { return .permanent }
        if let verb = words.first.map(String.init) {
            if words.count == 2 && shortTwoWordApprovalVerbs.contains(verb) { return .singleAction }
            if words.count <= 3 && threeWordApprovalVerbs.contains(verb) && !lower.contains(" to ") {
                return .singleAction
            }
        }
        if stripped.count <= 14, !mentionSectionConnectedAppsLabels.contains(lower), lower != "关联应用",
            !lower.contains("中"), chineseConnectPrefixes.contains(where: { lower.hasPrefix($0) })
        {
            return .singleAction
        }
        return nil
    }

    public static func matchesApprovalLabel(_ rawLabel: String) -> Bool {
        classifyApprovalLabel(rawLabel) != nil
    }

    private static func extractModalTextsAndButtons(_ modal: AXNode) -> (
        texts: [String], buttons: [String]
    ) {
        let modalTexts = collectApprovalPromptTexts(in: modal, includeContainerTitle: true)
        var modalButtons: [String] = []
        for btn in modal.descendants(where: {
            ($0.role == "AXButton" || $0.role == "AXLink") && $0.enabled != false
                && !modalWindowChromeSubroles.contains($0.subrole ?? "")
        }) {
            appendUnique(stripShortcutSuffix(buttonCandidateLabel(btn)), to: &modalButtons)
        }
        return (modalTexts, modalButtons)
    }

    public static func isSidebarDeleteConfirmationModal(_ modal: AXNode) -> Bool {
        let extracted = extractModalTextsAndButtons(modal)
        return isSidebarDeleteConfirmationModal(texts: extracted.texts, buttons: extracted.buttons)
    }

    internal static func isSidebarDeleteConfirmationModal(texts: [String], buttons: [String]) -> Bool {
        let trimmedTexts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter {
            !$0.isEmpty
        }
        let combinedLower = trimmedTexts.joined(separator: "\n").lowercased()
        if sidebarDeleteModalTextCues.contains(where: { combinedLower.contains($0) }) {
            return true
        }
        let normalizedButtons = Set(
            buttons.map {
                stripShortcutSuffix($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            .filter { !$0.isEmpty }
        )
        guard !normalizedButtons.isEmpty else { return false }
        if !normalizedButtons.isDisjoint(with: sidebarDeleteModalExplicitButtons) {
            return true
        }
        // Only infer a sidebar delete modal from generic [Cancel, Delete] buttons when the sheet has no body text;
        // non-empty modals without chat-deletion cues may be real business/Connected App delete confirmations.
        guard trimmedTexts.isEmpty else { return false }
        let allowedUnion = sidebarDeleteModalCancelLabels.union(sidebarDeleteModalConfirmLabels)
        return !normalizedButtons.isDisjoint(with: sidebarDeleteModalCancelLabels)
            && !normalizedButtons.isDisjoint(with: sidebarDeleteModalConfirmLabels)
            && normalizedButtons.isSubset(of: allowedUnion)
    }

    /// Extracts human-readable prompt text and enabled action buttons from open modal containers
    /// (`AXSheet` / `AXDialog`) so mid-turn Connected App OAuth/write confirmations hard-stop,
    /// while explicitly ignoring sidebar conversation delete confirmation dialogs.
    public static func extractModalApprovalInfo(from modals: [AXNode]) -> (
        prompt: String, buttons: [String]
    )? {
        guard !modals.isEmpty else { return nil }
        var promptParts: [String] = []
        var buttons: [String] = []
        for modal in modals {
            let (modalTexts, modalButtons) = extractModalTextsAndButtons(modal)
            if isSidebarDeleteConfirmationModal(texts: modalTexts, buttons: modalButtons) {
                continue
            }
            for line in modalTexts {
                appendUnique(line, to: &promptParts)
            }
            for label in modalButtons {
                appendUnique(label, to: &buttons)
            }
        }
        guard !buttons.isEmpty || !promptParts.isEmpty else { return nil }
        let prompt =
            promptParts.isEmpty
            ? "Gemini.app opened a modal dialog requiring human approval."
            : promptParts.joined(separator: "\n")
        return (prompt, buttons)
    }

    private static func isNonApprovalContentSubtree(_ node: AXNode) -> Bool {
        node.role == "AXTable" || isActionBarGroup(node) || isCodeWidgetButton(node)
            || isThinkingOrTaskStepNode(node)
    }

    private static func scanInlineApprovalContainer(_ container: AXNode) -> (
        buttons: [String], texts: [String], allBrowserHandoff: Bool
    ) {
        var buttons: [String] = []
        var texts: [String] = []
        var allBrowserHandoff = true
        func walk(_ node: AXNode) {
            if isNonApprovalContentSubtree(node) { return }
            if isInlineApprovalCandidateControl(node) {
                let stripped = stripShortcutSuffix(buttonCandidateLabel(node))
                if let tier = classifyApprovalLabel(stripped, role: node.role) {
                    appendUnique(stripped, to: &buttons)
                    if tier != .browserHandoff { allBrowserHandoff = false }
                }
            }
            if approvalTextRoles.contains(node.role), let candidate = node.primaryLabel,
                !candidate.isEmpty
            {
                appendUnique(candidate, to: &texts)
            }
            for child in node.children ?? [] {
                walk(child)
            }
        }
        walk(container)
        return (buttons, texts, !buttons.isEmpty && allBrowserHandoff)
    }

    /// Unified inline interactive approval & Connected App consent/browser-handoff card scanner.
    /// When `requireCompactConsentContext` is `true` (e.g. a trailing `Copy response` bar is already mounted),
    /// isolates the deepest compact card (`<= 500`/`600` chars) with explicit authorization/confirmation cues
    /// so long completed Markdown replies never false-trigger `.needsApproval`.
    public static func findApprovalInfo(
        in rows: [AXNode], requireCompactConsentContext: Bool = false
    ) -> (prompt: String, buttons: [String])? {
        if requireCompactConsentContext {
            func findCompactCard(in node: AXNode) -> (prompt: String, buttons: [String])? {
                for child in node.children ?? [] where child.role == "AXGroup" && !isActionBarGroup(child) {
                    if let nested = findCompactCard(in: child) { return nested }
                }
                let card = scanInlineApprovalContainer(node)
                guard !card.buttons.isEmpty else { return nil }
                let combined = card.texts.joined(separator: "\n")
                guard combined.count <= (card.allBrowserHandoff ? 600 : 500) else { return nil }
                let cues = card.allBrowserHandoff ? browserHandoffContextCues : inlineConsentContextCues
                guard cues.contains(where: { combined.lowercased().contains($0) }) else { return nil }
                return (
                    combined.isEmpty
                        ? "Connected App requires human authorization or browser action." : combined,
                    card.buttons
                )
            }
            for row in rows {
                if let hit = findCompactCard(in: row) { return hit }
            }
            return nil
        }
        var buttons: [String] = []
        var promptParts: [String] = []
        for row in rows {
            let scanned = scanInlineApprovalContainer(row)
            for btn in scanned.buttons { appendUnique(btn, to: &buttons) }
            for line in scanned.texts { appendUnique(line, to: &promptParts) }
        }
        guard !buttons.isEmpty || promptParts.contains(where: isWaitingForInputText) else { return nil }
        return (
            promptParts.isEmpty ? "Gemini is waiting for approval." : promptParts.joined(separator: "\n"),
            buttons
        )
    }

    public static func matchesExactApprovalButton(candidateLabel: String, requestedLabel: String)
        -> Bool
    {
        let candidate = stripShortcutSuffix(candidateLabel).trimmingCharacters(
            in: .whitespacesAndNewlines
        ).lowercased()
        let target = stripShortcutSuffix(requestedLabel).trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return !candidate.isEmpty && !target.isEmpty
            && (!permanentApprovalLabels.contains(candidate) || candidate == target)
            && candidate == target
    }
}
