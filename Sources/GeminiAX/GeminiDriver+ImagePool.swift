@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    // MARK: - Native Desktop Image Generation & Extraction (Plan E)

    internal func configureImageGenerationIfNeeded(
        _ options: ImageGenerationOptions,
        promptText: String,
        expectedConversationId: String? = nil,
        in window: AXUIElement,
        appEl: AXUIElement,
        pid: pid_t
    ) async throws {
        try await ensureGenerateImageToolEnabled(
            expectedConversationId: expectedConversationId, in: window, appEl: appEl, pid: pid)
        if let rawRatio = options.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRatio.isEmpty {
            // In blank image-creation gallery mode, Gemini.app hides the Aspect Ratio button until
            // the composer textarea contains non-empty prompt text.
            let pane = ax.findRightPaneElement(in: window) ?? window
            if findComposerToolbarLiveButton(in: pane, matching: GeminiSelectors.isAspectRatioButton) == nil,
                !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let composer = findComposerLiveElement(in: pane) ?? findComposerLiveElement(in: window)
            {
                _ = try? ax.setValue(promptText, on: composer)
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            try await ensureAspectRatioSelected(rawRatio, in: window, appEl: appEl, pid: pid)
        }
    }

    internal func openMenuAndPressMatchedItem(
        initialButton: AXUIElement,
        refreshButton: () -> AXUIElement?,
        requirePathValue: Bool,
        itemMatches: (AXNode) -> Bool,
        notFoundError: @autoclosure () -> Error,
        pressFailedMessage: (AXError) -> String,
        settleNanoseconds: UInt64 = 20_000_000,
        in window: AXUIElement,
        appEl: AXUIElement,
        pid: pid_t
    ) async throws {
        var activeBtn = initialButton
        let menuFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var activeToken: AXAsyncPressToken?
        var menuClosedCleanly = false
        var didPressMatchedItem = false
        defer {
            if activeToken != nil {
                let openMenus = ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: activeBtn)
                let needsFallbackDismiss = !openMenus.isEmpty
                    || (!didPressMatchedItem && (!menuClosedCleanly || !(activeToken?.isFinished ?? true)))
                if needsFallbackDismiss {
                    ax.dismissMenuSafely(
                        appEl: appEl, window: window, anchor: activeBtn, pid: pid,
                        alwaysSendEscapeFallback: !didPressMatchedItem || !openMenus.isEmpty)
                } else {
                    _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: activeBtn)
                }
            }
            FocusGuard.restoreIfStolen(menuFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        let selection = try await driveFolderPopupSelection(
            initialButton: activeBtn,
            refreshButton: refreshButton,
            openMenu: { btn in
                activeBtn = btn
                let tok = ax.pressAsync(btn, timeout: 2.0)
                activeToken = tok
                return tok
            },
            pollMenu: { btn in
                let menus = ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn)
                let item = ax.findPopupMenuItems(in: menus, requirePathValue: requirePathValue).first {
                    itemMatches($0.node)
                }?.element
                return (menus.count, item)
            },
            cleanupFailedAttempt: { btn, _ in
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid, alwaysSendEscapeFallback: true)
                activeToken = nil
            }
        )
        activeBtn = selection.finalButton
        activeToken = selection.finalToken
        guard let matchedItem = selection.matchedItem else { throw notFoundError() }
        ax.setMessagingTimeout(matchedItem, seconds: 1.0)
        let pressErr = ax.press(matchedItem)
        guard Self.isPressAccepted(pressErr) else {
            throw DriverError.submissionFailed(pressFailedMessage(pressErr))
        }
        didPressMatchedItem = true
        if settleNanoseconds > 0 { try await Task.sleep(nanoseconds: settleNanoseconds) }
        if ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: activeBtn).isEmpty {
            menuClosedCleanly = true
        }
    }

    internal func clearActiveImageGenToolIfPresent(in window: AXUIElement) async {
        let pane = ax.findRightPaneElement(in: window) ?? window
        guard let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1),
            GeminiSelectors.hasActiveGenerateImageChip(in: snap)
        else { return }
        if let removeBtn = ax.findFirstElement(
            in: pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true,
            matching: GeminiSelectors.isRemoveImageToolButton)
        {
            _ = ax.press(removeBtn)
            try? await Task.sleep(nanoseconds: 180_000_000)
        }
    }

    internal static func validatePostImageToolActivation(
        expectedConversationId: String?,
        hasActiveMessageRows: Bool,
        selectedConversationId: String?
    ) throws {
        if let expectedId = expectedConversationId {
            if let selected = selectedConversationId, selected != expectedId {
                throw DriverError.submissionFailed(
                    "Aborted image-tool activation because sidebar switched from '\(expectedId)' to '\(selected)'.")
            }
        } else if hasActiveMessageRows || selectedConversationId != nil {
            let activeId = selectedConversationId ?? "unknown"
            throw DriverError.submissionFailed(
                "Aborted image-tool activation because existing conversation '\(activeId)' became active.")
        }
    }

    internal func ensureGenerateImageToolEnabled(
        expectedConversationId: String? = nil, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        let pane = ax.findRightPaneElement(in: window) ?? window
        if let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1),
            GeminiSelectors.hasActiveGenerateImageChip(in: snap)
        {
            return
        }
        let findToolsBtn: () -> AXUIElement? = {
            let activePane = self.ax.findRightPaneElement(in: window) ?? window
            return self.ax.findFirstElement(
                in: activePane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true,
                matching: GeminiSelectors.isToolsMenuButton)
        }
        var menuError: Error?
        if let activeToolsBtn = findToolsBtn() {
            do {
                try await openMenuAndPressMatchedItem(
                    initialButton: activeToolsBtn,
                    refreshButton: findToolsBtn,
                    requirePathValue: false,
                    itemMatches: GeminiSelectors.isGenerateImageMenuItem,
                    notFoundError: DriverError.unavailable("Generate image item not found in Gemini Tools menu."),
                    pressFailedMessage: { "Failed to enable Generate image tool (AXError \($0.rawValue))." },
                    settleNanoseconds: 25_000_000,
                    in: window, appEl: appEl, pid: pid)
            } catch {
                menuError = error
            }
        } else {
            menuError = DriverError.unavailable("Gemini Tools menu button not found for Generate image.")
        }
        if menuError != nil && expectedConversationId == nil {
            // Zero-menu fallback on blank chats ONLY: click native sidebar "图片 / Images" nav row
            // (strictly scanning rows before any `sidebar.conversation.*` entry so personal chats are untouchable).
            let activePane = ax.findRightPaneElement(in: window) ?? window
            if !hasActiveMessageRows(in: activePane, window: window),
                let sidebarImgBtn = findSafeSidebarImagesNavButton(in: window),
                Self.isPressAccepted(ax.press(sidebarImgBtn))
            {
                menuError = nil
            }
        }
        if let menuError { throw menuError }
        let activated = try? await Self.awaitCondition(timeout: 1.8, pollNanoseconds: 60_000_000) { () -> Bool? in
            let p = ax.findRightPaneElement(in: window) ?? window
            guard let snap = try? await ax.snapshotTree(
                p, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
            else { return nil }
            return GeminiSelectors.hasActiveGenerateImageChip(in: snap) ? true : nil
        }
        guard activated == true else {
            throw DriverError.submissionFailed("Generate image tool did not activate after clicking menu item.")
        }
        let postPane = ax.findRightPaneElement(in: window) ?? window
        let selectedConvId = readSidebarConversations(in: window, rowLimit: 16).first(where: \.selected)?.id
        try Self.validatePostImageToolActivation(
            expectedConversationId: expectedConversationId,
            hasActiveMessageRows: hasActiveMessageRows(in: postPane, window: window),
            selectedConversationId: selectedConvId)
    }

    internal func findSafeSidebarImagesNavButton(in window: AXUIElement) -> AXUIElement? {
        guard let outline = findSidebarOutlineElement(in: window) else { return nil }
        let rows = ax.copyElementArrayAttribute(outline, attribute: kAXRowsAttribute).prefix(12)
        for row in rows {
            if ax.findFirstElement(
                in: row, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { ($0.identifier ?? "").hasPrefix("sidebar.conversation.") }) != nil
            {
                break
            }
            if let btn = ax.findFirstElement(
                in: row, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
                matching: GeminiSelectors.isSidebarImagesButton)
            {
                return btn
            }
        }
        return nil
    }

    internal func ensureAspectRatioSelected(
        _ rawRatio: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        guard let targetRatio = GeminiSelectors.normalizeAspectRatio(rawRatio) else {
            throw DriverError.submissionFailed("Unsupported aspect ratio '\(rawRatio)'.")
        }
        let findRatioBtn: () -> AXUIElement? = {
            let p = self.ax.findRightPaneElement(in: window) ?? window
            return self.findComposerToolbarLiveButton(in: p, matching: GeminiSelectors.isAspectRatioButton)
        }
        guard let activeRatioBtn = try await Self.awaitCondition(
            timeout: 1.8, pollNanoseconds: 60_000_000, { findRatioBtn() })
        else {
            throw DriverError.unavailable("Gemini aspect ratio selector not found.")
        }
        if GeminiSelectors.normalizeAspectRatio(buttonLabel(activeRatioBtn)) == targetRatio {
            return
        }
        try await openMenuAndPressMatchedItem(
            initialButton: activeRatioBtn,
            refreshButton: findRatioBtn,
            requirePathValue: false,
            itemMatches: { GeminiSelectors.matchesAspectRatioOption($0, targetRatio: targetRatio) },
            notFoundError: DriverError.submissionFailed(
                "Aspect ratio option '\(targetRatio)' not found in Gemini menu."),
            pressFailedMessage: { "Failed to select aspect ratio '\(targetRatio)' (AXError \($0.rawValue))." },
            settleNanoseconds: 20_000_000,
            in: window, appEl: appEl, pid: pid)
    }

    internal func countComposerAttachments(in window: AXUIElement) async -> Int {
        let pane = ax.findRightPaneElement(in: window) ?? window
        guard let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        else { return 0 }
        return GeminiSelectors.countComposerImageAttachments(in: snap)
    }

    internal func hasComposerUploadingOrNewAttachment(in window: AXUIElement, beforeCount: Int) async -> Bool {
        let pane = ax.findRightPaneElement(in: window) ?? window
        guard let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        else { return false }
        return GeminiSelectors.countComposerImageAttachments(in: snap) >= beforeCount + 1
            || GeminiSelectors.hasAttachmentUploadingIndicator(in: snap)
    }

    internal func pasteReferenceImage(
        atPath imagePath: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        let pasteFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        defer { FocusGuard.restoreIfStolen(pasteFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
        _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
        let beforeCount = await countComposerAttachments(in: window)
        guard let composer = try await Self.awaitCondition(
            timeout: 2.0, pollNanoseconds: 60_000_000,
            {
                let pane = self.ax.findRightPaneElement(in: window) ?? window
                return self.findComposerLiveElement(in: pane) ?? self.findComposerLiveElement(in: window)
            })
        else {
            throw DriverError.unavailable("Could not find Gemini composer input for reference image paste.")
        }
        _ = ax.setFocused(composer)
        let axClient = self.ax
        let winHandle = AXElementHandle(window)
        let appHandle = AXElementHandle(appEl)
        let compHandle = AXElementHandle(composer)
        do {
            _ = try await clipboardGuard.withUploadClipboard(imagePath: imagePath, skipIdleWait: true) {
                let selection = try await self.driveFolderPopupSelection(
                    initialButton: compHandle,
                    refreshButton: { compHandle },
                    openMenu: { handle in
                        _ = axClient.setFocused(handle.element)
                        return axClient.showMenuAsync(handle.element, timeout: 1.2)
                    },
                    pollMenu: { handle in
                        let menus = axClient.findOpenPopupMenus(
                            appEl: appHandle.element, window: winHandle.element, anchor: handle.element)
                        let item = axClient.findPopupMenuItems(in: menus, requirePathValue: false).first {
                            GeminiSelectors.isPasteMenuItem($0.node)
                        }.map { AXElementHandle($0.element) }
                        return (menus.count, item)
                    },
                    cleanupFailedAttempt: { handle, _ in
                        axClient.dismissMenuSafely(
                            appEl: appHandle.element, window: winHandle.element, anchor: handle.element,
                            pid: pid, alwaysSendEscapeFallback: true)
                    }
                )
                if let pasteHandle = selection.matchedItem {
                    axClient.setMessagingTimeout(pasteHandle.element, seconds: 1.0)
                    _ = axClient.press(pasteHandle.element)
                } else {
                    await axClient.dismissMenuSafelyAsync(
                        appEl: appHandle.element, window: winHandle.element, anchor: compHandle.element,
                        pid: pid, alwaysSendEscapeFallback: !(selection.finalToken?.isFinished ?? true))
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    _ = axClient.setFocused(compHandle.element)
                    await axClient.postPasteShortcutToPidAsync(pid)
                }
                _ = try? await Self.awaitCondition(timeout: 1.5, pollNanoseconds: 60_000_000) { () -> Bool? in
                    await self.hasComposerUploadingOrNewAttachment(in: winHandle.element, beforeCount: beforeCount)
                        ? true : nil
                }
            }
        } catch ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem {
            throw DriverError.transientWindowLost(
                "User clipboard holds a large or promised item (>16MB); deferring reference image paste to protect clipboard."
            )
        }
        let attached = try await Self.awaitCondition(timeout: 4.0, pollNanoseconds: 100_000_000) { () -> Bool? in
            let nowCount = await self.countComposerAttachments(in: window)
            return nowCount >= beforeCount + 1 ? true : nil
        }
        guard attached == true else {
            throw DriverError.submissionFailed(
                "Reference image paste did not mount an attachment chip for '\(imagePath)'.")
        }
    }

    public func extractLatestImage(
        _ conv: ConversationRef,
        beforeCardCount: Int,
        outputPath: String,
        minShortEdge: Int
    ) async throws -> ExtractedImageResult {
        guard ax.isAXTrusted() else {
            throw DriverError.unavailable("Accessibility trust is missing.")
        }
        return try await withAutomationCriticalSection(op: "extract_latest_image") {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            guard let running = ax.runningApp() else {
                throw DriverError.unavailable("Gemini.app is not running.")
            }
            let pid = running.processIdentifier
            let appEl = ax.appElement(for: pid)
            let window = try await ax.findMainWindow(appEl: appEl, maxAttempts: 2)
            await state.setCachedWindow(AXElementHandle(window), pid: pid)
            try await ensureConversationSelected(conv.id, in: window, pid: pid)
            let rightPane = ax.findRightPaneElement(in: window) ?? window
            let msgRoot = ax.findAllElements(
                in: rightPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { $0.role == "AXScrollArea" }
            ).last ?? rightPane
            let meta = await state.meta(for: conv.id)
            if beforeCardCount > 0 {
                guard let trailingSnap = try? await snapshotLatestMessageWindow(in: msgRoot, window: window)
                else {
                    throw DriverError.transientWindowLost(
                        "Failed to verify new image card count before extraction.")
                }
                let trailingCards = GeminiSelectors.countTrailingTurnImageCards(
                    in: trailingSnap, expectedPromptPrefix: meta?.promptPrefix)
                if trailingCards == 0 && GeminiSelectors.countAllImageCards(in: trailingSnap) <= beforeCardCount {
                    throw DriverError.emptyResponse(
                        "No new generated image card appeared after follow-up (before=\(beforeCardCount)).")
                }
            }
            guard let cardEl = await findLatestImageCardElement(in: msgRoot) else {
                throw DriverError.emptyResponse(
                    "Generated image card ('tab_stop_rich_image_card_*') not found in latest assistant turn.")
            }
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            let cardHandle = AXElementHandle(cardEl)
            let appHandle = AXElementHandle(appEl)
            let winHandle = AXElementHandle(window)
            let axClient = self.ax
            for attempt in 0..<2 {
                do {
                    let extracted = try await clipboardGuard.extractImageToFile(
                        outputPath: outputPath,
                        minShortEdge: minShortEdge,
                        skipIdleWait: true
                    ) {
                        let selection = try await self.driveFolderPopupSelection(
                            initialButton: cardHandle,
                            refreshButton: { cardHandle },
                            openMenu: { handle in axClient.showMenuAsync(handle.element, timeout: 1.5) },
                            pollMenu: { handle in
                                let menus = axClient.findOpenPopupMenus(
                                    appEl: appHandle.element, window: winHandle.element, anchor: handle.element)
                                let item = axClient.findPopupMenuItems(in: menus, requirePathValue: false).first {
                                    GeminiSelectors.isCopyImageMenuItem($0.node)
                                }.map { AXElementHandle($0.element) }
                                return (menus.count, item)
                            },
                            cleanupFailedAttempt: { handle, _ in
                                axClient.dismissMenuSafely(
                                    appEl: appHandle.element, window: winHandle.element,
                                    anchor: handle.element, pid: pid, alwaysSendEscapeFallback: true)
                            }
                        )
                        guard let copyItemHandle = selection.matchedItem else {
                            axClient.dismissMenuSafely(
                                appEl: appHandle.element, window: winHandle.element,
                                anchor: cardHandle.element, pid: pid, alwaysSendEscapeFallback: true)
                            throw DriverError.submissionFailed(
                                "Copy image menu item not found in generated image context menu.")
                        }
                        axClient.setMessagingTimeout(copyItemHandle.element, seconds: 1.0)
                        let err = axClient.press(copyItemHandle.element)
                        guard Self.isPressAccepted(err) else {
                            throw DriverError.submissionFailed(
                                "Failed to press Copy image menu item (AXError \(err.rawValue)).")
                        }
                    }
                    return extracted.result
                } catch ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem {
                    throw DriverError.transientWindowLost(
                        "User clipboard holds a large or promised item (>16MB); deferring image extraction to protect clipboard."
                    )
                } catch ClipboardGuardError.thumbnailTooSmall where attempt == 0 {
                    // P3 probe mitigation: wait 600ms for full-res image hydration and retry once.
                    try await Task.sleep(nanoseconds: 600_000_000)
                }
            }
            throw DriverError.emptyResponse("Failed to extract full-resolution generated image.")
        }
    }

    /// P4 mitigation: isolates trailing assistant rows after the last user message row so multi-turn
    /// reuse of `tab_stop_rich_image_card_0` always targets the latest turn's image card.
    internal func findLatestImageCardElement(in msgRoot: AXUIElement) async -> AXUIElement? {
        let sliced = await resolveTrailingAssistantRowElements(in: msgRoot, rowSnapshotDepth: 8)
        if sliced.hasRows && sliced.activeRows.isEmpty { return nil }
        let roots = sliced.hasRows ? sliced.activeRows : [msgRoot]
        var cards: [AXUIElement] = []
        for root in roots {
            cards.append(contentsOf: ax.findAllElements(
                in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false,
                matching: GeminiSelectors.isRichImageCard))
        }
        return cards.last
    }
}
