@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import Foundation
import GDDCore

/// Live macOS `AXUIElement` driver for `/Applications/Gemini.app`.
///
/// Concurrency contract:
/// - `ToolExecutor` already acquires `UILock` around `submit` and `read`, so `GeminiDriver`
///   never acquires `UILock` itself (preventing deadlocks).
/// - `doctor(includeModels:)` is strictly read-only and non-invasive (never clicks/opens popovers).
/// - `read(_:)` returns promptly so `JobWaiter` can multiplex 1–4 concurrent tasks fairly.
public struct GeminiDriver: GeminiDriving {
    private actor DriverState {
        struct Meta {
            var startedAt: Date
            var promptPrefix: String?
        }

        private var metadata: [String: Meta] = [:]

        func recordSubmission(conversationId: String, promptPrefix: String?) {
            metadata[conversationId] = Meta(startedAt: Date(), promptPrefix: promptPrefix)
        }

        func meta(for conversationId: String) -> Meta? {
            metadata[conversationId]
        }
    }

    private static let supportedModels: [String] = ["auto", "hydrogen", "neon", "carbon"]
    private static let supportedLevelsByModel: [String: [String]] = [
        "auto": [],
        "hydrogen": ["low", "medium", "high"],
        "neon": ["low", "medium", "high"],
        "carbon": ["low", "medium", "high"],
    ]

    private enum FocusContext {
        @TaskLocal static var previousFrontmost: NSRunningApplication?
    }

    private let ax: AXClient
    private let state = DriverState()

    public init(ax: AXClient = AXClient()) {
        self.ax = ax
    }

    @discardableResult
    private func pressPreservingFocus(_ element: AXUIElement) -> AXError {
        ax.press(element, restoreFocusTo: FocusContext.previousFrontmost)
    }

    // MARK: - GeminiDriving

    public func doctor(includeModels: Bool) async -> DoctorReport {
        let installed = ax.isAppInstalled()
        let running = ax.runningApp()
        let trusted = ax.isAXTrusted()
        var notes: [String] = []

        if !installed {
            notes.append("Gemini.app not found in /Applications or ~/Applications.")
        }
        if !trusted {
            notes.append("Accessibility permission is not granted for the current host process.")
        }
        if installed && running == nil {
            notes.append("Gemini.app is not currently running (will launch in background on demand).")
        }

        if let running, trusted {
            let appEl = ax.appElement(for: running.processIdentifier)
            do {
                let win = try await ax.findMainWindow(appEl: appEl)
                let rightPane = ax.findRightPaneElement(in: win) ?? win
                if let msBtn = ax.findFirstElement(
                    in: rightPane,
                    maxDepth: 5,
                    outlineRowLimit: 1,
                    skipMessageListRows: true,
                    matching: { $0.identifier == "tab_stop_model_selector" }
                ) {
                    let msNode = ax.readShallowNode(msBtn)
                    if let desc = msNode.description ?? msNode.title {
                        let parsed = GeminiSelectors.parseModelSelectorDescription(desc)
                        if let m = parsed.model {
                            let lvlStr = parsed.level.map { " (\($0))" } ?? ""
                            notes.append("Current Gemini.app selection: \(m)\(lvlStr).")
                        }
                    }
                }
            } catch {
                notes.append("Gemini.app running but main window not yet accessible: \(error.localizedDescription)")
            }
        }

        let models = includeModels ? Self.supportedModels : []
        let levels = includeModels ? Self.supportedLevelsByModel : [:]
        return DoctorReport(
            ok: installed && trusted,
            appInstalled: installed,
            appRunning: running != nil,
            axTrusted: trusted,
            availableModels: models,
            availableLevelsByModel: levels,
            notes: notes
        )
    }

    public func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        guard ax.isAXTrusted() else {
            throw DriverError.unavailable(
                "Accessibility trust is missing. Grant Accessibility permission to Antigravity/terminal in System Settings."
            )
        }

        let previousFrontmost = NSWorkspace.shared.frontmostApplication
        defer { ax.restoreFocusIfStolen(previousFrontmost: previousFrontmost) }

        return try await FocusContext.$previousFrontmost.withValue(previousFrontmost) {
            let pid = try await ax.ensureRunningInBackground()
            ax.restoreFocusIfStolen(previousFrontmost: previousFrontmost)

            let appEl = ax.appElement(for: pid)
            let window = try await ax.findMainWindow(appEl: appEl)

            let result: SubmitResult
            if let approvalBtnLabel = req.approvalButton {
                result = try await submitApproval(
                    approvalBtnLabel,
                    req: req,
                    pid: pid,
                    appEl: appEl,
                    window: window
                )
            } else if let existingConv = req.conversation {
                result = try await submitFollowUp(
                    existingConv,
                    req: req,
                    pid: pid,
                    appEl: appEl,
                    window: window
                )
            } else {
                result = try await submitNewChat(req: req, pid: pid, appEl: appEl, window: window)
            }
            ax.restoreFocusIfStolen(previousFrontmost: previousFrontmost)
            return result
        }
    }

    public func read(_ conv: ConversationRef) async throws -> TurnState {
        guard ax.isAXTrusted() else {
            throw DriverError.unavailable("Accessibility trust is missing.")
        }
        guard let running = ax.runningApp() else {
            return .failed(reason: "Gemini.app is not running.")
        }

        let previousFrontmost = NSWorkspace.shared.frontmostApplication
        defer { ax.restoreFocusIfStolen(previousFrontmost: previousFrontmost) }

        return try await FocusContext.$previousFrontmost.withValue(previousFrontmost) {
            let appEl = ax.appElement(for: running.processIdentifier)
            let window = try await ax.findMainWindow(appEl: appEl)

            if !conv.isTemporary && !conv.id.hasPrefix("pending-") {
                try await ensureConversationSelected(conv.id, in: window)
            }

            let rightPane = ax.findRightPaneElement(in: window) ?? window
            let messageRoot = findMessageScrollAreaElement(in: rightPane) ?? rightPane
            let snapshot: AXNode
        do {
            snapshot = try await ax.snapshotTree(messageRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false)
        } catch {
            snapshot = try await ax.snapshotTree(window, maxDepth: 16, outlineRowLimit: 4, skipMessageListRows: false)
        }

        let meta = await state.meta(for: conv.id)
        let elapsed = meta.map { Date().timeIntervalSince($0.startedAt) } ?? 0
        var turn = GeminiSelectors.extractTurnState(
            from: snapshot,
            expectedPromptPrefix: meta?.promptPrefix,
            elapsed: elapsed
        )

        // If `extractTurnState` reports `.running` cleanly, double-check whether generation stopped without copy-button.
        if case .running = turn {
            return .running(elapsed: elapsed)
        }
        if case .done(let md, let steps) = turn, md.isEmpty, steps.isEmpty {
            turn = .done(markdown: "(empty response)", steps: steps)
        }
        return turn
        }
    }

    // MARK: - Submission Flows

    private func submitNewChat(
        req: SubmitRequest,
        pid: pid_t,
        appEl: AXUIElement,
        window: AXUIElement
    ) async throws -> SubmitResult {
        let beforeSidebarIDs = Set(readSidebarConversations(in: window).map(\.id))

        // 1. New Chat
        if let newChatBtn = findNewChatLiveButton(in: window) {
            _ = pressPreservingFocus(newChatBtn)
            await settleAfterAction(pid: pid, element: window, duration: 0.35)
        }

        // 2. Mode (MUST run after New Chat because New Chat resets mode to Ask)
        try await ensureMode(req.mode, in: window, pid: pid)

        // 3. Model & Thinking Level (MUST run before Temp Chat)
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            requestedModel: req.model,
            requestedLevel: req.level,
            in: window,
            pid: pid
        )

        // 4. Temporary Chat toggle (Ask mode only; Task mode has no temporary chat)
        if req.mode != .task {
            try await ensureTemporaryChat(active: !req.keepHistory, in: window, pid: pid)
        }

        // 5. Folder attachment (Task mode only)
        if req.mode == .task {
            try await ensureTaskFolder(req.folder, in: window, appEl: appEl, pid: pid)
        }

        // 6. Set prompt via AXValue (zero clipboard) & send
        let promptPrefix = makePromptPrefix(req.prompt)
        try await enterPromptAndSend(req.prompt, in: window, pid: pid)

        // 7. Resolve ConversationRef
        let convRef: ConversationRef
        if !req.keepHistory {
            convRef = ConversationRef(id: "ephemeral-\(UUID().uuidString.lowercased())", title: nil, isTemporary: true)
        } else if let discovered = await pollNewSidebarConversation(
            in: window,
            previousIDs: beforeSidebarIDs,
            timeout: 15.0
        ) {
            convRef = ConversationRef(id: discovered.id, title: discovered.title, isTemporary: false)
        } else {
            convRef = ConversationRef(id: "pending-\(UUID().uuidString.lowercased())", title: nil, isTemporary: false)
        }

        await state.recordSubmission(conversationId: convRef.id, promptPrefix: promptPrefix)
        return SubmitResult(
            conversation: convRef,
            appliedModel: appliedModel,
            appliedLevel: appliedLevel,
            note: modelNote
        )
    }

    private func submitFollowUp(
        _ conv: ConversationRef,
        req: SubmitRequest,
        pid: pid_t,
        appEl: AXUIElement,
        window: AXUIElement
    ) async throws -> SubmitResult {
        if !conv.isTemporary && !conv.id.hasPrefix("pending-") {
            try await ensureConversationSelected(conv.id, in: window)
        }

        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            requestedModel: req.model,
            requestedLevel: req.level,
            in: window,
            pid: pid
        )

        let promptPrefix = makePromptPrefix(req.prompt)
        try await enterPromptAndSend(req.prompt, in: window, pid: pid)
        await state.recordSubmission(conversationId: conv.id, promptPrefix: promptPrefix)

        return SubmitResult(
            conversation: conv,
            appliedModel: appliedModel,
            appliedLevel: appliedLevel,
            note: modelNote
        )
    }

    private func submitApproval(
        _ buttonName: String,
        req: SubmitRequest,
        pid: pid_t,
        appEl: AXUIElement,
        window: AXUIElement
    ) async throws -> SubmitResult {
        let conv = req.conversation ?? ConversationRef(id: "ephemeral-current", isTemporary: true)
        if !conv.isTemporary && !conv.id.hasPrefix("pending-") {
            try await ensureConversationSelected(conv.id, in: window)
        }

        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let targetNeedle = GeminiSelectors.stripShortcutSuffix(buttonName).lowercased()

        let msgRoot = findMessageScrollAreaElement(in: rightPane) ?? rightPane
        let btnEl = ax.findFirstElement(in: msgRoot, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false) { node in
            guard node.role == "AXButton", node.enabled != false else { return false }
            let candidate = GeminiSelectors.stripShortcutSuffix(node.title ?? node.description ?? "").lowercased()
            return !candidate.isEmpty && (candidate == targetNeedle || candidate.contains(targetNeedle))
        }

        guard let btnEl else {
            throw DriverError.submissionFailed("Approval button '\(buttonName)' not found in active Gemini turn.")
        }

        _ = pressPreservingFocus(btnEl)
        await settleAfterAction(pid: pid, element: rightPane, duration: 0.4)
        await state.recordSubmission(conversationId: conv.id, promptPrefix: nil)

        return SubmitResult(
            conversation: conv,
            appliedModel: req.model,
            appliedLevel: req.level
        )
    }

    // MARK: - Control Helpers

    private func ensureMode(_ mode: GeminiMode, in window: AXUIElement, pid: pid_t) async throws {
        var rightPane = ax.findRightPaneElement(in: window) ?? window
        let initialSnap = try await ax.snapshotTree(rightPane, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true)
        if GeminiSelectors.detectMode(in: initialSnap) == mode {
            return
        }

        for attempt in 0..<2 {
            rightPane = ax.findRightPaneElement(in: window) ?? window
            guard let modeBtn = findModeLiveButton(mode, in: rightPane) else {
                // In newer Gemini.app builds without an explicit Ask/Task toggle in Ask mode, Ask is default.
                if mode == .ask { return }
                throw DriverError.unavailable("Could not find Gemini mode button for '\(mode.rawValue)'.")
            }
            _ = pressPreservingFocus(modeBtn)
            await settleAfterAction(pid: pid, element: rightPane, duration: 0.4)

            let updatedSnap = try await ax.snapshotTree(rightPane, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true)
            if GeminiSelectors.detectMode(in: updatedSnap) == mode {
                return
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        if mode == .task {
            throw DriverError.unavailable("Failed to switch Gemini.app into Task mode ('chat-input-mode-assign' did not become selected).")
        }
    }

    private func ensureModelAndLevel(
        requestedModel: String,
        requestedLevel: String?,
        in window: AXUIElement,
        pid: pid_t
    ) async throws -> (model: String, level: String?, note: String?) {
        let targetModel = Presets.normalizeModel(requestedModel) ?? requestedModel.lowercased()
        let targetLevel: String? = (targetModel == "auto")
            ? nil
            : requestedLevel.flatMap { Presets.normalizeLevel($0) ?? GeminiSelectors.normalizeLocalizedLevel($0) }

        let splitGroup = ax.findSplitGroupElement(in: window) ?? window
        guard let msBtn = findModelSelectorLiveButton(in: splitGroup) else {
            throw DriverError.unavailable("Could not find Gemini model selector ('tab_stop_model_selector').")
        }

        let currentDesc = ax.readShallowNode(msBtn).description ?? ax.readShallowNode(msBtn).title ?? ""
        let currentParsed = GeminiSelectors.parseModelSelectorDescription(currentDesc)

        // Fast path: skip opening popover if model + level already match!
        if currentParsed.model == targetModel && (targetLevel == nil || currentParsed.level == targetLevel) {
            return (targetModel, targetModel == "auto" ? nil : (currentParsed.level ?? targetLevel), nil)
        }

        let wasHiddenBeforePopover = ax.runningApp()?.isHidden == true
        defer {
            if wasHiddenBeforePopover, let app = ax.runningApp(), !app.isHidden {
                ax.restoreFocusIfStolen(previousFrontmost: FocusContext.previousFrontmost)
                _ = app.hide()
            }
        }

        // Step 1: Select model if needed
        if currentParsed.model != targetModel {
            guard let popover = await openModelPopover(msBtn: msBtn, in: splitGroup, pid: pid) else {
                throw DriverError.unavailable("Failed to open Gemini model selector popover.")
            }
            let popSnap = try await ax.snapshotTree(popover, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true)
            let options = GeminiSelectors.extractModelOptions(from: popSnap)
            guard let targetOpt = options.first(where: { $0.canonical == targetModel }) else {
                await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
                throw PresetError.unavailableModel(requested: targetModel, available: options.map(\.canonical))
            }
            guard let modelBtnEl = ax.findFirstElement(in: popover, maxDepth: 4, matching: {
                $0.role == "AXButton" && ($0.description == targetOpt.description || $0.title == targetOpt.description)
            }) else {
                await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
                throw DriverError.unavailable("Model option button '\(targetOpt.description)' disappeared.")
            }

            _ = pressPreservingFocus(modelBtnEl)
            await waitForModelDescriptionChange(msBtn: msBtn, targetModel: targetModel, timeout: 2.0)
        }

        // Step 2: Select thinking level if needed (Auto has no Thinking level control)
        var appliedLevel: String? = nil
        var note: String? = nil

        if targetModel != "auto" {
            let refreshedDesc = ax.readShallowNode(msBtn).description ?? ax.readShallowNode(msBtn).title ?? ""
            let refreshedParsed = GeminiSelectors.parseModelSelectorDescription(refreshedDesc)
            appliedLevel = refreshedParsed.level

            if let targetLevel, refreshedParsed.level != targetLevel {
                guard let popover = await openModelPopover(msBtn: msBtn, in: splitGroup, pid: pid) else {
                    throw DriverError.unavailable("Failed to reopen Gemini model popover for thinking level.")
                }
                guard let tlBtnEl = ax.findFirstElement(in: popover, maxDepth: 5, matching: { node in
                    guard node.role == "AXButton" else { return false }
                    let label = (node.description ?? node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return label == "thinking level" || label == "思考等级"
                }) else {
                    await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
                    appliedLevel = nil
                    note = "\(targetLevel) unavailable → none"
                    return (targetModel, appliedLevel, note)
                }

                let tlVal = ax.readShallowNode(tlBtnEl).value
                if let tlVal, let normVal = GeminiSelectors.normalizeLocalizedLevel(tlVal), normVal == targetLevel {
                    appliedLevel = normVal
                } else {
                    _ = pressPreservingFocus(tlBtnEl)
                    if let nestedPop = await waitForNestedPopover(inside: tlBtnEl, timeout: 1.8) {
                        let nestedSnap = try await ax.snapshotTree(nestedPop, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true)
                        let levelOptions = GeminiSelectors.extractThinkingLevelOptions(from: nestedSnap)
                        if let match = levelOptions.first(where: { $0.canonical == targetLevel }) {
                            if let lvlBtnEl = ax.findFirstElement(in: nestedPop, maxDepth: 4, matching: {
                                $0.role == "AXButton" && ($0.description == match.description || $0.title == match.description)
                            }) {
                                _ = pressPreservingFocus(lvlBtnEl)
                                try await Task.sleep(nanoseconds: 350_000_000)
                                appliedLevel = match.canonical
                            }
                        } else {
                            note = "\(targetLevel) unavailable → \(levelOptions.first?.canonical ?? "default")"
                        }
                    }
                }
            }
        }

        // Always close popovers cleanly before proceeding
        await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
        let finalDesc = ax.readShallowNode(msBtn).description ?? ax.readShallowNode(msBtn).title ?? ""
        let finalParsed = GeminiSelectors.parseModelSelectorDescription(finalDesc)
        return (finalParsed.model ?? targetModel, finalParsed.level ?? appliedLevel, note)
    }

    private func ensureTemporaryChat(active: Bool, in window: AXUIElement, pid: pid_t) async throws {
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = try await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)
        let currentlyActive = GeminiSelectors.isTempChatActive(in: paneSnap)
        if currentlyActive == active {
            return
        }
        guard let tempBtn = ax.findFirstElement(
            in: window,
            maxDepth: 7,
            outlineRowLimit: 1,
            skipMessageListRows: true,
            matching: { $0.identifier == "tempChat_button" }
        ) ?? ax.findFirstElement(
            in: window,
            maxDepth: 7,
            outlineRowLimit: 1,
            skipMessageListRows: true,
            matching: { node in
                guard node.role == "AXButton", node.identifier != "collapse_button" else { return false }
                let label = (node.primaryLabel ?? "").lowercased()
                return label == "temporary chat" || label == "exit temporary chat"
                    || label == "开启临时对话" || label == "关闭临时对话"
            }
        ) else {
            if !active { return }
            return
        }
        _ = pressPreservingFocus(tempBtn)
        // Wait for Temporary Chat UI state to settle (avoid exiting early on intermediate layout notifications).
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 150_000_000)
            let updatedPane = ax.findRightPaneElement(in: window) ?? window
            if let snap = try? await ax.snapshotTree(updatedPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true),
               GeminiSelectors.isTempChatActive(in: snap) == active,
               findComposerLiveElement(in: updatedPane) != nil {
                return
            }
        }
    }

    private func ensureTaskFolder(_ folder: String?, in window: AXUIElement, appEl: AXUIElement, pid: pid_t) async throws {
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = try await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)
        let currentAttached = GeminiSelectors.detectAttachedFolderName(in: paneSnap)

        if let currentAttached {
            if let folder {
                let targetBase = URL(fileURLWithPath: folder).lastPathComponent
                if currentAttached == targetBase {
                    return
                }
            }
            if let removeBtn = ax.findFirstElement(in: rightPane, maxDepth: 6, skipMessageListRows: true, matching: {
                $0.role == "AXButton" && (($0.primaryLabel ?? "").lowercased() == "remove" || ($0.primaryLabel ?? "") == "移除")
            }) {
                _ = pressPreservingFocus(removeBtn)
                await settleAfterAction(pid: pid, element: rightPane, duration: 0.35)
            }
        }

        guard let folder else { return }
        guard let folderBtn = ax.findFirstElement(in: rightPane, maxDepth: 6, skipMessageListRows: true, matching: {
            $0.role == "AXButton" && ["folder", "folders", "文件夹"].contains(($0.primaryLabel ?? "").lowercased())
        }) else {
            throw DriverError.unavailable("Gemini task-mode folder attach button not found.")
        }

        _ = pressPreservingFocus(folderBtn)
        let targetName = URL(fileURLWithPath: folder).lastPathComponent.lowercased()
        let normalizedTarget = (folder as NSString).standardizingPath.lowercased()

        // Poll up to 3.5s for AXMenuItem entries
        var matchedItem: AXUIElement?
        for _ in 0..<14 {
            try await Task.sleep(nanoseconds: 250_000_000)
            let items = ax.findAllElements(in: appEl, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) { node in
                node.role == "AXMenuItem" && node.identifier != "performAction" && node.enabled != false
            }
            for item in items {
                let shallow = ax.readShallowNode(item)
                let val = (shallow.value ?? "").lowercased()
                let title = (shallow.title ?? shallow.description ?? "").lowercased()
                if val == normalizedTarget || val.hasSuffix("/" + targetName) || title == targetName {
                    matchedItem = item
                    break
                }
            }
            if matchedItem != nil { break }
        }

        if let matchedItem {
            _ = pressPreservingFocus(matchedItem)
            await settleAfterAction(pid: pid, element: rightPane, duration: 0.45)
        } else {
            // Dismiss menu cleanly
            if let assignBtn = findModeLiveButton(.task, in: rightPane) {
                _ = pressPreservingFocus(assignBtn)
            }
            throw DriverError.unavailable("Folder '\(folder)' was not found in Gemini.app's Folder attach menu.")
        }
    }

    private func enterPromptAndSend(_ prompt: String, in window: AXUIElement, pid: pid_t) async throws {
        var composer: AXUIElement? = nil
        var activeRightPane: AXUIElement = ax.findRightPaneElement(in: window) ?? window
        let composerDeadline = Date().addingTimeInterval(3.0)
        while Date() < composerDeadline {
            activeRightPane = ax.findRightPaneElement(in: window) ?? window
            if let hit = findComposerLiveElement(in: activeRightPane) ?? findComposerLiveElement(in: window) {
                composer = hit
                break
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        guard let composer else {
            throw DriverError.unavailable("Could not find Gemini composer input ('AXTextArea').")
        }

        let writeDisposition = try ax.setValue(prompt, on: composer)
        if case .deliveredUnverified = writeDisposition {
            // Quirk (#10): >64KB prompts can return -25204 while succeeding; do NOT retry setValue.
            // Poll up to 4 * 0.35s for enabled send_button instead.
            var sendReady = false
            for _ in 0..<4 {
                try await Task.sleep(nanoseconds: 350_000_000)
                activeRightPane = ax.findRightPaneElement(in: window) ?? window
                if let sendBtn = findSendLiveButton(in: activeRightPane),
                   ax.readShallowNode(sendBtn).enabled != false {
                    sendReady = true
                    break
                }
            }
            if !sendReady {
                throw DriverError.submissionFailed("Prompt delivery could not be verified (send button stayed disabled).")
            }
        } else {
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        // Wait briefly for send_button to appear/enable after setting value
        var sendBtn: AXUIElement?
        for _ in 0..<12 {
            activeRightPane = ax.findRightPaneElement(in: window) ?? window
            if let candidate = findSendLiveButton(in: activeRightPane),
               ax.readShallowNode(candidate).enabled != false {
                sendBtn = candidate
                break
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        guard let sendBtn else {
            throw DriverError.submissionFailed("Gemini send button ('send_button') not found or disabled.")
        }

        let pressErr = pressPreservingFocus(sendBtn)
        if pressErr != .success {
            // Quirk (#10): verify stop_button appears OR send_button disappears before treating as error.
            var confirmed = false
            for _ in 0..<5 {
                try await Task.sleep(nanoseconds: 400_000_000)
                activeRightPane = ax.findRightPaneElement(in: window) ?? window
                if findStopLiveButton(in: activeRightPane) != nil || findSendLiveButton(in: activeRightPane) == nil {
                    confirmed = true
                    break
                }
            }
            if !confirmed {
                throw DriverError.submissionFailed("Failed to click Gemini send button (AXError \(pressErr.rawValue)).")
            }
        } else {
            _ = await TurnObserver.waitForChange(pid: pid, element: activeRightPane, timeout: 0.4)
        }
    }

    // MARK: - Sidebar Selection & Polling

    private func readSidebarConversations(in window: AXUIElement) -> [SidebarConversation] {
        guard let outline = ax.findFirstElement(in: window, maxDepth: 6, outlineRowLimit: 16, skipMessageListRows: true, matching: {
            $0.role == kAXOutlineRole
        }) else {
            return []
        }
        guard let outlineSnap = try? buildSyncOutlineSnapshot(outline) else { return [] }
        return GeminiSelectors.extractSidebarConversations(from: outlineSnap)
    }

    private func buildSyncOutlineSnapshot(_ outline: AXUIElement) throws -> AXNode? {
        let buttons = ax.findAllElements(in: outline, maxDepth: 4, outlineRowLimit: 16, skipMessageListRows: true) { node in
            node.role == "AXButton" && (node.identifier?.hasPrefix("sidebar.conversation.") ?? false)
        }
        if buttons.isEmpty { return nil }
        let rowNodes: [AXNode] = buttons.map { btnEl in
            let b = ax.readShallowNode(btnEl)
            return AXNode(role: "AXRow", selected: b.selected, children: [b])
        }
        return AXNode(role: kAXOutlineRole, children: rowNodes)
    }

    private func pollNewSidebarConversation(
        in window: AXUIElement,
        previousIDs: Set<String>,
        timeout: TimeInterval
    ) async -> SidebarConversation? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = readSidebarConversations(in: window)
            if let newlyAdded = current.first(where: { !previousIDs.contains($0.id) }) {
                return newlyAdded
            }
            if let selected = current.first(where: \.selected), !previousIDs.contains(selected.id) {
                return selected
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        return readSidebarConversations(in: window).first(where: \.selected)
    }

    private func ensureConversationSelected(_ convID: String, in window: AXUIElement) async throws {
        var conversations = readSidebarConversations(in: window)
        if conversations.isEmpty {
            // Try toggling sidebar open if collapsed
            if let toggle = ax.findFirstElement(in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, matching: {
                $0.identifier == "sidebar_toggle" || ["toggle sidebar", "open/close sidebar", "打开/关闭边栏"].contains(($0.primaryLabel ?? "").lowercased())
            }) {
                _ = pressPreservingFocus(toggle)
                try await Task.sleep(nanoseconds: 350_000_000)
                conversations = readSidebarConversations(in: window)
            }
        }
        if let existing = conversations.first(where: { $0.id == convID }), existing.selected {
            return
        }
        let targetIdent = "sidebar.conversation.\(convID)"
        guard let btn = ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: 16, skipMessageListRows: true, matching: {
            $0.role == "AXButton" && $0.identifier == targetIdent
        }) else {
            return
        }
        let err = pressPreservingFocus(btn)
        if err.rawValue == -25205 || err == .success {
            // Quirk (#10): -25205 (delivery_uncertain) often succeeds; re-verify selected after 0.35s.
            try await Task.sleep(nanoseconds: 350_000_000)
        }
    }

    // MARK: - Live Element Finders

    private func findNewChatLiveButton(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true) { node in
            guard node.role == "AXButton" || node.role == "AXLink" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "new chat" || label == "发起新对话"
        }
    }

    private func findModeLiveButton(_ mode: GeminiMode, in rightPane: AXUIElement) -> AXUIElement? {
        let targetID = mode == .task ? "chat-input-mode-assign" : "chat-input-mode-ask"
        let fallbackNames: Set<String> = mode == .task ? ["任务", "task", "assign"] : ["对话", "ask", "chat"]
        return ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) { node in
            guard node.role == "AXButton" else { return false }
            if node.identifier == targetID { return true }
            return fallbackNames.contains((node.primaryLabel ?? "").lowercased())
        }
    }

    private func findModelSelectorLiveButton(in splitGroup: AXUIElement) -> AXUIElement? {
        if let byID = ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true, matching: {
            $0.identifier == "tab_stop_model_selector"
        }) {
            return byID
        }
        return ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) { node in
            guard node.role == "AXButton" || node.role == "AXMenuButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label.contains("choose model") || label.contains("select model") || label.contains("选择模型")
        }
    }

    private func findComposerLiveElement(in root: AXUIElement) -> AXUIElement? {
        let candidates = ax.findAllElements(in: root, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true) { node in
            node.role == "AXTextArea" || node.role == "AXTextField"
        }
        let preferred: [String] = [
            "问问 gemini", "ask gemini", "ask questions in a temporary chat",
            "分配任务", "assign a task", "接下来做什么？", "what's next?",
            "向 gemini 输入提示", "为 gemini 输入提示",
        ]
        if let hit = candidates.first(where: { el in
            let n = ax.readShallowNode(el)
            let label = (n.description ?? n.title ?? n.value ?? "").lowercased()
            return preferred.contains { label.contains($0) }
        }) {
            return hit
        }
        return candidates.first
    }

    private func findSendLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) { node in
            if node.identifier == "send_button" { return true }
            guard node.role == "AXButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "send" || label == "submit" || label == "提交" || label == "发送"
        }
    }

    private func findStopLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) { node in
            if node.identifier == "stop_button" { return true }
            guard node.role == "AXButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label == "stop" || label == "停止"
        }
    }

    private func findMessageScrollAreaElement(in rightPane: AXUIElement) -> AXUIElement? {
        let areas = ax.findAllElements(in: rightPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXScrollArea"
        }
        return areas.last
    }

    // MARK: - Popover Helpers

    private func findOpenPopover(in splitGroup: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXPopover"
        }
    }

    private func openModelPopover(msBtn: AXUIElement, in splitGroup: AXUIElement, pid: pid_t) async -> AXUIElement? {
        if let existing = findOpenPopover(in: splitGroup) {
            return existing
        }
        // macOS AppKit skips creating NSPopover windows while the owning app is hidden.
        // Unhide without activating (never `open -g`), then let ensureModelAndLevel re-hide afterward.
        if let app = ax.runningApp(), app.isHidden {
            _ = app.unhide()
            ax.restoreFocusIfStolen(previousFrontmost: FocusContext.previousFrontmost)
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        _ = pressPreservingFocus(msBtn)
        for attempt in 0..<15 {
            let delay = attempt == 0 ? 0.15 : 0.12
            _ = await TurnObserver.waitForChange(pid: pid, element: splitGroup, timeout: delay)
            if let pop = findOpenPopover(in: splitGroup) {
                return pop
            }
        }
        return nil
    }

    private func waitForNestedPopover(inside tlBtn: AXUIElement, timeout: TimeInterval) async -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let pop = ax.findFirstElement(in: tlBtn, maxDepth: 3, outlineRowLimit: 1, skipMessageListRows: true, matching: {
                $0.role == "AXPopover"
            }) {
                return pop
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    private func waitForModelDescriptionChange(msBtn: AXUIElement, targetModel: String, timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let desc = ax.readShallowNode(msBtn).description ?? ax.readShallowNode(msBtn).title ?? ""
            if GeminiSelectors.parseModelSelectorDescription(desc).model == targetModel {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func closeModelPopoverIfOpen(msBtn: AXUIElement, in splitGroup: AXUIElement) async {
        for _ in 0..<2 {
            if findOpenPopover(in: splitGroup) != nil {
                _ = pressPreservingFocus(msBtn)
                try? await Task.sleep(nanoseconds: 250_000_000)
            } else {
                break
            }
        }
    }

    private func settleAfterAction(pid: pid_t, element: AXUIElement, duration: TimeInterval) async {
        _ = await TurnObserver.waitForChange(pid: pid, element: element, timeout: duration)
    }

    private func makePromptPrefix(_ prompt: String) -> String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(48))
    }
}
