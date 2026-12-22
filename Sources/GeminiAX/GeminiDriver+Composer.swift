@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    // MARK: - Composer Send Gate & Attachment Readiness

    internal static let defaultTextOnlySendTimeoutSeconds: TimeInterval = 4.0
    internal static let defaultAttachmentSendTimeoutSeconds: TimeInterval = 28.0
    internal static let maxUploadingGraceExtensionSeconds: TimeInterval = 12.0
    internal static let postUploadSettleSeconds: TimeInterval = 4.0
    internal static let textOnlySendButtonActivationNudgeDelaySeconds: TimeInterval = 0.5
    internal static let sendButtonActivationNudgeDelaySeconds: TimeInterval = 1.5

    internal enum SendButtonProbeState: String, Sendable, Equatable {
        case found, disabled, missing
    }

    internal static func formatSendGateTimeoutMessage(
        attachmentCount: Int,
        expectedAttachmentCount: Int,
        uploading: Bool,
        sendButtonState: SendButtonProbeState,
        snapshotFailed: Bool = false,
        activationRetried: Bool = false
    ) -> String {
        var parts = [
            "attachments=\(attachmentCount)/\(expectedAttachmentCount)",
            "uploading=\(uploading)",
            "send_btn=\(sendButtonState.rawValue)",
        ]
        if snapshotFailed { parts.append("snapshot_failed=true") }
        if activationRetried { parts.append("activation_retried=true") }
        let diag = parts.joined(separator: ", ")
        guard expectedAttachmentCount > 0 else {
            return "Gemini send button ('send_button') not found or disabled (\(diag))."
        }
        if snapshotFailed {
            return "Gemini composer snapshot failed while waiting for attachments before send (\(diag))."
        }
        if attachmentCount < expectedAttachmentCount {
            return "Reference image attachments incomplete before send (\(diag))."
        }
        if uploading {
            return "Reference images failed to finish uploading before send timeout (\(diag))."
        }
        return "Gemini send button stayed unavailable after attachments mounted (\(diag))."
    }

    @discardableResult
    internal static func awaitSendButtonReady(
        expectedAttachmentCount: Int,
        timeout: TimeInterval? = nil,
        maxUploadingExtension: TimeInterval = maxUploadingGraceExtensionSeconds,
        postUploadSettle: TimeInterval = postUploadSettleSeconds,
        activationNudgeDelay: TimeInterval? = nil,
        pollNanoseconds: UInt64 = 80_000_000,
        now: () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0 },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        probe: () async -> (
            attachmentCount: Int, uploading: Bool, snapshotFailed: Bool, sendButtonState: SendButtonProbeState
        ),
        nudgeComposer: () async -> Void = {}
    ) async throws -> Bool {
        let baseTimeout =
            timeout
            ?? (expectedAttachmentCount > 0 ? defaultAttachmentSendTimeoutSeconds : defaultTextOnlySendTimeoutSeconds)
        let effectiveNudgeDelay =
            activationNudgeDelay
            ?? (expectedAttachmentCount > 0
                ? sendButtonActivationNudgeDelaySeconds
                : textOnlySendButtonActivationNudgeDelaySeconds)
        let baseDeadline = now() + max(0, baseTimeout)
        let hardDeadline = baseDeadline + (expectedAttachmentCount > 0 ? max(0, maxUploadingExtension) : 0)
        var didNudge = false
        var stuckDisabledSince: TimeInterval?
        var lastUploadingAt: TimeInterval?
        while true {
            try Task.checkCancellation()
            let obs = await probe()
            let currentTime = now()
            if expectedAttachmentCount > 0 && obs.uploading { lastUploadingAt = currentTime }
            let attachmentsReady =
                expectedAttachmentCount == 0
                || (!obs.snapshotFailed && obs.attachmentCount >= expectedAttachmentCount && !obs.uploading)
            if attachmentsReady && obs.sendButtonState == .found { return didNudge }
            let needsNudgeState =
                obs.sendButtonState == .disabled
                || (expectedAttachmentCount == 0 && obs.sendButtonState == .missing)
            if !didNudge && attachmentsReady && needsNudgeState {
                if let since = stuckDisabledSince {
                    if currentTime - since >= max(0, effectiveNudgeDelay) {
                        didNudge = true
                        stuckDisabledSince = nil
                        await nudgeComposer()
                        continue
                    }
                } else {
                    stuckDisabledSince = currentTime
                }
            } else {
                stuckDisabledSince = nil
            }
            let effectiveDeadline: TimeInterval =
                if expectedAttachmentCount > 0, let upAt = lastUploadingAt {
                    min(hardDeadline, max(baseDeadline, upAt + max(postUploadSettle, effectiveNudgeDelay + 1.0)))
                } else {
                    baseDeadline
                }
            if currentTime >= effectiveDeadline {
                throw DriverError.submissionFailed(
                    formatSendGateTimeoutMessage(
                        attachmentCount: obs.attachmentCount, expectedAttachmentCount: expectedAttachmentCount,
                        uploading: obs.uploading, sendButtonState: obs.sendButtonState,
                        snapshotFailed: obs.snapshotFailed, activationRetried: didNudge))
            }
            if pollNanoseconds > 0 { try await sleep(pollNanoseconds) }
        }
    }

    internal static func performSendGateComposerNudge(
        prompt: String,
        connectedApp: String?,
        hasUnsentDraft: Bool,
        focusComposer: () -> Void,
        overwriteValue: (String) -> Void,
        insertAtCaret: (String) -> Void,
        sleepNanoseconds: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async {
        focusComposer()
        if connectedApp != nil {
            if hasUnsentDraft { insertAtCaret(" ") }
            return
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if !hasUnsentDraft {
            overwriteValue(prompt)
            await sleepNanoseconds(40_000_000)
            insertAtCaret(" ")
            await sleepNanoseconds(40_000_000)
            overwriteValue(prompt)
        } else {
            overwriteValue(prompt + " ")
            insertAtCaret(" ")
            await sleepNanoseconds(40_000_000)
            overwriteValue(prompt)
        }
    }

    // MARK: - Connected Apps `@` Mention Popover Driver

    internal static let mentionInitialPollTimeoutSeconds: TimeInterval = 0.6
    internal static let mentionClosePollTimeoutSeconds: TimeInterval = 0.8

    internal struct ConnectedAppMentionSelectionOutcome: Sendable, Equatable {
        let matchedOption: MentionPopoverOption
        let appendedBody: String
    }

    internal struct MentionSelectionOps<Popover, Button> {
        var now: () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0 }
        var sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
        var ensureNoPreExistingBlockingModal: () throws -> Void = {}
        var focusAndClearComposer: () throws -> Void
        var typeMentionQuery: (String) throws -> Void
        var findOpenPopover: () -> Popover?
        var snapshotPopover: (Popover) async throws -> AXNode
        var dismissPopover: (Popover?) async -> Void
        var findMatchingOptionButton: (Popover, MentionPopoverOption) -> Button?
        var pressOptionButton: (Button) -> AXError
        var readComposerValue: (() -> String)? = nil
        var dismissUnexpectedModalsIfPresent: () async -> Bool
        var appendPromptBodyAtCaret: (String) async throws -> Void
    }

    internal static func dismissUnexpectedModals<Modal>(
        candidates: [Modal],
        isDeleteConfirmationModal: (Modal) async -> Bool,
        dismissModal: (Modal) -> Void
    ) async -> Bool {
        guard !candidates.isEmpty else { return false }
        var dismissedAny = false
        for modal in candidates {
            if await isDeleteConfirmationModal(modal) {
                continue
            }
            dismissedAny = true
            dismissModal(modal)
        }
        return dismissedAny
    }

    internal static func formatAvailableConnectedApps(in parsed: MentionPopoverParseResult) -> String {
        let hasExplicitConnected = parsed.options.contains { $0.section == .connectedApps }
        let candidates =
            hasExplicitConnected
            ? parsed.options.filter { $0.section == .connectedApps }
            : parsed.options.filter { $0.section == .unknown }
        var seen: Set<String> = []
        var items: [String] = []
        for opt in candidates where seen.insert(opt.name.lowercased()).inserted {
            items.append(opt.requiresConnection ? "\(opt.name) [not connected]" : opt.name)
        }
        return items.isEmpty ? "none" : items.joined(separator: ", ")
    }

    internal static func modalApprovalTurnState(from modalSnapshots: [AXNode]) -> TurnState? {
        GeminiSelectors.extractModalApprovalInfo(from: modalSnapshots).map {
            .needsApproval(prompt: $0.prompt, buttons: $0.buttons)
        }
    }

    internal static func appendConnectedAppBodyAtCaret(
        remainingBody: String,
        focus: () -> Void,
        collapseSelectionToEnd: () -> Bool,
        readValue: () -> String,
        insertSelectedText: (String) throws -> AXWriteDisposition,
        sleepNanoseconds: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) async throws {
        let trimmedBody = remainingBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty else { return }
        focus()
        _ = collapseSelectionToEnd()
        let existingVal = readValue()
        let needsSpace =
            !existingVal.isEmpty && existingVal.last?.isWhitespace != true && remainingBody.first?.isWhitespace != true
        let disp = try insertSelectedText(needsSpace ? " " + remainingBody : remainingBody)
        let probeTail = String(trimmedBody.suffix(16))
        func hasLanded(_ current: String) -> Bool {
            current.contains(probeTail) || current.count >= existingVal.count + trimmedBody.count
        }
        if case .ok = disp, hasLanded(readValue()) { return }
        try await sleepNanoseconds(80_000_000)
        if hasLanded(readValue()) { return }
        throw DriverError.submissionFailed(
            "Connected App prompt body could not be verified after AXSelectedText "
                + "(refusing destructive AXValue overwrite).")
    }

    internal static func driveConnectedAppMentionSelection<Popover, Button>(
        rawConnectedApp: String,
        prompt: String,
        initialTimeout: TimeInterval = mentionInitialPollTimeoutSeconds,
        closeTimeout: TimeInterval = mentionClosePollTimeoutSeconds,
        pollNanoseconds: UInt64 = 40_000_000,
        ops: MentionSelectionOps<Popover, Button>
    ) async throws -> ConnectedAppMentionSelectionOutcome {
        let cleanApp = try Security.validateConnectedAppName(rawConnectedApp)
        try ops.ensureNoPreExistingBlockingModal()

        func pollUntil<T>(timeout: TimeInterval, _ check: () -> T?) async throws -> T? {
            let deadline = ops.now() + max(0, timeout)
            while true {
                try Task.checkCancellation()
                if let hit = check() { return hit }
                if ops.now() >= deadline { return check() }
                if pollNanoseconds > 0 { try await ops.sleep(pollNanoseconds) }
            }
        }

        func abortWithCleanComposer(popover: Popover?, error: DriverError) async -> DriverError {
            try? ops.focusAndClearComposer()
            if let openPop = ops.findOpenPopover() ?? popover {
                await ops.dismissPopover(openPop)
                _ = try? await pollUntil(timeout: 0.25) { ops.findOpenPopover() == nil ? true : nil }
            }
            try? ops.focusAndClearComposer()
            return error
        }

        try ops.focusAndClearComposer()
        try ops.typeMentionQuery("@")
        guard let activePopover = try await pollUntil(timeout: initialTimeout, ops.findOpenPopover) else {
            throw await abortWithCleanComposer(
                popover: nil,
                error: .connectedAppUnavailable(
                    "Connected Apps '@' mention popover did not appear in desktop Gemini.app for '\(cleanApp)'."))
        }
        let parsed = GeminiSelectors.parseMentionPopover(from: try await ops.snapshotPopover(activePopover))
        if let unsupported = parsed.unsupportedInCurrentModeMessage {
            throw await abortWithCleanComposer(
                popover: activePopover,
                error: .connectedAppUnavailable(
                    "Connected App '\(cleanApp)' cannot be used in Gemini.app's current mode (\(unsupported))."))
        }
        guard let matched = GeminiSelectors.matchConnectedAppOption(named: cleanApp, in: parsed) else {
            let avail = formatAvailableConnectedApps(in: parsed)
            throw await abortWithCleanComposer(
                popover: activePopover,
                error: .connectedAppUnavailable(
                    "Connected App '\(cleanApp)' is not available in desktop Gemini.app (available: \(avail))."))
        }
        if matched.requiresConnection {
            throw await abortWithCleanComposer(
                popover: activePopover,
                error: .connectedAppUnavailable(
                    "Connected App '\(matched.name)' is not connected yet in Gemini.app; "
                        + "connect and authorize it manually in Gemini.app -> Connected Apps first."))
        }
        guard let optionButton = ops.findMatchingOptionButton(activePopover, matched) else {
            throw await abortWithCleanComposer(
                popover: activePopover,
                error: .connectedAppUnavailable(
                    "Connected App option '\(matched.name)' disappeared from Gemini.app mention popover."))
        }
        let pressErr = ops.pressOptionButton(optionButton)
        guard AXClient.isActionPotentiallyDelivered(pressErr) else {
            throw await abortWithCleanComposer(
                popover: activePopover,
                error: .submissionFailed(
                    "Failed to select Connected App '\(matched.name)' "
                        + "in mention popover (AXError \(pressErr.rawValue))."))
        }
        let closed = (try await pollUntil(timeout: closeTimeout) { ops.findOpenPopover() == nil ? true : nil }) == true
        if await ops.dismissUnexpectedModalsIfPresent() {
            if let openPop = ops.findOpenPopover() { await ops.dismissPopover(openPop) }
            try? ops.focusAndClearComposer()
            throw DriverError.connectedAppUnavailable(
                "Connected App '\(matched.name)' opened an authorization dialog in Gemini.app; "
                    + "connect and authorize it manually in Gemini.app -> Connected Apps first.")
        }
        if !closed {
            throw await abortWithCleanComposer(
                popover: ops.findOpenPopover() ?? activePopover,
                error: .submissionFailed(
                    "Gemini.app '@' mention popover did not close after selecting Connected App '\(matched.name)'."))
        }
        if let readValue = ops.readComposerValue {
            let postText = readValue().trimmingCharacters(in: .whitespacesAndNewlines)
            if postText.isEmpty || postText == "@" {
                throw await abortWithCleanComposer(
                    popover: ops.findOpenPopover(),
                    error: .submissionFailed(
                        "Connected App '\(matched.name)' mention left composer empty or bare '@' "
                            + "after popover closed."))
            }
        }
        let remainingBody = GeminiSelectors.stripLeadingConnectedAppMention(
            from: prompt, requestedApp: cleanApp, matchedDisplayName: matched.name
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainingBody.isEmpty { try await ops.appendPromptBodyAtCaret(remainingBody) }
        return ConnectedAppMentionSelectionOutcome(matchedOption: matched, appendedBody: remainingBody)
    }

    private func liveComposerElement(in window: AXUIElement) -> AXUIElement? {
        let pane = ax.findRightPaneElement(in: window) ?? window
        return findComposerLiveElement(in: pane) ?? findComposerLiveElement(in: window)
    }

    private func awaitComposerElement(in window: AXUIElement) async throws -> AXUIElement {
        if let hit = try await Self.awaitCondition(
            timeout: 3.0, pollNanoseconds: 60_000_000, { self.liveComposerElement(in: window) })
        {
            return hit
        }
        throw DriverError.unavailable("Could not find Gemini composer input ('AXTextArea').")
    }

    internal func selectConnectedAppMentionAndAppendPrompt(
        rawConnectedApp: String, prompt: String, in window: AXUIElement, pid: pid_t
    ) async throws -> ConnectedAppMentionSelectionOutcome {
        let appEl = ax.appElement(for: pid)
        if !sidebarDeleteTracker.isActive,
            !ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty
        {
            _ = await dismissSidebarDeleteModalsInWindow(appEl: appEl, window: window)
        }
        let preExistingModals = ax.findOpenModalContainers(appEl: appEl, window: window)
        var hasBlockingPreExistingModal = false
        for modal in preExistingModals {
            if !(await isLiveSidebarDeleteModal(modal)) {
                hasBlockingPreExistingModal = true
                break
            }
        }
        if hasBlockingPreExistingModal {
            throw DriverError.windowBlockedByModal(
                "Gemini.app window is blocked by an open modal dialog.")
        }
        let composer = try await awaitComposerElement(in: window)
        let resolveLiveComposer = { self.liveComposerElement(in: window) ?? composer }
        return try await Self.driveConnectedAppMentionSelection(
            rawConnectedApp: rawConnectedApp,
            prompt: prompt,
            ops: MentionSelectionOps(
                ensureNoPreExistingBlockingModal: {
                    if hasBlockingPreExistingModal {
                        throw DriverError.windowBlockedByModal(
                            "Gemini.app window is blocked by an open modal dialog.")
                    }
                },
                focusAndClearComposer: {
                    let liveComp = resolveLiveComposer()
                    _ = self.ax.setFocused(liveComp)
                    _ = try self.ax.setValue("", on: liveComp)
                },
                typeMentionQuery: { query in
                    let liveComp = resolveLiveComposer()
                    _ = self.ax.setFocused(liveComp)
                    if (try? self.ax.insertSelectedText(query, on: liveComp)) == nil
                        || !GeminiSelectors.hasUnsentComposerDraft(self.ax.readShallowNode(liveComp))
                    {
                        _ = self.ax.setFocused(liveComp)
                        _ = try self.ax.setValue(query, on: liveComp)
                    }
                },
                findOpenPopover: { self.ax.findOpenMentionPopover(in: window) },
                snapshotPopover: { pop in
                    try await self.ax.snapshotTree(
                        pop, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
                },
                dismissPopover: { pop in
                    guard let pop else { return }
                    self.ax.setMessagingTimeout(pop, seconds: 0.8)
                    if self.ax.cancel(pop) != .success, !self.windowPositioner.isGeminiFrontmost() {
                        await self.ax.postEscapeToPidAsync(pid)
                    }
                },
                findMatchingOptionButton: { pop, option in
                    self.ax.findFirstElement(
                        in: pop, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true,
                        matching: { GeminiSelectors.matchesMentionOptionButton($0, option: option) })
                },
                pressOptionButton: { btn in
                    self.ax.setMessagingTimeout(btn, seconds: 1.0)
                    return self.ax.press(btn)
                },
                readComposerValue: { self.ax.readShallowNode(resolveLiveComposer()).value ?? "" },
                dismissUnexpectedModalsIfPresent: {
                    let modals = self.ax.findOpenModalContainers(appEl: appEl, window: window).filter {
                        candidate in
                        !preExistingModals.contains { CFEqual($0, candidate) }
                    }
                    return await Self.dismissUnexpectedModals(
                        candidates: modals,
                        isDeleteConfirmationModal: { modal in
                            await self.isLiveSidebarDeleteModal(modal)
                        },
                        dismissModal: { modal in
                            self.ax.setMessagingTimeout(modal, seconds: 0.8)
                            if self.ax.cancel(modal) != .success,
                                let cancelBtn = self.ax.findFirstElement(
                                    in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                                    matching: {
                                        $0.role == "AXButton"
                                            && ["cancel", "close", "取消", "关闭"].contains(
                                                GeminiSelectors.normalizeControlLabel(
                                                    $0.primaryLabel ?? ""))
                                    })
                            {
                                _ = self.ax.press(cancelBtn)
                            }
                        }
                    )
                },
                appendPromptBodyAtCaret: { remainingBody in
                    let liveComp = resolveLiveComposer()
                    try await Self.appendConnectedAppBodyAtCaret(
                        remainingBody: remainingBody,
                        focus: { _ = self.ax.setFocused(liveComp) },
                        collapseSelectionToEnd: { self.ax.collapseSelectionToEnd(on: liveComp) },
                        readValue: { self.ax.readShallowNode(liveComp).value ?? "" },
                        insertSelectedText: { try self.ax.insertSelectedText($0, on: liveComp) }
                    )
                }
            )
        )
    }

    // MARK: - Composer Prompt Entry & Submission

    @discardableResult
    internal func enterPromptAndSend(
        _ prompt: String, in window: AXUIElement, pid: pid_t,
        expectedAttachmentCount: Int = 0, connectedApp: String? = nil,
        preselectedMentionOutcome: ConnectedAppMentionSelectionOutcome? = nil
    ) async throws -> ConnectedAppMentionSelectionOutcome? {
        let composer = try await awaitComposerElement(in: window)
        var mentionOutcome = preselectedMentionOutcome
        if let rawConnectedApp = connectedApp {
            if mentionOutcome == nil {
                mentionOutcome = try await selectConnectedAppMentionAndAppendPrompt(
                    rawConnectedApp: rawConnectedApp, prompt: prompt, in: window, pid: pid)
            }
        } else {
            _ = ax.setFocused(composer)
            if case .deliveredUnverified = try ax.setValue(prompt, on: composer),
                !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                try await Task.sleep(nanoseconds: 120_000_000)
                let live = liveComposerElement(in: window) ?? composer
                if !GeminiSelectors.hasUnsentComposerDraft(ax.readShallowNode(live)) {
                    _ = ax.setFocused(live)
                    _ = try? ax.setValue(prompt, on: live)
                }
            }
        }
        let clearAutomatedDraftIfNeeded = {
            guard connectedApp == nil else { return }
            let live = self.liveComposerElement(in: window) ?? composer
            _ = try? self.ax.setValue("", on: live)
        }
        var readySendBtn: AXUIElement?
        do {
            try await Self.awaitSendButtonReady(
                expectedAttachmentCount: expectedAttachmentCount,
                probe: {
                    let pane = ax.findRightPaneElement(in: window) ?? window
                    var count = 0
                    var uploading = false
                    var snapshotFailed = false
                    if expectedAttachmentCount > 0 {
                        if let snap = try? await ax.snapshotTree(
                            pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
                        {
                            count = GeminiSelectors.countComposerImageAttachments(in: snap)
                            uploading = GeminiSelectors.hasAttachmentUploadingIndicator(in: snap)
                        } else {
                            snapshotFailed = true
                        }
                    }
                    guard let candidate = findSendLiveButton(in: pane) else {
                        readySendBtn = nil
                        return (count, uploading, snapshotFailed, .missing)
                    }
                    let isEnabled = ax.readShallowNode(candidate).enabled != false
                    readySendBtn = isEnabled ? candidate : nil
                    return (count, uploading, snapshotFailed, isEnabled ? .found : .disabled)
                },
                nudgeComposer: {
                    let liveComposer = self.liveComposerElement(in: window) ?? composer
                    await Self.performSendGateComposerNudge(
                        prompt: prompt, connectedApp: connectedApp,
                        hasUnsentDraft: GeminiSelectors.hasUnsentComposerDraft(self.ax.readShallowNode(liveComposer)),
                        focusComposer: { _ = self.ax.setFocused(liveComposer) },
                        overwriteValue: { _ = try? self.ax.setValue($0, on: liveComposer) },
                        insertAtCaret: {
                            _ = self.ax.setFocused(liveComposer)
                            _ = self.ax.collapseSelectionToEnd(on: liveComposer)
                            _ = try? self.ax.insertSelectedText($0, on: liveComposer)
                        }
                    )
                }
            )
            guard let sendBtn = readySendBtn ?? findSendLiveButton(in: ax.findRightPaneElement(in: window) ?? window)
            else {
                throw DriverError.submissionFailed("Gemini send button ('send_button') not found.")
            }
            let pressErr = ax.press(sendBtn)
            if pressErr != .success {
                let confirmed = try await Self.awaitCondition(
                    timeout: 1.6, pollNanoseconds: 200_000_000, evaluateFirst: false
                ) { () -> Bool? in
                    let pane = ax.findRightPaneElement(in: window) ?? window
                    return (findStopGeneratingButton(in: pane) != nil || findSendLiveButton(in: pane) == nil)
                        ? true : nil
                }
                if confirmed != true {
                    throw DriverError.submissionFailed(
                        "Failed to click Gemini send button (AXError \(pressErr.rawValue)).")
                }
            } else {
                _ = await TurnObserver.waitForChange(
                    pid: pid, element: ax.findRightPaneElement(in: window) ?? window, timeout: 0.4)
            }
        } catch {
            clearAutomatedDraftIfNeeded()
            throw error
        }
        return mentionOutcome
    }
}
