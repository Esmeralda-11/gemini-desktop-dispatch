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
    internal static let maxTransientStopGraceExtensionSeconds: TimeInterval = 12.0
    internal static let postStopSettleSeconds: TimeInterval = 2.0
    internal static let textOnlySendButtonActivationNudgeDelaySeconds: TimeInterval = 0.5
    internal static let sendButtonActivationNudgeDelaySeconds: TimeInterval = 1.5

    internal enum SendButtonProbeState: String, Sendable, Equatable {
        case found, disabled, missing
    }

    internal struct SendGateProbeObservation: Sendable, Equatable {
        var attachmentCount: Int
        var uploading: Bool
        var snapshotFailed: Bool
        var sendButtonState: SendButtonProbeState
        var composerHasDraft: Bool? = nil
        var micButtonVisible: Bool? = nil
        var stopButtonVisible: Bool? = nil

        init(
            attachmentCount: Int,
            uploading: Bool,
            snapshotFailed: Bool,
            sendButtonState: SendButtonProbeState,
            composerHasDraft: Bool? = nil,
            micButtonVisible: Bool? = nil,
            stopButtonVisible: Bool? = nil
        ) {
            self.attachmentCount = attachmentCount
            self.uploading = uploading
            self.snapshotFailed = snapshotFailed
            self.sendButtonState = sendButtonState
            self.composerHasDraft = composerHasDraft
            self.micButtonVisible = micButtonVisible
            self.stopButtonVisible = stopButtonVisible
        }
    }

    internal static func formatSendGateTimeoutMessage(
        attachmentCount: Int,
        expectedAttachmentCount: Int,
        uploading: Bool,
        sendButtonState: SendButtonProbeState,
        snapshotFailed: Bool = false,
        activationRetried: Bool = false,
        composerHasDraft: Bool? = nil,
        micButtonVisible: Bool? = nil,
        stopButtonVisible: Bool? = nil
    ) -> String {
        var parts = [
            "attachments=\(attachmentCount)/\(expectedAttachmentCount)",
            "uploading=\(uploading)",
            "send_btn=\(sendButtonState.rawValue)",
        ]
        if snapshotFailed { parts.append("snapshot_failed=true") }
        if activationRetried { parts.append("activation_retried=true") }
        if let composerHasDraft { parts.append("composer_draft=\(composerHasDraft)") }
        if let micButtonVisible { parts.append("mic_btn=\(micButtonVisible)") }
        if let stopButtonVisible { parts.append("stop_btn=\(stopButtonVisible)") }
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
        now: () -> TimeInterval = { DispatchTime.nowSeconds },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        probe: () async -> (
            attachmentCount: Int, uploading: Bool, snapshotFailed: Bool, sendButtonState: SendButtonProbeState
        ),
        nudgeComposer: () async -> Void = {}
    ) async throws -> Bool {
        try await awaitSendButtonReadyWithDiagnostics(
            expectedAttachmentCount: expectedAttachmentCount,
            timeout: timeout,
            maxUploadingExtension: maxUploadingExtension,
            postUploadSettle: postUploadSettle,
            activationNudgeDelay: activationNudgeDelay,
            pollNanoseconds: pollNanoseconds,
            now: now,
            sleep: sleep,
            probe: {
                let obs = await probe()
                return SendGateProbeObservation(
                    attachmentCount: obs.attachmentCount,
                    uploading: obs.uploading,
                    snapshotFailed: obs.snapshotFailed,
                    sendButtonState: obs.sendButtonState
                )
            },
            nudgeComposer: nudgeComposer
        )
    }

    @discardableResult
    internal static func awaitSendButtonReadyWithDiagnostics(
        expectedAttachmentCount: Int,
        timeout: TimeInterval? = nil,
        maxUploadingExtension: TimeInterval = maxUploadingGraceExtensionSeconds,
        postUploadSettle: TimeInterval = postUploadSettleSeconds,
        maxTransientStopExtension: TimeInterval = maxTransientStopGraceExtensionSeconds,
        postStopSettle: TimeInterval = postStopSettleSeconds,
        activationNudgeDelay: TimeInterval? = nil,
        pollNanoseconds: UInt64 = 80_000_000,
        now: () -> TimeInterval = { DispatchTime.nowSeconds },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        probe: () async -> SendGateProbeObservation,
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
        let uploadHardDeadline = baseDeadline + (expectedAttachmentCount > 0 ? max(0, maxUploadingExtension) : 0)
        let stopHardDeadline = baseDeadline + max(0, maxTransientStopExtension)
        var didNudge = false
        var stuckDisabledSince: TimeInterval?
        var lastUploadingAt: TimeInterval?
        var lastTransientStopAt: TimeInterval?
        while true {
            try Task.checkCancellation()
            let obs = await probe()
            let currentTime = now()
            if expectedAttachmentCount > 0 && obs.uploading { lastUploadingAt = currentTime }
            let waitingOnTransientStop = (obs.stopButtonVisible == true && obs.sendButtonState == .missing)
            if waitingOnTransientStop {
                lastTransientStopAt = currentTime
            }
            let attachmentsReady =
                expectedAttachmentCount == 0
                || (!obs.snapshotFailed && obs.attachmentCount >= expectedAttachmentCount && !obs.uploading)
            if attachmentsReady && obs.sendButtonState == .found { return didNudge }
            let needsNudgeState =
                !waitingOnTransientStop
                && (obs.sendButtonState == .disabled
                    || (expectedAttachmentCount == 0 && obs.sendButtonState == .missing))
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
            let uploadDeadline: TimeInterval =
                if expectedAttachmentCount > 0, let upAt = lastUploadingAt {
                    min(uploadHardDeadline, max(baseDeadline, upAt + max(postUploadSettle, effectiveNudgeDelay + 1.0)))
                } else {
                    baseDeadline
                }
            let stopDeadline: TimeInterval =
                if let stopAt = lastTransientStopAt {
                    min(stopHardDeadline, max(baseDeadline, stopAt + max(postStopSettle, effectiveNudgeDelay + 0.5)))
                } else {
                    baseDeadline
                }
            let effectiveDeadline = max(uploadDeadline, stopDeadline)
            if currentTime >= effectiveDeadline {
                throw DriverError.submissionFailed(
                    formatSendGateTimeoutMessage(
                        attachmentCount: obs.attachmentCount,
                        expectedAttachmentCount: expectedAttachmentCount,
                        uploading: obs.uploading,
                        sendButtonState: obs.sendButtonState,
                        snapshotFailed: obs.snapshotFailed,
                        activationRetried: didNudge,
                        composerHasDraft: obs.composerHasDraft,
                        micButtonVisible: obs.micButtonVisible,
                        stopButtonVisible: obs.stopButtonVisible
                    )
                )
            }
            if pollNanoseconds > 0 { try await sleep(pollNanoseconds) }
        }
    }

    internal static func performSendGateComposerNudge(
        prompt: String,
        connectedApp: String?,
        hasUnsentDraft: Bool,
        readHasUnsentDraft: (() -> Bool)? = nil,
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
        guard !prompt.trimmed.isEmpty else { return }
        if !hasUnsentDraft {
            overwriteValue(prompt)
            await sleepNanoseconds(40_000_000)
            if readHasUnsentDraft?() == false {
                focusComposer()
                insertAtCaret(prompt)
                await sleepNanoseconds(40_000_000)
                return
            }
        } else {
            overwriteValue(prompt + " ")
        }
        insertAtCaret(" ")
        await sleepNanoseconds(40_000_000)
        overwriteValue(prompt)
        if readHasUnsentDraft?() == false {
            await sleepNanoseconds(40_000_000)
            if readHasUnsentDraft?() == false {
                focusComposer()
                insertAtCaret(prompt)
            }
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
        var now: () -> TimeInterval = { DispatchTime.nowSeconds }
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
        let trimmedBody = remainingBody.trimmed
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
            let postText = readValue().trimmed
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
        ).trimmed
        if !remainingBody.isEmpty { try await ops.appendPromptBodyAtCaret(remainingBody) }
        return ConnectedAppMentionSelectionOutcome(matchedOption: matched, appendedBody: remainingBody)
    }

    private func liveComposerElement(in window: AXUIElement) -> AXUIElement? {
        let pane = rightPane(in: window)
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
        try await ensureNoBlockingWindowModalBeforeSubmit(appEl: appEl, window: window)
        let preExistingModals = ax.findOpenModalContainers(appEl: appEl, window: window)
        let composer = try await awaitComposerElement(in: window)
        let resolveLiveComposer = { self.liveComposerElement(in: window) ?? composer }
        return try await Self.driveConnectedAppMentionSelection(
            rawConnectedApp: rawConnectedApp,
            prompt: prompt,
            ops: MentionSelectionOps(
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
                    try await self.snap(pop, maxDepth: 8)
                },
                dismissPopover: { pop in
                    guard let pop else { return }
                    self.ax.setMessagingTimeout(pop, seconds: 0.8)
                    if self.ax.cancel(pop) != .success, !self.windowPositioner.isGeminiFrontmost() {
                        await self.ax.postEscapeToPidAsync(pid)
                    }
                },
                findMatchingOptionButton: { pop, option in
                    self.findFirst(in: pop, maxDepth: 8,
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
                                let cancelBtn = self.findFirst(in: modal, maxDepth: 6, matching: {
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

    internal static func normalizedComposerText(_ node: AXNode) -> String {
        GeminiSelectors.cleanObjectText(node.value ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmed
    }

    internal static func composerMatchesExpectedPrompt(_ node: AXNode, prompt: String) -> Bool {
        normalizedComposerText(node) == prompt.replacingOccurrences(of: "\r\n", with: "\n").trimmed
    }

    internal static func writeTextOnlyPromptToComposer(
        prompt: String,
        initialSettleNanoseconds: UInt64 = 100_000_000,
        retrySettleNanoseconds: UInt64 = 80_000_000,
        focusComposer: () -> Void,
        setValue: (String) throws -> AXWriteDisposition,
        insertAtCaret: (String) throws -> AXWriteDisposition,
        readComposerNode: () -> AXNode,
        sleepNanoseconds: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) async throws {
        if prompt.trimmed.isEmpty {
            focusComposer()
            _ = try setValue(prompt)
            return
        }

        let preWriteNode = readComposerNode()
        let preWriteText = normalizedComposerText(preWriteNode)
        let hadPreExistingStaleDraft =
            GeminiSelectors.hasUnsentComposerDraft(preWriteNode)
            && !composerMatchesExpectedPrompt(preWriteNode, prompt: prompt)
        var rejectedStaleTexts: Set<String> = hadPreExistingStaleDraft ? [preWriteText] : []

        func isVerifiedLanded(_ node: AXNode, hadWriteError: Bool) -> Bool {
            if composerMatchesExpectedPrompt(node, prompt: prompt) { return true }
            if hadWriteError { return false }
            guard GeminiSelectors.hasUnsentComposerDraft(node) else { return false }
            if rejectedStaleTexts.contains(normalizedComposerText(node)) {
                return false
            }
            return true
        }

        var initialDisp: AXWriteDisposition?
        var initialErr: Error?
        focusComposer()
        do {
            initialDisp = try setValue(prompt)
        } catch {
            initialErr = error
        }
        if initialErr == nil, let disp = initialDisp {
            switch disp {
            case .ok:
                if isVerifiedLanded(readComposerNode(), hadWriteError: false) { return }
                if initialSettleNanoseconds > 0 { try await sleepNanoseconds(initialSettleNanoseconds) }
                if isVerifiedLanded(readComposerNode(), hadWriteError: false) { return }
            case .deliveredUnverified:
                if initialSettleNanoseconds > 0 { try await sleepNanoseconds(initialSettleNanoseconds) }
                if isVerifiedLanded(readComposerNode(), hadWriteError: false) { return }
            }
        } else {
            if initialSettleNanoseconds > 0 {
                try await sleepNanoseconds(initialSettleNanoseconds)
            }
            let afterInitialErrNode = readComposerNode()
            if GeminiSelectors.hasUnsentComposerDraft(afterInitialErrNode)
                && !composerMatchesExpectedPrompt(afterInitialErrNode, prompt: prompt)
            {
                rejectedStaleTexts.insert(normalizedComposerText(afterInitialErrNode))
            }
        }

        var retryDisp: AXWriteDisposition?
        var retryErr: Error?
        focusComposer()
        do {
            retryDisp = try setValue(prompt)
        } catch {
            retryErr = error
        }
        if retryErr == nil, let disp = retryDisp {
            switch disp {
            case .ok:
                let immediateNode = readComposerNode()
                if isVerifiedLanded(immediateNode, hadWriteError: false) { return }
                if !GeminiSelectors.hasUnsentComposerDraft(immediateNode)
                    || rejectedStaleTexts.contains(normalizedComposerText(immediateNode))
                {
                    if retrySettleNanoseconds > 0 { try await sleepNanoseconds(retrySettleNanoseconds) }
                    if isVerifiedLanded(readComposerNode(), hadWriteError: false) { return }
                }
            case .deliveredUnverified:
                if retrySettleNanoseconds > 0 { try await sleepNanoseconds(retrySettleNanoseconds) }
                if isVerifiedLanded(readComposerNode(), hadWriteError: false) { return }
            }
        } else if retrySettleNanoseconds > 0 {
            try await sleepNanoseconds(retrySettleNanoseconds)
        }

        let postRetryNode = readComposerNode()
        if isVerifiedLanded(postRetryNode, hadWriteError: retryErr != nil) {
            return
        }
        if !GeminiSelectors.hasUnsentComposerDraft(postRetryNode) {
            focusComposer()
            let insertDisp = try insertAtCaret(prompt)
            if case .deliveredUnverified = insertDisp {
                if retrySettleNanoseconds > 0 { try await sleepNanoseconds(retrySettleNanoseconds) }
            } else if !GeminiSelectors.hasUnsentComposerDraft(readComposerNode()) {
                if retrySettleNanoseconds > 0 { try await sleepNanoseconds(retrySettleNanoseconds) }
            }
            let afterInsertNode = readComposerNode()
            if isVerifiedLanded(afterInsertNode, hadWriteError: false) {
                return
            }
            throw retryErr
                ?? initialErr
                ?? DriverError.submissionFailed(
                    "Gemini composer remained empty after AXValue and AXSelectedText prompt entry.")
        } else {
            throw retryErr
                ?? initialErr
                ?? DriverError.submissionFailed(
                    "Gemini composer retained stale draft after AXValue overwrite failed to update prompt.")
        }
    }

    @discardableResult
    internal func enterPromptAndSend(
        _ prompt: String, in window: AXUIElement, pid: pid_t,
        expectedAttachmentCount: Int = 0, connectedApp: String? = nil,
        preselectedMentionOutcome: ConnectedAppMentionSelectionOutcome? = nil
    ) async throws -> ConnectedAppMentionSelectionOutcome? {
        let composer = try await awaitComposerElement(in: window)
        let resolveLiveComposer = { self.liveComposerElement(in: window) ?? composer }
        var mentionOutcome = preselectedMentionOutcome
        if let rawConnectedApp = connectedApp {
            if mentionOutcome == nil {
                mentionOutcome = try await selectConnectedAppMentionAndAppendPrompt(
                    rawConnectedApp: rawConnectedApp, prompt: prompt, in: window, pid: pid)
            }
        } else {
            try await Self.writeTextOnlyPromptToComposer(
                prompt: prompt,
                focusComposer: { _ = self.ax.setFocused(resolveLiveComposer()) },
                setValue: { try self.ax.setValue($0, on: resolveLiveComposer()) },
                insertAtCaret: { text in
                    let live = resolveLiveComposer()
                    _ = self.ax.setFocused(live)
                    _ = self.ax.collapseSelectionToEnd(on: live)
                    return try self.ax.insertSelectedText(text, on: live)
                },
                readComposerNode: { self.ax.readShallowNode(resolveLiveComposer()) }
            )
        }
        let clearAutomatedDraftIfNeeded = {
            guard connectedApp == nil else { return }
            let live = resolveLiveComposer()
            _ = try? self.ax.setValue("", on: live)
        }
        var readySendBtn: AXUIElement?
        do {
            try await Self.awaitSendButtonReadyWithDiagnostics(
                expectedAttachmentCount: expectedAttachmentCount,
                probe: {
                    let pane = rightPane(in: window)
                    var count = 0
                    var uploading = false
                    var snapshotFailed = false
                    if expectedAttachmentCount > 0 {
                        if let snap = try? await snap(pane, maxDepth: 10)
                        {
                            count = GeminiSelectors.countComposerImageAttachments(in: snap)
                            uploading = GeminiSelectors.hasAttachmentUploadingIndicator(in: snap)
                        } else {
                            snapshotFailed = true
                        }
                    }
                    let attachmentsReady =
                        expectedAttachmentCount == 0
                        || (!snapshotFailed && count >= expectedAttachmentCount && !uploading)
                    guard let candidate = findSendLiveButton(in: pane) else {
                        readySendBtn = nil
                        let hasDraft = GeminiSelectors.hasUnsentComposerDraft(
                            ax.readShallowNode(resolveLiveComposer()))
                        return SendGateProbeObservation(
                            attachmentCount: count,
                            uploading: uploading,
                            snapshotFailed: snapshotFailed,
                            sendButtonState: .missing,
                            composerHasDraft: hasDraft,
                            micButtonVisible: findMicLiveButton(in: pane) != nil,
                            stopButtonVisible: findComposerStopLiveButton(in: pane) != nil
                        )
                    }
                    let isEnabled = ax.readShallowNode(candidate).enabled != false
                    readySendBtn = isEnabled ? candidate : nil
                    if isEnabled && attachmentsReady {
                        return SendGateProbeObservation(
                            attachmentCount: count,
                            uploading: uploading,
                            snapshotFailed: snapshotFailed,
                            sendButtonState: .found
                        )
                    }
                    let hasDraft = GeminiSelectors.hasUnsentComposerDraft(
                        ax.readShallowNode(resolveLiveComposer()))
                    return SendGateProbeObservation(
                        attachmentCount: count,
                        uploading: uploading,
                        snapshotFailed: snapshotFailed,
                        sendButtonState: isEnabled ? .found : .disabled,
                        composerHasDraft: hasDraft,
                        micButtonVisible: findMicLiveButton(in: pane) != nil,
                        stopButtonVisible: findComposerStopLiveButton(in: pane) != nil
                    )
                },
                nudgeComposer: {
                    await Self.performSendGateComposerNudge(
                        prompt: prompt,
                        connectedApp: connectedApp,
                        hasUnsentDraft: GeminiSelectors.hasUnsentComposerDraft(
                            self.ax.readShallowNode(resolveLiveComposer())),
                        readHasUnsentDraft: {
                            GeminiSelectors.hasUnsentComposerDraft(
                                self.ax.readShallowNode(resolveLiveComposer()))
                        },
                        focusComposer: { _ = self.ax.setFocused(resolveLiveComposer()) },
                        overwriteValue: { _ = try? self.ax.setValue($0, on: resolveLiveComposer()) },
                        insertAtCaret: {
                            let live = resolveLiveComposer()
                            _ = self.ax.setFocused(live)
                            _ = self.ax.collapseSelectionToEnd(on: live)
                            _ = try? self.ax.insertSelectedText($0, on: live)
                        }
                    )
                }
            )
            guard let sendBtn = readySendBtn ?? findSendLiveButton(in: rightPane(in: window))
            else {
                throw DriverError.submissionFailed("Gemini send button ('send_button') not found.")
            }
            let pressErr = ax.press(sendBtn)
            if pressErr != .success {
                let confirmed = try await Self.awaitCondition(
                    timeout: 1.6, pollNanoseconds: 200_000_000, evaluateFirst: false
                ) { () -> Bool? in
                    let pane = rightPane(in: window)
                    return (findComposerStopLiveButton(in: pane) != nil || findSendLiveButton(in: pane) == nil)
                        ? true : nil
                }
                if confirmed != true {
                    throw DriverError.submissionFailed(
                        "Failed to click Gemini send button (AXError \(pressErr.rawValue)).")
                }
            } else {
                _ = await TurnObserver.waitForChange(
                    pid: pid, element: rightPane(in: window), timeout: 0.4)
            }
        } catch {
            clearAutomatedDraftIfNeeded()
            throw error
        }
        return mentionOutcome
    }
}
