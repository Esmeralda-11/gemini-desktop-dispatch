import Foundation
import GDDCore

/// Section classification inside Gemini.app's `@` mention autocomplete popover (`borderlessPopoverWindow`).
public enum MentionPopoverSection: String, Sendable, Equatable {
    case desktop, skills, connectedApps, unknown
}

/// Parsed option inside Gemini.app's `@` mention autocomplete popover.
public struct MentionPopoverOption: Sendable, Equatable {
    public let name, rawDescription: String
    public let section: MentionPopoverSection
    public let requiresConnection, selected: Bool

    public init(
        name: String, section: MentionPopoverSection, rawDescription: String,
        requiresConnection: Bool = false, selected: Bool = false
    ) {
        (self.name, self.section, self.rawDescription, self.requiresConnection, self.selected) =
            (name, section, rawDescription, requiresConnection, selected)
    }
}

/// Parsed snapshot of Gemini.app's `@` mention autocomplete popover.
public struct MentionPopoverParseResult: Sendable, Equatable {
    public let options: [MentionPopoverOption]
    public let unsupportedInCurrentModeMessage: String?

    public init(options: [MentionPopoverOption] = [], unsupportedInCurrentModeMessage: String? = nil) {
        (self.options, self.unsupportedInCurrentModeMessage) = (options, unsupportedInCurrentModeMessage)
    }
}

extension GeminiSelectors {
    // MARK: - Composer Input, Task Folder Chip & Image-Gen Toolbar Selectors

    internal static let composerPreferredNames: [String] = [
        "问问 gemini", "ask gemini", "分配任务", "assign a task", "接下来做什么？", "what's next?",
        "向 gemini 输入提示", "为 gemini 输入提示",
    ]
    private static let attachedChipExcludedLabels: Set<String> = [
        "移除", "remove", "共享屏幕", "share screen", "文件夹", "folder", "folders", "附加", "attach",
    ]
    private static let explicitToolsMenuLabels: Set<String> = [
        "tools", "tool", "more tools", "工具", "更多工具",
    ]
    private static let fallbackAttachToolsMenuLabels: Set<String> = [
        "add", "attach", "添加", "附加",
    ]
    private static let generateImageLabels: Set<String> = [
        "generate image", "create image", "image generation", "imagen",
        "生成图片", "生成图像", "创建图片", "创建图像", "生成圖片", "生成圖像",
    ]
    private static let aspectRatioLabels: Set<String> = [
        "aspect ratio", "image ratio", "宽高比", "图片宽高比", "纵横比", "图片比例", "画面比例", "長寬比",
    ]
    private static let pasteMenuLabels: Set<String> = ["paste", "粘贴", "貼上"]
    private static let chipRemoveOrSelectedMarkers: [String] = [
        "取消", "移除", "关闭", "已选", "remove", "cancel", "deselect", "clear", "close", "selected",
    ]
    private static let uploadingKeywords: [String] = [
        "uploading", "processing image", "正在上传", "上传中", "正在处理", "處理中",
    ]
    private static let strictAttachmentUploadKeywords: [String] = [
        "uploading", "processing image", "正在上传", "上传中", "attachment", "附件",
    ]
    private static let attachmentImageExtensions: [String] = [
        ".png", ".jpg", ".jpeg", ".heic", ".heif", ".tiff", ".tif", ".gif", ".bmp", ".webp",
    ]
    private static let attachmentSkipRoles: Set<String> = [
        "AXRow", "AXOutline", "AXMenuBar", "AXMenuBarItem", "AXScrollBar",
    ]
    private static let attachmentUploadSkipRoles: Set<String> = [
        "AXRow", "AXOutline", "AXMenuBar", "AXMenuBarItem", "AXScrollBar",
        "AXToolbar", "AXMenu", "AXSheet", "AXPopover",
    ]
    private static let composerControlIDs: Set<String> = [
        "send_button", "mic_button", "tab_stop_model_selector", "chat-input-mode-toggle",
        "chat-input-mode-ask", "chat-input-mode-assign",
    ]
    private static let knownAspectRatioRegex = try? NSRegularExpression(
        pattern: "(?<!\\d)(16:9|9:16|21:9|1:1|4:3|3:4|3:2|2:3|4:5|5:4)(?!\\d)")

    public static func findComposerInput(in rightPane: AXNode) -> AXNode? {
        let inputs = rightPane.descendants { $0.role == "AXTextArea" || $0.role == "AXTextField" }
        return inputs.first { node in
            let label = (node.description ?? node.title ?? node.value ?? "").lowercased()
            return composerPreferredNames.contains { label.contains($0) }
        } ?? inputs.first
    }

    public static func hasUnsentComposerDraft(_ composerNode: AXNode) -> Bool {
        let rawValue = composerNode.value ?? ""
        if rawValue.contains("\u{FFFC}") { return true }
        let raw = cleanObjectText(rawValue)
        guard !raw.isEmpty, !composerPreferredNames.contains(raw.lowercased()) else { return false }
        if let desc = composerNode.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty,
            desc.caseInsensitiveCompare(raw) == .orderedSame,
            composerPreferredNames.contains(where: { desc.lowercased().contains($0) })
        {
            return false
        }
        return true
    }

    internal static func attachedFolderChipName(in buttons: [AXNode]) -> String? {
        for (idx, btn) in buttons.enumerated() where idx + 1 < buttons.count && !isAttachmentChipNode(btn) {
            let label = (btn.primaryLabel ?? "").lowercased()
            guard label == "移除" || label == "remove" else { continue }
            let nextBtn = buttons[idx + 1]
            if isComposerControlNode(nextBtn) || isAttachmentChipNode(nextBtn) { continue }
            let nextLabel = (nextBtn.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !nextLabel.isEmpty && !attachedChipExcludedLabels.contains(nextLabel.lowercased())
                && !attachedChipExcludedLabels.contains(normalizeControlLabel(nextLabel))
            {
                return nextLabel
            }
        }
        return nil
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

    public static func matchFolderMenuItem(_ node: AXNode, normalizedTargetPath: String) -> Bool {
        guard node.role == "AXMenuItem", node.identifier != "performAction", node.enabled != false else { return false }
        let val = (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (val.hasPrefix("/") || val.hasPrefix("~")) && BookmarkReader.normalizePath(val) == normalizedTargetPath
    }

    private static func isEligibleToolbarMenuControl(_ node: AXNode) -> Bool {
        guard ["AXButton", "AXMenuButton", "AXPopUpButton"].contains(node.role),
            node.enabled != false
        else { return false }
        let ident = (node.identifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !ident.hasPrefix("sidebar.") && !ident.contains("conversation")
            && !ident.contains("notebook")
    }

    /// Tier-1 explicit Tools menu button matcher (`"工具"`, `"Tools"`, `"添加文件和工具"`, `"Add files and tools"`).
    public static func isExplicitToolsMenuButton(_ node: AXNode) -> Bool {
        guard isEligibleToolbarMenuControl(node) else { return false }
        if let ident = node.identifier?.lowercased(),
            ident.contains("tools") || ident.contains("tool_picker")
        {
            return true
        }
        let candidates = node.textCandidates + [node.help].compactMap { $0 }
        return candidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return explicitToolsMenuLabels.contains(norm)
                || norm.hasPrefix("添加文件和工具")
                || norm.hasPrefix("add files and tools")
        }
    }

    /// Tier-2 fallback Attach/Add button matcher (`"添加"`, `"add"`, `"附加"`, `"attach"`).
    public static func isFallbackAttachToolsMenuButton(_ node: AXNode) -> Bool {
        guard isEligibleToolbarMenuControl(node) else { return false }
        if let ident = node.identifier?.lowercased(), ident.contains("attach") {
            return true
        }
        return node.textCandidates.contains { cand in
            fallbackAttachToolsMenuLabels.contains(normalizeControlLabel(cand))
        }
    }

    public static func isToolsMenuButton(_ node: AXNode) -> Bool {
        isExplicitToolsMenuButton(node) || isFallbackAttachToolsMenuButton(node)
    }

    public static func findPreferredToolsMenuButton(in root: AXNode) -> AXNode? {
        let scope = findComposerToolbarScope(in: root)
        return firstPrunedDescendant(
            in: scope, skipRoles: attachmentSkipRoles, where: isExplicitToolsMenuButton)
            ?? firstPrunedDescendant(
                in: scope, skipRoles: attachmentSkipRoles, where: isFallbackAttachToolsMenuButton)
    }

    public static func isGenerateImageMenuItem(_ node: AXNode) -> Bool {
        guard ["AXMenuItem", "AXButton", "AXCheckBox"].contains(node.role), node.enabled != false else {
            return false
        }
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

    public static func isGenerateImageActiveChip(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXCheckBox", !(node.identifier?.hasPrefix("sidebar.") ?? false)
        else { return false }
        if let ident = node.identifier?.lowercased(),
            ident.contains("image_gen") || ident.contains("generate_image") || ident.contains("imagen_chip")
        {
            return true
        }
        let allTexts = (node.textCandidates + [node.help].compactMap { $0 })
        let matchesLabel = allTexts.contains { cand in
            let norm = normalizeControlLabel(cand)
            return generateImageLabels.contains { norm == $0 || norm.contains($0) }
        }
        guard matchesLabel else { return false }
        if node.selected == true { return true }
        if node.role == "AXCheckBox" {
            return ["1", "true", "on"].contains(
                (node.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        return allTexts.contains { cand in
            let lower = cand.lowercased()
            return chipRemoveOrSelectedMarkers.contains { lower.contains($0) }
        }
    }

    private static func hasImageToolbarControl(in node: AXNode) -> Bool {
        node.firstDescendant {
            isToolsMenuButton($0) || isGenerateImageActiveChip($0)
                || isRemoveImageToolButton($0) || isAspectRatioButton($0)
        } != nil
    }

    public static func findComposerToolbarScope(in root: AXNode) -> AXNode {
        func findTightest(_ node: AXNode) -> AXNode? {
            guard node.firstDescendant(where: { $0.role == "AXTextArea" || $0.role == "AXTextField" }) != nil
            else {
                return nil
            }
            for child in node.children ?? [] {
                if let deeper = findTightest(child) {
                    if hasImageToolbarControl(in: deeper) { return deeper }
                    return hasImageToolbarControl(in: node) ? node : deeper
                }
            }
            return node
        }
        return findTightest(root) ?? root
    }

    private static func isRemoveImageToolLabel(_ node: AXNode) -> Bool {
        guard node.role == "AXButton" || node.role == "AXCheckBox" else { return false }
        let allTexts = node.textCandidates + [node.help].compactMap { $0 }
        return allTexts.contains { cand in
            let norm = normalizeControlLabel(cand)
            return norm.hasPrefix("移除工具") || norm.hasPrefix("remove tool")
                || norm.contains("移除生成图片") || norm.contains("remove create image")
                || norm.contains("remove generate image")
        }
    }

    public static func isRemoveImageToolButton(_ node: AXNode) -> Bool {
        (node.role == "AXButton" || node.role == "AXCheckBox") && node.enabled != false
            && (isGenerateImageActiveChip(node) || isRemoveImageToolLabel(node))
    }

    public static func isImageGenComposerInput(_ node: AXNode) -> Bool {
        guard (node.role == "AXTextArea" || node.role == "AXTextField"),
            node.identifier != "code-widget"
        else { return false }
        let placeholders = [node.description, node.title, node.help].compactMap { $0 }
        return placeholders.contains { cand in
            let low = cand.lowercased()
            return low.contains("创作的图片") || low.contains("要生成的图片")
                || low.contains("想要生成的图片") || low.contains("描述图片")
                || low.contains("describe the image") || low.contains("describe an image")
                || low.contains("describe your image") || low.contains("image you want to create")
                || low.contains("create an image")
        }
    }

    private static func isImageToolChipLabel(_ node: AXNode) -> Bool {
        guard ["AXStaticText", "AXButton", "AXGroup"].contains(node.role) else { return false }
        let help = (node.help ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["图片", "图像", "圖片", "圖像", "image", "create image", "generate image"].contains(help) {
            return true
        }
        return node.textCandidates.contains {
            ["图片", "图像", "圖片", "圖像", "image", "生成图片", "create image", "generate image"]
                .contains(normalizeControlLabel($0))
        }
    }

    public static func hasActiveGenerateImageChip(in root: AXNode) -> Bool {
        let scope = findComposerToolbarScope(in: root)
        if firstPrunedDescendant(
            in: scope, skipRoles: attachmentSkipRoles,
            where: { isGenerateImageActiveChip($0) || isAspectRatioButton($0) || isImageGenComposerInput($0) })
            != nil
        {
            return true
        }
        return firstPrunedDescendant(in: scope, skipRoles: attachmentSkipRoles, where: isRemoveImageToolButton) != nil
            && firstPrunedDescendant(in: scope, skipRoles: attachmentSkipRoles, where: isImageToolChipLabel) != nil
    }

    public static func normalizeAspectRatio(_ raw: String) -> String? {
        let normalized = raw.replacingOccurrences(of: "：", with: ":")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
            let match = knownAspectRatioRegex?.firstMatch(
                in: normalized, range: NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)),
            let range = Range(match.range(at: 1), in: normalized)
        else { return nil }
        return String(normalized[range])
    }

    /// Extracts and normalizes the currently applied aspect ratio from an aspect-ratio button subtree
    /// in strict precedence: `[value, title]` -> depth `<= 3` child `AXStaticText` -> `[help, description]`.
    public static func extractAppliedAspectRatio(from buttonNode: AXNode) -> String? {
        for direct in [buttonNode.value, buttonNode.title].compactMap({ $0 }) {
            if let ratio = normalizeAspectRatio(direct) { return ratio }
        }
        func scanChildStaticText(_ node: AXNode, depth: Int) -> String? {
            guard depth <= 3 else { return nil }
            for child in node.children ?? [] {
                if child.role == "AXStaticText" {
                    for cand in [child.value, child.title, child.description].compactMap({ $0 }) {
                        if let ratio = normalizeAspectRatio(cand) { return ratio }
                    }
                }
                if let deeper = scanChildStaticText(child, depth: depth + 1) {
                    return deeper
                }
            }
            return nil
        }
        if let childRatio = scanChildStaticText(buttonNode, depth: 1) {
            return childRatio
        }
        for fallback in [buttonNode.help, buttonNode.description].compactMap({ $0 }) {
            if let ratio = normalizeAspectRatio(fallback) { return ratio }
        }
        return nil
    }

    public static func hasSelectedMenuItemMarkChar(_ rawMarkChar: String?) -> Bool {
        guard let trimmed = rawMarkChar?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return false }
        return trimmed != "-" && trimmed != "—"
    }

    private static func isCompactAspectRatioLabel(_ raw: String) -> Bool {
        let norm = normalizeControlLabel(raw)
        guard norm.count <= 16, let ratio = normalizeAspectRatio(norm) else { return false }
        let cleaned = norm.replacingOccurrences(of: ratio, with: "")
            .replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
            .replacingOccurrences(of: "（", with: "").replacingOccurrences(of: "）", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty
            || ["方形", "square", "横向", "纵向", "landscape", "portrait", "宽屏", "竖屏"].contains(cleaned)
    }

    public static func isAspectRatioButton(_ node: AXNode) -> Bool {
        guard isEligibleToolbarMenuControl(node) else { return false }
        if let ident = node.identifier?.lowercased(), ident.contains("aspect") || ident.contains("ratio") {
            return true
        }
        return node.textCandidates.contains { cand in
            let norm = normalizeControlLabel(cand)
            return aspectRatioLabels.contains { norm == $0 || norm.contains($0) }
                || isCompactAspectRatioLabel(cand)
        }
    }

    public static func matchesAspectRatioOption(_ node: AXNode, targetRatio: String) -> Bool {
        guard ["AXMenuItem", "AXButton", "AXRadioButton"].contains(node.role), node.enabled != false,
            let canonicalTarget = normalizeAspectRatio(targetRatio)
        else { return false }
        return node.textCandidates.contains { normalizeAspectRatio($0) == canonicalTarget }
    }

    public static func isPasteMenuItem(_ node: AXNode) -> Bool {
        (node.role == "AXMenuItem" || node.role == "AXButton") && node.enabled != false
            && node.textCandidates.contains { pasteMenuLabels.contains(normalizeControlLabel($0)) }
    }

    // MARK: - Single-Pass Composer Attachment Count & Upload Spinner Scan

    private static func hasAttachmentImageExtension(_ raw: String?) -> Bool {
        guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !low.isEmpty else {
            return false
        }
        return attachmentImageExtensions.contains { low.hasSuffix($0) }
    }

    internal static func isPreviewAttachmentButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton", !isRemoveImageToolLabel(node), !isGenerateImageActiveChip(node) else {
            return false
        }
        let norm = normalizeControlLabel(node.primaryLabel ?? "")
        return norm.contains("preview attachment") || norm.contains("预览附件") || norm.contains("預覽附件")
            || hasAttachmentImageExtension(node.help)
    }

    private static let removeAttachmentActionLabels: Set<String> = [
        "移除附件", "删除附件", "移除图片", "移除圖片",
        "remove attachment", "delete attachment", "remove image",
        "移除", "remove",
    ]

    /// Matches SwiftUI custom accessibility actions such as
    /// `"Name:移除附件\nTarget:0x0\nSelector:(null)"` or `"Remove attachment"` on attachment preview chips.
    public static func matchingRemoveAttachmentActionName(in actionNames: [String]) -> String? {
        actionNames.first { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("AX") else { return false }
            let firstLine =
                trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? trimmed
            let label = firstLine.hasPrefix("Name:") ? String(firstLine.dropFirst(5)) : firstLine
            return removeAttachmentActionLabels.contains(normalizeControlLabel(label))
        }
    }

    internal static func isRemoveAttachmentButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton", !isRemoveImageToolLabel(node), !isGenerateImageActiveChip(node) else {
            return false
        }
        let norm = normalizeControlLabel(node.primaryLabel ?? "")
        let ident = (node.identifier ?? "").lowercased()
        return norm == "remove" || norm == "移除" || norm.hasPrefix("remove ") || norm.hasPrefix("移除")
            || ident.contains("remove_attachment") || ident.contains("attachment_remove")
    }

    private static func isAttachmentChipNode(_ node: AXNode) -> Bool {
        if node.role == "AXButton" {
            if isPreviewAttachmentButton(node) { return true }
            let ident = (node.identifier ?? "").lowercased()
            return !isRemoveImageToolLabel(node) && !isGenerateImageActiveChip(node)
                && (ident.contains("remove_attachment") || ident.contains("attachment_remove"))
        }
        guard node.role == "AXImage" else { return false }
        let ident = (node.identifier ?? "").lowercased()
        let desc = (node.description ?? node.title ?? "").lowercased()
        return ident.contains("attachment") || ident.contains("thumbnail")
            || desc.contains("attachment") || desc.contains("image") || desc.contains("图片") || desc.contains("附件")
    }

    internal static func isComposerControlNode(_ node: AXNode) -> Bool {
        if node.role == "AXTextArea" || node.role == "AXTextField" { return true }
        if let ident = node.identifier, composerControlIDs.contains(ident) { return true }
        if node.role == "AXButton",
            node.textCandidates.contains(where: { cand in
                (cand.contains("⌘↩") || cand.lowercased().contains("⌘return"))
                    && ["send", "submit", "提交", "发送"].contains(normalizeControlLabel(cand))
            })
        {
            return true
        }
        return isToolsMenuButton(node) || isGenerateImageActiveChip(node)
            || isRemoveImageToolButton(node) || isAspectRatioButton(node)
    }

    private static func isSpinnerOrUploadTextNode(_ node: AXNode) -> Bool {
        if node.role == "AXProgressIndicator" || node.role == "AXBusyIndicator" { return true }
        guard textContentRoles.contains(node.role) else { return false }
        let low = (node.primaryLabel ?? "").lowercased()
        return uploadingKeywords.contains { low.contains($0) }
    }

    private static func isExplicitlyAttachmentLabeledIndicator(_ node: AXNode) -> Bool {
        if node.role == "AXProgressIndicator" || node.role == "AXBusyIndicator" {
            if [node.help, node.description, node.title].contains(where: hasAttachmentImageExtension) { return true }
            let combined = [node.help, node.description, node.title, node.identifier]
                .compactMap { $0?.lowercased() }.joined(separator: " ")
            return strictAttachmentUploadKeywords.contains { combined.contains($0) }
        }
        guard textContentRoles.contains(node.role) else { return false }
        let low = (node.primaryLabel ?? "").lowercased()
        return strictAttachmentUploadKeywords.contains { low.contains($0) }
    }

    /// Counts reference-image attachment chips currently mounted in the composer area
    /// (skips message rows, sidebar outline, and the task-mode attached folder chip).
    public static func countComposerImageAttachments(in rightPane: AXNode) -> Int {
        let folderChipName = detectAttachedFolderName(in: rightPane)?.lowercased()
        let buttons = prunedDescendants(in: rightPane, skipRoles: attachmentSkipRoles) { $0.role == "AXButton" }
        var previewCount = 0
        var removeCount = 0
        for (idx, btn) in buttons.enumerated() {
            if isPreviewAttachmentButton(btn) {
                previewCount += 1
            } else if isRemoveAttachmentButton(btn) {
                if let folderChipName, idx + 1 < buttons.count,
                    (buttons[idx + 1].primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        == folderChipName
                {
                    continue
                }
                removeCount += 1
            }
        }
        if previewCount > 0 || removeCount > 0 { return max(previewCount, removeCount) }
        return prunedDescendants(in: rightPane, skipRoles: attachmentSkipRoles) {
            $0.role == "AXImage" && isAttachmentChipNode($0)
        }.count
    }

    /// Single-pass bottom-up scan for active attachment upload/processing indicators, ignoring
    /// unrelated spinners in headers, update banners, toolbars, or message-list scroll areas.
    public static func hasAttachmentUploadingIndicator(in rightPane: AXNode) -> Bool {
        struct SubtreeState {
            var uploading = false, hasChip = false, hasSpinner = false, hasOtherControl = false
        }
        func scan(_ node: AXNode) -> SubtreeState {
            guard !attachmentUploadSkipRoles.contains(node.role) else { return SubtreeState() }
            if isExplicitlyAttachmentLabeledIndicator(node) { return SubtreeState(uploading: true) }
            let kids = (node.children ?? []).filter { !attachmentUploadSkipRoles.contains($0.role) }
            if kids.contains(where: isAttachmentChipNode) && kids.contains(where: isSpinnerOrUploadTextNode) {
                return SubtreeState(uploading: true)
            }
            var state = SubtreeState(
                hasChip: isAttachmentChipNode(node) || isRemoveAttachmentButton(node),
                hasSpinner: isSpinnerOrUploadTextNode(node),
                hasOtherControl: node.role == "AXTextArea" || node.role == "AXTextField"
                    || (node.role == "AXButton" && !isAttachmentChipNode(node) && !isRemoveAttachmentButton(node))
            )
            for child in kids {
                let sub = scan(child)
                if sub.uploading { return SubtreeState(uploading: true) }
                state.hasChip = state.hasChip || sub.hasChip
                state.hasSpinner = state.hasSpinner || sub.hasSpinner
                state.hasOtherControl = state.hasOtherControl || sub.hasOtherControl
            }
            if state.hasChip && state.hasSpinner && !state.hasOtherControl { state.uploading = true }
            return state
        }
        return scan(rightPane).uploading
    }

    // MARK: - Connected Apps `@` Mention Popover Selectors

    public static let mentionPopoverIdentifier = "borderlessPopoverWindow"
    internal static let mentionSectionConnectedAppsLabels: Set<String> = [
        "关联的应用", "已关联的应用", "connected apps", "extensions",
    ]
    private static let mentionSectionSkillsLabels: Set<String> = ["技能", "skills", "skill"]
    private static let mentionSectionDesktopLabels: Set<String> = [
        "桌面版 gemini", "gemini desktop", "gemini for mac",
    ]
    private static let mentionDirectoryActionLabels: Set<String> = [
        "查看所有关联应用", "查看所有关联的应用", "view all connected apps", "see all connected apps",
        "管理关联应用", "管理关联的应用", "manage connected apps",
        "查看所有 skill", "查看所有技能", "view all skills", "see all skills",
    ]
    private static let mentionRequireConnectTokens: Set<String> = [
        "关联", "连接", "未关联", "未连接", "关联账号", "connect", "link", "not connected", "connect account",
    ]
    private static let mentionUnsupportedModeCues: [String] = [
        "在此模式下，无法使用 skill 和关联的应用", "在此模式下,无法使用 skill 和关联的应用",
        "cannot use skills and connected apps in this mode",
        "skills and connected apps are not available in this mode",
        "connected apps aren't available in this mode", "connected apps aren’t available in this mode",
    ]

    private static func classifyMentionSection(_ raw: String) -> MentionPopoverSection? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mentionSectionConnectedAppsLabels.contains(norm) { return .connectedApps }
        if mentionSectionSkillsLabels.contains(norm) { return .skills }
        if mentionSectionDesktopLabels.contains(norm) { return .desktop }
        return nil
    }

    private static func mentionOptionRawDescription(_ node: AXNode) -> String {
        let direct = cleanObjectText(buttonCandidateLabel(node))
        if !direct.isEmpty { return direct }
        return node.descendants { $0.role == "AXStaticText" }
            .compactMap { $0.primaryLabel.map(cleanObjectText) }
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Parses Gemini.app's `@` mention autocomplete `AXPopover` into structured options and
    /// detects mode-restriction banners (such as Generate Image mode blocking Connected Apps).
    public static func parseMentionPopover(from popover: AXNode) -> MentionPopoverParseResult {
        var unsupportedMsg: String?
        var options: [MentionPopoverOption] = []
        var currentSection: MentionPopoverSection = .unknown

        func walk(_ node: AXNode) {
            if node.role == "AXHeading" {
                let direct = (node.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let heading =
                    direct.isEmpty
                    ? node.descendants { $0.role == "AXStaticText" }.compactMap(\.primaryLabel).joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    : direct
                if let sec = classifyMentionSection(heading) { currentSection = sec }
                return
            }
            if node.role == "AXStaticText" {
                let text = cleanObjectText(node.primaryLabel ?? "")
                let lower = text.lowercased()
                if unsupportedMsg == nil, mentionUnsupportedModeCues.contains(where: { lower.contains($0) }) {
                    unsupportedMsg = text
                }
                if let sec = classifyMentionSection(text) { currentSection = sec }
                return
            }
            if node.role == "AXButton", node.enabled != false {
                let rawDesc = mentionOptionRawDescription(node)
                guard !rawDesc.isEmpty else { return }
                let segments = rawDesc.split(
                    omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == "，" }
                ).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let displayName = segments.first ?? rawDesc
                guard !displayName.isEmpty, !mentionDirectoryActionLabels.contains(displayName.lowercased()) else {
                    return
                }
                let trailingSec = segments.last.flatMap(classifyMentionSection)
                let requiresConnect: Bool
                if segments.count >= 3, trailingSec != nil {
                    requiresConnect = mentionRequireConnectTokens.contains(segments[segments.count - 2].lowercased())
                } else if segments.count >= 2, trailingSec == nil {
                    requiresConnect = mentionRequireConnectTokens.contains(segments[segments.count - 1].lowercased())
                } else {
                    requiresConnect = false
                }
                options.append(
                    MentionPopoverOption(
                        name: displayName, section: trailingSec ?? currentSection, rawDescription: rawDesc,
                        requiresConnection: requiresConnect, selected: node.selected == true))
                return
            }
            for child in node.children ?? [] { walk(child) }
        }
        walk(popover)
        return MentionPopoverParseResult(options: options, unsupportedInCurrentModeMessage: unsupportedMsg)
    }

    private static func normalizeMentionKey(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("@") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// Matches a requested Connected App name strictly within the Connected Apps section
    /// (falling back to `.unknown` only when the popover omits Connected Apps section headers).
    public static func matchConnectedAppOption(
        named requestedApp: String, in parsed: MentionPopoverParseResult
    ) -> MentionPopoverOption? {
        let needle = normalizeMentionKey(requestedApp)
        guard !needle.isEmpty else { return nil }
        let hasExplicitConnected = parsed.options.contains { $0.section == .connectedApps }
        let appOptions =
            hasExplicitConnected
            ? parsed.options.filter { $0.section == .connectedApps }
            : parsed.options.filter { $0.section == .unknown }
        guard !appOptions.isEmpty else { return nil }
        if let exact = appOptions.first(where: { normalizeMentionKey($0.name) == needle }) { return exact }
        func stripGooglePrefix(_ key: String) -> String {
            key.hasPrefix("google ") ? String(key.dropFirst("google ".count)) : key
        }
        let needleShort = stripGooglePrefix(needle)
        let shortMatches = appOptions.filter { stripGooglePrefix(normalizeMentionKey($0.name)) == needleShort }
        if shortMatches.count == 1 { return shortMatches[0] }
        let compactNeedle = needle.replacingOccurrences(of: " ", with: "")
        let compactMatches = appOptions.filter {
            normalizeMentionKey($0.name).replacingOccurrences(of: " ", with: "") == compactNeedle
        }
        return compactMatches.count == 1 ? compactMatches[0] : nil
    }

    public static func matchesMentionOptionButton(_ node: AXNode, option: MentionPopoverOption) -> Bool {
        node.role == "AXButton" && node.enabled != false && mentionOptionRawDescription(node) == option.rawDescription
    }

    /// Strips a redundant leading `@AppName` prefix from `prompt` when `connected_app` has already
    /// been selected via the structured `@` popover so the composer never sends `@App @App ...`.
    public static func stripLeadingConnectedAppMention(
        from prompt: String, requestedApp: String, matchedDisplayName: String? = nil
    ) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else { return prompt }
        let candidates = [matchedDisplayName, requestedApp]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { raw -> String in
                var s = raw
                while s.hasPrefix("@") { s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
                return s
            }
            .filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        let afterAt = String(trimmed.dropFirst())
        let lowerAfterAt = afterAt.lowercased()
        for name in candidates {
            let lowerName = name.lowercased()
            if lowerAfterAt == lowerName { return "" }
            if lowerAfterAt.hasPrefix(lowerName) {
                let tail = afterAt[afterAt.index(afterAt.startIndex, offsetBy: name.count)...]
                if let first = tail.first, first.isWhitespace || ":,：，".contains(first) {
                    let bodyTail = ":,：，".contains(first) ? tail.dropFirst() : tail
                    return String(bodyTail).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return prompt
    }
}
