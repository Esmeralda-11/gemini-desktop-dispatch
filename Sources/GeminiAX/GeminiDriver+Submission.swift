@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

extension GeminiDriver {
    // MARK: - Submission Flows

    private func prepareComposerAndSend(
        req: SubmitRequest,
        expectedConversationId: String?,
        expandSidebarBeforeAttach: Bool = false,
        in window: AXUIElement,
        appEl: AXUIElement,
        pid: pid_t,
        beforeSend: (() async -> Void)? = nil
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
            let staged = try await pasteReferenceImage(
                atPath: imagePath, in: window, appEl: appEl, pid: pid)
            stagedRefURLs.append(contentsOf: staged)
        }
        if let beforeSend { await beforeSend() }
        return try await enterPromptAndSend(
            req.prompt, in: window, pid: pid,
            expectedAttachmentCount: refImages.count, connectedApp: req.connectedApp,
            preselectedMentionOutcome: preselectedMention)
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
        if !sidebarDeleteTracker.isActive,
            !ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty
        {
            _ = await dismissSidebarDeleteModalsInWindow(appEl: appEl, window: window)
        }
        if await hasNonDeleteOpenModal(appEl: appEl, window: window) {
            throw DriverError.windowBlockedByModal(
                "Gemini.app window is blocked by an open modal dialog.")
        }
    }

    internal func submitNewChat(
        req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws
        -> SubmitResult
    {
        try Self.validateSubmissionConnectedAppCompatibility(req: req, mode: req.mode)
        try await ensureNoBlockingWindowModalBeforeSubmit(appEl: appEl, window: window)
        _ = try await ensureSidebarExpandedIfNeeded(in: window)
        if resetSidebarScrollIfDisplaced(in: window, threshold: 0.05) {
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        var beforeSidebarIDs = Set(
            readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit + 16).map(\.id))
        try await triggerNewChatAction(in: window, appEl: appEl, pid: pid)
        var newChatPolls = 0
        _ = try await Self.awaitCondition(
            timeout: 0.9, pollNanoseconds: 70_000_000, evaluateFirst: false
        ) {
            () -> Bool? in
            let activePane = ax.findRightPaneElement(in: window) ?? window
            if findActiveExitTempChatButton(in: window) == nil,
                !hasActiveMessageRows(in: activePane, window: window)
            {
                if req.mode == .task && findModeLiveButton(.task, in: window) != nil { return true }
                if let snap = try? await ax.snapshotTree(
                    activePane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1),
                    GeminiSelectors.isBlankNewChatReady(in: snap, for: req.mode)
                {
                    return true
                }
            }
            newChatPolls += 1
            if newChatPolls == 6 { try await triggerNewChatAction(in: window, appEl: appEl, pid: pid) }
            return nil
        }
        try await Self.driveModeTransition(
            targetMode: req.mode,
            inspect: {
                let pane = self.ax.findRightPaneElement(in: window) ?? window
                let paneSnap =
                    (try? await self.ax.snapshotTree(
                        pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1))
                    ?? self.ax.readShallowNode(pane)
                let otherMode: GeminiMode = (req.mode == .task) ? .ask : .task
                var detected = GeminiSelectors.detectMode(in: paneSnap)
                var targetBtn = GeminiSelectors.findModeButton(in: paneSnap, mode: req.mode) != nil
                var otherBtn = GeminiSelectors.findModeButton(in: paneSnap, mode: otherMode) != nil
                var nonPersistent =
                    (self.findActiveExitTempChatButton(in: window) != nil)
                    || GeminiSelectors.isUserOpenedTemporaryChatView(in: paneSnap)
                if detected == nil || (detected != req.mode && !targetBtn), pane != window,
                    let winSnap = try? await self.ax.snapshotTree(
                        window, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
                {
                    detected = detected ?? GeminiSelectors.detectMode(in: winSnap)
                    targetBtn =
                        targetBtn || (GeminiSelectors.findModeButton(in: winSnap, mode: req.mode) != nil)
                    otherBtn =
                        otherBtn || (GeminiSelectors.findModeButton(in: winSnap, mode: otherMode) != nil)
                    nonPersistent =
                        nonPersistent || GeminiSelectors.isUserOpenedTemporaryChatView(in: winSnap)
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
                let pane = self.ax.findRightPaneElement(in: window) ?? window
                let snap =
                    (try? await self.ax.snapshotTree(
                        pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1))
                    ?? self.ax.readShallowNode(pane)
                return GeminiSelectors.summarizeModeDiagnostics(
                    in: snap, hidden: FocusGuard.isAppHidden(self.ax.runningApp()),
                    hasSplitGroup: self.ax.findSplitGroupElement(in: window) != nil)
            }
        )
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            mode: req.mode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid)
        let appliedFolder: String? =
            (req.mode == .task)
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
        let polled =
            try await Self.awaitCondition(timeout: 3.0, pollNanoseconds: 200_000_000) {
                () -> SidebarConversation? in
                let current = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
                if let selected = current.first(where: { $0.selected && !beforeSidebarIDs.contains($0.id) }) {
                    return selected
                }
                return hasOtherPending ? nil : current.first(where: { !beforeSidebarIDs.contains($0.id) })
            }
            ?? {
                let fallback = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
                if let selected = fallback.first(where: { $0.selected && !beforeSidebarIDs.contains($0.id) }
                ) {
                    return selected
                }
                return hasOtherPending ? nil : fallback.first(where: { !beforeSidebarIDs.contains($0.id) })
            }()
        let convRef =
            polled.map { ConversationRef(id: $0.id, title: $0.title) }
            ?? ConversationRef(id: "pending-\(UUID().uuidString.lowercased())", title: nil)
        let effectivePrefixSource = Self.effectivePromptPrefixSource(
            for: req.prompt, connectedApp: req.connectedApp,
            matchedDisplayName: mentionOutcome?.matchedOption.name)
        await state.recordSubmission(
            conversationId: convRef.id,
            promptPrefix: effectivePrefixSource.isEmpty ? nil : String(effectivePrefixSource.prefix(48)),
            folder: appliedFolder, pid: pid, beforeSidebarIDs: beforeSidebarIDs)
        let tracksCards =
            req.imageGen != nil || req.connectedApp != nil || !req.effectiveReferenceImages.isEmpty
        return SubmitResult(
            conversation: convRef, appliedModel: appliedModel, appliedLevel: appliedLevel,
            appliedMode: req.mode,
            appliedFolder: appliedFolder, note: modelNote,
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
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        let currentConvs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
        let claimed = (await state.registeredConfirmedConversationIds(excluding: conv.id)).union(
            extraClaimedIds)
        guard
            let discovered = Self.selectUniqueUnclaimedPendingConversation(
                currentConvs: currentConvs.map { ($0.id, $0.title, $0.selected) },
                beforeSidebarIDs: savedBefore ?? [],
                registeredConfirmedIDs: claimed)
        else { return nil }
        await state.migrateConversationId(from: conv.id, to: discovered.id)
        return ConversationRef(id: discovered.id, title: discovered.title)
    }

    internal func verifyAndSelectWriteTarget(
        _ conv: ConversationRef, in window: AXUIElement, pid: pid_t
    ) async throws
        -> ConversationRef
    {
        var resolved = conv
        if resolved.id.isEmpty || resolved.id.hasPrefix("pending-") {
            guard !resolved.id.isEmpty,
                let candidate = await resolveUniquePendingConversationUnlocked(resolved, in: window),
                !candidate.id.isEmpty, !candidate.id.hasPrefix("pending-")
            else {
                throw DriverError.transientWindowLost(
                    "Cannot submit follow-up or approval for unconfirmed conversation ID '\(conv.id)' (refusing cross-conversation blind action)."
                )
            }
            resolved = candidate
        }
        try await ensureConversationSelected(resolved.id, in: window, pid: pid)
        return resolved
    }

    internal static func effectivePromptPrefixSource(
        for prompt: String, connectedApp: String?, matchedDisplayName: String? = nil
    ) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rawApp = connectedApp else { return trimmed }
        let stripped = GeminiSelectors.stripLeadingConnectedAppMention(
            from: prompt, requestedApp: rawApp, matchedDisplayName: matchedDisplayName
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? trimmed : stripped
    }

    internal func submitFollowUp(
        _ conv: ConversationRef, req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws -> SubmitResult {
        try Self.validateSubmissionConnectedAppCompatibility(req: req, mode: nil)
        try await ensureNoBlockingWindowModalBeforeSubmit(appEl: appEl, window: window)
        let resolvedConv = try await verifyAndSelectWriteTarget(conv, in: window, pid: pid)
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let detectedMode = await detectPaneMode(in: rightPane, fallback: req.mode)
        try Self.validateSubmissionConnectedAppCompatibility(req: req, mode: detectedMode)
        if detectedMode == .task && (req.imageGen != nil || !req.referenceImages.isEmpty) {
            throw DriverError.submissionFailed(
                "Reference images ('input_files') and image generation parameters ('aspect_ratio') "
                    + "are not supported on Task conversations.")
        }
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            mode: detectedMode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid
        )
        let appliedFolder: String? =
            (detectedMode == .task)
            ? (await state.meta(for: resolvedConv.id)?.lastFolder ?? req.folder) : nil
        let preSnapshot = try? await snapshotLatestMessageWindow(
            in: messageRootElement(in: rightPane), window: window)
        let tracksCards =
            req.imageGen != nil || req.connectedApp != nil || !req.effectiveReferenceImages.isEmpty
        let beforeImageCardCount: Int? =
            preSnapshot.map { GeminiSelectors.countAllImageCards(in: $0) } ?? (tracksCards ? 0 : nil)
        var mountGate = preSnapshot.flatMap { GeminiSelectors.makeFollowupMountGate(from: $0) }
        let mentionOutcome = try await prepareComposerAndSend(
            req: req, expectedConversationId: resolvedConv.id, in: window, appEl: appEl, pid: pid)
        if let gate = mountGate {
            var mounted = false
            _ = try? await Self.awaitCondition(
                timeout: 0.8, pollNanoseconds: 100_000_000, evaluateFirst: true
            ) {
                () -> Bool? in
                let currentPane = ax.findRightPaneElement(in: window) ?? window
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
        let effectivePrefixSource = Self.effectivePromptPrefixSource(
            for: req.prompt, connectedApp: req.connectedApp,
            matchedDisplayName: mentionOutcome?.matchedOption.name)
        await state.recordSubmission(
            conversationId: resolvedConv.id,
            promptPrefix: effectivePrefixSource.isEmpty ? nil : String(effectivePrefixSource.prefix(48)),
            folder: appliedFolder, pid: pid, followupMountGate: mountGate)
        return SubmitResult(
            conversation: resolvedConv, appliedModel: appliedModel, appliedLevel: appliedLevel,
            appliedMode: detectedMode, appliedFolder: appliedFolder, note: modelNote,
            beforeImageCardCount: beforeImageCardCount)
    }

    internal func findApprovalButtonInLatestTurn(named buttonName: String, in msgRoot: AXUIElement)
        async
        -> (button: AXUIElement?, hasActiveRows: Bool)
    {
        let sliced = await resolveTrailingAssistantRowElements(in: msgRoot, rowSnapshotDepth: 6)
        if sliced.hasRows && sliced.activeRows.isEmpty { return (nil, false) }
        let roots = sliced.hasRows ? sliced.activeRows : [msgRoot]
        let button = Self.firstResolvedCandidate(in: roots) { root in
            ax.findFirstElement(
                in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false,
                matching: {
                    ($0.role == "AXButton" || $0.role == "AXLink") && $0.enabled != false
                        && GeminiSelectors.matchesExactApprovalButton(
                            candidateLabel: GeminiSelectors.buttonCandidateLabel($0),
                            requestedLabel: buttonName)
                })
        }
        return (button, true)
    }

    internal func findApprovalButtonInOpenModals(
        named buttonName: String, appEl: AXUIElement, window: AXUIElement
    ) -> AXUIElement? {
        let modals = ax.findOpenModalContainers(appEl: appEl, window: window)
        return Self.firstResolvedCandidate(in: modals) { modal in
            ax.findFirstElement(
                in: modal, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true,
                matching: {
                    ($0.role == "AXButton" || $0.role == "AXLink") && $0.enabled != false
                        && GeminiSelectors.matchesExactApprovalButton(
                            candidateLabel: GeminiSelectors.buttonCandidateLabel($0), requestedLabel: buttonName)
                })
        }
    }

    internal func submitApproval(
        _ buttonName: String, req: SubmitRequest, pid: pid_t, window: AXUIElement
    ) async throws
        -> SubmitResult
    {
        guard let targetConv = req.conversation else {
            throw DriverError.conversationNotFound(
                "Cannot submit approval without a persistent conversation ID (refusing cross-conversation blind action)."
            )
        }
        let resolvedConv = try await verifyAndSelectWriteTarget(targetConv, in: window, pid: pid)
        let appEl = ax.appElement(for: pid)
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let modalBtn = findApprovalButtonInOpenModals(named: buttonName, appEl: appEl, window: window)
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
        _ = ax.press(btnEl)
        _ = await TurnObserver.waitForChange(pid: pid, element: rightPane, timeout: 0.35)
        _ = try? await Self.awaitCondition(
            timeout: 1.0, pollNanoseconds: 60_000_000, evaluateFirst: true
        ) {
            () -> Bool? in
            if matchedInModal {
                return findApprovalButtonInOpenModals(named: buttonName, appEl: appEl, window: window)
                    == nil
                    ? true : nil
            }
            let currentPane = ax.findRightPaneElement(in: window) ?? window
            if findStopGeneratingButton(in: currentPane) != nil { return true }
            let afterLookup = await findApprovalButtonInLatestTurn(
                named: buttonName, in: messageRootElement(in: currentPane))
            return afterLookup.button == nil ? true : nil
        }
        let refreshedPane = ax.findRightPaneElement(in: window) ?? window
        let detectedMode = await detectPaneMode(in: refreshedPane, fallback: req.mode)
        let existingMeta = await state.meta(for: resolvedConv.id)
        let appliedFolder: String? =
            (detectedMode == .task) ? (existingMeta?.lastFolder ?? req.folder) : nil
        await state.recordSubmission(
            conversationId: resolvedConv.id,
            promptPrefix: existingMeta?.promptPrefix, folder: appliedFolder, pid: pid,
            beforeSidebarIDs: existingMeta?.beforeSidebarIDs ?? [])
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
        now: () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0 },
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        selectConversation: (String) async -> StopTurnSelectionOutcome,
        hasStopButton: () -> Bool,
        pressStopButton: () -> Bool
    ) async -> Bool {
        let cleanId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanId.isEmpty { return true }
        if cleanId.hasPrefix("pending-") { return false }
        switch await selectConversation(cleanId) {
        case .conversationNotFound:
            return true
        case .unreachable:
            return false
        case .selected:
            break
        }
        guard hasStopButton() else { return true }
        guard pressStopButton() else { return !hasStopButton() }
        let deadline = now() + max(0, timeout)
        while now() < deadline {
            if Task.isCancelled { return false }
            if !hasStopButton() { return true }
            if pollNanoseconds > 0 {
                do {
                    try await sleep(pollNanoseconds)
                } catch {
                    return false
                }
            }
            if Task.isCancelled { return false }
            if !hasStopButton() { return true }
        }
        return !hasStopButton()
    }

    public func stopTurn(_ conversationId: String) async -> Bool {
        await stopTurn(conversationId, allowUnminimize: true)
    }

    public func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        let cleanId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanId.isEmpty { return true }
        if cleanId.hasPrefix("pending-") { return false }
        if !allowUnminimize && windowPositioner.isGeminiFrontmost() { return false }
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return false }
        return await withAutomationCriticalSection {
            if !allowUnminimize && windowPositioner.isGeminiFrontmost() { return false }
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer {
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
            }
            guard let liveRunning = ax.runningApp() else { return false }
            let pid = liveRunning.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: allowUnminimize)
            else {
                return false
            }
            return await Self.driveStopTurn(
                conversationId: cleanId,
                selectConversation: { targetId in
                    do {
                        try await self.ensureConversationSelected(targetId, in: window, pid: pid)
                        return .selected
                    } catch DriverError.conversationNotFound {
                        if self.resetSidebarScrollIfDisplaced(in: window, threshold: 0.02) {
                            do {
                                try await self.ensureConversationSelected(targetId, in: window, pid: pid)
                                return .selected
                            } catch DriverError.conversationNotFound {
                                // Continue to hidden-outline check below.
                            } catch {
                                return .unreachable
                            }
                        }
                        if FocusGuard.isAppHidden(self.ax.runningApp()) && !self.hasSidebarOutline(in: window) {
                            return .unreachable
                        }
                        return .conversationNotFound
                    } catch {
                        return .unreachable
                    }
                },
                hasStopButton: {
                    let rightPane = self.ax.findRightPaneElement(in: window) ?? window
                    return self.findStopGeneratingButton(in: rightPane) != nil
                },
                pressStopButton: {
                    let rightPane = self.ax.findRightPaneElement(in: window) ?? window
                    guard let stopBtn = self.findStopGeneratingButton(in: rightPane) else { return false }
                    self.ax.setMessagingTimeout(stopBtn, seconds: 1.0)
                    return Self.isPressAccepted(self.ax.press(stopBtn))
                }
            )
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
        _ ctx: GenerationProbeContext,
        paneHydrated: () -> Bool,
        hasStopButton: () -> Bool
    ) -> ConversationGenerationProbe? {
        let cleanId = ctx.conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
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

    public func probeConversationGeneration(_ conversationId: String) async
        -> ConversationGenerationProbe
    {
        let cleanId = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanId.isEmpty { return .indeterminate(reason: "empty_conversation_id") }
        if cleanId.hasPrefix("pending-") { return .indeterminate(reason: "pending_conversation_id") }
        guard ax.isAXTrusted() else { return .indeterminate(reason: "ax_untrusted") }
        guard let running = ax.runningApp() else { return .notGenerating }
        return await withAutomationCriticalSection {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer {
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
            }
            guard let liveRunning = ax.runningApp() else { return .notGenerating }
            let pid = liveRunning.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false) else {
                return .indeterminate(reason: "window_unavailable")
            }
            let appEl = ax.appElement(for: pid)
            var openModals = ax.findOpenModalContainers(appEl: appEl, window: window)
            if !openModals.isEmpty && !sidebarDeleteTracker.isActive {
                let cleared = await dismissSidebarDeleteModalsInWindow(appEl: appEl, window: window)
                if cleared > 0 {
                    openModals = ax.findOpenModalContainers(appEl: appEl, window: window)
                }
            }
            let windowHydrated =
                ax.findSplitGroupElement(in: window) != nil || findSidebarOutlineElement(in: window) != nil
            let alreadySelected =
                !isRightPaneShowingUserTemporaryChat(in: window)
                && readSelectedSidebarConversationId(in: window, visibleOnly: true) == cleanId
            let preCtx = GenerationProbeContext(
                conversationId: cleanId,
                axTrusted: true,
                appRunning: true,
                windowAccessible: true,
                hasBlockingModal: !openModals.isEmpty,
                windowHydrated: windowHydrated,
                alreadySelectedInMainPane: alreadySelected,
                deferredForegroundOrDraft: windowPositioner.isGeminiFrontmost()
                    || shouldDeferGlobalSidebarCleanup(in: window)
            )
            let isPaneHydrated: () -> Bool = {
                let pane = self.ax.findRightPaneElement(in: window) ?? window
                return self.findComposerLiveElement(in: pane) != nil
                    || self.findLastScrollArea(in: pane) != nil
            }
            let hasStopBtn: () -> Bool = {
                let pane = self.ax.findRightPaneElement(in: window) ?? window
                return self.findStopGeneratingButton(in: pane) != nil
            }
            if let early = Self.evaluatePreSelectionGenerationProbe(
                preCtx, paneHydrated: isPaneHydrated, hasStopButton: hasStopBtn)
            {
                return early
            }
            do {
                try await ensureConversationSelected(cleanId, in: window, pid: pid)
            } catch DriverError.conversationNotFound {
                if resetSidebarScrollIfDisplaced(in: window, threshold: 0.02) {
                    do {
                        try await ensureConversationSelected(cleanId, in: window, pid: pid)
                    } catch DriverError.conversationNotFound {
                        if FocusGuard.isAppHidden(ax.runningApp()) || !hasSidebarOutline(in: window) {
                            return .indeterminate(reason: "sidebar_unavailable")
                        }
                        return .notGenerating
                    } catch {
                        return .indeterminate(reason: "selection_failed")
                    }
                } else if FocusGuard.isAppHidden(ax.runningApp()) || !hasSidebarOutline(in: window) {
                    return .indeterminate(reason: "sidebar_unavailable")
                } else {
                    return .notGenerating
                }
            } catch {
                return .indeterminate(reason: "selection_failed")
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
        let detectedMode: GeminiMode?
        let targetButtonAvailable: Bool
        let anyModeToggleAvailable: Bool
        let hasExistingMessageRows: Bool
        let isNonPersistentView: Bool

        init(
            detectedMode: GeminiMode?,
            targetButtonAvailable: Bool,
            anyModeToggleAvailable: Bool,
            hasExistingMessageRows: Bool,
            isNonPersistentView: Bool = false
        ) {
            self.detectedMode = detectedMode
            self.targetButtonAvailable = targetButtonAvailable
            self.anyModeToggleAvailable = anyModeToggleAvailable
            self.hasExistingMessageRows = hasExistingMessageRows
            self.isNonPersistentView = isNonPersistentView
        }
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
                    && pollIdx >= 1)
                    || pollIdx == 6
                {
                    recoveryCount += 1
                    try await recoverBlankChat()
                } else if pollDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: pollDelayNanoseconds)
                }
                latest = try await inspect()
                if matchesTarget(latest) { return }
                if latest.targetButtonAvailable && !latest.hasExistingMessageRows
                    && !latest.isNonPersistentView
                {
                    break
                }
            }
        }
        if latest.isNonPersistentView {
            throw DriverError.unavailable(
                "Gemini.app remained on a temporary chat screen after New Chat recovery. [\(await diagnostics())]"
            )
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
            if pressAttempt + 1 < pressBudget
                && (latest.hasExistingMessageRows || latest.isNonPersistentView)
            {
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
                "Gemini.app did not clear existing message rows for a new '\(targetMode.rawValue)' chat. [\(diag)]"
            )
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
        return pane != window
            ? !ax.findTrailingMessageRowElements(in: pane, trailingCount: 1).isEmpty : false
    }

    internal func triggerNewChatAction(in window: AXUIElement, appEl: AXUIElement, pid: pid_t)
        async throws
    {
        _ = ax.cancelOpenMenus(appEl: appEl, window: window)
        if let popover = ax.findFirstElement(
            in: ax.findSplitGroupElement(in: window) ?? window, maxDepth: 5, outlineRowLimit: 1,
            skipMessageListRows: true, matching: { $0.role == "AXPopover" })
        {
            _ = ax.cancel(popover)
        }
        if ax.findSplitGroupElement(in: window) == nil, findNewChatLiveButton(in: window) == nil,
            findModeLiveButton(.task, in: window) == nil,
            let miniCollapseBtn = ax.findFirstElement(
                in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { $0.role == "AXButton" && $0.identifier == "collapse_button" })
        {
            _ = ax.press(miniCollapseBtn)
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if !hasSidebarOutline(in: window) { _ = try await ensureSidebarExpandedIfNeeded(in: window) }
        // If the user manually left Gemini.app on a blank Temporary Chat screen, exit that active toggle first
        // (never turns temporary chat on) so New Chat reliably lands on a persistent conversation.
        if let exitTempBtn = findActiveExitTempChatButton(in: window) {
            _ = ax.press(exitTempBtn)
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        if let newChatBtn = findNewChatLiveButton(in: window) {
            _ = ax.press(newChatBtn)
        } else if ax.runningApp()?.processIdentifier == pid {
            ax.postNewChatShortcutToPid(pid)
        }
    }

    internal func ensureModelAndLevel(
        mode: GeminiMode, requestedModel: String, requestedLevel: String?, in window: AXUIElement,
        pid: pid_t
    ) async throws -> (model: String, level: String?, note: String?) {
        let targetModel = Presets.normalizeModel(requestedModel) ?? requestedModel.lowercased()
        let (targetLevel, levelSkipNote) = Self.effectiveTargetLevel(
            mode: mode, model: targetModel, requestedLevel: requestedLevel)
        let splitGroup = ax.findSplitGroupElement(in: window) ?? window
        guard let msBtn = findModelSelectorLiveButton(in: splitGroup) else {
            throw DriverError.unavailable(
                "Could not find Gemini model selector ('tab_stop_model_selector').")
        }
        let currentParsed = GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn))
        if mode == .task && currentParsed.model == targetModel {
            return (targetModel, nil, levelSkipNote)
        }
        if mode != .task && currentParsed.model == targetModel
            && (targetLevel == nil || currentParsed.level == targetLevel)
        {
            return (targetModel, targetModel == "auto" ? nil : (currentParsed.level ?? targetLevel), nil)
        }
        let popoverFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var shouldCleanupPopover = true
        func findPopover() -> AXUIElement? {
            ax.findFirstElement(
                in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true
            ) {
                $0.role == "AXPopover"
            }
        }

        func openPopover() async throws -> AXUIElement? {
            if let existing = findPopover() { return existing }
            _ = ax.press(msBtn)
            _ = await TurnObserver.waitForChange(pid: pid, element: splitGroup, timeout: 0.2)
            return try await Self.awaitCondition(timeout: 1.2, pollNanoseconds: 60_000_000) {
                findPopover()
            }
        }

        func closePopover() async {
            for _ in 0..<2 {
                guard let popover = findPopover() else { break }
                if ax.cancel(popover) != .success { _ = ax.press(msBtn) }
                if (try? await Self.awaitCondition(
                    timeout: 0.20, pollNanoseconds: 50_000_000, evaluateFirst: false,
                    { findPopover() == nil ? true : nil })) == true
                {
                    break
                }
            }
            shouldCleanupPopover = false
        }
        defer {
            if shouldCleanupPopover, let popover = findPopover(), ax.cancel(popover) != .success {
                _ = ax.press(msBtn)
            }
            FocusGuard.restoreIfStolen(
                popoverFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        if currentParsed.model != targetModel {
            guard let popover = try await openPopover() else {
                throw DriverError.unavailable("Failed to open Gemini model selector popover.")
            }
            let options = GeminiSelectors.extractModelOptions(
                from: try await ax.snapshotTree(
                    popover, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true))
            if mode == .ask, !options.isEmpty, await state.capabilities(for: pid) == nil {
                var discoveredModels: [String] = []
                var seen: Set<String> = []
                var discoveredLevels: [String: [String]] = [:]
                for opt in options where seen.insert(opt.canonical).inserted {
                    discoveredModels.append(opt.canonical)
                    discoveredLevels[opt.canonical] =
                        (opt.canonical == "auto")
                        ? [] : (Self.supportedLevelsByModel[opt.canonical] ?? ["low", "medium", "high"])
                }
                await state.storeCapabilities(
                    CachedCapabilities(
                        pid: pid, models: discoveredModels, levelsByModel: discoveredLevels, fetchedAt: Date()))
            }
            guard let targetOpt = options.first(where: { $0.canonical == targetModel }) else {
                throw PresetError.unavailableModel(
                    requested: targetModel, available: options.map(\.canonical))
            }
            guard
                let modelBtnEl = ax.findFirstElement(
                    in: popover, maxDepth: 4,
                    matching: {
                        $0.role == "AXButton"
                            && ($0.description == targetOpt.description || $0.title == targetOpt.description)
                    })
            else {
                throw DriverError.unavailable("Model option button '\(targetOpt.description)' disappeared.")
            }
            _ = ax.press(modelBtnEl)
            _ = try await Self.awaitCondition(timeout: 2.0, pollNanoseconds: 50_000_000) { () -> Bool? in
                GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn)).model == targetModel
                    ? true : nil
            }
        }
        if mode == .task {
            await closePopover()
            return (
                GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn)).model ?? targetModel, nil,
                levelSkipNote
            )
        }
        var appliedLevel: String?
        var note: String?
        if targetModel != "auto" {
            let refreshedParsed = GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn))
            appliedLevel = refreshedParsed.level
            if let targetLevel, refreshedParsed.level != targetLevel {
                guard let popover = try await openPopover() else {
                    throw DriverError.unavailable("Failed to reopen Gemini model popover for thinking level.")
                }
                guard
                    let tlBtnEl = ax.findFirstElement(
                        in: popover, maxDepth: 5,
                        matching: {
                            $0.role == "AXButton"
                                && (["thinking level", "思考等级"].contains(
                                    GeminiSelectors.buttonCandidateLabel($0).lowercased())
                                    || ["thinking level", "思考等级"].contains(
                                        ($0.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                            .lowercased()))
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
                    _ = ax.press(tlBtnEl)
                    if let nestedPop = try await Self.awaitCondition(
                        timeout: 1.8, pollNanoseconds: 50_000_000,
                        { () -> AXUIElement? in
                            ax.findFirstElement(
                                in: tlBtnEl, maxDepth: 3, outlineRowLimit: 1, skipMessageListRows: true,
                                matching: { $0.role == "AXPopover" })
                        })
                    {
                        let levelOptions = GeminiSelectors.extractThinkingLevelOptions(
                            from: try await ax.snapshotTree(
                                nestedPop, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true))
                        if let match = levelOptions.first(where: { $0.canonical == targetLevel }),
                            let lvlBtnEl = ax.findFirstElement(
                                in: nestedPop, maxDepth: 4,
                                matching: {
                                    $0.role == "AXButton"
                                        && ($0.description == match.description || $0.title == match.description)
                                })
                        {
                            _ = ax.press(lvlBtnEl)
                            _ = try await Self.awaitCondition(timeout: 0.6, pollNanoseconds: 50_000_000) {
                                () -> Bool? in
                                GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn)).level
                                    == match.canonical ? true : nil
                            }
                            appliedLevel = match.canonical
                        } else {
                            note =
                                "\(targetLevel) unavailable → kept \(refreshedParsed.level ?? levelOptions.first(where: \.selected)?.canonical ?? "default")"
                        }
                    } else {
                        note = "Thinking level popover did not open, kept \(refreshedParsed.level ?? "default")"
                    }
                }
            }
        }
        await closePopover()
        let finalParsed = GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn))
        return (
            finalParsed.model ?? targetModel,
            targetModel == "auto" ? nil : (finalParsed.level ?? appliedLevel), note
        )
    }
}
