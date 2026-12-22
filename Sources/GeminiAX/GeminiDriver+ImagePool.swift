@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    // MARK: - Native Desktop Image Generation & Extraction (Plan E)

    internal static func awaitAspectRatioButtonAfterWakeup<Button>(
        timeout: TimeInterval = 1.5,
        pollNanoseconds: UInt64 = 60_000_000,
        findButton: () -> Button?,
        writeWakeupPrompt: () -> Void
    ) async throws -> Button? {
        if let existing = findButton() { return existing }
        writeWakeupPrompt()
        return try await awaitCondition(
            timeout: timeout, pollNanoseconds: pollNanoseconds, evaluateFirst: true
        ) {
            findButton()
        }
    }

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
        if let rawRatio = options.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawRatio.isEmpty
        {
            let trimmedPrompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPrompt.isEmpty {
                _ = try await Self.awaitAspectRatioButtonAfterWakeup(
                    timeout: 1.5,
                    pollNanoseconds: 60_000_000,
                    findButton: {
                        let pane = self.ax.findRightPaneElement(in: window) ?? window
                        return self.findComposerToolbarLiveButton(
                            in: pane, matching: GeminiSelectors.isAspectRatioButton)
                    },
                    writeWakeupPrompt: {
                        let pane = self.ax.findRightPaneElement(in: window) ?? window
                        guard
                            let composer = self.findComposerLiveElement(in: pane)
                                ?? self.findComposerLiveElement(in: window)
                        else { return }
                        _ = self.ax.setFocused(composer)
                        _ = try? self.ax.setValue(promptText, on: composer)
                        _ = self.ax.collapseSelectionToEnd(on: composer)
                    }
                )
            }
            try await ensureAspectRatioSelected(rawRatio, in: window, appEl: appEl, pid: pid)
        }
    }

    internal enum PopupMenuAttemptAction<Output> {
        case finish(Output)
        case retryOrFail
    }

    internal static func drivePopupMenuLoop<Button, Item, Output>(
        initialButton: Button,
        initialMaxAttempts: Int,
        expandToThreeOnFlashKill: Bool,
        pollIntervalsNanoseconds: [UInt64],
        mouseClickBackoffNanoseconds: UInt64,
        recentMouseClickAgeSeconds: () -> Double,
        clampBeforeAttempt: (Bool) async -> Bool,
        refreshButton: () -> Button?,
        shouldFinishBeforeAttempt: ((_ attempt: Int, _ button: Button) async -> Output?)? = nil,
        openMenu: (Button) -> AXAsyncPressToken,
        pollMenu: (Button) -> (menuCount: Int, matchedItem: Item?),
        cleanupAttempt: (Button, AXAsyncPressToken) -> Void,
        onPollEnded: (
            _ attempt: Int, _ attemptLimit: Int, _ button: Button, _ token: AXAsyncPressToken,
            _ sawAnyMenu: Bool, _ lastMenuCount: Int, _ matchedItem: Item?
        ) async throws -> PopupMenuAttemptAction<Output>
    ) async throws -> Output? {
        var activeButton = initialButton
        if await clampBeforeAttempt(false), let refreshed = refreshButton() {
            activeButton = refreshed
        }
        var attemptLimit = max(1, initialMaxAttempts)
        var attempt = 0
        while attempt < attemptLimit {
            try Task.checkCancellation()
            if let earlyOut = await shouldFinishBeforeAttempt?(attempt, activeButton) {
                return earlyOut
            }
            let token = openMenu(activeButton)
            var sawAnyMenu = false
            var lastMenuCount = 0
            var matchedItem: Item?
            for delayNs in pollIntervalsNanoseconds {
                try Task.checkCancellation()
                if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
                let polled = pollMenu(activeButton)
                lastMenuCount = polled.menuCount
                if polled.menuCount > 0 { sawAnyMenu = true }
                if let hit = polled.matchedItem {
                    matchedItem = hit
                    break
                }
                let tokenFailed = token.resultError.map { !isPressAccepted($0) } ?? false
                if token.isFinished && polled.menuCount == 0 && (sawAnyMenu || tokenFailed) { break }
            }
            if matchedItem == nil && expandToThreeOnFlashKill && sawAnyMenu && lastMenuCount == 0
                && attemptLimit < 3
            {
                attemptLimit = 3
            }
            switch try await onPollEnded(
                attempt, attemptLimit, activeButton, token, sawAnyMenu, lastMenuCount, matchedItem)
            {
            case .finish(let out):
                return out
            case .retryOrFail:
                guard attempt + 1 < attemptLimit else { return nil }
                cleanupAttempt(activeButton, token)
                if mouseClickBackoffNanoseconds > 0 && recentMouseClickAgeSeconds() < 0.20 {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: mouseClickBackoffNanoseconds)
                }
                _ = await clampBeforeAttempt(true)
                if let refreshed = refreshButton() { activeButton = refreshed }
                attempt += 1
            }
        }
        return nil
    }

    /// Drives up to `maxAttempts` (default 3) idempotent popup-menu selections with post-condition
    /// verification, eliminating `AXError.cannotComplete` pseudo-success and flash-dismissal drop-offs.
    internal static func driveVerifiedPopupMenuSelection<Button, Item>(
        initialButton: Button,
        maxAttempts: Int = 3,
        pollIntervalsNanoseconds: [UInt64] = folderMenuPollIntervalsNanoseconds,
        settleNanoseconds: UInt64 = 20_000_000,
        verifyTimeoutSeconds: TimeInterval = 0.45,
        finalVerifyTimeoutSeconds: TimeInterval = 1.5,
        verifyPollNanoseconds: UInt64 = 50_000_000,
        verifySinglePass: Bool = false,
        mouseClickBackoffNanoseconds: UInt64 = 160_000_000,
        recentMouseClickAgeSeconds: () -> Double = { GeminiDriver.recentGlobalMouseClickSeconds() },
        clampBeforeAttempt: (Bool) async -> Bool = { _ in false },
        refreshButton: () -> Button?,
        openMenu: (Button) -> AXAsyncPressToken,
        pollMenu: (Button) -> (menuCount: Int, matchedItem: Item?),
        pressItem: (Item) -> AXError,
        verifyEffect: (() async -> Bool)?,
        cleanupAttempt: (Button, AXAsyncPressToken?) -> Void,
        notFoundError: () -> Error,
        pressFailedMessage: (AXError) -> String
    ) async throws -> (finalButton: Button, finalToken: AXAsyncPressToken?) {
        var lastPressError: AXError?
        let out: (finalButton: Button, finalToken: AXAsyncPressToken?)? = try await drivePopupMenuLoop(
            initialButton: initialButton,
            initialMaxAttempts: maxAttempts,
            expandToThreeOnFlashKill: false,
            pollIntervalsNanoseconds: pollIntervalsNanoseconds,
            mouseClickBackoffNanoseconds: mouseClickBackoffNanoseconds,
            recentMouseClickAgeSeconds: recentMouseClickAgeSeconds,
            clampBeforeAttempt: clampBeforeAttempt,
            refreshButton: refreshButton,
            shouldFinishBeforeAttempt: { attempt, button in
                guard attempt > 0, let verifyEffect, await verifyEffect() else { return nil }
                return (button, nil)
            },
            openMenu: openMenu,
            pollMenu: pollMenu,
            cleanupAttempt: { btn, tok in cleanupAttempt(btn, tok) }
        ) { attempt, budget, button, token, sawAnyMenu, lastMenuCount, matchedItem in
            if attempt > 0, let verifyEffect, await verifyEffect() {
                cleanupAttempt(button, token)
                return .finish((button, nil))
            }
            guard let item = matchedItem else {
                if (sawAnyMenu && lastMenuCount > 0) || attempt + 1 >= budget {
                    cleanupAttempt(button, token)
                    throw notFoundError()
                }
                return .retryOrFail
            }
            let pressErr = pressItem(item)
            lastPressError = pressErr
            if pressErr == .success || pressErr == .cannotComplete {
                if settleNanoseconds > 0 { try await Task.sleep(nanoseconds: settleNanoseconds) }
                if let verifyEffect {
                    let confirmed: Bool
                    if verifySinglePass {
                        confirmed = await verifyEffect()
                    } else {
                        let probeWindow =
                            (attempt + 1 == budget) ? finalVerifyTimeoutSeconds : verifyTimeoutSeconds
                        confirmed =
                            (try await awaitCondition(
                                timeout: probeWindow, pollNanoseconds: verifyPollNanoseconds,
                                evaluateFirst: true
                            ) { await verifyEffect() ? true : nil }) == true
                    }
                    if confirmed { return .finish((button, token)) }
                } else if pressErr == .success {
                    return .finish((button, token))
                }
            }
            if attempt + 1 >= budget { cleanupAttempt(button, token) }
            return .retryOrFail
        }
        if let out { return out }
        throw DriverError.submissionFailed(pressFailedMessage(lastPressError ?? .cannotComplete))
    }

    internal func openMenuAndPressMatchedItem(
        initialButton: AXUIElement,
        refreshButton: () -> AXUIElement?,
        requirePathValue: Bool,
        itemMatches: (AXNode) -> Bool,
        notFoundError: @autoclosure () -> Error,
        pressFailedMessage: (AXError) -> String,
        settleNanoseconds: UInt64 = 20_000_000,
        verifyTimeoutSeconds: TimeInterval = 0.45,
        finalVerifyTimeoutSeconds: TimeInterval = 1.5,
        verifySinglePass: Bool = false,
        verifyEffect: (() async -> Bool)? = nil,
        in window: AXUIElement,
        appEl: AXUIElement,
        pid: pid_t
    ) async throws {
        var activeBtn = initialButton
        let menuFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var activeToken: AXAsyncPressToken?
        var menuClosedCleanly = false
        defer {
            if activeToken != nil && !menuClosedCleanly {
                ax.dismissMenuSafely(appEl: appEl, window: window, anchor: activeBtn, pid: pid)
            }
            FocusGuard.restoreIfStolen(
                menuFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        let outcome = try await Self.driveVerifiedPopupMenuSelection(
            initialButton: activeBtn,
            maxAttempts: 3,
            settleNanoseconds: settleNanoseconds,
            verifyTimeoutSeconds: verifyTimeoutSeconds,
            finalVerifyTimeoutSeconds: finalVerifyTimeoutSeconds,
            verifySinglePass: verifySinglePass,
            clampBeforeAttempt: { force in
                await self.clampWindowForPopupMenuIfNeeded(
                    force: force, settleNanoseconds: force ? 60_000_000 : 40_000_000)
            },
            refreshButton: refreshButton,
            openMenu: { btn in
                activeBtn = btn
                let tok = self.ax.pressAsync(btn, timeout: 2.0)
                activeToken = tok
                return tok
            },
            pollMenu: { btn in
                let menus = self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn)
                let item = self.ax.findPopupMenuItems(in: menus, requirePathValue: requirePathValue).first {
                    itemMatches($0.node)
                }?.element
                return (menus.count, item)
            },
            pressItem: { matchedItem in
                self.ax.setMessagingTimeout(matchedItem, seconds: 1.0)
                return self.ax.press(matchedItem)
            },
            verifyEffect: verifyEffect,
            cleanupAttempt: { btn, _ in
                self.ax.dismissMenuSafely(appEl: appEl, window: window, anchor: btn, pid: pid)
                activeToken = nil
            },
            notFoundError: { notFoundError() },
            pressFailedMessage: pressFailedMessage
        )
        activeBtn = outcome.finalButton
        activeToken = outcome.finalToken
        if !ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: activeBtn).isEmpty {
            await ax.dismissMenuSafelyAsync(appEl: appEl, window: window, anchor: activeBtn, pid: pid)
        }
        menuClosedCleanly = true
    }

    internal func clearActiveImageGenToolIfPresent(in window: AXUIElement) async {
        let pane = ax.findRightPaneElement(in: window) ?? window
        guard
            let snap = try? await ax.snapshotTree(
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
                    "Aborted image-tool activation because sidebar switched from '\(expectedId)' to '\(selected)'."
                )
            }
        } else if hasActiveMessageRows || selectedConversationId != nil {
            let activeId = selectedConversationId ?? "unknown"
            throw DriverError.submissionFailed(
                "Aborted image-tool activation because existing conversation '\(activeId)' became active.")
        }
    }

    internal static func driveEnsureGenerateImageToolEnabled(
        isChipAlreadyActive: () async throws -> Bool,
        activateViaToolsPopupMenu: () async throws -> Void,
        awaitChipActive: () async throws -> Bool
    ) async throws {
        try Task.checkCancellation()
        if try await isChipAlreadyActive() { return }
        try await activateViaToolsPopupMenu()
        guard try await awaitChipActive() else {
            throw DriverError.submissionFailed(
                "Generate image tool did not activate after clicking menu item.")
        }
    }

    internal func findPreferredToolsToolbarLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        findComposerToolbarLiveButton(
            in: rightPane, matching: GeminiSelectors.isExplicitToolsMenuButton)
            ?? findComposerToolbarLiveButton(
                in: rightPane, matching: GeminiSelectors.isFallbackAttachToolsMenuButton)
    }

    internal func ensureGenerateImageToolEnabled(
        expectedConversationId: String? = nil, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        let isChipActiveNow: () async -> Bool = {
            let p = self.ax.findRightPaneElement(in: window) ?? window
            guard
                let snap = try? await self.ax.snapshotTree(
                    p, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
            else { return false }
            return GeminiSelectors.hasActiveGenerateImageChip(in: snap)
        }
        let findToolsBtn: () -> AXUIElement? = {
            let activePane = self.ax.findRightPaneElement(in: window) ?? window
            return self.findPreferredToolsToolbarLiveButton(in: activePane)
        }
        try await Self.driveEnsureGenerateImageToolEnabled(
            isChipAlreadyActive: {
                try Task.checkCancellation()
                return await isChipActiveNow()
            },
            activateViaToolsPopupMenu: {
                guard
                    let activeToolsBtn = try await Self.awaitCondition(
                        timeout: 1.5, pollNanoseconds: 60_000_000, { findToolsBtn() })
                else {
                    throw DriverError.unavailable(
                        "Gemini Tools menu button not found for Generate image.")
                }
                try await self.openMenuAndPressMatchedItem(
                    initialButton: activeToolsBtn,
                    refreshButton: findToolsBtn,
                    requirePathValue: false,
                    itemMatches: GeminiSelectors.isGenerateImageMenuItem,
                    notFoundError: DriverError.unavailable(
                        "Generate image item not found in Gemini Tools menu."),
                    pressFailedMessage: {
                        "Failed to enable Generate image tool (AXError \($0.rawValue))."
                    },
                    settleNanoseconds: 25_000_000,
                    verifyTimeoutSeconds: 1.8,
                    finalVerifyTimeoutSeconds: 2.2,
                    verifyEffect: isChipActiveNow,
                    in: window, appEl: appEl, pid: pid)
            },
            awaitChipActive: {
                let activated = try await Self.awaitCondition(
                    timeout: 1.8, pollNanoseconds: 60_000_000
                ) {
                    await isChipActiveNow() ? true : nil
                }
                return activated == true
            }
        )
        let postPane = ax.findRightPaneElement(in: window) ?? window
        let selectedConvId = readSidebarConversations(
            in: window, rowLimit: Self.sidebarOutlineRowLimit
        ).first(where: \.selected)?.id
        try Self.validatePostImageToolActivation(
            expectedConversationId: expectedConversationId,
            hasActiveMessageRows: hasActiveMessageRows(in: postPane, window: window),
            selectedConversationId: selectedConvId)
    }

    internal static func verifyAppliedAspectRatioOrMenuMark(
        targetRatio: String,
        readButtonRatio: () -> String?,
        probeMenuItemMarkChar: () async -> String?
    ) async -> Bool {
        if let applied = readButtonRatio() {
            return applied == targetRatio
        }
        let markChar = await probeMenuItemMarkChar()
        return GeminiSelectors.hasSelectedMenuItemMarkChar(markChar)
    }

    internal static func verifyAspectRatioSelectionAfterPress(
        targetRatio: String,
        readOnlyTimeoutSeconds: TimeInterval = 0.30,
        readOnlyPollNanoseconds: UInt64 = 50_000_000,
        readButtonRatio: () -> String?,
        probeMenuItemMarkCharOnce: () async -> String?
    ) async -> Bool {
        var lastObserved: String?
        let matchedReadOnly = try? await awaitCondition(
            timeout: readOnlyTimeoutSeconds,
            pollNanoseconds: readOnlyPollNanoseconds,
            evaluateFirst: true
        ) { () -> Bool? in
            guard let applied = readButtonRatio() else { return nil }
            lastObserved = applied
            return applied == targetRatio ? true : nil
        }
        if matchedReadOnly == true { return true }
        return await verifyAppliedAspectRatioOrMenuMark(
            targetRatio: targetRatio,
            readButtonRatio: { lastObserved ?? readButtonRatio() },
            probeMenuItemMarkChar: probeMenuItemMarkCharOnce
        )
    }

    private func probeAspectRatioMenuMarkChar(
        targetRatio: String, button: AXUIElement, in window: AXUIElement,
        appEl: AXUIElement, pid: pid_t
    ) async -> String? {
        let token = ax.pressAsync(button, timeout: 1.2)
        let matchedItem = try? await Self.awaitCondition(
            timeout: 0.6, pollNanoseconds: 30_000_000, evaluateFirst: false
        ) { () -> AXUIElement? in
            let menus = self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: button)
            if let item = self.ax.findPopupMenuItems(in: menus, requirePathValue: false).first(
                where: { GeminiSelectors.matchesAspectRatioOption($0.node, targetRatio: targetRatio) }
            )?.element {
                return item
            }
            if token.isFinished && menus.isEmpty { throw CancellationError() }
            return nil
        }
        let markChar = matchedItem.flatMap { ax.readMenuItemMarkChar($0) }
        await ax.dismissMenuSafelyAsync(appEl: appEl, window: window, anchor: button, pid: pid)
        return markChar
    }

    internal func ensureAspectRatioSelected(
        _ rawRatio: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        guard let targetRatio = GeminiSelectors.normalizeAspectRatio(rawRatio) else {
            throw DriverError.submissionFailed("Unsupported aspect ratio '\(rawRatio)'.")
        }
        let findRatioBtn: () -> AXUIElement? = {
            let p = self.ax.findRightPaneElement(in: window) ?? window
            return self.findComposerToolbarLiveButton(
                in: p, matching: GeminiSelectors.isAspectRatioButton)
        }
        let readButtonRatio: () -> String? = {
            guard let btn = findRatioBtn() else { return nil }
            return GeminiSelectors.extractAppliedAspectRatio(
                from: self.ax.snapshotNodeSync(btn, maxDepth: 3))
        }
        guard
            let activeRatioBtn = try await Self.awaitCondition(
                timeout: 1.8, pollNanoseconds: 60_000_000, { findRatioBtn() })
        else {
            throw DriverError.unavailable("Gemini aspect ratio selector not found.")
        }
        if readButtonRatio() == targetRatio { return }
        let isTargetRatioApplied: () async -> Bool = {
            await Self.verifyAspectRatioSelectionAfterPress(
                targetRatio: targetRatio,
                readButtonRatio: readButtonRatio,
                probeMenuItemMarkCharOnce: {
                    guard let btn = findRatioBtn() else { return nil }
                    return await self.probeAspectRatioMenuMarkChar(
                        targetRatio: targetRatio, button: btn, in: window,
                        appEl: appEl, pid: pid)
                }
            )
        }
        try await openMenuAndPressMatchedItem(
            initialButton: activeRatioBtn,
            refreshButton: findRatioBtn,
            requirePathValue: false,
            itemMatches: { GeminiSelectors.matchesAspectRatioOption($0, targetRatio: targetRatio) },
            notFoundError: DriverError.submissionFailed(
                "Aspect ratio option '\(targetRatio)' not found in Gemini menu."),
            pressFailedMessage: {
                "Failed to select aspect ratio '\(targetRatio)' (AXError \($0.rawValue))."
            },
            settleNanoseconds: 20_000_000,
            verifySinglePass: true,
            verifyEffect: isTargetRatioApplied,
            in: window, appEl: appEl, pid: pid)
    }

    private func snapshotComposerPane(in window: AXUIElement) async -> AXNode? {
        let pane = ax.findRightPaneElement(in: window) ?? window
        return try? await ax.snapshotTree(
            pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
    }

    internal func countComposerAttachments(in window: AXUIElement) async -> Int {
        await snapshotComposerPane(in: window).map(GeminiSelectors.countComposerImageAttachments) ?? 0
    }

    internal func removeComposerAttachmentsIfPresent(in window: AXUIElement) async {
        for _ in 0..<8 {
            let beforeCount = await countComposerAttachments(in: window)
            guard beforeCount > 0 else { return }
            let pane = ax.findRightPaneElement(in: window) ?? window
            let folderChipName =
                (await snapshotComposerPane(in: window))
                .flatMap(GeminiSelectors.detectAttachedFolderName)?.lowercased()
            let buttons = ax.findAllElements(
                in: pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: Self.nonControlRoles
            ) { $0.role == "AXButton" }
            var triggered = false
            for btn in buttons {
                let node = ax.readShallowNode(btn)
                guard GeminiSelectors.isPreviewAttachmentButton(node) else { continue }
                if let action = GeminiSelectors.matchingRemoveAttachmentActionName(
                    in: ax.copyActionNames(btn))
                {
                    if Self.isPressAccepted(ax.performAction(btn, action)) {
                        triggered = true
                        break
                    }
                }
            }
            if !triggered {
                for (idx, btn) in buttons.enumerated() {
                    let node = ax.readShallowNode(btn)
                    guard GeminiSelectors.isRemoveAttachmentButton(node) else { continue }
                    if let folderChipName, idx + 1 < buttons.count {
                        let nextLabel =
                            (ax.readShallowNode(buttons[idx + 1]).primaryLabel ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if nextLabel == folderChipName { continue }
                    }
                    if Self.isPressAccepted(ax.press(btn)) {
                        triggered = true
                        break
                    }
                }
            }
            guard triggered else { return }
            _ = try? await Self.awaitCondition(
                timeout: 0.8, pollNanoseconds: 50_000_000, evaluateFirst: false
            ) { () -> Bool? in
                await self.countComposerAttachments(in: window) < beforeCount ? true : nil
            }
        }
    }

    internal func hasComposerAttachmentUploading(in window: AXUIElement) async -> Bool {
        await snapshotComposerPane(in: window).map(GeminiSelectors.hasAttachmentUploadingIndicator) ?? false
    }

    internal static let defaultAttachmentMountTimeoutSeconds: TimeInterval = 6.0

    internal static func shouldRetryImageExtractionInCall(_ error: Error, attempt: Int) -> Bool {
        if error is CancellationError { return false }
        guard attempt == 0 else { return false }
        return (error as? RetryableImageExtractError)?.isRetryableImageExtract ?? false
    }

    internal static func executeImageExtractionWithRetry<Card>(
        maxSnapshotBytes: Int = ClipboardGuard.defaultMaxSnapshotBytes,
        retrySleepNanoseconds: UInt64 = 600_000_000,
        resolveCard: (Int) async throws -> Card?,
        extractWithCard: (Card, Int) async throws -> ExtractedImageResult
    ) async throws -> ExtractedImageResult {
        let limitLabel = ClipboardGuard.formatSnapshotLimitLabel(bytes: maxSnapshotBytes)
        var lastError: Error?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard let card = try await resolveCard(attempt) else {
                throw lastError
                    ?? DriverError.emptyResponse(
                        "Generated image card ('tab_stop_rich_image_card_*') not found in latest assistant turn."
                    )
            }
            do {
                return try await extractWithCard(card, attempt)
            } catch is CancellationError {
                throw CancellationError()
            } catch ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem {
                throw DriverError.transientWindowLost(
                    "User clipboard holds a large or promised item (>\(limitLabel)); "
                        + "deferring image extraction to protect clipboard."
                )
            } catch {
                lastError = error
                guard shouldRetryImageExtractionInCall(error, attempt: attempt) else {
                    throw error
                }
                if retrySleepNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: retrySleepNanoseconds)
                }
            }
        }
        throw lastError
            ?? DriverError.emptyResponse("Failed to extract full-resolution generated image.")
    }

    internal static let stageContextMenuPasteTimeoutSeconds: TimeInterval = 0.35

    /// Stage-gated primary paste executor:
    /// - When `isParkedOnVirtualStage == false` (`keep_behind` / main screen): NEVER calls `AXShowMenu`,
    ///   directly runs `focusAndCollapse` + `postPasteShortcut` and returns `true`.
    /// - When `isParkedOnVirtualStage == true`: tries `350ms` context-menu `Paste / 粘贴`; on failure or
    ///   timeout, cancels open menus via `AXCancel` and returns `false` so `ClipboardGuard`'s `fallbackPaste`
    ///   runs only after verifying no human `⌘C` occurred.
    internal static func executeStageGatedPrimaryPaste(
        isParkedOnVirtualStage: Bool,
        focusAndCollapse: () -> Void,
        tryContextMenuPasteWithin350ms: () async -> Bool,
        cancelOpenContextMenu: () -> Void,
        postPasteShortcut: () async -> Void
    ) async -> Bool {
        focusAndCollapse()
        guard isParkedOnVirtualStage else {
            await postPasteShortcut()
            return true
        }
        if await tryContextMenuPasteWithin350ms() { return true }
        cancelOpenContextMenu()
        return false
    }

    internal enum ContextMenuPastePollResult<Item: Equatable>: Equatable {
        case matched(Item)
        case aborted
    }

    internal static func pollContextMenuPasteOutcome<Item: Equatable>(
        timeout: TimeInterval = stageContextMenuPasteTimeoutSeconds,
        pollNanoseconds: UInt64 = 25_000_000,
        isTokenFinished: () -> Bool,
        inspectMenus: () -> (menuCount: Int, matchedItem: Item?)
    ) async -> ContextMenuPastePollResult<Item> {
        let result = try? await awaitCondition(
            timeout: timeout,
            pollNanoseconds: pollNanoseconds,
            evaluateFirst: false
        ) { () -> ContextMenuPastePollResult<Item>? in
            let state = inspectMenus()
            if let hit = state.matchedItem { return .matched(hit) }
            if isTokenFinished() && state.menuCount == 0 { return .aborted }
            return nil
        }
        return result ?? .aborted
    }

    private func tryComposerContextMenuPaste(
        on composer: AXUIElement, appEl: AXUIElement, window: AXUIElement
    ) async -> Bool {
        let token = ax.showMenuAsync(composer, timeout: 0.45)
        let polled = await Self.pollContextMenuPasteOutcome(
            isTokenFinished: { token.isFinished },
            inspectMenus: {
                let menus = self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: composer)
                let hit = self.ax.findPopupMenuItems(in: menus, requirePathValue: false).first {
                    GeminiSelectors.isPasteMenuItem($0.node)
                }.map { AXElementHandle($0.element) }
                return (menus.count, hit)
            }
        )
        guard case .matched(let pasteHandle) = polled else {
            _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: composer)
            return false
        }
        ax.setMessagingTimeout(pasteHandle.element, seconds: 0.5)
        let accepted = Self.isPressAccepted(ax.press(pasteHandle.element))
        if !accepted {
            _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: composer)
        }
        return accepted
    }

    internal func pasteReferenceImage(
        atPath imagePath: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws -> [URL] {
        try await pasteReferenceImageWithOutcome(
            atPath: imagePath, in: window, appEl: appEl, pid: pid
        ).stagedURLs
    }

    internal func pasteReferenceImageWithOutcome(
        atPath imagePath: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws -> (stagedURLs: [URL], clipboardRestored: Bool) {
        let pasteFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        defer {
            FocusGuard.restoreIfStolen(
                pasteFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
        let beforeCount = await countComposerAttachments(in: window)
        guard
            let initialComposer = try await Self.awaitCondition(
                timeout: 2.0, pollNanoseconds: 60_000_000,
                {
                    let pane = self.ax.findRightPaneElement(in: window) ?? window
                    return self.findComposerLiveElement(in: pane)
                        ?? self.findComposerLiveElement(in: window)
                })
        else {
            throw DriverError.unavailable(
                "Could not find Gemini composer input for reference image paste.")
        }
        let axClient = self.ax
        let winHandle = AXElementHandle(window)
        let appHandle = AXElementHandle(appEl)
        let initialCompHandle = AXElementHandle(initialComposer)
        let resolveActiveComposer: @Sendable (Int) -> AXElementHandle = { attempt in
            if attempt == 0 { return initialCompHandle }
            let pane = axClient.findRightPaneElement(in: winHandle.element) ?? winHandle.element
            let refreshed =
                self.findComposerLiveElement(in: pane)
                ?? self.findComposerLiveElement(in: winHandle.element)
                ?? initialCompHandle.element
            return AXElementHandle(refreshed)
        }
        var stagedURLs: [URL] = []
        let attached: Bool
        var clipboardRestored = false
        do {
            let outcome = try await clipboardGuard.executeReferenceImagePasteTransaction(
                imagePath: imagePath,
                skipIdleWait: false,
                triggerPaste: { attempt in
                    let comp = resolveActiveComposer(attempt)
                    let parkedOnStage = await self.isGeminiParkedOnVirtualStage()
                    return await Self.executeStageGatedPrimaryPaste(
                        isParkedOnVirtualStage: parkedOnStage,
                        focusAndCollapse: {
                            _ = axClient.setFocused(comp.element)
                            _ = axClient.collapseSelectionToEnd(on: comp.element)
                        },
                        tryContextMenuPasteWithin350ms: {
                            await self.tryComposerContextMenuPaste(
                                on: comp.element, appEl: appHandle.element, window: winHandle.element)
                        },
                        cancelOpenContextMenu: {
                            _ = axClient.cancelOpenMenus(
                                appEl: appHandle.element, window: winHandle.element,
                                anchor: comp.element)
                        },
                        postPasteShortcut: {
                            await axClient.postPasteShortcutToPidAsync(pid)
                        }
                    )
                },
                fallbackPaste: { attempt in
                    let comp = resolveActiveComposer(attempt)
                    let allowEsc = !self.windowPositioner.isGeminiFrontmost()
                    await axClient.dismissMenuSafelyAsync(
                        appEl: appHandle.element, window: winHandle.element,
                        anchor: comp.element, pid: pid, allowEscapeFallback: allowEsc)
                    _ = axClient.setFocused(comp.element)
                    _ = axClient.collapseSelectionToEnd(on: comp.element)
                    await axClient.postPasteShortcutToPidAsync(pid)
                },
                hasMountedOrUploading: {
                    await self.countComposerAttachments(in: winHandle.element) >= beforeCount + 1
                },
                isUploading: {
                    await self.hasComposerAttachmentUploading(in: winHandle.element)
                }
            )
            stagedURLs.append(outcome.stagedFileURL)
            clipboardRestored = outcome.clipboardRestored
            if outcome.mountedOrUploading {
                let chipMounted = try await Self.awaitCondition(
                    timeout: Self.defaultAttachmentMountTimeoutSeconds,
                    pollNanoseconds: 80_000_000
                ) { () -> Bool? in
                    await self.countComposerAttachments(in: winHandle.element) >= beforeCount + 1 ? true : nil
                }
                attached = (chipMounted == true)
            } else {
                attached = false
            }
        } catch is CancellationError {
            ImageTranscoder.cleanupStagedReferenceFiles(stagedURLs)
            throw CancellationError()
        } catch ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem {
            ImageTranscoder.cleanupStagedReferenceFiles(stagedURLs)
            let limitLabel = ClipboardGuard.formatSnapshotLimitLabel(
                bytes: clipboardGuard.maxSnapshotBytes)
            throw DriverError.transientWindowLost(
                "User clipboard holds a large or promised item (>\(limitLabel)); "
                    + "deferring reference image paste to protect clipboard."
            )
        } catch {
            ImageTranscoder.cleanupStagedReferenceFiles(stagedURLs)
            throw error
        }
        guard attached else {
            ImageTranscoder.cleanupStagedReferenceFiles(stagedURLs)
            throw DriverError.submissionFailed(
                "Reference image paste did not mount an attachment chip for '\(imagePath)'.")
        }
        return (stagedURLs, clipboardRestored)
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
        return try await withAutomationCriticalSection {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            defer {
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
            }
            guard let running = ax.runningApp() else {
                throw DriverError.unavailable("Gemini.app is not running.")
            }
            let pid = running.processIdentifier
            let appEl = ax.appElement(for: pid)
            let window = try await ax.findMainWindow(appEl: appEl, maxAttempts: 2)
            await state.setCachedWindow(AXElementHandle(window), pid: pid)
            try await ensureConversationSelected(conv.id, in: window, pid: pid)
            let rightPane = ax.findRightPaneElement(in: window) ?? window
            let msgRoot = messageRootElement(in: rightPane)
            let meta = await state.meta(for: conv.id)
            if beforeCardCount > 0 {
                let trailingSnap: AXNode
                do {
                    trailingSnap = try await snapshotLatestMessageWindow(in: msgRoot, window: window)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw DriverError.transientWindowLost(
                        "Failed to verify new image card count before extraction.")
                }
                let trailingCards = GeminiSelectors.countTrailingTurnImageCards(
                    in: trailingSnap, expectedPromptPrefix: meta?.promptPrefix)
                if trailingCards == 0
                    && GeminiSelectors.countAllImageCards(in: trailingSnap) <= beforeCardCount
                {
                    throw DriverError.emptyResponse(
                        "No new generated image card appeared after follow-up (before=\(beforeCardCount)).")
                }
            }
            guard let initialCardEl = await findLatestImageCardElement(in: msgRoot) else {
                throw DriverError.emptyResponse(
                    "Generated image card ('tab_stop_rich_image_card_*') not found in latest assistant turn.")
            }
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            let initialCardHandle = AXElementHandle(initialCardEl)
            let appHandle = AXElementHandle(appEl)
            let winHandle = AXElementHandle(window)
            let axClient = self.ax
            let refreshLatestCardHandle: @Sendable () -> AXElementHandle? = {
                let pane = axClient.findRightPaneElement(in: winHandle.element) ?? winHandle.element
                let root = self.messageRootElement(in: pane)
                return self.findLatestImageCardElementSync(in: root).map(AXElementHandle.init)
            }
            return try await Self.executeImageExtractionWithRetry(
                maxSnapshotBytes: clipboardGuard.maxSnapshotBytes,
                resolveCard: { attempt -> AXElementHandle? in
                    if attempt == 0 { return initialCardHandle }
                    let refreshedPane =
                        axClient.findRightPaneElement(in: winHandle.element) ?? winHandle.element
                    let refreshedRoot = self.messageRootElement(in: refreshedPane)
                    return await self.findLatestImageCardElement(in: refreshedRoot).map(AXElementHandle.init)
                },
                extractWithCard: { activeCardHandle, attempt in
                    if attempt > 0 {
                        _ = await self.clampWindowForPopupMenuIfNeeded(
                            force: false, settleNanoseconds: 30_000_000)
                    }
                    axClient.setMessagingTimeout(activeCardHandle.element, seconds: 0.8)
                    var postScrollCard = activeCardHandle
                    if axClient.scrollToVisible(activeCardHandle.element) == .success
                    {
                        try await Task.sleep(nanoseconds: 25_000_000)
                        let refreshedPane =
                            axClient.findRightPaneElement(in: winHandle.element) ?? winHandle.element
                        let refreshedRoot = self.messageRootElement(in: refreshedPane)
                        if let refreshedEl = await self.findLatestImageCardElement(in: refreshedRoot) {
                            postScrollCard = AXElementHandle(refreshedEl)
                        } else if let syncRefreshed = refreshLatestCardHandle() {
                            postScrollCard = syncRefreshed
                        }
                    }
                    let resolvedCard = postScrollCard
                    let extracted = try await self.clipboardGuard.extractImageToFile(
                        outputPath: outputPath,
                        minShortEdge: minShortEdge,
                        skipIdleWait: true
                    ) {
                        let selection = try await self.selectContextMenuItem(
                            anchor: resolvedCard, refreshAnchor: refreshLatestCardHandle,
                            app: appHandle, window: winHandle, pid: pid,
                            timeout: 1.5, focusBeforeOpen: false, match: GeminiSelectors.isCopyImageMenuItem)
                        guard let copyItemHandle = selection.matchedItem else {
                            axClient.dismissMenuSafely(
                                appEl: appHandle.element, window: winHandle.element,
                                anchor: selection.finalButton.element, pid: pid)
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
                }
            )
        }
    }

    /// Pure trailing-assistant search-root selector shared by async and sync image-card lookups.
    internal static func selectTrailingImageCardSearchRoots<Element>(
        messageRoot: Element,
        trailingRows: [Element],
        rowSnapshots: [AXNode]
    ) -> [Element] {
        guard !trailingRows.isEmpty else { return [messageRoot] }
        guard rowSnapshots.count == trailingRows.count else { return trailingRows }
        let range = GeminiSelectors.sliceTrailingAssistantRowIndices(in: rowSnapshots)
        return range.isEmpty ? [] : Array(trailingRows[range])
    }

    private func findLastRichImageCard(in roots: [AXUIElement]) -> AXUIElement? {
        var lastCard: AXUIElement?
        for root in roots {
            if let hit = ax.findAllElements(
                in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false,
                matching: GeminiSelectors.isRichImageCard
            ).last {
                lastCard = hit
            }
        }
        return lastCard
    }

    /// P4 mitigation: isolates trailing assistant rows after the last user message row so multi-turn
    /// reuse of `tab_stop_rich_image_card_0` always targets the latest turn's image card.
    internal func findLatestImageCardElement(in msgRoot: AXUIElement) async -> AXUIElement? {
        let sliced = await resolveTrailingAssistantRowElements(in: msgRoot, rowSnapshotDepth: 8)
        let roots = sliced.hasRows ? sliced.activeRows : [msgRoot]
        return roots.isEmpty ? nil : findLastRichImageCard(in: roots)
    }

    internal func findLatestImageCardElementSync(in msgRoot: AXUIElement) -> AXUIElement? {
        let trailingRows = ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 8)
        let rowSnaps =
            trailingRows.isEmpty
            ? [] : ax.snapshotTrailingMessageRows(in: msgRoot, trailingCount: 8, maxDepth: 8)
        let roots = Self.selectTrailingImageCardSearchRoots(
            messageRoot: msgRoot, trailingRows: trailingRows, rowSnapshots: rowSnaps)
        return roots.isEmpty ? nil : findLastRichImageCard(in: roots)
    }

    private func selectContextMenuItem(
        anchor: AXElementHandle, refreshAnchor: (() -> AXElementHandle?)? = nil,
        app: AXElementHandle, window: AXElementHandle, pid: pid_t,
        timeout: Float, focusBeforeOpen: Bool, match: @escaping @Sendable (AXNode) -> Bool
    ) async throws -> (
        matchedItem: AXElementHandle?, finalButton: AXElementHandle, finalToken: AXAsyncPressToken?
    ) {
        let axClient = self.ax
        let sel = try await driveFolderPopupSelection(
            initialButton: anchor,
            refreshButton: refreshAnchor ?? { anchor },
            openMenu: { handle in
                if focusBeforeOpen { _ = axClient.setFocused(handle.element) }
                return axClient.showMenuAsync(handle.element, timeout: timeout)
            },
            pollMenu: { handle in
                let menus = axClient.findOpenPopupMenus(
                    appEl: app.element, window: window.element, anchor: handle.element)
                let item = axClient.findPopupMenuItems(in: menus, requirePathValue: false).first {
                    match($0.node)
                }.map { AXElementHandle($0.element) }
                return (menus.count, item)
            },
            cleanupFailedAttempt: { handle, _ in
                axClient.dismissMenuSafely(
                    appEl: app.element, window: window.element, anchor: handle.element,
                    pid: pid)
            }
        )
        return (sel.matchedItem, sel.finalButton, sel.finalToken)
    }
}
