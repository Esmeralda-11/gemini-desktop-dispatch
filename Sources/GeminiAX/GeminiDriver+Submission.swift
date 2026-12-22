@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    // MARK: - Submission Flows

    private func prepareComposerAndSend(
        req: SubmitRequest, expectedConversationId: String?, expandSidebarBeforeAttach: Bool = false,
        in window: AXUIElement, appEl: AXUIElement, pid: pid_t, beforeSend: (() async -> Void)? = nil
    ) async throws -> ConnectedAppMentionSelectionOutcome? {
        if let imageGen = req.imageGen {
            try await configureImageGenerationIfNeeded(
                imageGen, promptText: req.prompt, expectedConversationId: expectedConversationId,
                in: window, appEl: appEl, pid: pid)
        } else if req.connectedApp != nil || req.clearImageGenTool {
            await clearActiveImageGenToolIfPresent(in: window)
        }
        let refImages = req.effectiveReferenceImages
        if expandSidebarBeforeAttach {
            // Expand sidebar before pasting reference images so toggle clicks never disrupt composer
            // focus or trigger layout reflow while attachments are uploading.
            _ = try? await ensureSidebarExpandedIfNeeded(in: window)
        }
        var preselectedMention: ConnectedAppMentionSelectionOutcome?
        if let rawConnectedApp = req.connectedApp {
            // Validate and select `@App` BEFORE touching the clipboard or pasting images so
            // unavailable/unconnected apps fail fast with zero leftover attachments.
            preselectedMention = try await selectConnectedAppMentionAndAppendPrompt(
                rawConnectedApp: rawConnectedApp, prompt: req.prompt, in: window, pid: pid)
        }
        var stagedRefURLs: [URL] = []
        defer { ImageTranscoder.cleanupStagedReferenceFiles(stagedRefURLs) }
        for imagePath in refImages {
            let staged = try await pasteReferenceImageWithOutcome(
                atPath: imagePath, in: window, appEl: appEl, pid: pid
            ).stagedURLs
            stagedRefURLs.append(contentsOf: staged)
        }
        if let beforeSend { await beforeSend() }
        return try await enterPromptAndSend(
            req.prompt, in: window, pid: pid, expectedAttachmentCount: refImages.count,
            connectedApp: req.connectedApp, preselectedMentionOutcome: preselectedMention)
    }

    internal static func validateSubmissionConnectedAppCompatibility(
        req: SubmitRequest, mode: GeminiMode?
    ) throws {
        do {
            try RouteCompiler.validateConnectedAppCompatibility(
                hasConnectedApp: req.connectedApp != nil, command: req.imageGen != nil ? "image" : nil,
                hasAspectRatio: req.imageGen?.aspectRatio != nil, mode: mode)
        } catch {
            throw DriverError.submissionFailed(error.localizedDescription)
        }
    }

    internal func ensureNoBlockingWindowModalBeforeSubmit(
        appEl: AXUIElement, window: AXUIElement
    ) async throws {
        await sweepIdleSidebarDeleteModals(appEl: appEl, window: window)
        if await hasNonDeleteOpenModal(appEl: appEl, window: window) {
            throw DriverError.windowBlockedByModal("Gemini.app window is blocked by an open modal dialog.")
        }
    }

    private func recordSubmittedPromptMetadata(
        conversationId: String, req: SubmitRequest, matchedDisplayName: String?,
        folder: String?, pid: pid_t, beforeSidebarIDs: Set<String> = [],
        followupMountGate: FollowupMountGate? = nil
    ) async {
        let prefixSrc = Self.effectivePromptPrefixSource(
            for: req.prompt, connectedApp: req.connectedApp, matchedDisplayName: matchedDisplayName)
        await state.recordSubmission(
            conversationId: conversationId,
            promptPrefix: prefixSrc.isEmpty ? nil : String(prefixSrc.prefix(48)),
            promptTail: GeminiSelectors.extractPromptTail(prefixSrc),
            runNonce: GeminiSelectors.extractRunNonceFromPrompt(req.prompt),
            folder: folder, pid: pid, beforeSidebarIDs: beforeSidebarIDs,
            followupMountGate: followupMountGate)
    }

    internal func submitNewChat(
        req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws -> SubmitResult {
        try Self.validateSubmissionConnectedAppCompatibility(req: req, mode: req.mode)
        try await ensureNoBlockingWindowModalBeforeSubmit(appEl: appEl, window: window)
        _ = try await ensureSidebarExpandedIfNeeded(in: window)
        if resetSidebarScrollIfDisplaced(in: window, threshold: 0.05) {
            await sleepMs(60)
        }
        var beforeSidebarIDs = Set(
            readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit + 16).map(\.id))
        try await triggerNewChatAction(in: window, appEl: appEl, pid: pid)
        var newChatPolls = 0
        _ = try await Self.awaitCondition(
            timeout: 0.9, pollNanoseconds: 70_000_000, evaluateFirst: false
        ) { () -> Bool? in
            let activePane = rightPane(in: window)
            if findActiveExitTempChatButton(in: window) == nil,
                !hasActiveMessageRows(in: activePane, window: window)
            {
                if req.mode == .task && findModeLiveButton(.task, in: window) != nil { return true }
                if let snap = try? await snap(activePane, maxDepth: 10),
                    GeminiSelectors.isBlankNewChatReady(in: snap, for: req.mode)
                { return true }
            }
            newChatPolls += 1
            if newChatPolls == 6 { try await triggerNewChatAction(in: window, appEl: appEl, pid: pid) }
            return nil
        }
        try await Self.driveModeTransition(
            targetMode: req.mode,
            inspect: {
                let pane = self.rightPane(in: window)
                let paneSnap = (try? await self.snap(pane, maxDepth: 10))
                    ?? self.ax.readShallowNode(pane)
                let otherMode: GeminiMode = (req.mode == .task) ? .ask : .task
                var detected = GeminiSelectors.detectMode(in: paneSnap)
                var targetBtn = GeminiSelectors.findModeButton(in: paneSnap, mode: req.mode) != nil
                var otherBtn = GeminiSelectors.findModeButton(in: paneSnap, mode: otherMode) != nil
                var nonPersistent = (self.findActiveExitTempChatButton(in: window) != nil)
                    || GeminiSelectors.isUserOpenedTemporaryChatView(in: paneSnap)
                if detected == nil || (detected != req.mode && !targetBtn), pane != window,
                    let winSnap = try? await self.snap(window, maxDepth: 10)
                {
                    detected = detected ?? GeminiSelectors.detectMode(in: winSnap)
                    targetBtn = targetBtn || (GeminiSelectors.findModeButton(in: winSnap, mode: req.mode) != nil)
                    otherBtn = otherBtn || (GeminiSelectors.findModeButton(in: winSnap, mode: otherMode) != nil)
                    nonPersistent = nonPersistent || GeminiSelectors.isUserOpenedTemporaryChatView(in: winSnap)
                }
                return ModeInspectionSnapshot(
                    detectedMode: detected, targetButtonAvailable: targetBtn,
                    anyModeToggleAvailable: targetBtn || otherBtn,
                    hasExistingMessageRows: self.hasActiveMessageRows(in: pane, window: window),
                    isNonPersistentView: nonPersistent)
            },
            recoverBlankChat: { try await self.triggerNewChatAction(in: window, appEl: appEl, pid: pid) },
            pressTargetButton: {
                guard let modeBtn = self.findModeLiveButton(req.mode, in: window) else { return false }
                _ = self.ax.press(modeBtn)
                return true
            },
            diagnostics: {
                let pane = self.rightPane(in: window)
                let snap = (try? await self.ax.snapshotTree(
                    pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1))
                    ?? self.ax.readShallowNode(pane)
                return GeminiSelectors.summarizeModeDiagnostics(
                    in: snap, hidden: FocusGuard.isAppHidden(self.ax.runningApp()),
                    hasSplitGroup: self.ax.findSplitGroupElement(in: window) != nil)
            })
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            mode: req.mode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid)
        let appliedFolder: String? = (req.mode == .task)
            ? try await ensureTaskFolder(req.folder, in: window, appEl: appEl, pid: pid) : nil
        let mentionOutcome = try await prepareComposerAndSend(
            req: req, expectedConversationId: nil, expandSidebarBeforeAttach: true,
            in: window, appEl: appEl, pid: pid
        ) {
            // Re-snapshot pre-existing sidebar conversation IDs right before sending (read-only AX scan
            // covering delayed sidebar hydration without disturbing composer focus).
            beforeSidebarIDs.formUnion(
                readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit + 16).map(\.id))
        }
        _ = try await ensureSidebarExpandedIfNeeded(in: window)
        let hasOtherPending = await state.hasUnresolvedPendingConversation()
        func findCreatedSidebarConversation() -> SidebarConversation? {
            let current = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            if let selected = current.first(where: { $0.selected && !beforeSidebarIDs.contains($0.id) }) {
                return selected
            }
            return hasOtherPending ? nil : current.first(where: { !beforeSidebarIDs.contains($0.id) })
        }
        let polled = try await Self.awaitCondition(
            timeout: 3.0, pollNanoseconds: 200_000_000, findCreatedSidebarConversation
        ) ?? findCreatedSidebarConversation()
        let convRef = polled.map { ConversationRef(id: $0.id, title: $0.title) }
            ?? ConversationRef(id: "pending-\(String.lowerUUID())", title: nil)
        await recordSubmittedPromptMetadata(
            conversationId: convRef.id, req: req, matchedDisplayName: mentionOutcome?.matchedOption.name,
            folder: appliedFolder, pid: pid, beforeSidebarIDs: beforeSidebarIDs)
        let tracksCards = req.imageGen != nil || req.connectedApp != nil || !req.effectiveReferenceImages.isEmpty
        return SubmitResult(
            conversation: convRef, appliedModel: appliedModel, appliedLevel: appliedLevel,
            appliedMode: req.mode, appliedFolder: appliedFolder, note: modelNote,
            beforeImageCardCount: tracksCards ? 0 : nil)
    }

    internal static func selectUniqueUnclaimedPendingConversation(
        currentConvs: [(id: String, title: String?, selected: Bool)], beforeSidebarIDs: Set<String>,
        registeredConfirmedIDs: Set<String>
    ) -> (id: String, title: String?)? {
        let unclaimed = currentConvs.filter {
            !beforeSidebarIDs.contains($0.id) && !registeredConfirmedIDs.contains($0.id)
        }
        return unclaimed.count == 1 ? (unclaimed[0].id, unclaimed[0].title) : nil
    }

    internal func resolveUniquePendingConversationUnlocked(
        _ conv: ConversationRef, in window: AXUIElement, extraClaimedIds: Set<String> = []
    ) async -> ConversationRef? {
        guard conv.id.hasPrefix("pending-") else { return nil }
        _ = try? await ensureSidebarExpandedIfNeeded(in: window)
        let savedBefore = await state.meta(for: conv.id)?.beforeSidebarIDs
        guard savedBefore != nil || !extraClaimedIds.isEmpty else { return nil }
        if resetSidebarScrollIfDisplaced(in: window, threshold: 0.05) {
            await sleepMs(60)
        }
        let currentConvs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
        let claimed = (await state.registeredConfirmedConversationIds(excluding: conv.id)).union(extraClaimedIds)
        guard let discovered = Self.selectUniqueUnclaimedPendingConversation(
            currentConvs: currentConvs.map { ($0.id, $0.title, $0.selected) },
            beforeSidebarIDs: savedBefore ?? [], registeredConfirmedIDs: claimed)
        else { return nil }
        await state.migrateConversationId(from: conv.id, to: discovered.id)
        return ConversationRef(id: discovered.id, title: discovered.title)
    }

    internal func verifyAndSelectWriteTarget(
        _ conv: ConversationRef, in window: AXUIElement, pid: pid_t
    ) async throws -> ConversationRef {
        var resolved = conv
        if resolved.id.isEmpty || resolved.id.hasPrefix("pending-") {
            guard !resolved.id.isEmpty,
                let candidate = await resolveUniquePendingConversationUnlocked(resolved, in: window),
                !candidate.id.isEmpty, !candidate.id.hasPrefix("pending-")
            else {
                throw DriverError.transientWindowLost(
                    "Cannot submit follow-up or approval for unconfirmed conversation ID '\(conv.id)' "
                        + "(refusing cross-conversation blind action).")
            }
            resolved = candidate
        }
        try await ensureConversationSelected(resolved.id, in: window, pid: pid)
        return resolved
    }

    internal static func effectivePromptPrefixSource(
        for prompt: String, connectedApp: String?, matchedDisplayName: String? = nil
    ) -> String {
        let trimmed = prompt.trimmed
        guard let rawApp = connectedApp else { return trimmed }
        let stripped = GeminiSelectors.stripLeadingConnectedAppMention(
            from: prompt, requestedApp: rawApp, matchedDisplayName: matchedDisplayName
        ).trimmed
        return stripped.isEmpty ? trimmed : stripped
    }

    internal func submitFollowUp(
        _ conv: ConversationRef, req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws -> SubmitResult {
        try Self.validateSubmissionConnectedAppCompatibility(req: req, mode: nil)
        try await ensureNoBlockingWindowModalBeforeSubmit(appEl: appEl, window: window)
        let resolvedConv = try await verifyAndSelectWriteTarget(conv, in: window, pid: pid)
        let rightPane = rightPane(in: window)
        let detectedMode = await detectPaneMode(in: rightPane, fallback: req.mode)
        try Self.validateSubmissionConnectedAppCompatibility(req: req, mode: detectedMode)
        if detectedMode == .task && (req.imageGen != nil || !req.referenceImages.isEmpty) {
            throw DriverError.submissionFailed(
                "Reference images ('input_files') and image generation parameters ('aspect_ratio') "
                    + "are not supported on Task conversations.")
        }
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            mode: detectedMode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid)
        let appliedFolder: String? = (detectedMode == .task)
            ? (await state.meta(for: resolvedConv.id)?.lastFolder ?? req.folder) : nil
        let preSnapshot = try? await snapshotLatestMessageWindow(
            in: messageRootElement(in: rightPane), window: window)
        let tracksCards = req.imageGen != nil || req.connectedApp != nil || !req.effectiveReferenceImages.isEmpty
        let beforeImageCardCount: Int? = preSnapshot.map { GeminiSelectors.countAllImageCards(in: $0) }
            ?? (tracksCards ? 0 : nil)
        var mountGate = preSnapshot.flatMap { GeminiSelectors.makeFollowupMountGate(from: $0) }
        let mentionOutcome = try await prepareComposerAndSend(
            req: req, expectedConversationId: resolvedConv.id, in: window, appEl: appEl, pid: pid)
        if let gate = mountGate {
            var mounted = false
            _ = try? await Self.awaitCondition(
                timeout: 0.8, pollNanoseconds: 100_000_000, evaluateFirst: true
            ) { () -> Bool? in
                let currentPane = self.rightPane(in: window)
                if findStopGeneratingButton(in: currentPane) != nil { return true }
                if let postSnap = try? await snapshotLatestMessageWindow(
                    in: messageRootElement(in: currentPane), window: window),
                    GeminiSelectors.hasFollowupTurnMounted(in: postSnap, gate: gate)
                {
                    mounted = true
                    return true
                }
                return nil
            }
            if mounted { mountGate = nil }
        }
        await recordSubmittedPromptMetadata(
            conversationId: resolvedConv.id, req: req, matchedDisplayName: mentionOutcome?.matchedOption.name,
            folder: appliedFolder, pid: pid, followupMountGate: mountGate)
        return SubmitResult(
            conversation: resolvedConv, appliedModel: appliedModel, appliedLevel: appliedLevel,
            appliedMode: detectedMode, appliedFolder: appliedFolder, note: modelNote,
            beforeImageCardCount: beforeImageCardCount)
    }

    private static func isExactApprovalControl(_ node: AXNode, named buttonName: String) -> Bool {
        (node.role == "AXButton" || node.role == "AXLink") && node.enabled != false
            && GeminiSelectors.matchesExactApprovalButton(
                candidateLabel: GeminiSelectors.buttonCandidateLabel(node), requestedLabel: buttonName)
    }

    internal func findApprovalButtonInLatestTurn(
        named buttonName: String, in msgRoot: AXUIElement
    ) async -> (button: AXUIElement?, hasActiveRows: Bool) {
        let sliced = await resolveTrailingAssistantRowElements(in: msgRoot, rowSnapshotDepth: 6)
        if sliced.hasRows && sliced.activeRows.isEmpty { return (nil, false) }
        let button = Self.firstResolvedCandidate(in: sliced.hasRows ? sliced.activeRows : [msgRoot]) { root in
            ax.findFirstElement(in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false) {
                Self.isExactApprovalControl($0, named: buttonName)
            }
        }
        return (button, true)
    }

    internal func findApprovalButtonInOpenModals(
        named buttonName: String, expectedConversationId: String, appEl: AXUIElement,
        window: AXUIElement
    ) async -> AXUIElement? {
        guard !isRightPaneShowingUserTemporaryChat(in: window),
            !expectedConversationId.isEmpty,
            !expectedConversationId.hasPrefix("pending-"),
            readSelectedSidebarConversationId(in: window) == expectedConversationId
        else { return nil }
        for modal in ax.findOpenModalContainers(appEl: appEl, window: window) {
            guard !(await isLiveSidebarDeleteModal(modal)) else { continue }
            if let hit = findFirst(in: modal, maxDepth: 8, matching: {
                Self.isExactApprovalControl($0, named: buttonName)
            }) {
                return hit
            }
        }
        return nil
    }

    /// Testable approval press + post-press verification: rejects hard AX errors immediately and
    /// throws `DriverError.submissionFailed` if the same-label approval button remains after `confirmTimeout`.
    internal static func driveApprovalPressAndConfirm(
        buttonName: String, confirmTimeout: TimeInterval = 1.0, pollNanoseconds: UInt64 = 60_000_000,
        pressButton: () -> AXError, waitForChange: () async -> Void = {},
        isApprovalDismissedOrRunning: () async -> Bool
    ) async throws {
        let pressErr = pressButton()
        guard AXClient.isActionPotentiallyDelivered(pressErr) else {
            throw DriverError.submissionFailed(
                "Failed to press approval button '\(buttonName)' (AXError \(pressErr.rawValue)).")
        }
        await waitForChange()
        let confirmed = (try await awaitCondition(
            timeout: confirmTimeout, pollNanoseconds: pollNanoseconds, evaluateFirst: true
        ) { await isApprovalDismissedOrRunning() ? true : nil }) == true
        guard confirmed else {
            throw DriverError.submissionFailed(
                "Approval button '\(buttonName)' remained visible after press (AXError \(pressErr.rawValue)).")
        }
    }

    internal func submitApproval(
        _ buttonName: String, req: SubmitRequest, pid: pid_t, window: AXUIElement
    ) async throws -> SubmitResult {
        guard let targetConv = req.conversation else {
            throw DriverError.conversationNotFound(
                "Cannot submit approval without a persistent conversation ID "
                    + "(refusing cross-conversation blind action).")
        }
        let appEl = ax.appElement(for: pid)
        await sweepIdleSidebarDeleteModals(appEl: appEl, window: window)
        let resolvedConv = try await verifyAndSelectWriteTarget(targetConv, in: window, pid: pid)
        let rightPane = rightPane(in: window)
        let modalBtn = await findApprovalButtonInOpenModals(
            named: buttonName, expectedConversationId: resolvedConv.id, appEl: appEl, window: window)
        let btnEl: AXUIElement
        let matchedInModal: Bool
        if let modalBtn {
            btnEl = modalBtn
            matchedInModal = true
        } else {
            let lookup = await findApprovalButtonInLatestTurn(
                named: buttonName, in: messageRootElement(in: rightPane))
            if !lookup.hasActiveRows {
                throw DriverError.submissionFailed(
                    "No active assistant rows in latest Gemini turn for approval button '\(buttonName)'.")
            }
            guard let rowBtn = lookup.button else {
                throw DriverError.submissionFailed(
                    "Exact approval button '\(buttonName)' not found in latest Gemini turn or modal dialog.")
            }
            btnEl = rowBtn
            matchedInModal = false
        }
        try await Self.driveApprovalPressAndConfirm(
            buttonName: buttonName,
            pressButton: { self.ax.press(btnEl) },
            waitForChange: { _ = await TurnObserver.waitForChange(pid: pid, element: rightPane, timeout: 0.35) },
            isApprovalDismissedOrRunning: {
                if matchedInModal {
                    return await self.findApprovalButtonInOpenModals(
                        named: buttonName, expectedConversationId: resolvedConv.id, appEl: appEl,
                        window: window) == nil
                }
                let currentPane = self.rightPane(in: window)
                if self.findStopGeneratingButton(in: currentPane) != nil { return true }
                let afterLookup = await self.findApprovalButtonInLatestTurn(
                    named: buttonName, in: self.messageRootElement(in: currentPane))
                return afterLookup.button == nil
            })
        let refreshedPane = self.rightPane(in: window)
        let detectedMode = await detectPaneMode(in: refreshedPane, fallback: req.mode)
        let existingMeta = await state.meta(for: resolvedConv.id)
        let appliedFolder: String? = (detectedMode == .task) ? (existingMeta?.lastFolder ?? req.folder) : nil
        await state.recordSubmission(
            conversationId: resolvedConv.id, promptPrefix: existingMeta?.promptPrefix,
            promptTail: existingMeta?.promptTail, runNonce: existingMeta?.runNonce,
            folder: appliedFolder, pid: pid, beforeSidebarIDs: existingMeta?.beforeSidebarIDs ?? [])
        return SubmitResult(
            conversation: resolvedConv, appliedModel: req.model,
            appliedLevel: detectedMode == .task ? nil : req.level,
            appliedMode: detectedMode, appliedFolder: appliedFolder)
    }

    internal enum StopTurnSelectionOutcome: Sendable, Equatable {
        case selected
        case conversationNotFound
        case unreachable
    }

    internal static func driveStopTurn(
        conversationId: String,
        timeout: TimeInterval = 2.0,
        pollNanoseconds: UInt64 = 100_000_000,
        repressDelaySeconds: TimeInterval = 0.40,
        now: () -> TimeInterval = { DispatchTime.nowSeconds },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        selectConversation: (String) async -> StopTurnSelectionOutcome,
        hasStopButton: () -> Bool,
        pressStopButton: () -> Bool = { false },
        pressStopButtonWithError: (() -> AXError)? = nil
    ) async -> Bool {
        let cleanId = conversationId.trimmed
        if cleanId.isEmpty { return true }
        if cleanId.hasPrefix("pending-") { return false }
        switch await selectConversation(cleanId) {
        case .conversationNotFound: return true
        case .unreachable: return false
        case .selected: break
        }
        guard hasStopButton() else { return true }
        let firstErr: AXError?
        if let pressStopButtonWithError {
            let err = pressStopButtonWithError()
            guard AXClient.isActionPotentiallyDelivered(err) else { return !hasStopButton() }
            firstErr = err
        } else {
            guard pressStopButton() else { return !hasStopButton() }
            firstErr = nil
        }
        let startTime = now()
        let deadline = startTime + max(0, timeout)
        var didRepress = false
        while now() < deadline {
            if Task.isCancelled { return false }
            if !hasStopButton() { return true }
            if let err = firstErr, err != .success, !didRepress,
                now() - startTime >= repressDelaySeconds, let pressStopButtonWithError
            {
                didRepress = true
                _ = pressStopButtonWithError()
                if !hasStopButton() { return true }
            }
            if pollNanoseconds > 0 {
                do { try await sleep(pollNanoseconds) } catch { return false }
            }
            if Task.isCancelled { return false }
            if !hasStopButton() { return true }
        }
        return !hasStopButton()
    }

    private func selectConversationForBackgroundOp(
        _ targetId: String, requireVisibleOutline: Bool, in window: AXUIElement, pid: pid_t
    ) async -> StopTurnSelectionOutcome {
        do {
            try await ensureConversationSelected(targetId, in: window, pid: pid)
            return .selected
        } catch DriverError.conversationNotFound {
            let hidden = FocusGuard.isAppHidden(ax.runningApp())
            let noOutline = !hasSidebarOutline(in: window)
            if requireVisibleOutline ? (hidden || noOutline) : (hidden && noOutline) { return .unreachable }
            return .conversationNotFound
        } catch {
            return .unreachable
        }
    }

    public func stopTurn(_ conversationId: String) async -> Bool {
        await stopTurn(conversationId, allowUnminimize: true)
    }

    public func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        let cleanId = conversationId.trimmed
        if cleanId.isEmpty { return true }
        if cleanId.hasPrefix("pending-") || isSessionHardFrozen
            || (!allowUnminimize && windowPositioner.isGeminiFrontmost())
        {
            return false
        }
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return false }
        return await withFocusedCriticalSection(geminiApp: running) {
            guard !isSessionHardFrozen else { return false }
            if !allowUnminimize {
                guard !windowPositioner.isGeminiFrontmost(),
                    (await sessionExecutionCapability()).allowsUIAutomation
                else { return false }
            }
            guard let liveRunning = ax.runningApp(),
                let window = await resolveAccessibleWindow(
                    pid: liveRunning.processIdentifier, allowUnminimize: allowUnminimize)
            else { return false }
            let pid = liveRunning.processIdentifier
            return await Self.driveStopTurn(
                conversationId: cleanId,
                selectConversation: { targetId in
                    await self.selectConversationForBackgroundOp(
                        targetId, requireVisibleOutline: false, in: window, pid: pid)
                },
                hasStopButton: {
                    let rightPane = self.rightPane(in: window)
                    return self.findStopGeneratingButton(in: rightPane) != nil
                },
                pressStopButtonWithError: {
                    let rightPane = self.rightPane(in: window)
                    guard let stopBtn = self.findStopGeneratingButton(in: rightPane) else {
                        return .invalidUIElement
                    }
                    self.ax.setMessagingTimeout(stopBtn, seconds: 1.0)
                    return self.ax.press(stopBtn)
                })
        }
    }

    internal struct GenerationProbeContext: Sendable {
        var conversationId: String
        var axTrusted: Bool
        var appRunning: Bool
        var windowAccessible: Bool
        var hasBlockingModal: Bool
        var windowHydrated: Bool
        var alreadySelectedInMainPane: Bool
        var deferredForegroundOrDraft: Bool
    }

    internal static func evaluatePreSelectionGenerationProbe(
        _ ctx: GenerationProbeContext, paneHydrated: () -> Bool, hasStopButton: () -> Bool
    ) -> ConversationGenerationProbe? {
        let cleanId = ctx.conversationId.trimmed
        if cleanId.isEmpty { return .indeterminate(reason: "empty_conversation_id") }
        if cleanId.hasPrefix("pending-") { return .indeterminate(reason: "pending_conversation_id") }
        guard ctx.axTrusted else { return .indeterminate(reason: "ax_untrusted") }
        guard ctx.appRunning else { return .notGenerating }
        guard ctx.windowAccessible else { return .indeterminate(reason: "window_unavailable") }
        if ctx.hasBlockingModal { return .indeterminate(reason: "modal_blocking_window") }
        guard ctx.windowHydrated else { return .indeterminate(reason: "window_unhydrated") }
        if ctx.alreadySelectedInMainPane {
            if hasStopButton() { return .generating }
            return paneHydrated() ? .notGenerating : .indeterminate(reason: "pane_unhydrated")
        }
        if ctx.deferredForegroundOrDraft { return .deferredForeground }
        return nil
    }

    public func probeConversationGeneration(_ conversationId: String) async -> ConversationGenerationProbe {
        let cleanId = conversationId.trimmed
        if cleanId.isEmpty { return .indeterminate(reason: "empty_conversation_id") }
        if cleanId.hasPrefix("pending-") { return .indeterminate(reason: "pending_conversation_id") }
        guard ax.isAXTrusted() else { return .indeterminate(reason: "ax_untrusted") }
        guard let running = ax.runningApp() else { return .notGenerating }
        return await withFocusedCriticalSection(geminiApp: running) {
            guard let liveRunning = ax.runningApp() else { return .notGenerating }
            let pid = liveRunning.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false) else {
                return .indeterminate(reason: "window_unavailable")
            }
            let appEl = ax.appElement(for: pid)
            await sweepIdleSidebarDeleteModals(appEl: appEl, window: window)
            let openModals = ax.findOpenModalContainers(appEl: appEl, window: window)
            let windowHydrated =
                ax.findSplitGroupElement(in: window) != nil || findSidebarOutlineElement(in: window) != nil
            let alreadySelected = !isRightPaneShowingUserTemporaryChat(in: window)
                && readSelectedSidebarConversationId(in: window, visibleOnly: true) == cleanId
            let preCtx = GenerationProbeContext(
                conversationId: cleanId, axTrusted: true, appRunning: true, windowAccessible: true,
                hasBlockingModal: !openModals.isEmpty, windowHydrated: windowHydrated,
                alreadySelectedInMainPane: alreadySelected,
                deferredForegroundOrDraft: windowPositioner.isGeminiFrontmost()
                    || shouldDeferGlobalSidebarCleanup(in: window))
            let isPaneHydrated: () -> Bool = {
                let pane = self.rightPane(in: window)
                return self.findComposerLiveElement(in: pane) != nil || self.findLastScrollArea(in: pane) != nil
            }
            let hasStopBtn: () -> Bool = {
                self.findStopGeneratingButton(in: self.rightPane(in: window)) != nil
            }
            if let early = Self.evaluatePreSelectionGenerationProbe(
                preCtx, paneHydrated: isPaneHydrated, hasStopButton: hasStopBtn)
            { return early }
            switch await selectConversationForBackgroundOp(
                cleanId, requireVisibleOutline: true, in: window, pid: pid)
            {
            case .selected: break
            case .conversationNotFound: return .notGenerating
            case .unreachable:
                return (FocusGuard.isAppHidden(ax.runningApp()) || !hasSidebarOutline(in: window))
                    ? .indeterminate(reason: "sidebar_unavailable") : .indeterminate(reason: "selection_failed")
            }
            if hasStopBtn() { return .generating }
            return isPaneHydrated() ? .notGenerating : .indeterminate(reason: "pane_unhydrated")
        }
    }

    public func isConversationGenerating(_ conversationId: String) async -> Bool {
        await probeConversationGeneration(conversationId) == .generating
    }

    // MARK: - Mode, Model & Folder Controls

    internal struct ModeInspectionSnapshot: Sendable, Equatable {
        var detectedMode: GeminiMode?
        var targetButtonAvailable: Bool
        var anyModeToggleAvailable: Bool
        var hasExistingMessageRows: Bool
        var isNonPersistentView: Bool = false
    }

    internal static func driveModeTransition(
        targetMode: GeminiMode, maxDiscoveryPolls: Int = 12, maxActivationPollsPerPress: Int = 8,
        maxPressAttempts: Int = 2, pollDelayNanoseconds: UInt64 = 75_000_000,
        inspect: @Sendable () async throws -> ModeInspectionSnapshot,
        recoverBlankChat: @Sendable () async throws -> Void,
        pressTargetButton: @Sendable () async throws -> Bool,
        diagnostics: @Sendable () async -> String
    ) async throws {
        func matchesTarget(_ snap: ModeInspectionSnapshot) -> Bool {
            !snap.hasExistingMessageRows && !snap.isNonPersistentView
                && (snap.detectedMode == targetMode
                    || (targetMode == .ask && snap.detectedMode == nil && !snap.anyModeToggleAvailable))
        }
        var latest = try await inspect()
        var recoveryCount = 0
        if matchesTarget(latest) { return }
        if !latest.targetButtonAvailable || latest.hasExistingMessageRows || latest.isNonPersistentView {
            for pollIdx in 0..<max(1, maxDiscoveryPolls) {
                try Task.checkCancellation()
                if ((latest.hasExistingMessageRows || latest.isNonPersistentView) && recoveryCount == 0
                    && pollIdx >= 1) || pollIdx == 6
                {
                    recoveryCount += 1
                    try await recoverBlankChat()
                } else if pollDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: pollDelayNanoseconds)
                }
                latest = try await inspect()
                if matchesTarget(latest) { return }
                if latest.targetButtonAvailable && !latest.hasExistingMessageRows && !latest.isNonPersistentView {
                    break
                }
            }
        }
        if latest.isNonPersistentView {
            throw DriverError.unavailable(
                "Gemini.app remained on a temporary chat screen after New Chat recovery. [\(await diagnostics())]")
        }
        if !latest.targetButtonAvailable {
            if matchesTarget(latest) { return }
            throw DriverError.unavailable(
                "Could not find Gemini mode button for '\(targetMode.rawValue)'. [\(await diagnostics())]")
        }
        let pressBudget = max(1, maxPressAttempts)
        let verifyBudget = max(1, maxActivationPollsPerPress)
        var anyPressDelivered = false
        for pressAttempt in 0..<pressBudget {
            try Task.checkCancellation()
            guard try await pressTargetButton() else {
                try await recoverBlankChat()
                latest = try await inspect()
                if matchesTarget(latest) { return }
                continue
            }
            anyPressDelivered = true
            var activated = false
            for _ in 0..<verifyBudget {
                try Task.checkCancellation()
                if pollDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: pollDelayNanoseconds) }
                try Task.checkCancellation()
                latest = try await inspect()
                if matchesTarget(latest) {
                    activated = true
                    break
                }
            }
            if activated { return }
            if pressAttempt + 1 < pressBudget && (latest.hasExistingMessageRows || latest.isNonPersistentView) {
                try await recoverBlankChat()
            }
        }
        let diag = await diagnostics()
        if latest.isNonPersistentView {
            throw DriverError.unavailable(
                "Gemini.app remained on a temporary chat screen after New Chat recovery. [\(diag)]")
        }
        if latest.hasExistingMessageRows {
            throw DriverError.unavailable(
                "Gemini.app did not clear existing message rows for a new '\(targetMode.rawValue)' chat. [\(diag)]")
        }
        let modeName = targetMode == .task ? "Task" : "Ask"
        let buttonID = targetMode == .task ? "chat-input-mode-assign" : "chat-input-mode-ask"
        throw DriverError.unavailable(
            anyPressDelivered
                ? "Failed to switch Gemini.app into \(modeName) mode ('\(buttonID)' did not become selected). [\(diag)]"
                : "Could not find Gemini mode button for '\(targetMode.rawValue)'. [\(diag)]")
    }

    internal func hasActiveMessageRows(in pane: AXUIElement, window: AXUIElement) -> Bool {
        if let msgRoot = findLastScrollArea(in: pane) {
            return !ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 1).isEmpty
        }
        return pane != window ? !ax.findTrailingMessageRowElements(in: pane, trailingCount: 1).isEmpty : false
    }

    internal func triggerNewChatAction(in window: AXUIElement, appEl: AXUIElement, pid: pid_t) async throws {
        _ = ax.cancelOpenMenus(appEl: appEl, window: window)
        if let popover = findFirst(in: ax.findSplitGroupElement(in: window) ?? window, maxDepth: 5,
            matching: { $0.role == "AXPopover" })
        { _ = ax.cancel(popover) }
        if ax.findSplitGroupElement(in: window) == nil, findNewChatLiveButton(in: window) == nil,
            findModeLiveButton(.task, in: window) == nil,
            let miniCollapseBtn = findFirst(in: window, maxDepth: 6,
                matching: { $0.role == "AXButton" && $0.identifier == "collapse_button" })
        {
            _ = ax.press(miniCollapseBtn)
            try await sleepMsThrowing(150)
        }
        if !hasSidebarOutline(in: window) { _ = try await ensureSidebarExpandedIfNeeded(in: window) }
        // If the user manually left Gemini.app on a blank Temporary Chat screen, exit that active toggle first
        // (never turns temporary chat on) so New Chat reliably lands on a persistent conversation.
        if let exitTempBtn = findActiveExitTempChatButton(in: window) {
            _ = ax.press(exitTempBtn)
            try await sleepMsThrowing(120)
        }
        if let newChatBtn = findNewChatLiveButton(in: window) {
            _ = ax.press(newChatBtn)
        } else if ax.runningApp()?.processIdentifier == pid {
            ax.postNewChatShortcutToPid(pid)
        }
    }

    internal func ensureModelAndLevel(
        mode: GeminiMode, requestedModel: String, requestedLevel: String?, in window: AXUIElement, pid: pid_t
    ) async throws -> (model: String, level: String?, note: String?) {
        let targetModel = Presets.normalizeModel(requestedModel) ?? requestedModel.lowercased()
        let (targetLevel, levelSkipNote) = Self.effectiveTargetLevel(
            mode: mode, model: targetModel, requestedLevel: requestedLevel)
        let splitGroup = ax.findSplitGroupElement(in: window) ?? window
        guard let msBtn = findModelSelectorLiveButton(in: splitGroup) else {
            throw DriverError.unavailable("Could not find Gemini model selector ('tab_stop_model_selector').")
        }
        func parseSelector() -> (model: String?, level: String?) {
            GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn))
        }
        func findOptionButton(in container: AXUIElement, matching desc: String) -> AXUIElement? {
            ax.findFirstElement(
                in: container, maxDepth: 4,
                matching: { $0.role == "AXButton" && ($0.description == desc || $0.title == desc) })
        }
        let currentParsed = parseSelector()
        if mode == .task && currentParsed.model == targetModel { return (targetModel, nil, levelSkipNote) }
        if mode != .task && currentParsed.model == targetModel
            && (targetLevel == nil || currentParsed.level == targetLevel)
        {
            return (targetModel, targetModel == "auto" ? nil : (currentParsed.level ?? targetLevel), nil)
        }
        let popoverFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var shouldCleanupPopover = true
        func findPopover() -> AXUIElement? {
            findFirst(in: splitGroup, maxDepth: 5) { $0.role == "AXPopover" }
        }
        func openPopover() async throws -> AXUIElement? {
            if let existing = findPopover() { return existing }
            _ = ax.press(msBtn)
            _ = await TurnObserver.waitForChange(pid: pid, element: splitGroup, timeout: 0.2)
            return try await Self.awaitCondition(timeout: 1.2, pollNanoseconds: 60_000_000) { findPopover() }
        }
        func closePopover() async {
            for _ in 0..<2 {
                guard let popover = findPopover() else { break }
                if ax.cancel(popover) != .success { _ = ax.press(msBtn) }
                if (try? await Self.awaitCondition(
                    timeout: 0.20, pollNanoseconds: 50_000_000, evaluateFirst: false,
                    { findPopover() == nil ? true : nil })) == true
                { break }
            }
            shouldCleanupPopover = false
        }
        defer {
            if shouldCleanupPopover, let popover = findPopover(), ax.cancel(popover) != .success {
                _ = ax.press(msBtn)
            }
            FocusGuard.restoreIfStolen(popoverFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        if currentParsed.model != targetModel {
            guard let popover = try await openPopover() else {
                throw DriverError.unavailable("Failed to open Gemini model selector popover.")
            }
            let options = GeminiSelectors.extractModelOptions(from: try await snap(popover, maxDepth: 5))
            if mode == .ask, !options.isEmpty, await state.capabilities(for: pid) == nil {
                var discoveredModels: [String] = []
                var discoveredLevels: [String: [String]] = [:]
                for opt in options where discoveredLevels[opt.canonical] == nil {
                    discoveredModels.append(opt.canonical)
                    discoveredLevels[opt.canonical] = (opt.canonical == "auto")
                        ? [] : (Self.supportedLevelsByModel[opt.canonical] ?? ["low", "medium", "high"])
                }
                await state.storeCapabilities(
                    CachedCapabilities(
                        pid: pid, models: discoveredModels, levelsByModel: discoveredLevels, fetchedAt: Date()))
            }
            guard let targetOpt = options.first(where: { $0.canonical == targetModel }) else {
                throw PresetError.unavailableModel(requested: targetModel, available: options.map(\.canonical))
            }
            guard let modelBtnEl = findOptionButton(in: popover, matching: targetOpt.description) else {
                throw DriverError.unavailable("Model option button '\(targetOpt.description)' disappeared.")
            }
            let modelPressErr = ax.press(modelBtnEl)
            guard AXClient.isActionPotentiallyDelivered(modelPressErr) else {
                await closePopover()
                throw DriverError.submissionFailed(
                    "Failed to press Gemini model option '\(targetModel)' (AXError \(modelPressErr.rawValue)).")
            }
            let modelSwitched = (try await Self.awaitCondition(
                timeout: 2.0, pollNanoseconds: 50_000_000
            ) { () -> Bool? in
                parseSelector().model == targetModel ? true : nil
            }) == true
            guard modelSwitched, parseSelector().model == targetModel else {
                await closePopover()
                throw DriverError.submissionFailed(
                    "Model switch to '\(targetModel)' did not take effect "
                        + "(selector remained '\(parseSelector().model ?? "unknown")').")
            }
        }
        if mode == .task {
            await closePopover()
            guard let finalModel = parseSelector().model, finalModel == targetModel else {
                throw DriverError.submissionFailed(
                    "Task mode model verification failed for '\(targetModel)'.")
            }
            return (finalModel, nil, levelSkipNote)
        }
        var appliedLevel: String?
        var note: String?
        if targetModel != "auto" {
            let refreshedParsed = parseSelector()
            appliedLevel = refreshedParsed.level
            if let targetLevel, refreshedParsed.level != targetLevel {
                guard let popover = try await openPopover() else {
                    throw DriverError.unavailable("Failed to reopen Gemini model popover for thinking level.")
                }
                guard let tlBtnEl = ax.findFirstElement(
                    in: popover, maxDepth: 5,
                    matching: { node in
                        guard node.role == "AXButton" else { return false }
                        let labels: Set<String> = ["thinking level", "思考等级"]
                        return labels.contains(GeminiSelectors.buttonCandidateLabel(node).lowercased())
                            || labels.contains((node.description ?? "").lowerTrimmed)
                    })
                else {
                    await closePopover()
                    return (targetModel, nil, "\(targetLevel) unavailable → none")
                }
                if let tlVal = ax.readShallowNode(tlBtnEl).value,
                    let normVal = GeminiSelectors.normalizeLocalizedLevel(tlVal), normVal == targetLevel
                {
                    appliedLevel = normVal
                } else {
                    let tlPressErr = ax.press(tlBtnEl)
                    guard AXClient.isActionPotentiallyDelivered(tlPressErr) else {
                        await closePopover()
                        throw DriverError.submissionFailed(
                            "Failed to open thinking level selector (AXError \(tlPressErr.rawValue)).")
                    }
                    if let nestedPop = try await Self.awaitCondition(
                        timeout: 1.8, pollNanoseconds: 50_000_000,
                        { findFirst(in: tlBtnEl, maxDepth: 3, matching: { $0.role == "AXPopover" }) })
                    {
                        let levelOptions = GeminiSelectors.extractThinkingLevelOptions(
                            from: try await snap(nestedPop, maxDepth: 4))
                        if let match = levelOptions.first(where: { $0.canonical == targetLevel }),
                            let lvlBtnEl = findOptionButton(in: nestedPop, matching: match.description)
                        {
                            let lvlPressErr = ax.press(lvlBtnEl)
                            guard AXClient.isActionPotentiallyDelivered(lvlPressErr) else {
                                await closePopover()
                                throw DriverError.submissionFailed(
                                    "Failed to press thinking level '\(targetLevel)' "
                                        + "(AXError \(lvlPressErr.rawValue)).")
                            }
                            let levelSwitched = (try await Self.awaitCondition(
                                timeout: 0.8, pollNanoseconds: 50_000_000
                            ) {
                                parseSelector().level == match.canonical ? true : nil
                            }) == true
                            guard levelSwitched else {
                                await closePopover()
                                throw DriverError.submissionFailed(
                                    "Thinking level switch to '\(targetLevel)' did not take effect "
                                        + "(selector remained '\(parseSelector().level ?? "unknown")').")
                            }
                            appliedLevel = match.canonical
                        } else {
                            let kept = refreshedParsed.level
                                ?? levelOptions.first(where: \.selected)?.canonical ?? "default"
                            note = "\(targetLevel) unavailable → kept \(kept)"
                        }
                    } else {
                        await closePopover()
                        throw DriverError.submissionFailed(
                            "Thinking level popover did not open for requested level '\(targetLevel)'.")
                    }
                }
            }
        }
        await closePopover()
        let finalParsed = parseSelector()
        guard finalParsed.model == targetModel else {
            throw DriverError.submissionFailed(
                "Final Gemini model mismatch: expected '\(targetModel)', observed '\(finalParsed.model ?? "unknown")'.")
        }
        return (
            targetModel,
            targetModel == "auto" ? nil : (finalParsed.level ?? appliedLevel), note)
    }
}
