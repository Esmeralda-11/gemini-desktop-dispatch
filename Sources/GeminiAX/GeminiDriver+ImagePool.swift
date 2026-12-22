@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import os

extension GeminiDriver {
    // MARK: - Native Desktop Image Generation & Extraction (Plan E)

    private func rightPane(in window: AXUIElement) -> AXUIElement {
        ax.findRightPaneElement(in: window) ?? window
    }

    internal static func awaitAspectRatioButtonAfterWakeup<Button>(
        timeout: TimeInterval = 1.5, pollNanoseconds: UInt64 = 60_000_000,
        findButton: () -> Button?, writeWakeupPrompt: () -> Void
    ) async throws -> Button? {
        if let existing = findButton() { return existing }
        writeWakeupPrompt()
        return try await awaitCondition(timeout: timeout, pollNanoseconds: pollNanoseconds, evaluateFirst: true) {
            findButton()
        }
    }

    internal func configureImageGenerationIfNeeded(
        _ options: ImageGenerationOptions, promptText: String, expectedConversationId: String? = nil,
        in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        try await ensureGenerateImageToolEnabled(
            expectedConversationId: expectedConversationId, in: window, appEl: appEl, pid: pid)
        guard let rawRatio = options.aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRatio.isEmpty
        else { return }
        if !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try await Self.awaitAspectRatioButtonAfterWakeup(
                findButton: {
                    self.findComposerToolbarLiveButton(
                        in: self.rightPane(in: window), matching: GeminiSelectors.isAspectRatioButton)
                },
                writeWakeupPrompt: {
                    let pane = self.rightPane(in: window)
                    guard let composer = self.findComposerLiveElement(in: pane)
                        ?? self.findComposerLiveElement(in: window) else { return }
                    _ = self.ax.setFocused(composer)
                    _ = try? self.ax.setValue(promptText, on: composer)
                    _ = self.ax.collapseSelectionToEnd(on: composer)
                })
        }
        try await ensureAspectRatioSelected(rawRatio, in: window, appEl: appEl, pid: pid)
    }

    internal enum PopupMenuAttemptAction<Output> {
        case finish(Output)
        case retryOrFail
    }

    internal static let overflowRetryBackoffNanoseconds: UInt64 = 80_000_000

    internal static func drivePopupMenuLoop<Button, Item, Output>(
        initialButton: Button, initialMaxAttempts: Int, expandToThreeOnFlashKill: Bool,
        pollIntervalsNanoseconds: [UInt64], mouseClickBackoffNanoseconds: UInt64,
        recentMouseClickAgeSeconds: () -> Double, clampBeforeAttempt: (Bool) async -> Bool,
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
        if await clampBeforeAttempt(false), let refreshed = refreshButton() { activeButton = refreshed }
        var attemptLimit = max(1, initialMaxAttempts)
        var attempt = 0
        while attempt < attemptLimit {
            try Task.checkCancellation()
            if let earlyOut = await shouldFinishBeforeAttempt?(attempt, activeButton) { return earlyOut }
            let token = openMenu(activeButton)
            var sawAnyMenu = false
            var lastMenuCount = 0
            var matchedItem: Item?
            for delayNs in pollIntervalsNanoseconds {
                try Task.checkCancellation()
                if token.didOverflow { break }
                if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
                if token.didOverflow { break }
                let polled = pollMenu(activeButton)
                lastMenuCount = polled.menuCount
                if polled.menuCount > 0 { sawAnyMenu = true }
                if let hit = polled.matchedItem {
                    matchedItem = hit
                    break
                }
                let tokenFailed = token.resultError.map { !AXClient.isActionPotentiallyDelivered($0) } ?? false
                if token.isFinished && polled.menuCount == 0 && (sawAnyMenu || tokenFailed) { break }
            }
            if matchedItem == nil && expandToThreeOnFlashKill && sawAnyMenu && lastMenuCount == 0 && attemptLimit < 3 {
                attemptLimit = 3
            }
            switch try await onPollEnded(
                attempt, attemptLimit, activeButton, token, sawAnyMenu, lastMenuCount, matchedItem)
            {
            case .finish(let out): return out
            case .retryOrFail:
                guard attempt + 1 < attemptLimit else { return nil }
                cleanupAttempt(activeButton, token)
                let backoffNs: UInt64 = token.didOverflow ? overflowRetryBackoffNanoseconds
                    : ((mouseClickBackoffNanoseconds > 0 && recentMouseClickAgeSeconds() < 0.20)
                        ? mouseClickBackoffNanoseconds : 0)
                if backoffNs > 0 {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: backoffNs)
                }
                _ = await clampBeforeAttempt(true)
                if let refreshed = refreshButton() { activeButton = refreshed }
                attempt += 1
            }
        }
        return nil
    }

    /// Drives up to `maxAttempts` (default 3) idempotent popup-menu selections with post-condition
    /// verification, eliminating `AXError.cannotComplete` / `-25200` pseudo-success and flash-dismissal drop-offs.
    internal static func driveVerifiedPopupMenuSelection<Button, Item>(
        initialButton: Button, maxAttempts: Int = 3,
        pollIntervalsNanoseconds: [UInt64] = folderMenuPollIntervalsNanoseconds,
        settleNanoseconds: UInt64 = 20_000_000, verifyTimeoutSeconds: TimeInterval = 0.45,
        finalVerifyTimeoutSeconds: TimeInterval = 1.5, verifyPollNanoseconds: UInt64 = 50_000_000,
        verifySinglePass: Bool = false, fastProbeTimeoutSeconds: TimeInterval = 0.10,
        fastProbePollNanoseconds: UInt64 = 30_000_000, mouseClickBackoffNanoseconds: UInt64 = 160_000_000,
        recentMouseClickAgeSeconds: () -> Double = { GeminiDriver.recentGlobalMouseClickSeconds() },
        clampBeforeAttempt: (Bool) async -> Bool = { _ in false },
        refreshButton: () -> Button?, openMenu: (Button) -> AXAsyncPressToken,
        pollMenu: (Button) -> (menuCount: Int, matchedItem: Item?), pressItem: (Item) -> AXError,
        verifyEffect: (() async -> Bool)?, fastVerifyEffect: (() async -> Bool)? = nil,
        isMenuStillOpen: ((Button) -> Bool)? = nil, cleanupAttempt: (Button, AXAsyncPressToken?) -> Void,
        notFoundError: () -> Error, pressFailedMessage: (AXError) -> String
    ) async throws -> (finalButton: Button, finalToken: AXAsyncPressToken?) {
        var lastPressError: AXError?
        let out: (finalButton: Button, finalToken: AXAsyncPressToken?)? = try await drivePopupMenuLoop(
            initialButton: initialButton, initialMaxAttempts: maxAttempts, expandToThreeOnFlashKill: false,
            pollIntervalsNanoseconds: pollIntervalsNanoseconds,
            mouseClickBackoffNanoseconds: mouseClickBackoffNanoseconds,
            recentMouseClickAgeSeconds: recentMouseClickAgeSeconds, clampBeforeAttempt: clampBeforeAttempt,
            refreshButton: refreshButton,
            shouldFinishBeforeAttempt: { attempt, button in
                guard attempt > 0, let verifyEffect, await verifyEffect() else { return nil }
                return (button, nil)
            },
            openMenu: openMenu, pollMenu: pollMenu, cleanupAttempt: { btn, tok in cleanupAttempt(btn, tok) }
        ) { attempt, budget, button, token, sawAnyMenu, lastMenuCount, matchedItem in
            if attempt > 0, let verifyEffect, await verifyEffect() {
                cleanupAttempt(button, token)
                return .finish((button, nil))
            }
            guard let item = matchedItem else {
                if token.didOverflow {
                    if attempt + 1 >= budget {
                        cleanupAttempt(button, token)
                        throw DriverError.submissionFailed(
                            "Popup menu open aborted due to AX bounded work-pool overflow.")
                    }
                    return .retryOrFail
                }
                if (sawAnyMenu && lastMenuCount > 0) || attempt + 1 >= budget {
                    cleanupAttempt(button, token)
                    throw notFoundError()
                }
                return .retryOrFail
            }
            let pressErr = pressItem(item)
            lastPressError = pressErr
            if AXClient.isActionPotentiallyDelivered(pressErr) {
                guard let verifyEffect else {
                    if pressErr == .success {
                        if settleNanoseconds > 0 { try await Task.sleep(nanoseconds: settleNanoseconds) }
                        return .finish((button, token))
                    }
                    if attempt + 1 >= budget { cleanupAttempt(button, token) }
                    return .retryOrFail
                }
                if pressErr != .success && fastProbeTimeoutSeconds > 0 {
                    let probeVerify = fastVerifyEffect ?? verifyEffect
                    let stepSec = max(0.01, Double(fastProbePollNanoseconds) / 1_000_000_000)
                    let rounds = max(1, Int(ceil(fastProbeTimeoutSeconds / stepSec)))
                    var menuClosed = false
                    for round in 0...rounds {
                        if await probeVerify() { return .finish((button, token)) }
                        if let isMenuStillOpen, !isMenuStillOpen(button) {
                            menuClosed = true
                            break
                        }
                        if round < rounds {
                            try Task.checkCancellation()
                            try await Task.sleep(nanoseconds: fastProbePollNanoseconds)
                        }
                    }
                    if let isMenuStillOpen, !menuClosed, isMenuStillOpen(button) {
                        cleanupAttempt(button, token)
                        return .retryOrFail
                    }
                }
                if settleNanoseconds > 0 { try await Task.sleep(nanoseconds: settleNanoseconds) }
                let probeWindow = (attempt + 1 == budget) ? finalVerifyTimeoutSeconds : verifyTimeoutSeconds
                let confirmed = verifySinglePass
                    ? await verifyEffect()
                    : ((try await awaitCondition(
                        timeout: probeWindow, pollNanoseconds: verifyPollNanoseconds, evaluateFirst: true
                    ) { await verifyEffect() ? true : nil }) == true)
                if confirmed { return .finish((button, token)) }
            }
            if attempt + 1 >= budget { cleanupAttempt(button, token) }
            return .retryOrFail
        }
        if let out { return out }
        throw DriverError.submissionFailed(pressFailedMessage(lastPressError ?? .cannotComplete))
    }

    internal func openMenuAndPressMatchedItem(
        initialButton: AXUIElement, refreshButton: () -> AXUIElement?, requirePathValue: Bool,
        itemMatches: (AXNode) -> Bool, notFoundError: @autoclosure () -> Error,
        pressFailedMessage: (AXError) -> String, settleNanoseconds: UInt64 = 20_000_000,
        verifyTimeoutSeconds: TimeInterval = 0.45, finalVerifyTimeoutSeconds: TimeInterval = 1.5,
        verifySinglePass: Bool = false, verifyEffect: (() async -> Bool)? = nil,
        fastVerifyEffect: (() async -> Bool)? = nil, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        var activeBtn = initialButton
        let menuFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var activeToken: AXAsyncPressToken?
        var menuClosedCleanly = false
        defer {
            if activeToken != nil && !menuClosedCleanly {
                ax.dismissMenuSafely(appEl: appEl, window: window, anchor: activeBtn, pid: pid)
            }
            FocusGuard.restoreIfStolen(menuFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        let outcome = try await Self.driveVerifiedPopupMenuSelection(
            initialButton: activeBtn, maxAttempts: 3, settleNanoseconds: settleNanoseconds,
            verifyTimeoutSeconds: verifyTimeoutSeconds, finalVerifyTimeoutSeconds: finalVerifyTimeoutSeconds,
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
                let item = self.ax.findPopupMenuItems(in: menus, requirePathValue: requirePathValue)
                    .first { itemMatches($0.node) }?.element
                return (menus.count, item)
            },
            pressItem: {
                self.ax.setMessagingTimeout($0, seconds: 1.0)
                return self.ax.press($0)
            },
            verifyEffect: verifyEffect, fastVerifyEffect: fastVerifyEffect,
            isMenuStillOpen: { !self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: $0).isEmpty },
            cleanupAttempt: { btn, _ in
                self.ax.dismissMenuSafely(appEl: appEl, window: window, anchor: btn, pid: pid)
                activeToken = nil
            },
            notFoundError: { notFoundError() }, pressFailedMessage: pressFailedMessage)
        activeBtn = outcome.finalButton
        activeToken = outcome.finalToken
        if !ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: activeBtn).isEmpty {
            await ax.dismissMenuSafelyAsync(appEl: appEl, window: window, anchor: activeBtn, pid: pid)
        }
        menuClosedCleanly = true
    }

    internal func clearActiveImageGenToolIfPresent(in window: AXUIElement) async {
        let pane = rightPane(in: window)
        guard let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1),
            GeminiSelectors.hasActiveGenerateImageChip(in: snap),
            let removeBtn = ax.findFirstElement(
                in: pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true,
                matching: GeminiSelectors.isRemoveImageToolButton)
        else { return }
        _ = ax.press(removeBtn)
        try? await Task.sleep(nanoseconds: 180_000_000)
    }

    internal static func validatePostImageToolActivation(
        expectedConversationId: String?, hasActiveMessageRows: Bool, selectedConversationId: String?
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

    internal static func driveEnsureGenerateImageToolEnabled(
        isChipAlreadyActive: () async throws -> Bool,
        activateViaToolsPopupMenu: () async throws -> Void,
        awaitChipActive: () async throws -> Bool
    ) async throws {
        try Task.checkCancellation()
        if try await isChipAlreadyActive() { return }
        try await activateViaToolsPopupMenu()
        guard try await awaitChipActive() else {
            throw DriverError.submissionFailed("Generate image tool did not activate after clicking menu item.")
        }
    }

    internal func findPreferredToolsToolbarLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        findComposerToolbarLiveButton(in: rightPane, matching: GeminiSelectors.isExplicitToolsMenuButton)
            ?? findComposerToolbarLiveButton(in: rightPane, matching: GeminiSelectors.isFallbackAttachToolsMenuButton)
    }

    internal func ensureGenerateImageToolEnabled(
        expectedConversationId: String? = nil, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        let isChipActiveNow: () async -> Bool = {
            let snap = try? await self.ax.snapshotTree(
                self.rightPane(in: window), maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
            return snap.map(GeminiSelectors.hasActiveGenerateImageChip) ?? false
        }
        let findToolsBtn = { self.findPreferredToolsToolbarLiveButton(in: self.rightPane(in: window)) }
        try await Self.driveEnsureGenerateImageToolEnabled(
            isChipAlreadyActive: {
                try Task.checkCancellation()
                return await isChipActiveNow()
            },
            activateViaToolsPopupMenu: {
                guard let activeToolsBtn = try await Self.awaitCondition(
                    timeout: 1.5, pollNanoseconds: 60_000_000, findToolsBtn)
                else { throw DriverError.unavailable("Gemini Tools menu button not found for Generate image.") }
                try await self.openMenuAndPressMatchedItem(
                    initialButton: activeToolsBtn, refreshButton: findToolsBtn, requirePathValue: false,
                    itemMatches: GeminiSelectors.isGenerateImageMenuItem,
                    notFoundError: DriverError.unavailable("Generate image item not found in Gemini Tools menu."),
                    pressFailedMessage: { "Failed to enable Generate image tool (AXError \($0.rawValue))." },
                    settleNanoseconds: 25_000_000, verifyTimeoutSeconds: 1.8, finalVerifyTimeoutSeconds: 2.2,
                    verifyEffect: isChipActiveNow, in: window, appEl: appEl, pid: pid)
            },
            awaitChipActive: {
                (try await Self.awaitCondition(timeout: 1.8, pollNanoseconds: 60_000_000) {
                    await isChipActiveNow() ? true : nil
                }) == true
            })
        let selectedConvId = readSidebarConversations(
            in: window, rowLimit: Self.sidebarOutlineRowLimit
        ).first(where: \.selected)?.id
        try Self.validatePostImageToolActivation(
            expectedConversationId: expectedConversationId,
            hasActiveMessageRows: hasActiveMessageRows(in: rightPane(in: window), window: window),
            selectedConversationId: selectedConvId)
    }

    internal static func verifyAppliedAspectRatioOrMenuMark(
        targetRatio: String, readButtonRatio: () -> String?, probeMenuItemMarkChar: () async -> String?
    ) async -> Bool {
        if let applied = readButtonRatio() { return applied == targetRatio }
        return GeminiSelectors.hasSelectedMenuItemMarkChar(await probeMenuItemMarkChar())
    }

    internal static func verifyAspectRatioSelectionAfterPress(
        targetRatio: String, readOnlyTimeoutSeconds: TimeInterval = 0.30,
        readOnlyPollNanoseconds: UInt64 = 50_000_000, readButtonRatio: () -> String?,
        probeMenuItemMarkCharOnce: () async -> String?
    ) async -> Bool {
        var lastObserved: String?
        let matchedReadOnly = try? await awaitCondition(
            timeout: readOnlyTimeoutSeconds, pollNanoseconds: readOnlyPollNanoseconds, evaluateFirst: true
        ) { () -> Bool? in
            guard let applied = readButtonRatio() else { return nil }
            lastObserved = applied
            return applied == targetRatio ? true : nil
        }
        if matchedReadOnly == true { return true }
        return await verifyAppliedAspectRatioOrMenuMark(
            targetRatio: targetRatio, readButtonRatio: { lastObserved ?? readButtonRatio() },
            probeMenuItemMarkChar: probeMenuItemMarkCharOnce)
    }

    private func probeAspectRatioMenuMarkChar(
        targetRatio: String, button: AXUIElement, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async -> String? {
        let token = ax.pressAsync(button, timeout: 1.2)
        let matchedItem = try? await Self.awaitCondition(
            timeout: 0.6, pollNanoseconds: 30_000_000, evaluateFirst: false
        ) { () -> AXUIElement? in
            if token.didOverflow { throw CancellationError() }
            let menus = self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: button)
            if let item = self.ax.findPopupMenuItems(in: menus, requirePathValue: false).first(
                where: { GeminiSelectors.matchesAspectRatioOption($0.node, targetRatio: targetRatio) }
            )?.element { return item }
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
        let findRatioBtn = {
            self.findComposerToolbarLiveButton(
                in: self.rightPane(in: window), matching: GeminiSelectors.isAspectRatioButton)
        }
        let readButtonRatio: () -> String? = {
            findRatioBtn().flatMap {
                GeminiSelectors.extractAppliedAspectRatio(from: self.ax.snapshotNodeSync($0, maxDepth: 3))
            }
        }
        guard let activeRatioBtn = try await Self.awaitCondition(
            timeout: 1.8, pollNanoseconds: 60_000_000, findRatioBtn)
        else { throw DriverError.unavailable("Gemini aspect ratio selector not found.") }
        if readButtonRatio() == targetRatio { return }
        let isTargetRatioApplied: () async -> Bool = {
            await Self.verifyAspectRatioSelectionAfterPress(
                targetRatio: targetRatio, readButtonRatio: readButtonRatio,
                probeMenuItemMarkCharOnce: {
                    guard let btn = findRatioBtn() else { return nil }
                    return await self.probeAspectRatioMenuMarkChar(
                        targetRatio: targetRatio, button: btn, in: window, appEl: appEl, pid: pid)
                })
        }
        try await openMenuAndPressMatchedItem(
            initialButton: activeRatioBtn, refreshButton: findRatioBtn, requirePathValue: false,
            itemMatches: { GeminiSelectors.matchesAspectRatioOption($0, targetRatio: targetRatio) },
            notFoundError: DriverError.submissionFailed(
                "Aspect ratio option '\(targetRatio)' not found in Gemini menu."),
            pressFailedMessage: { "Failed to select aspect ratio '\(targetRatio)' (AXError \($0.rawValue))." },
            settleNanoseconds: 20_000_000, verifySinglePass: true, verifyEffect: isTargetRatioApplied,
            fastVerifyEffect: { readButtonRatio() == targetRatio }, in: window, appEl: appEl, pid: pid)
    }

    private func snapshotComposerPane(in window: AXUIElement) async -> AXNode? {
        try? await ax.snapshotTree(
            rightPane(in: window), maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
    }

    internal func countComposerAttachments(in window: AXUIElement) async -> Int {
        await snapshotComposerPane(in: window).map(GeminiSelectors.countComposerImageAttachments) ?? 0
    }

    /// Testable attachment removal driver: if a custom action returns non-`.success` on pass 0
    /// and the attachment count does not drop, subsequent passes bypass custom actions to press
    /// the explicit remove button directly.
    internal static func driveComposerAttachmentRemoval(
        maxPasses: Int = 8, countAttachments: () async -> Int,
        tryCustomAction: () async -> AXError?, tryExplicitRemoveButton: () async -> AXError?,
        awaitCountDrop: (_ beforeCount: Int) async -> Bool
    ) async {
        var skipCustomAction = false
        for _ in 0..<max(1, maxPasses) {
            let beforeCount = await countAttachments()
            guard beforeCount > 0 else { return }
            var triggered = false
            var usedNonSuccessCustom = false
            if !skipCustomAction, let err = await tryCustomAction(), AXClient.isActionPotentiallyDelivered(err) {
                triggered = true
                usedNonSuccessCustom = (err != .success)
            }
            if !triggered, let err = await tryExplicitRemoveButton(), AXClient.isActionPotentiallyDelivered(err) {
                triggered = true
            }
            guard triggered else { return }
            if !(await awaitCountDrop(beforeCount)) && usedNonSuccessCustom { skipCustomAction = true }
        }
    }

    internal func removeComposerAttachmentsIfPresent(in window: AXUIElement) async {
        func findButtons() -> [AXUIElement] {
            ax.findAllElements(
                in: rightPane(in: window), maxDepth: 10, outlineRowLimit: 1,
                skipMessageListRows: true, skipRoles: Self.nonControlRoles) { $0.role == "AXButton" }
        }
        await Self.driveComposerAttachmentRemoval(
            maxPasses: 8, countAttachments: { await self.countComposerAttachments(in: window) },
            tryCustomAction: {
                for btn in findButtons()
                where GeminiSelectors.isPreviewAttachmentButton(self.ax.readShallowNode(btn)) {
                    guard let action = GeminiSelectors.matchingRemoveAttachmentActionName(
                        in: self.ax.copyActionNames(btn)) else { continue }
                    let err = self.ax.performAction(btn, action)
                    if AXClient.isActionPotentiallyDelivered(err) { return err }
                }
                return nil
            },
            tryExplicitRemoveButton: {
                let folderChip = (await self.snapshotComposerPane(in: window))
                    .flatMap(GeminiSelectors.detectAttachedFolderName)?.lowercased()
                let buttons = findButtons()
                for (idx, btn) in buttons.enumerated()
                where GeminiSelectors.isRemoveAttachmentButton(self.ax.readShallowNode(btn)) {
                    if let folderChip, idx + 1 < buttons.count {
                        let next = (self.ax.readShallowNode(buttons[idx + 1]).primaryLabel ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if next == folderChip { continue }
                    }
                    let err = self.ax.press(btn)
                    if AXClient.isActionPotentiallyDelivered(err) { return err }
                }
                return nil
            },
            awaitCountDrop: { beforeCount in
                (try? await Self.awaitCondition(timeout: 0.8, pollNanoseconds: 50_000_000, evaluateFirst: false) {
                    await self.countComposerAttachments(in: window) < beforeCount ? true : nil
                }) == true
            })
    }

    internal func hasComposerAttachmentUploading(in window: AXUIElement) async -> Bool {
        await snapshotComposerPane(in: window).map(GeminiSelectors.hasAttachmentUploadingIndicator) ?? false
    }

    internal static let defaultAttachmentMountTimeoutSeconds: TimeInterval = 6.0

    internal static func shouldRetryImageExtractionInCall(_ error: Error, attempt: Int) -> Bool {
        guard !(error is CancellationError), attempt == 0 else { return false }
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
                throw lastError ?? DriverError.emptyResponse(
                    "Generated image card ('tab_stop_rich_image_card_*') not found in latest assistant turn.")
            }
            do {
                return try await extractWithCard(card, attempt)
            } catch is CancellationError { throw CancellationError() }
            catch ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem {
                throw DriverError.transientWindowLost(
                    "User clipboard holds a large or promised item (>\(limitLabel)); "
                        + "deferring image extraction to protect clipboard.")
            } catch {
                lastError = error
                guard shouldRetryImageExtractionInCall(error, attempt: attempt) else { throw error }
                if retrySleepNanoseconds > 0 { try await Task.sleep(nanoseconds: retrySleepNanoseconds) }
            }
        }
        throw lastError ?? DriverError.emptyResponse("Failed to extract full-resolution generated image.")
    }

    internal static let stageContextMenuPasteTimeoutSeconds: TimeInterval = 0.35

    /// Stage-gated primary paste executor:
    /// - When `isParkedOnVirtualStage == false` (`keep_behind` / main screen): NEVER calls `AXShowMenu`,
    ///   directly runs `focusAndCollapse` + `postPasteShortcut` and returns `true`.
    /// - When `isParkedOnVirtualStage == true`: tries `350ms` context-menu `Paste / 粘贴`; on failure or
    ///   timeout, cancels open menus via `AXCancel` and returns `false` so `ClipboardGuard`'s `fallbackPaste`
    ///   runs only after verifying no human `⌘C` occurred.
    internal static func executeStageGatedPrimaryPaste(
        isParkedOnVirtualStage: Bool, focusAndCollapse: () -> Void,
        tryContextMenuPasteWithin350ms: () async -> Bool,
        cancelOpenContextMenu: () -> Void, postPasteShortcut: () async -> Void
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
        case matched(Item), aborted
    }

    internal enum ContextMenuPastePressDecision: Equatable {
        case accepted, acceptedSlowFallback, failed
    }

    internal static func pollContextMenuPasteOutcome<Item: Equatable>(
        timeout: TimeInterval = stageContextMenuPasteTimeoutSeconds,
        pollNanoseconds: UInt64 = 25_000_000, isTokenOverflowed: () -> Bool = { false },
        isTokenFinished: () -> Bool, inspectMenus: () -> (menuCount: Int, matchedItem: Item?)
    ) async -> ContextMenuPastePollResult<Item> {
        if isTokenOverflowed() { return .aborted }
        let result = try? await awaitCondition(
            timeout: timeout, pollNanoseconds: pollNanoseconds, evaluateFirst: false
        ) { () -> ContextMenuPastePollResult<Item>? in
            if isTokenOverflowed() { return .aborted }
            let state = inspectMenus()
            if let hit = state.matchedItem { return .matched(hit) }
            if isTokenFinished() && state.menuCount == 0 { return .aborted }
            return nil
        }
        return result ?? .aborted
    }

    /// Evaluates a context-menu Paste press with `<= 80ms` (`2 × 35ms`) fast menu-close probing
    /// when `pressErr != .success` is potentially delivered (`-25200` / `.cannotComplete` / etc.).
    internal static func evaluateContextMenuPastePress(
        _ pressErr: AXError, probeStepNanoseconds: UInt64 = 35_000_000, probeRounds: Int = 2,
        isMenuStillOpen: () -> Bool
    ) async -> ContextMenuPastePressDecision {
        if pressErr == .success { return .accepted }
        guard AXClient.isActionPotentiallyDelivered(pressErr) else { return .failed }
        if !isMenuStillOpen() { return .acceptedSlowFallback }
        for _ in 0..<max(1, probeRounds) {
            if probeStepNanoseconds > 0 { try? await Task.sleep(nanoseconds: probeStepNanoseconds) }
            if !isMenuStillOpen() { return .acceptedSlowFallback }
        }
        return .failed
    }

    /// Seals double-paste after attachment mount: exact `beforeCount + 1` succeeds;
    /// `> beforeCount + 1` attempts cleanup and throws if extra chips remain.
    internal static func reconcilePostPasteAttachmentCount(
        beforeCount: Int, imagePath: String,
        readCount: () async -> Int, removeExtraAttachment: () async -> Void
    ) async throws {
        let targetCount = beforeCount + 1
        var liveCount = await readCount()
        guard liveCount > targetCount else { return }
        for _ in 0..<min(4, liveCount - targetCount) {
            await removeExtraAttachment()
            liveCount = await readCount()
            if liveCount <= targetCount { return }
        }
        if liveCount > targetCount {
            throw DriverError.submissionFailed(
                "Duplicate reference image paste detected for '\(imagePath)' "
                    + "(expected \(targetCount) attachments, found \(liveCount)).")
        }
    }

    private func tryComposerContextMenuPaste(
        on composer: AXUIElement, appEl: AXUIElement, window: AXUIElement,
        onSlowFallbackDelay: @Sendable (TimeInterval) -> Void
    ) async -> Bool {
        let token = ax.showMenuAsync(composer, timeout: 0.45)
        let polled = await Self.pollContextMenuPasteOutcome(
            isTokenOverflowed: { token.didOverflow }, isTokenFinished: { token.isFinished },
            inspectMenus: {
                let menus = self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: composer)
                let hit = self.ax.findPopupMenuItems(in: menus, requirePathValue: false)
                    .first { GeminiSelectors.isPasteMenuItem($0.node) }.map { AXElementHandle($0.element) }
                return (menus.count, hit)
            })
        guard case .matched(let pasteHandle) = polled else {
            _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: composer)
            return false
        }
        ax.setMessagingTimeout(pasteHandle.element, seconds: 0.5)
        let decision = await Self.evaluateContextMenuPastePress(ax.press(pasteHandle.element)) {
            !self.ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: composer).isEmpty
        }
        switch decision {
        case .accepted: return true
        case .acceptedSlowFallback:
            onSlowFallbackDelay(1.2)
            return true
        case .failed:
            _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: composer)
            return false
        }
    }

    internal func pasteReferenceImage(
        atPath imagePath: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws -> [URL] {
        try await pasteReferenceImageWithOutcome(atPath: imagePath, in: window, appEl: appEl, pid: pid).stagedURLs
    }

    internal func pasteReferenceImageWithOutcome(
        atPath imagePath: String, in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws -> (stagedURLs: [URL], clipboardRestored: Bool) {
        let pasteFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        defer { FocusGuard.restoreIfStolen(pasteFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
        _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
        let beforeCount = await countComposerAttachments(in: window)
        let winHandle = AXElementHandle(window)
        let findComposerNow: @Sendable () -> AXUIElement? = {
            self.findComposerLiveElement(in: self.rightPane(in: winHandle.element))
                ?? self.findComposerLiveElement(in: winHandle.element)
        }
        guard let initialComposer = try await Self.awaitCondition(
            timeout: 2.0, pollNanoseconds: 60_000_000, findComposerNow)
        else { throw DriverError.unavailable("Could not find Gemini composer input for reference image paste.") }
        let axClient = self.ax
        let appHandle = AXElementHandle(appEl)
        let initialCompHandle = AXElementHandle(initialComposer)
        let fallbackDelayLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0.36)
        let resolveActiveComposer: @Sendable (Int) -> AXElementHandle = {
            $0 == 0 ? initialCompHandle : AXElementHandle(findComposerNow() ?? initialCompHandle.element)
        }
        var stagedURLs: [URL] = []
        var succeeded = false
        defer { if !succeeded { ImageTranscoder.cleanupStagedReferenceFiles(stagedURLs) } }
        let clipboardRestored: Bool
        let attached: Bool
        do {
            let outcome = try await clipboardGuard.executeReferenceImagePasteTransaction(
                imagePath: imagePath, skipIdleWait: false,
                fallbackTriggerDelayProvider: { fallbackDelayLock.withLock { $0 } },
                triggerPaste: { attempt in
                    fallbackDelayLock.withLock { $0 = 0.36 }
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
                                on: comp.element, appEl: appHandle.element, window: winHandle.element,
                                onSlowFallbackDelay: { delay in fallbackDelayLock.withLock { $0 = delay } })
                        },
                        cancelOpenContextMenu: {
                            _ = axClient.cancelOpenMenus(
                                appEl: appHandle.element, window: winHandle.element, anchor: comp.element)
                        },
                        postPasteShortcut: { await axClient.postPasteShortcutToPidAsync(pid) })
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
                isUploading: { await self.hasComposerAttachmentUploading(in: winHandle.element) })
            stagedURLs.append(outcome.stagedFileURL)
            clipboardRestored = outcome.clipboardRestored
            if outcome.mountedOrUploading {
                let didMount = try await Self.awaitCondition(
                    timeout: Self.defaultAttachmentMountTimeoutSeconds, pollNanoseconds: 80_000_000
                ) { await self.countComposerAttachments(in: winHandle.element) >= beforeCount + 1 ? true : nil }
                attached = (didMount == true)
                if attached {
                    try await Self.reconcilePostPasteAttachmentCount(
                        beforeCount: beforeCount, imagePath: imagePath,
                        readCount: { await self.countComposerAttachments(in: winHandle.element) },
                        removeExtraAttachment: {
                            await self.removeComposerAttachmentsIfPresent(in: winHandle.element)
                        })
                }
            } else { attached = false }
        } catch ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem {
            let limitLabel = ClipboardGuard.formatSnapshotLimitLabel(bytes: clipboardGuard.maxSnapshotBytes)
            throw DriverError.transientWindowLost(
                "User clipboard holds a large or promised item (>\(limitLabel)); "
                    + "deferring reference image paste to protect clipboard.")
        }
        guard attached else {
            throw DriverError.submissionFailed(
                "Reference image paste did not mount an attachment chip for '\(imagePath)'.")
        }
        succeeded = true
        return (stagedURLs, clipboardRestored)
    }

    /// Confirms Copy Image press delivery within `<= 100ms` when `AXPress` returns non-`.success`
    /// but potentially delivered: passes if either the context menu closes or pasteboard `changeCount` advances.
    internal static func confirmCopyImagePressDelivery(
        _ pressErr: AXError, prePressChangeCount: Int,
        probeStepNanoseconds: UInt64 = 30_000_000, probeRounds: Int = 3,
        isMenuStillOpen: () -> Bool, currentChangeCount: () -> Int
    ) async -> Bool {
        if pressErr == .success { return true }
        guard AXClient.isActionPotentiallyDelivered(pressErr) else { return false }
        if !isMenuStillOpen() || currentChangeCount() != prePressChangeCount { return true }
        for _ in 0..<max(1, probeRounds) {
            if probeStepNanoseconds > 0 { try? await Task.sleep(nanoseconds: probeStepNanoseconds) }
            if !isMenuStillOpen() || currentChangeCount() != prePressChangeCount { return true }
        }
        return false
    }

    public func extractLatestImage(
        _ conv: ConversationRef, beforeCardCount: Int, outputPath: String, minShortEdge: Int
    ) async throws -> ExtractedImageResult {
        guard ax.isAXTrusted() else { throw DriverError.unavailable("Accessibility trust is missing.") }
        return try await withAutomationCriticalSection {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            guard let running = ax.runningApp() else { throw DriverError.unavailable("Gemini.app is not running.") }
            let pid = running.processIdentifier
            let appEl = ax.appElement(for: pid)
            let window = try await ax.findMainWindow(appEl: appEl, maxAttempts: 2)
            await state.setCachedWindow(AXElementHandle(window), pid: pid)
            try await ensureConversationSelected(conv.id, in: window, pid: pid)
            let msgRoot = messageRootElement(in: rightPane(in: window))
            let meta = await state.meta(for: conv.id)
            if beforeCardCount > 0 {
                let trailingSnap: AXNode
                do { trailingSnap = try await snapshotLatestMessageWindow(in: msgRoot, window: window) }
                catch is CancellationError { throw CancellationError() }
                catch { throw DriverError.transientWindowLost(
                    "Failed to verify new image card count before extraction.") }
                let trailingCards = GeminiSelectors.countTrailingTurnImageCards(
                    in: trailingSnap, expectedPromptPrefix: meta?.promptPrefix)
                if trailingCards == 0 && GeminiSelectors.countAllImageCards(in: trailingSnap) <= beforeCardCount {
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
            let msgRootNow: @Sendable () -> AXUIElement = {
                self.messageRootElement(in: self.rightPane(in: winHandle.element))
            }
            let dismissMenu: @Sendable (AXUIElement) -> Void = {
                axClient.dismissMenuSafely(appEl: appHandle.element, window: winHandle.element, anchor: $0, pid: pid)
            }
            let refreshLatestCardHandle: @Sendable () -> AXElementHandle? = {
                self.findLatestImageCardElementSync(in: msgRootNow()).map(AXElementHandle.init)
            }
            return try await Self.executeImageExtractionWithRetry(
                maxSnapshotBytes: clipboardGuard.maxSnapshotBytes,
                resolveCard: { attempt -> AXElementHandle? in
                    attempt == 0 ? initialCardHandle
                        : await self.findLatestImageCardElement(in: msgRootNow()).map(AXElementHandle.init)
                },
                extractWithCard: { activeCardHandle, attempt in
                    if attempt > 0 {
                        _ = await self.clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
                    }
                    axClient.setMessagingTimeout(activeCardHandle.element, seconds: 0.8)
                    var postScrollCard = activeCardHandle
                    if axClient.scrollToVisible(activeCardHandle.element) == .success {
                        try await Task.sleep(nanoseconds: 25_000_000)
                        if let refreshed = await self.findLatestImageCardElement(in: msgRootNow())
                            .map(AXElementHandle.init) ?? refreshLatestCardHandle()
                        {
                            postScrollCard = refreshed
                        }
                    }
                    let resolvedCard = postScrollCard
                    let extracted = try await self.clipboardGuard.extractImageToFile(
                        outputPath: outputPath, minShortEdge: minShortEdge, skipIdleWait: true
                    ) {
                        let sel = try await self.driveFolderPopupSelection(
                            initialButton: resolvedCard, refreshButton: refreshLatestCardHandle,
                            openMenu: { axClient.showMenuAsync($0.element, timeout: 1.5) },
                            pollMenu: { handle in
                                let menus = axClient.findOpenPopupMenus(
                                    appEl: appHandle.element, window: winHandle.element, anchor: handle.element)
                                let item = axClient.findPopupMenuItems(in: menus, requirePathValue: false)
                                    .first { GeminiSelectors.isCopyImageMenuItem($0.node) }
                                    .map { AXElementHandle($0.element) }
                                return (menus.count, item)
                            },
                            cleanupFailedAttempt: { handle, _ in dismissMenu(handle.element) })
                        guard let copyItemHandle = sel.matchedItem else {
                            dismissMenu(sel.finalButton.element)
                            throw DriverError.submissionFailed(
                                "Copy image menu item not found in generated image context menu.")
                        }
                        axClient.setMessagingTimeout(copyItemHandle.element, seconds: 1.0)
                        let preCount = self.clipboardGuard.currentPasteboardChangeCount()
                        let err = axClient.press(copyItemHandle.element)
                        let delivered = await Self.confirmCopyImagePressDelivery(
                            err, prePressChangeCount: preCount,
                            isMenuStillOpen: {
                                !axClient.findOpenPopupMenus(
                                    appEl: appHandle.element, window: winHandle.element,
                                    anchor: sel.finalButton.element).isEmpty
                            },
                            currentChangeCount: { self.clipboardGuard.currentPasteboardChangeCount() })
                        guard delivered else {
                            _ = axClient.cancelOpenMenus(
                                appEl: appHandle.element, window: winHandle.element, anchor: sel.finalButton.element)
                            throw DriverError.submissionFailed(
                                "Clipboard did not receive image data after copy action "
                                    + "(Copy image press AXError \(err.rawValue)).")
                        }
                    }
                    return extracted.result
                })
        }
    }

    /// Pure trailing-assistant search-root selector shared by async and sync image-card lookups.
    internal static func selectTrailingImageCardSearchRoots<Element>(
        messageRoot: Element, trailingRows: [Element], rowSnapshots: [AXNode]
    ) -> [Element] {
        guard !trailingRows.isEmpty else { return [messageRoot] }
        guard rowSnapshots.count == trailingRows.count else { return trailingRows }
        let range = GeminiSelectors.sliceTrailingAssistantRowIndices(in: rowSnapshots)
        return range.isEmpty ? [] : Array(trailingRows[range])
    }

    private func findLastRichImageCard(in roots: [AXUIElement]) -> AXUIElement? {
        roots.reversed().compactMap {
            ax.findAllElements(
                in: $0, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false,
                matching: GeminiSelectors.isRichImageCard).last
        }.first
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
        let rowSnaps = trailingRows.isEmpty
            ? [] : ax.snapshotTrailingMessageRows(in: msgRoot, trailingCount: 8, maxDepth: 8)
        let roots = Self.selectTrailingImageCardSearchRoots(
            messageRoot: msgRoot, trailingRows: trailingRows, rowSnapshots: rowSnaps)
        return roots.isEmpty ? nil : findLastRichImageCard(in: roots)
    }
}
