@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    internal func withAutomationCriticalSection<T>(
        op: String, isBackgroundMaintenance: Bool = false, _ body: () async throws -> T
    ) async rethrows -> T {
        _ = op
        return try await automationState.withAutomation(isBackgroundMaintenance: isBackgroundMaintenance, body)
    }

    public func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await FocusGuard.withBatchScope(geminiApp: ax.runningApp()) { try await body() }
    }

    // MARK: - Slot Folder Affinity, Stage Directives & Foreground / Unread-Dot Primitives

    internal static func resolveUnambiguousAuthorizedPath(
        forAttachedChipName chipName: String?, authorizedFolders: [AuthorizedFolderEntry]
    ) -> String? {
        guard let trimmed = chipName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let matches = authorizedFolders.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        return matches.count == 1 ? BookmarkReader.normalizePath(matches[0].path) : nil
    }

    internal func recordAttachedFolderForTesting(_ folderPath: String?, pid: pid_t) async {
        await state.setLastAttachedFolder(folderPath, for: pid)
    }

    internal func cachedAttachedFolder(for pid: pid_t) async -> String? { await state.lastAttachedFolder(for: pid) }

    internal func resolveAttachedFolderHint(pid: pid_t?, passiveChipProbe: () async -> String?) async -> String? {
        guard let pid, pid > 0 else { return nil }
        if let cached = await state.lastAttachedFolder(for: pid) { return cached }
        guard let chipName = await passiveChipProbe(),
            let resolved = Self.resolveUnambiguousAuthorizedPath(
                forAttachedChipName: chipName, authorizedFolders: folderProvider())
        else { return nil }
        await state.setLastAttachedFolder(resolved, for: pid)
        return resolved
    }

    public func currentAttachedFolderHint() async -> String? {
        let running = ax.runningApp()
        return await resolveAttachedFolderHint(pid: running?.processIdentifier) {
            guard ax.isAXTrusted(), let running, !FocusGuard.isAppHidden(running),
                let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false),
                let snap = try? await ax.snapshotTree(
                    ax.findRightPaneElement(in: window) ?? window, maxDepth: 6, outlineRowLimit: 1,
                    skipMessageListRows: true, maxAttempts: 1)
            else { return nil }
            return GeminiSelectors.detectAttachedFolderName(in: snap)
        }
    }

    internal func resolveAccessibleWindow(pid: pid_t, allowUnminimize: Bool = true) async -> AXUIElement? {
        if let cachedWin = await state.cachedWindow(for: pid), ax.isWindowElementAlive(cachedWin.element) {
            if allowUnminimize || !ax.isWindowMinimized(cachedWin.element) {
                return cachedWin.element
            }
        }
        guard
            let found = try? await ax.findMainWindow(
                appEl: ax.appElement(for: pid), maxAttempts: 1, allowUnminimize: allowUnminimize)
        else {
            return nil
        }
        await state.setCachedWindow(AXElementHandle(found), pid: pid)
        return found
    }

    public func isGeminiWindowFrontmost() async -> Bool { windowPositioner.isGeminiFrontmost() }

    public func hasRecallHold() async -> Bool {
        (await stageController?.handle(.status))?.status?.recallHoldReason != nil
    }

    public func systemHIDIdleSeconds() async -> Double? { Self.liveHIDIdleSecondsOrNil() }

    public func isWindowUnparkedOnMainWithStageEnabled() async -> Bool {
        guard let snap = (await stageController?.handle(.status))?.status else { return false }
        return snap.activeMode == .virtualStage && !snap.isGeminiParked && snap.windowState != .cloakedOnStage
    }

    internal func shouldAbortSidebarCleanup(_ shouldAbort: (@Sendable () async -> Bool)?) async -> Bool {
        if Task.isCancelled || windowPositioner.isGeminiFrontmost() { return true }
        if let shouldAbort, await shouldAbort() { return true }
        return false
    }

    internal func recordSubmissionForTesting(
        conversationId: String, promptPrefix: String? = nil, folder: String? = nil,
        pid: pid_t? = nil, beforeSidebarIDs: Set<String> = []
    ) async {
        await state.recordSubmission(
            conversationId: conversationId, promptPrefix: promptPrefix, folder: folder,
            pid: pid, beforeSidebarIDs: beforeSidebarIDs)
    }

    internal func migrateConversationIdForTesting(from oldId: String, to newId: String) async {
        await state.migrateConversationId(from: oldId, to: newId)
    }

    internal func metaPromptPrefixForTesting(_ conversationId: String) async -> String? {
        await state.meta(for: conversationId)?.promptPrefix
    }

    internal func evaluateBackgroundSidebarCleanupAllowed(
        isUserTempChatOrDraft: () async -> Bool = { false }
    ) async -> Bool {
        guard !windowPositioner.isGeminiFrontmost() else { return false }
        guard (await stageController?.handle(.status))?.status?.recallHoldReason == nil else { return false }
        return !(await isUserTempChatOrDraft())
    }

    internal func hasUnsentUserComposerDraft(in window: AXUIElement) -> Bool {
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        guard let composer = findComposerLiveElement(in: rightPane) ?? findComposerLiveElement(in: window) else {
            return false
        }
        return GeminiSelectors.hasUnsentComposerDraft(ax.readShallowNode(composer))
    }

    /// Defers background sidebar cleanup (unread-dot clearing / optional managed Ask deletion) when `Gemini.app`
    /// is not running, hidden, or minimized, or when the user opened a Temporary Chat or left an unsent draft.
    public func shouldDeferBackgroundSidebarCleanup() async -> Bool {
        guard ax.isAXTrusted() else { return false }
        guard let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
        else {
            return windowPositioner is LiveGeminiWindowPositioner
        }
        return isRightPaneShowingUserTemporaryChat(in: window) || hasUnsentUserComposerDraft(in: window)
    }

    internal func canPerformBackgroundSidebarCleanupLocked(in window: AXUIElement) async -> Bool {
        await evaluateBackgroundSidebarCleanupAllowed {
            self.isRightPaneShowingUserTemporaryChat(in: window) || self.hasUnsentUserComposerDraft(in: window)
        }
    }

    internal func evaluateForegroundUserActivity(hidIdleSeconds: Double, probeDraft: () async -> Bool) async -> Bool {
        guard windowPositioner.isGeminiFrontmost() else { return false }
        return
            (hidIdleSeconds.isFinite && hidIdleSeconds >= 0.0
            && hidIdleSeconds < Self.foregroundActiveHIDIdleThresholdSeconds) ? true : await probeDraft()
    }

    public func isUserActivelyUsingGeminiForeground() async -> Bool {
        await evaluateForegroundUserActivity(hidIdleSeconds: Self.liveHIDIdleSeconds()) {
            guard windowPositioner is LiveGeminiWindowPositioner, ax.isAXTrusted(),
                let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
                let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
            else { return false }
            if isRightPaneShowingUserTemporaryChat(in: window) { return true }
            return hasUnsentUserComposerDraft(in: window)
        }
    }

    public func releaseRecallHold(reason: String?) async {
        _ = await stageController?.handle(.releaseHold(reason: reason))
    }

    public func parkWindowOnStageIfEnabled() async {
        if await isUserActivelyUsingGeminiForeground() { return }
        if stagePrefsStore?.loadSavedPrefs()?.backend == StageBackendPreference.none { return }
        guard let snap = (await stageController?.handle(.status))?.status, snap.daemonRunning,
            snap.recallHoldReason == nil, !snap.isGeminiParked,
            snap.stagePrefs?.backend != StageBackendPreference.none
        else { return }
        let stageEligible =
            (snap.activeMode == .virtualStage) || (snap.virtualDisplayAvailable && snap.degradedReason == nil)
        if stageEligible { _ = await stageController?.handle(.park(respectRecallHold: true)) }
    }

    public func recallWindowToMainDisplay(reason: String) async {
        if reason == "needs_approval" || reason == "setup", let running = ax.runningApp(), running.isHidden {
            _ = running.unhide()
        }
        if (await stageController?.handle(.recall(reason: reason)))?.ok == true { return }
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0, winFrame.height > 0,
            let mainDisplay = displayController.onlineDisplays().first(where: \.isMain)
                ?? displayController.onlineDisplays().first,
            !StageTopologyPlanner.isWindowFullyContained(winFrame, within: mainDisplay.frame, inset: 0.0)
        else { return }
        _ = windowPositioner.setGeminiWindowOrigin(
            StageTopologyPlanner.computeRecallWindowOrigin(mainFrame: mainDisplay.frame, windowSize: winFrame.size))
    }

    public func rescueWindowIfOffscreen() async {
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0, winFrame.height > 0 else {
            return
        }
        let onlineFrames = displayController.onlineDisplays().map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        if !onlineFrames.isEmpty
            && StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: onlineFrames)
        {
            await recallWindowToMainDisplay(reason: "offscreen_rescue")
        }
    }


    internal func ensureTaskFolder(_ folder: String?, in window: AXUIElement, appEl: AXUIElement, pid: pid_t)
        async throws -> String?
    {
        let trimmedFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        var authorizedFolders = folderProvider()
        let targetEntry: AuthorizedFolderEntry?
        if let trimmedFolder, !trimmedFolder.isEmpty {
            do {
                targetEntry = try BookmarkReader.validateAuthorizedFolder(
                    trimmedFolder, authorizedFolders: authorizedFolders)
            } catch DriverError.unauthorizedFolder {
                BookmarkReader.invalidateLiveCache()
                authorizedFolders = folderProvider()
                targetEntry = try BookmarkReader.validateAuthorizedFolder(
                    trimmedFolder, authorizedFolders: authorizedFolders)
            }
        } else {
            targetEntry = nil
        }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let currentAttached = GeminiSelectors.detectAttachedFolderName(
            in: try await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true))
        if let targetEntry,
            GeminiSelectors.canFastSkipAttachedFolder(
                currentAttachedName: currentAttached, targetFolder: targetEntry, authorizedFolders: authorizedFolders)
        {
            await state.setLastAttachedFolder(targetEntry.path, for: pid)
            return targetEntry.path
        }
        if currentAttached != nil {
            await state.setLastAttachedFolder(nil, for: pid)
            if let removeBtn = ax.findFirstElement(
                in: rightPane, maxDepth: 6, skipMessageListRows: true,
                matching: {
                    $0.role == "AXButton" && ["remove", "移除"].contains(($0.primaryLabel ?? "").lowercased())
                })
            {
                _ = ax.press(removeBtn)
                _ = await TurnObserver.waitForChange(pid: pid, element: rightPane, timeout: 0.3)
            }
        }
        guard let targetEntry else { return nil }
        let findFolderBtn: () -> AXUIElement? = {
            ax.findFirstElement(
                in: ax.findRightPaneElement(in: window) ?? window, maxDepth: 6, skipMessageListRows: true
            ) {
                $0.role == "AXButton" && ["folder", "folders", "文件夹"].contains(($0.primaryLabel ?? "").lowercased())
            }
        }
        guard let activeFolderBtn = findFolderBtn() else {
            throw DriverError.unavailable("Gemini task-mode folder attach button not found.")
        }
        let normalizedTarget = BookmarkReader.normalizePath(targetEntry.path)
        do {
            try await openMenuAndPressMatchedItem(
                initialButton: activeFolderBtn,
                refreshButton: findFolderBtn,
                requirePathValue: true,
                itemMatches: { GeminiSelectors.matchFolderMenuItem($0, normalizedTargetPath: normalizedTarget) },
                notFoundError: DriverError.unauthorizedFolder(
                    "Folder '\(targetEntry.path)' was not found in Gemini.app's Folder attach menu."),
                pressFailedMessage: {
                    "Failed to select folder '\(targetEntry.path)' in Gemini.app menu (AXError \($0.rawValue))."
                },
                settleNanoseconds: 15_000_000,
                in: window, appEl: appEl, pid: pid)
        } catch let err as DriverError {
            if case .unauthorizedFolder = err { BookmarkReader.invalidateLiveCache() }
            throw err
        }
        let chipAppeared = try await Self.awaitCondition(timeout: 1.8, pollNanoseconds: 75_000_000) { () -> Bool? in
            guard
                let snap = try? await ax.snapshotTree(
                    ax.findRightPaneElement(in: window) ?? window, maxDepth: 6, outlineRowLimit: 1,
                    skipMessageListRows: true),
                let attachedChip = GeminiSelectors.detectAttachedFolderName(in: snap),
                GeminiSelectors.canFastSkipAttachedFolder(
                    currentAttachedName: attachedChip, targetFolder: targetEntry, authorizedFolders: authorizedFolders)
            else { return nil }
            return true
        }
        guard chipAppeared == true else {
            throw DriverError.submissionFailed(
                "Selected folder '\(targetEntry.path)' in menu but attached folder chip did not appear.")
        }
        await state.setLastAttachedFolder(targetEntry.path, for: pid)
        return targetEntry.path
    }
    @discardableResult
    internal func clampWindowForPopupMenuIfNeeded(force: Bool = false, settleNanoseconds: UInt64 = 40_000_000) async
        -> Bool
    {
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0, winFrame.height > 0 else {
            return false
        }
        let displays = displayController.onlineDisplays().filter { $0.frame.width > 0 && $0.frame.height > 0 }
        guard !displays.isEmpty else { return false }
        var lockedStage: DisplayInfo?
        if let stageController {
            let snap = await stageController.statusSnapshot(daemonRunning: true)
            if snap.activeMode == .virtualStage,
                (snap.isGeminiParked || snap.windowState == .cloakedOnStage),
                snap.recallHoldReason == nil,
                !windowPositioner.isGeminiFrontmost(),
                let sDisp = snap.stageDisplay
            {
                lockedStage = displays.first(where: { $0.id == sDisp.id })
            }
        }
        let visibleMain = windowPositioner.visibleMainDisplayFrame()
        func effectiveBoundsAndInset(for disp: DisplayInfo) -> (bounds: StageRect, inset: Double) {
            let bounds =
                (disp.isMain && visibleMain != nil && visibleMain!.width > 0 && visibleMain!.height > 0
                    && disp.frame.intersects(visibleMain!)) ? visibleMain! : disp.frame
            let fits =
                bounds.width >= StageWindowPrefsStore.minimumValidWidth + StageTopologyPlanner.safeWindowInset * 2.0
                && bounds.height >= StageWindowPrefsStore.minimumValidHeight + StageTopologyPlanner.safeWindowInset
                    * 2.0
            return (bounds, fits ? StageTopologyPlanner.safeWindowInset : 0.0)
        }
        let isContained =
            !StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: displays.map(\.frame))
            && (lockedStage.map {
                StageTopologyPlanner.isWindowFullyContained(
                    winFrame, within: $0.frame, inset: StageTopologyPlanner.safeWindowInset)
            }
                ?? displays.contains {
                    let spec = effectiveBoundsAndInset(for: $0)
                    return StageTopologyPlanner.isWindowFullyContained(winFrame, within: spec.bounds, inset: spec.inset)
                })
        guard force || !isContained else { return false }

        func overlapArea(_ rect: StageRect) -> Double {
            max(0.0, min(winFrame.maxX, rect.maxX) - max(winFrame.minX, rect.minX))
                * max(0.0, min(winFrame.maxY, rect.maxY) - max(winFrame.minY, rect.minY))
        }
        let targetDisplay =
            lockedStage ?? displays.first(where: { $0.frame.contains(winFrame.center) })
            ?? displays.max(by: { overlapArea($0.frame) < overlapArea($1.frame) }).flatMap({
                $0.frame.intersects(winFrame) ? $0 : nil
            })
            ?? displays.first(where: \.isMain) ?? displays[0]
        let (clampBounds, inset) = effectiveBoundsAndInset(for: targetDisplay)
        let stageTopClearance = (!targetDisplay.isMain && clampBounds.height > 440.0) ? max(inset, 38.0) : inset
        let maxSafeW = max(StageWindowPrefsStore.minimumValidWidth, clampBounds.width - inset * 2.0)
        func runClampPass(
            currentSize: StageSize, preferredOrigin: StagePoint, topReserve: Double, useEffectiveSize: Bool
        ) async -> (contained: Bool, originUsed: StagePoint, liveFrame: StageRect?) {
            let passMaxH = max(StageWindowPrefsStore.minimumValidHeight, clampBounds.height - topReserve - inset)
            let passFit = StageSize(
                width: min(currentSize.width, maxSafeW), height: min(currentSize.height, passMaxH))
            var sizeForOrigin = passFit
            if currentSize.width > maxSafeW + 0.5 || currentSize.height > passMaxH + 0.5 {
                let resized = windowPositioner.setGeminiWindowSize(passFit)
                if useEffectiveSize && !resized { sizeForOrigin = currentSize }
            } else if useEffectiveSize {
                sizeForOrigin = currentSize
            }
            var targetOrigin = StageTopologyPlanner.clampWindowOrigin(
                sizeForOrigin, within: clampBounds, preferredOrigin: preferredOrigin, inset: inset)
            if useEffectiveSize && !targetDisplay.isMain && clampBounds.height > 440.0 {
                let minY = clampBounds.minY + topReserve
                let maxY = max(clampBounds.minY + inset, clampBounds.maxY - inset - sizeForOrigin.height)
                if targetOrigin.y < minY { targetOrigin.y = min(minY, maxY) }
            }
            _ = windowPositioner.setGeminiWindowOrigin(targetOrigin)
            if settleNanoseconds > 0 { try? await Task.sleep(nanoseconds: settleNanoseconds) }
            let after = windowPositioner.readGeminiWindowFrame()
            return (
                after.map { StageTopologyPlanner.isWindowFullyContained($0, within: clampBounds, inset: inset) }
                    ?? false, targetOrigin, after
            )
        }
        let first = await runClampPass(
            currentSize: winFrame.size, preferredOrigin: winFrame.origin, topReserve: stageTopClearance,
            useEffectiveSize: false)
        if first.contained { return true }
        guard let afterFirst = first.liveFrame else { return false }
        let onTargetHorizontally = afterFirst.midX >= clampBounds.minX && afterFirst.midX <= clampBounds.maxX
        let rawObservedTop = ceil(afterFirst.minY - clampBounds.minY)
        let observedTop =
            (onTargetHorizontally && rawObservedTop > stageTopClearance && rawObservedTop <= 96.0)
            ? rawObservedTop : stageTopClearance
        let second = await runClampPass(
            currentSize: afterFirst.size, preferredOrigin: first.originUsed,
            topReserve: min(
                observedTop,
                max(stageTopClearance, clampBounds.height - StageWindowPrefsStore.minimumValidHeight - inset)),
            useEffectiveSize: true)
        return second.contained
    }

    internal func driveFolderPopupSelection<Button, Item>(
        initialButton: Button, pollIntervalsNanoseconds: [UInt64] = folderMenuPollIntervalsNanoseconds,
        preOpenSettleNanoseconds: UInt64 = 40_000_000, retrySettleNanoseconds: UInt64 = 60_000_000,
        refreshButton: () -> Button?, openMenu: (Button) -> AXAsyncPressToken,
        pollMenu: (Button) -> (menuCount: Int, matchedItem: Item?),
        cleanupFailedAttempt: (Button, AXAsyncPressToken) -> Void
    ) async throws -> (matchedItem: Item?, finalButton: Button, finalToken: AXAsyncPressToken?) {
        var activeButton = initialButton
        if await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: preOpenSettleNanoseconds),
            let refreshed = refreshButton()
        {
            activeButton = refreshed
        }
        for attempt in 0..<2 {
            let token = openMenu(activeButton)
            var sawAnyPopupMenu = false
            for delayNs in pollIntervalsNanoseconds {
                try Task.checkCancellation()
                if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
                let (menuCount, matched) = pollMenu(activeButton)
                if menuCount > 0 { sawAnyPopupMenu = true }
                if let matched { return (matched, activeButton, token) }
                let tokenFailed = token.resultError.map { !Self.isPressAccepted($0) } ?? false
                if token.isFinished && menuCount == 0 && (sawAnyPopupMenu || tokenFailed) { break }
            }
            if attempt == 0 && !sawAnyPopupMenu {
                cleanupFailedAttempt(activeButton, token)
                _ = await clampWindowForPopupMenuIfNeeded(force: true, settleNanoseconds: retrySettleNanoseconds)
                if let refreshed = refreshButton() { activeButton = refreshed }
                continue
            }
            return (nil, activeButton, token)
        }
        return (nil, activeButton, nil)
    }


    internal func enterPromptAndSend(
        _ prompt: String, in window: AXUIElement, pid: pid_t, expectedAttachmentCount: Int = 0
    ) async throws {
        guard
            let composer = try await Self.awaitCondition(
                timeout: 3.0, pollNanoseconds: 60_000_000,
                { () -> AXUIElement? in
                    let pane = ax.findRightPaneElement(in: window) ?? window
                    return findComposerLiveElement(in: pane) ?? findComposerLiveElement(in: window)
                })
        else { throw DriverError.unavailable("Could not find Gemini composer input ('AXTextArea').") }
        if case .deliveredUnverified = try ax.setValue(prompt, on: composer) {
            let sendReady = try await Self.awaitCondition(
                timeout: 1.5, pollNanoseconds: 350_000_000, evaluateFirst: false
            ) { () -> Bool? in
                guard let btn = findSendLiveButton(in: ax.findRightPaneElement(in: window) ?? window),
                    ax.readShallowNode(btn).enabled != false
                else { return nil }
                return true
            }
            if sendReady != true {
                throw DriverError.submissionFailed(
                    "Prompt delivery could not be verified (send button stayed disabled).")
            }
        }
        let sendTimeout: TimeInterval = expectedAttachmentCount > 0 ? 12.0 : 1.8
        guard
            let sendBtn = try await Self.awaitCondition(
                timeout: sendTimeout, pollNanoseconds: 80_000_000,
                { () -> AXUIElement? in
                    let pane = ax.findRightPaneElement(in: window) ?? window
                    if expectedAttachmentCount > 0 {
                        guard let snap = try? await ax.snapshotTree(
                            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
                        else { return nil }
                        if GeminiSelectors.countComposerImageAttachments(in: snap) < expectedAttachmentCount {
                            return nil
                        }
                        if GeminiSelectors.hasAttachmentUploadingIndicator(in: snap) {
                            return nil
                        }
                    }
                    guard let candidate = findSendLiveButton(in: pane),
                        ax.readShallowNode(candidate).enabled != false
                    else { return nil }
                    return candidate
                })
        else {
            throw DriverError.submissionFailed(
                expectedAttachmentCount > 0
                    ? "Gemini send button stayed disabled or reference images failed to finish uploading."
                    : "Gemini send button ('send_button') not found or disabled.")
        }
        let pressErr = ax.press(sendBtn)
        if pressErr != .success {
            let confirmed = try await Self.awaitCondition(
                timeout: 1.6, pollNanoseconds: 200_000_000, evaluateFirst: false
            ) { () -> Bool? in
                let pane = ax.findRightPaneElement(in: window) ?? window
                let stopFound =
                    ax.findFirstElement(in: pane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) {
                        GeminiSelectors.isStopGeneratingButton($0)
                    } != nil
                return (stopFound || findSendLiveButton(in: pane) == nil) ? true : nil
            }
            if confirmed != true {
                throw DriverError.submissionFailed("Failed to click Gemini send button (AXError \(pressErr.rawValue)).")
            }
        } else {
            _ = await TurnObserver.waitForChange(
                pid: pid, element: ax.findRightPaneElement(in: window) ?? window, timeout: 0.4)
        }
    }
}
