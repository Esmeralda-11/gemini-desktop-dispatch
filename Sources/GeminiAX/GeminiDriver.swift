@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

/// Single-engine macOS `AXUIElement` driver for `/Applications/Gemini.app`.
public struct GeminiDriver: GeminiDriving {
    public static let driverVersion = "5.3.0", sidebarOutlineRowLimit = 50
    public static let foregroundActiveHIDIdleThresholdSeconds: Double = 20.0
    internal static let followupMountGateWindowSeconds: TimeInterval = 30.0
    internal static let capabilityCacheTTL: TimeInterval = 600.0, attachedFolderCacheTTL: TimeInterval = 45.0
    internal static let transientReadBackoffNanoseconds: [UInt64] = [150_000_000, 300_000_000, 500_000_000]
    internal static let folderMenuPollIntervalsNanoseconds: [UInt64] = [
        20_000_000, 20_000_000, 25_000_000, 30_000_000, 40_000_000, 50_000_000, 80_000_000, 100_000_000, 150_000_000,
        200_000_000,
    ]
    internal static let turnSignalNotifications: [String] = [
        kAXUIElementDestroyedNotification, kAXLayoutChangedNotification, kAXValueChangedNotification,
        kAXTitleChangedNotification,
    ]

    internal struct CachedCapabilities: Sendable, Equatable {
        var pid: pid_t, models: [String], levelsByModel: [String: [String]], fetchedAt: Date
    }

    private actor DriverState {
        struct Meta {
            var startedAt: Date, promptPrefix: String?, lastFolder: String?, submittedPID: pid_t?,
                beforeSidebarIDs: Set<String>, followupMountGate: FollowupMountGate?
        }
        private static let maxMetadataEntries = 256
        private var metadata: [String: Meta] = [:], insertionOrder: [String] = []
        private var cachedWindowEntry: (pid: pid_t, handle: AXElementHandle)?
        private var cachedCapabilities: CachedCapabilities?
        private var attachedFolderEntry: (pid: pid_t, path: String, updatedAt: Date)?

        func recordSubmission(
            conversationId: String, promptPrefix: String?, folder: String? = nil,
            pid: pid_t? = nil, beforeSidebarIDs: Set<String> = [],
            followupMountGate: FollowupMountGate? = nil
        ) {
            if metadata[conversationId] == nil { insertionOrder.append(conversationId) }
            metadata[conversationId] = Meta(
                startedAt: Date(), promptPrefix: promptPrefix, lastFolder: folder, submittedPID: pid,
                beforeSidebarIDs: beforeSidebarIDs, followupMountGate: followupMountGate)
            while insertionOrder.count > Self.maxMetadataEntries {
                metadata.removeValue(forKey: insertionOrder.removeFirst())
            }
        }

        func clearFollowupMountGate(for conversationId: String) {
            metadata[conversationId]?.followupMountGate = nil
        }

        func migrateConversationId(from oldId: String, to newId: String) {
            guard oldId != newId, let existing = metadata.removeValue(forKey: oldId) else { return }
            if let idx = insertionOrder.firstIndex(of: oldId) {
                insertionOrder[idx] = newId
            } else if metadata[newId] == nil {
                insertionOrder.append(newId)
            }
            metadata[newId] = existing
        }

        func meta(for conversationId: String) -> Meta? { metadata[conversationId] }

        func registeredConfirmedConversationIds(excluding convId: String) -> Set<String> {
            Set(
                metadata.keys.filter {
                    !$0.isEmpty && !$0.hasPrefix("pending-") && !$0.hasPrefix("ephemeral-") && $0 != convId
                })
        }

        func hasUnresolvedPendingConversation() -> Bool {
            metadata.keys.contains { $0.hasPrefix("pending-") }
        }

        func cachedWindow(for pid: pid_t) -> AXElementHandle? {
            cachedWindowEntry?.pid == pid ? cachedWindowEntry?.handle : nil
        }

        func setCachedWindow(_ handle: AXElementHandle?, pid: pid_t) { cachedWindowEntry = handle.map { (pid, $0) } }

        func clearCachedRefs() { cachedWindowEntry = nil }

        func lastAttachedFolder(
            for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.attachedFolderCacheTTL
        ) -> String? {
            guard pid > 0, let entry = attachedFolderEntry else { return nil }
            let age = now.timeIntervalSince(entry.updatedAt)
            if entry.pid != pid || age < 0 || age >= ttl { attachedFolderEntry = nil }
            return attachedFolderEntry?.path
        }

        func setLastAttachedFolder(_ folderPath: String?, for pid: pid_t, now: Date = Date()) {
            if pid > 0 { attachedFolderEntry = (folderPath?.isEmpty == false) ? (pid, folderPath!, now) : nil }
        }

        func capabilities(for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL)
            -> CachedCapabilities?
        {
            guard let cached = cachedCapabilities else { return nil }
            let age = now.timeIntervalSince(cached.fetchedAt)
            if cached.pid != pid || age < 0 || age >= ttl { cachedCapabilities = nil }
            return cachedCapabilities
        }

        func storeCapabilities(_ capabilities: CachedCapabilities) { cachedCapabilities = capabilities }

        func clearCapabilities() { cachedCapabilities = nil }
    }

    private static let supportedModels = ["auto", "hydrogen", "neon", "carbon"]
    private static let supportedLevelsByModel: [String: [String]] = [
        "auto": [], "hydrogen": ["low", "medium", "high"], "neon": ["low", "medium", "high"],
        "carbon": ["low", "medium", "high"],
    ]
    private static let trackedHIDEventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        .mouseMoved, .scrollWheel,
    ]
    private static let newChatSidebarRowLimit = 12
    private static let nonControlRoles: Set<String> = [kAXOutlineRole, "AXMenuBar", "AXMenuBarItem", "AXScrollBar"]

    internal static func liveHIDIdleSecondsOrNil() -> Double? {
        var best = Double.greatestFiniteMagnitude
        if let anyType = CGEventType(rawValue: UInt32.max) {
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyType)
            if age.isFinite && age >= 0.0 && age < best { best = age }
        }
        for ev in trackedHIDEventTypes {
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
            if age.isFinite && age >= 0.0 && age < best { best = age }
        }
        return best < Double.greatestFiniteMagnitude ? best : nil
    }

    internal static func liveHIDIdleSeconds() -> Double {
        liveHIDIdleSecondsOrNil() ?? Double.greatestFiniteMagnitude
    }

    internal static func isPressAccepted(_ err: AXError) -> Bool { err == .success || err == .cannotComplete }

    internal static func awaitCondition<T>(
        timeout: TimeInterval, pollNanoseconds: UInt64 = 60_000_000, evaluateFirst: Bool = true,
        _ probe: () async throws -> T?
    ) async throws -> T? {
        if evaluateFirst {
            try Task.checkCancellation()
            if let hit = try await probe() { return hit }
        }
        guard timeout > 0 else { return nil }
        let budgetNs =
            timeout >= Double(UInt64.max / 2) / 1_000_000_000.0 ? (UInt64.max / 2) : UInt64(timeout * 1_000_000_000.0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ budgetNs
        while DispatchTime.now().uptimeNanoseconds < deadlineNs {
            try Task.checkCancellation()
            if pollNanoseconds > 0 { try await Task.sleep(nanoseconds: pollNanoseconds) }
            try Task.checkCancellation()
            if let hit = try await probe() { return hit }
        }
        return nil
    }

    private let ax: AXClient, state = DriverState()
    private let clipboardGuard: ClipboardGuard
    private let folderProvider: @Sendable () -> [AuthorizedFolderEntry]
    private let displayController: any SystemDisplayControlling, windowPositioner: any GeminiWindowPositioning
    private let stageController: (any StageControlling)?
    private let stagePrefsStore: StageUserPrefsStore?
    private let environmentProvider: @Sendable () -> [String: String]
    private let automationState: StageAutomationState

    public init(
        ax: AXClient = AXClient(),
        clipboardGuard: ClipboardGuard = ClipboardGuard(),
        folderProvider: @escaping @Sendable () -> [AuthorizedFolderEntry] = { BookmarkReader.readAuthorizedFolders() },
        stageController: (any StageControlling)? = nil,
        stagePrefsStore: StageUserPrefsStore? = nil,
        automationState: StageAutomationState = .shared
    ) {
        self.init(
            ax: ax, clipboardGuard: clipboardGuard, folderProvider: folderProvider,
            displayController: nil, windowPositioner: nil,
            stageController: stageController, stagePrefsStore: stagePrefsStore,
            environmentProvider: { ProcessInfo.processInfo.environment },
            stageMoveVerifyDelayNanoseconds: 30_000_000, automationState: automationState)
    }

    internal init(
        ax: AXClient = AXClient(),
        clipboardGuard: ClipboardGuard = ClipboardGuard(),
        folderProvider: @escaping @Sendable () -> [AuthorizedFolderEntry] = { BookmarkReader.readAuthorizedFolders() },
        displayController: (any SystemDisplayControlling)? = nil,
        windowPositioner: (any GeminiWindowPositioning)? = nil, stageController: (any StageControlling)? = nil,
        stagePrefsStore: StageUserPrefsStore? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        stageMoveVerifyDelayNanoseconds: UInt64 = 30_000_000, automationState: StageAutomationState = .shared
    ) {
        _ = stageMoveVerifyDelayNanoseconds
        self.ax = ax
        self.clipboardGuard = clipboardGuard
        self.folderProvider = folderProvider
        self.stageController = stageController
        self.stagePrefsStore = stagePrefsStore
        self.displayController = displayController ?? LiveSystemDisplayController()
        self.windowPositioner = windowPositioner ?? LiveGeminiWindowPositioner(ax: ax)
        self.environmentProvider = environmentProvider
        self.automationState = automationState
    }

    public static func effectiveTargetLevel(mode: GeminiMode, model: String, requestedLevel: String?) -> (
        level: String?, note: String?
    ) {
        let trimmedRaw = requestedLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyRaw = (trimmedRaw?.isEmpty == false) ? trimmedRaw : nil
        if mode == .task {
            guard let raw = nonEmptyRaw else { return (nil, nil) }
            let lvl = Presets.normalizeLevel(raw) ?? GeminiSelectors.normalizeLocalizedLevel(raw) ?? raw
            return (nil, "Task mode selects model only; thinking level '\(lvl)' skipped")
        }
        let canonicalModel =
            Presets.normalizeModel(model) ?? model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return canonicalModel == "auto"
            ? (nil, nil)
            : (nonEmptyRaw.flatMap { Presets.normalizeLevel($0) ?? GeminiSelectors.normalizeLocalizedLevel($0) }, nil)
    }

    internal func resolveModelCapabilities(
        for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL,
        probe: @Sendable () async -> (models: [String], levelsByModel: [String: [String]])?
    ) async -> (models: [String], levelsByModel: [String: [String]], fromCache: Bool) {
        if let cached = await state.capabilities(for: pid, now: now, ttl: ttl) {
            return (cached.models, cached.levelsByModel, true)
        }
        if let probed = await probe(), !probed.models.isEmpty {
            let entry = CachedCapabilities(
                pid: pid, models: probed.models, levelsByModel: probed.levelsByModel, fetchedAt: now)
            await state.storeCapabilities(entry)
            return (entry.models, entry.levelsByModel, false)
        }
        return (Self.supportedModels, Self.supportedLevelsByModel, false)
    }

    internal func cachedCapabilities(
        for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL
    ) async -> CachedCapabilities? {
        await state.capabilities(for: pid, now: now, ttl: ttl)
    }

    internal func clearCachedCapabilities() async { await state.clearCapabilities() }

    // MARK: - GeminiDriving: Doctor & Submit

    public func doctor(includeModels: Bool, includeFolders: Bool = false) async -> DoctorReport {
        let installed = ax.isAppInstalled()
        let running = ax.runningApp()
        let trusted = ax.isAXTrusted()
        var notes: [String] = []
        var windowHandle: AXElementHandle?
        if !installed { notes.append("Gemini.app not found in /Applications or ~/Applications.") }
        if !trusted { notes.append("Accessibility permission is not granted for the current host process.") }
        if installed && running == nil {
            notes.append("Gemini.app is not currently running (will launch in background on demand).")
        }
        if let running, trusted {
            await rescueWindowIfOffscreen()
            do {
                let win = try await ax.findMainWindow(
                    appEl: ax.appElement(for: running.processIdentifier), allowUnminimize: false)
                windowHandle = AXElementHandle(win)
                await state.setCachedWindow(windowHandle, pid: running.processIdentifier)
                if let msBtn = ax.findFirstElement(
                    in: ax.findRightPaneElement(in: win) ?? win, maxDepth: 5, outlineRowLimit: 1,
                    skipMessageListRows: true, matching: { $0.identifier == "tab_stop_model_selector" })
                {
                    let parsed = GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn))
                    if let m = parsed.model {
                        notes.append("Current Gemini.app selection: \(m)\(parsed.level.map { " (\($0))" } ?? "").")
                    }
                }
            } catch {
                notes.append("Gemini.app running but main window not yet accessible: \(error.localizedDescription)")
            }
        }
        var models: [String] = []
        var levels: [String: [String]] = [:]
        if includeModels {
            if let running, trusted {
                let resolved = await resolveModelCapabilities(for: running.processIdentifier) { nil }
                models = resolved.models
                levels = resolved.levelsByModel
                if !resolved.fromCache, let winEl = windowHandle?.element,
                    let msBtn = findModelSelectorLiveButton(in: ax.findSplitGroupElement(in: winEl) ?? winEl),
                    let active = GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn)).model,
                    !Self.supportedModels.contains(active)
                {
                    models = Self.supportedModels + [active]
                    levels[active] = (active == "auto") ? [] : ["low", "medium", "high"]
                }
            } else {
                models = Self.supportedModels
                levels = Self.supportedLevelsByModel
            }
        }
        return DoctorReport(
            ok: installed && trusted, version: Self.driverVersion, appInstalled: installed, appRunning: running != nil,
            axTrusted: trusted, focusPreserved: true, availableModels: models, availableLevelsByModel: levels,
            authorizedFolders: includeFolders ? folderProvider() : [], notes: notes)
    }

    public func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        folderProvider()
    }

    public func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        if req.approvalButton == nil && req.conversation == nil && req.mode == .task,
            let rawFolder = req.folder?.trimmingCharacters(in: .whitespacesAndNewlines), !rawFolder.isEmpty
        {
            _ = try BookmarkReader.validateAuthorizedFolder(rawFolder, authorizedFolders: folderProvider())
        }
        guard ax.isAXTrusted() else {
            throw DriverError.unavailable(
                "Accessibility trust is missing. Grant Accessibility permission to Antigravity/terminal in System Settings."
            )
        }
        let opLabel =
            req.approvalButton != nil
            ? "submit_approval" : (req.conversation != nil ? "submit_followup" : "submit_\(req.mode.rawValue)")
        return try await withAutomationCriticalSection(op: opLabel) {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            do {
                let pid = try await ax.ensureRunningInBackground()
                let appEl = ax.appElement(for: pid)
                let window: AXUIElement
                do { window = try await ax.findMainWindow(appEl: appEl) } catch let err as DriverError
                    where err.isRecoverableTransient
                {
                    await rescueWindowIfOffscreen()
                    window = try await ax.findMainWindow(appEl: appEl, maxAttempts: 2)
                }
                await state.setCachedWindow(AXElementHandle(window), pid: pid)
                if req.approvalButton == nil && !windowPositioner.isGeminiFrontmost() {
                    await parkWindowOnStageIfEnabled()
                }
                let dispatchOnWindow: (AXUIElement) async throws -> SubmitResult = { activeWin in
                    if let approvalBtnLabel = req.approvalButton {
                        return try await self.submitApproval(approvalBtnLabel, req: req, pid: pid, window: activeWin)
                    }
                    if let existingConv = req.conversation {
                        return try await self.submitFollowUp(
                            existingConv, req: req, pid: pid, appEl: appEl, window: activeWin)
                    }
                    return try await self.submitNewChat(req: req, pid: pid, appEl: appEl, window: activeWin)
                }
                let result: SubmitResult
                do { result = try await dispatchOnWindow(window) } catch DriverError.transientWindowLost {
                    await rescueWindowIfOffscreen()
                    let refreshed = (try? await ax.findMainWindow(appEl: appEl, maxAttempts: 2)) ?? window
                    await state.setCachedWindow(AXElementHandle(refreshed), pid: pid)
                    result = try await dispatchOnWindow(refreshed)
                }
                await FocusGuard.restoreIfStolenAsync(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
                return result
            } catch {
                await FocusGuard.restoreIfStolenAsync(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
                throw error
            }
        }
    }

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

    private func resolveAccessibleWindow(pid: pid_t, allowUnminimize: Bool = true) async -> AXUIElement? {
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

    private func shouldAbortSidebarCleanup(_ shouldAbort: (@Sendable () async -> Bool)?) async -> Bool {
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

    private func hasUnsentUserComposerDraft(in window: AXUIElement) -> Bool {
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

    private func canPerformBackgroundSidebarCleanupLocked(in window: AXUIElement) async -> Bool {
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

    private func findSidebarConversationButton(
        _ convId: String, in window: AXUIElement, rowLimit: Int = GeminiDriver.sidebarOutlineRowLimit
    ) -> AXUIElement? {
        let ident = "sidebar.conversation.\(convId)"
        let limit = max(Self.sidebarOutlineRowLimit, rowLimit)
        if let outline = findSidebarOutlineElement(in: window) {
            return ax.findFirstElement(
                in: outline, maxDepth: 5, outlineRowLimit: limit, skipMessageListRows: true,
                matching: { $0.role == "AXButton" && $0.identifier == ident })
        }
        return ax.findFirstElement(
            in: window, maxDepth: 8, outlineRowLimit: limit, skipMessageListRows: true,
            matching: { $0.role == "AXButton" && $0.identifier == ident })
    }

    private func withBackgroundSidebarWindow<T>(op: String, _ action: (AXUIElement, pid_t) async -> T?) async -> T? {
        guard !Task.isCancelled, ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            !windowPositioner.isGeminiFrontmost()
        else { return nil }
        let startGen = automationState.currentBackgroundPreemptGeneration()
        return await withAutomationCriticalSection(op: op, isBackgroundMaintenance: true) {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer {
                let userActivated =
                    Task.isCancelled
                    || automationState.currentBackgroundPreemptGeneration() != startGen
                    || (windowPositioner.isGeminiFrontmost()
                        && (Self.liveHIDIdleSecondsOrNil() ?? 0.0) < 3.0)
                if !userActivated {
                    FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
                }
            }
            let pid = running.processIdentifier
            guard !Task.isCancelled,
                let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false),
                await canPerformBackgroundSidebarCleanupLocked(in: window)
            else { return nil }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window)
            return await action(window, pid)
        }
    }

    public func readSidebarConversationDescription(_ conversationId: String) async -> String? {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
        else { return nil }
        if let btn = findSidebarConversationButton(clean, in: window) { return ax.readShallowNode(btn).primaryLabel }
        guard !hasSidebarOutline(in: window) else { return nil }
        return await withBackgroundSidebarWindow(op: "read_sidebar_desc_expand") { liveWin, _ in
            findSidebarConversationButton(clean, in: liveWin).flatMap { ax.readShallowNode($0).primaryLabel }
        }
    }

    public func listUnreadSidebarConversationIds() async -> [String] {
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            !windowPositioner.isGeminiFrontmost()
        else { return [] }
        return await withAutomationCriticalSection(op: "list_unread_sidebar") {
            let pid = running.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false),
                await canPerformBackgroundSidebarCleanupLocked(in: window)
            else { return [] }
            return readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
                .filter(\.ready)
                .map(\.id)
        }
    }

    /// Zero-switch sidebar scan returning ready conversation IDs and the currently selected ID.
    public func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running) else {
            return SidebarReadySnapshot()
        }
        return await withAutomationCriticalSection(op: "read_sidebar_ready_snapshot") {
            let pid = running.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid, allowUnminimize: false) else {
                return SidebarReadySnapshot()
            }
            let convs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            return SidebarReadySnapshot(
                readyIds: Set(convs.filter { $0.ready || $0.needsAttention }.map(\.id)),
                selectedId: convs.first(where: \.selected)?.id)
        }
    }

    /// Zero-switch sidebar scan returning conversation IDs whose unread/ready marker is set.
    public func listReadySidebarConversationIds() async -> Set<String> {
        await readSidebarReadySnapshot().readyIds
    }

    private static let markAsReadMenuTitles: Set<String> = ["mark as read", "标记为已读", "標記為已讀"]
    private static let deleteConversationMenuTitles: Set<String> = [
        "delete", "delete chat", "delete conversation", "删除", "删除对话", "刪除", "刪除對話",
    ]

    private func withSidebarContextMenuAction(
        convId: String,
        op: String,
        menuTitles: Set<String>,
        shouldAbort: (@Sendable () async -> Bool)? = nil,
        afterPress: (_ appEl: AXUIElement, _ window: AXUIElement, _ btn: AXUIElement, _ pid: pid_t) async -> Bool
    ) async -> Bool {
        let clean = convId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-"), !clean.hasPrefix("ephemeral-") else { return false }
        if await shouldAbortSidebarCleanup(shouldAbort) { return false }
        return await withBackgroundSidebarWindow(op: op) { window, pid in
            if await shouldAbortSidebarCleanup(shouldAbort) { return false }
            let appEl = ax.appElement(for: pid)
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            guard !(await shouldAbortSidebarCleanup(shouldAbort)),
                let btn = findSidebarConversationButton(clean, in: window)
            else { return false }
            let menuToken = ax.showMenuAsync(btn, timeout: 1.0)
            let menuItem = try? await Self.awaitCondition(
                timeout: 0.85, pollNanoseconds: 35_000_000, evaluateFirst: false
            ) { () -> AXUIElement? in
                if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                return ax.findPopupMenuItems(
                    in: ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn), requirePathValue: false
                ).first {
                    menuTitles.contains(
                        GeminiSelectors.stripShortcutSuffix($0.node.primaryLabel ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased())
                }?.element
            }
            if await shouldAbortSidebarCleanup(shouldAbort) {
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return false
            }
            if let menuItem { ax.setMessagingTimeout(menuItem, seconds: 1.0) }
            guard let menuItem, Self.isPressAccepted(ax.press(menuItem)) else {
                if !menuToken.isFinished, !(await shouldAbortSidebarCleanup(shouldAbort)) {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return false
            }
            return await afterPress(appEl, window, btn, pid)
        } ?? false
    }

    public func markSidebarConversationAsRead(_ conversationId: String) async -> Bool {
        await markSidebarConversationAsRead(conversationId, shouldAbort: nil)
    }

    public func markSidebarConversationAsRead(
        _ conversationId: String, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> Bool {
        await withSidebarContextMenuAction(
            convId: conversationId, op: "mark_sidebar_read", menuTitles: Self.markAsReadMenuTitles,
            shouldAbort: shouldAbort
        ) { appEl, window, btn, pid in
            _ = try? await Self.awaitCondition(
                timeout: 0.25, pollNanoseconds: 35_000_000, evaluateFirst: false
            ) { () -> Bool? in
                ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn).isEmpty ? true : nil
            }
            if !ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn).isEmpty {
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: false, allowEscapeFallback: !windowPositioner.isGeminiFrontmost())
            }
            return true
        }
    }

    private func findSidebarOutlineElement(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole })
    }

    public func deleteManagedConversation(_ conversationId: String) async -> Bool {
        await deleteManagedConversationDetailed(conversationId, shouldAbort: nil) == .deleted
    }

    public func deleteManagedConversationDetailed(_ conversationId: String) async -> SidebarDeletionOutcome {
        await deleteManagedConversationDetailed(conversationId, shouldAbort: nil)
    }

    public func deleteManagedConversationDetailed(
        _ conversationId: String, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarDeletionOutcome {
        await deleteManagedConversationDetailed(
            conversationId, rowLimit: Self.sidebarOutlineRowLimit, shouldAbort: shouldAbort)
    }

    public func deleteManagedConversationDetailed(
        _ conversationId: String, rowLimit: Int?, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarDeletionOutcome {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SidebarGCPlanner.isManagedSidebarConversationId(clean) else { return .yieldedOrFailed }
        if await shouldAbortSidebarCleanup(shouldAbort) { return .yieldedOrFailed }
        let effectiveRowLimit = max(Self.sidebarOutlineRowLimit, min(rowLimit ?? Self.sidebarOutlineRowLimit, 300))
        return await withBackgroundSidebarWindow(op: "delete_managed_conv") { window, pid -> SidebarDeletionOutcome in
            if await shouldAbortSidebarCleanup(shouldAbort) { return .yieldedOrFailed }
            let appEl = ax.appElement(for: pid)
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            if await shouldAbortSidebarCleanup(shouldAbort) { return .yieldedOrFailed }
            guard let btn = findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) else {
                guard let outline = findSidebarOutlineElement(in: window) else { return .yieldedOrFailed }
                let totalRows = ax.copyElementArrayAttribute(outline, attribute: kAXRowsAttribute).count
                return totalRows <= effectiveRowLimit ? .absentFromFullSidebar : .notVisibleInSidebar
            }
            let menuToken = ax.showMenuAsync(btn, timeout: 1.0)
            let menuItem = try? await Self.awaitCondition(
                timeout: 0.85, pollNanoseconds: 35_000_000, evaluateFirst: false
            ) { () -> AXUIElement? in
                if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                return ax.findPopupMenuItems(
                    in: ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn), requirePathValue: false
                ).first {
                    Self.deleteConversationMenuTitles.contains(
                        GeminiSelectors.stripShortcutSuffix($0.node.primaryLabel ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased())
                }?.element
            }
            if await shouldAbortSidebarCleanup(shouldAbort) {
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return .yieldedOrFailed
            }
            if let menuItem { ax.setMessagingTimeout(menuItem, seconds: 1.0) }
            guard let menuItem, Self.isPressAccepted(ax.press(menuItem)) else {
                if !menuToken.isFinished, !(await shouldAbortSidebarCleanup(shouldAbort)) {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
                let allowEsc = !windowPositioner.isGeminiFrontmost()
                ax.dismissMenuSafely(
                    appEl: appEl, window: window, anchor: btn, pid: pid,
                    alwaysSendEscapeFallback: allowEsc && !menuToken.isFinished,
                    allowEscapeFallback: allowEsc)
                return .yieldedOrFailed
            }
            let confirmLabels: Set<String> = [
                "delete", "delete chat", "confirm", "删除", "删除对话", "确认删除",
            ]
            let outcome = try? await Self.awaitCondition(
                timeout: 2.8, pollNanoseconds: 60_000_000, evaluateFirst: false
            ) { () -> Bool? in
                if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                let modals = ax.findOpenModalContainers(appEl: appEl, window: window)
                for modal in modals {
                    if let confirmBtn = ax.findFirstElement(
                        in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                        matching: {
                            $0.role == "AXButton" && $0.enabled != false
                                && confirmLabels.contains(
                                    GeminiSelectors.stripShortcutSuffix($0.primaryLabel ?? "")
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                        .lowercased())
                        })
                    {
                        if await shouldAbortSidebarCleanup(shouldAbort) { throw CancellationError() }
                        ax.setMessagingTimeout(confirmBtn, seconds: 1.0)
                        if Self.isPressAccepted(ax.press(confirmBtn)) { return true }
                    }
                }
                if modals.isEmpty && findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) == nil
                {
                    return true
                }
                return nil
            }
            if outcome == true {
                _ = try? await Self.awaitCondition(
                    timeout: 2.5, pollNanoseconds: 80_000_000, evaluateFirst: true
                ) { () -> Bool? in
                    if Task.isCancelled || windowPositioner.isGeminiFrontmost() { throw CancellationError() }
                    let modalsGone = ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty
                    let rowGone = findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) == nil
                    return (modalsGone && rowGone) ? true : nil
                }
                if ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty,
                    findSidebarConversationButton(clean, in: window, rowLimit: effectiveRowLimit) == nil
                {
                    return .deleted
                }
            }
            for modal in ax.findOpenModalContainers(appEl: appEl, window: window) {
                ax.setMessagingTimeout(modal, seconds: 0.8)
                if ax.cancel(modal) != .success,
                    let cancelBtn = ax.findFirstElement(
                        in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                        matching: {
                            $0.role == "AXButton"
                                && ["cancel", "取消"].contains(
                                    ($0.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                )
                        })
                {
                    _ = ax.press(cancelBtn)
                }
            }
            let allowEsc = !windowPositioner.isGeminiFrontmost()
            ax.dismissMenuSafely(
                appEl: appEl, window: window, anchor: btn, pid: pid,
                alwaysSendEscapeFallback: allowEsc, allowEscapeFallback: allowEsc)
            return .yieldedOrFailed
        } ?? .yieldedOrFailed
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
        let env = environmentProvider()
        let stageEligible =
            (snap.activeMode == .virtualStage) || (snap.virtualDisplayAvailable && snap.degradedReason == nil)
        if let rawMode = env["GDD_STAGE_MODE"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMode.isEmpty,
            let parsed = StageMode.parse(rawMode)
        {
            if parsed == .virtualStage || (parsed == .auto && stageEligible) {
                _ = await stageController?.handle(.park(respectRecallHold: true))
            }
            return
        }
        if ["GDD_BACKGROUND_HIDE", "GDD_AUTO_HIDE"].contains(where: {
            ["1", "true", "yes"].contains(env[$0]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "")
        }) {
            return
        }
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

    // MARK: - Read, Anti-Cross-Talk Protection & Turn Signals

    public func read(_ conv: ConversationRef) async throws -> TurnState {
        guard ax.isAXTrusted() else { throw DriverError.unavailable("Accessibility trust is missing.") }
        return try await withAutomationCriticalSection(op: "read") {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            return try await Self.executeReadWithTransientReconnect(
                backoffNanoseconds: Self.transientReadBackoffNanoseconds,
                onBeforeRetry: { _ in
                    await state.clearCachedRefs()
                    if let running = ax.runningApp() { try? await ax.tryRecoverWindowInBackground(for: running) }
                }, operation: { try await readOnce(conv) })
        }
    }

    public func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>)
        async throws -> ConversationRef?
    {
        guard conv.id.hasPrefix("pending-") else { return conv }
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return nil }
        return await withAutomationCriticalSection(op: "resolve_pending_conv") {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            guard
                let window = try? await ax.findMainWindow(
                    appEl: ax.appElement(for: running.processIdentifier), maxAttempts: 1)
            else { return nil }
            await state.setCachedWindow(AXElementHandle(window), pid: running.processIdentifier)
            return await resolveUniquePendingConversationUnlocked(
                conv, in: window, extraClaimedIds: knownExistingConversationIds)
        }
    }

    public func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        let boundedWait = max(0.01, maxWait)
        guard !Task.isCancelled else { return }
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            let window = await resolveAccessibleWindow(pid: running.processIdentifier, allowUnminimize: false)
        else {
            try? await Task.sleep(nanoseconds: UInt64(boundedWait * 1_000_000_000))
            return
        }
        var targets: [AXUIElement] = []
        if let rightPane = ax.findRightPaneElement(in: window) {
            targets.append(rightPane)
            if let stopBtn = ax.findFirstElement(
                in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { GeminiSelectors.isStopGeneratingButton($0) })
            {
                targets.append(stopBtn)
            }
        }
        if let outline = ax.findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole })
        {
            targets.append(outline)
        }
        targets.append(window)
        let started = Date()
        if await TurnObserver.waitForChange(
            pid: running.processIdentifier, elements: targets, notifications: Self.turnSignalNotifications,
            timeout: boundedWait) || Task.isCancelled
        {
            return
        }
        let remaining = boundedWait - Date().timeIntervalSince(started)
        if remaining > 0.01 { try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
    }

    internal static func executeReadWithTransientReconnect<T>(
        backoffNanoseconds: [UInt64] = transientReadBackoffNanoseconds,
        onBeforeRetry: @Sendable (Int) async -> Void = { _ in }, operation: @Sendable () async throws -> T
    ) async throws -> T {
        var lastTransientError: Error?
        for attempt in 0...backoffNanoseconds.count {
            if attempt > 0 {
                try Task.checkCancellation()
                if backoffNanoseconds[attempt - 1] > 0 {
                    try await Task.sleep(nanoseconds: backoffNanoseconds[attempt - 1])
                }
                try Task.checkCancellation()
                await onBeforeRetry(attempt)
            }
            do { return try await operation() } catch is CancellationError { throw CancellationError() } catch let err
                as DriverError
            {
                if case .transientWindowLost(let msg) = err, !msg.contains("while hidden") {
                    lastTransientError = err
                } else if case .unavailable = err {
                    lastTransientError = err
                } else {
                    throw err
                }
            }
        }
        throw DriverError.transientWindowLost(
            "Gemini.app window lost after \(backoffNanoseconds.count) reconnect attempts: \(lastTransientError?.localizedDescription ?? "Gemini.app window unavailable.")"
        )
    }

    private func readOnce(_ conv: ConversationRef) async throws -> TurnState {
        try Task.checkCancellation()
        guard let running = ax.runningApp() else { throw DriverError.unavailable("Gemini.app is not running.") }
        let appIsHidden = FocusGuard.isAppHidden(running)
        let pid = running.processIdentifier
        let window = try await ax.findMainWindow(appEl: ax.appElement(for: pid), maxAttempts: 1)
        await state.setCachedWindow(AXElementHandle(window), pid: pid)
        if conv.id.hasPrefix("ephemeral-") {
            throw DriverError.conversationNotFound(
                "Legacy temporary conversation '\(conv.id)' is unsupported in V5.1 (refusing blind DOM read)."
            )
        }
        if conv.id.isEmpty || conv.id.hasPrefix("pending-") {
            throw DriverError.transientWindowLost(
                "Cannot verify target conversation selection for unconfirmed ID '\(conv.id)' (refusing cross-conversation DOM read)."
            )
        }
        do {
            try await ensureConversationSelected(conv.id, in: window, pid: pid)
        } catch DriverError.conversationNotFound(let message) {
            if appIsHidden || FocusGuard.isAppHidden(ax.runningApp()) {
                throw DriverError.transientWindowLost("Gemini.app sidebar unavailable while hidden.")
            }
            throw DriverError.conversationNotFound(message)
        }
        let meta = await state.meta(for: conv.id)
        let elapsed = meta.map { Date().timeIntervalSince($0.startedAt) } ?? 0
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let messageRoot =
            ax.findAllElements(
                in: rightPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { $0.role == "AXScrollArea" }
            ).last ?? rightPane
        if ax.findFirstElement(
            in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { GeminiSelectors.isStopGeneratingButton($0) }) != nil,
            let outerSnap = try? await ax.snapshotTree(
                rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        {
            let trailingRows = ax.snapshotTrailingMessageRows(in: messageRoot, trailingCount: 8, maxDepth: 20)
            let combined =
                trailingRows.isEmpty
                ? outerSnap
                : AXNode(
                    role: outerSnap.role, subrole: outerSnap.subrole, identifier: outerSnap.identifier,
                    title: outerSnap.title, description: outerSnap.description, value: outerSnap.value,
                    enabled: outerSnap.enabled, selected: outerSnap.selected, help: outerSnap.help,
                    children: (outerSnap.children ?? []) + [
                        AXNode(role: "AXGroup", identifier: "gdd.shallowTrailingRows", children: trailingRows)
                    ])
            if GeminiSelectors.quickTurnProbe(in: combined, expectedPromptPrefix: meta?.promptPrefix) == .generating {
                return .running(elapsed: elapsed)
            }
        }
        let snapshot: AXNode
        do {
            snapshot = try await ax.snapshotTree(
                messageRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)
        } catch is CancellationError { throw CancellationError() } catch {
            snapshot = try await ax.snapshotTree(
                window, maxDepth: 16, outlineRowLimit: 4, skipMessageListRows: false, maxAttempts: 1)
        }
        let (turn, shouldClearGate) = Self.evaluateTurnStateWithMountGate(
            snapshot: snapshot, expectedPromptPrefix: meta?.promptPrefix, elapsed: elapsed,
            gate: meta?.followupMountGate)
        if shouldClearGate { await state.clearFollowupMountGate(for: conv.id) }
        if case .running = turn { return .running(elapsed: elapsed) }
        if case .failed(let rawReason) = turn {
            return .failed(
                reason: FailureReasonSanitizer.sanitize(rawReason, stage: "ax_read_turn", conversationId: conv.id))
        }
        if case .done(let md, let steps, let imageCardCount) = turn,
            md.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            steps.isEmpty, imageCardCount == 0
        {
            if appIsHidden || FocusGuard.isAppHidden(ax.runningApp()) {
                throw DriverError.transientWindowLost("Gemini.app message view unavailable while hidden.")
            }
            if let submittedPID = meta?.submittedPID, submittedPID != pid {
                throw DriverError.emptyResponse(
                    "Gemini.app restarted mid-turn (PID \(submittedPID) -> \(pid)), extracted response is empty.")
            }
            try await Task.sleep(nanoseconds: 400_000_000)
            if let retrySnap = try? await ax.snapshotTree(
                messageRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)
            {
                let retried = GeminiSelectors.extractTurnState(
                    from: retrySnap, expectedPromptPrefix: meta?.promptPrefix, elapsed: elapsed)
                if case .done(let md2, let steps2, let imageCardCount2) = retried,
                    !md2.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !steps2.isEmpty || imageCardCount2 > 0
                {
                    return retried
                }
                if case .running = retried { return retried }
                if case .needsApproval = retried { return retried }
                if case .failed(let retryReason) = retried {
                    return .failed(
                        reason: FailureReasonSanitizer.sanitize(
                            retryReason, stage: "ax_read_turn_retry", conversationId: conv.id))
                }
            }
            throw DriverError.emptyResponse(
                "Gemini.app completed turn with empty extracted content (refusing to fabricate success).")
        }
        return turn
    }

    internal static func evaluateTurnStateWithMountGate(
        snapshot: AXNode, expectedPromptPrefix: String?, elapsed: TimeInterval,
        gate: FollowupMountGate?, gateWindowSeconds: TimeInterval = followupMountGateWindowSeconds
    ) -> (turn: TurnState, shouldClearGate: Bool) {
        if let gate {
            if GeminiSelectors.hasFollowupTurnMounted(in: snapshot, gate: gate) {
                return (
                    GeminiSelectors.extractTurnState(
                        from: snapshot, expectedPromptPrefix: expectedPromptPrefix, elapsed: elapsed),
                    true
                )
            }
            if elapsed < gateWindowSeconds {
                return (.running(elapsed: elapsed), false)
            }
            return (
                .failed(reason: "Follow-up turn did not mount in Gemini.app within \(Int(gateWindowSeconds))s."),
                true
            )
        }
        return (
            GeminiSelectors.extractTurnState(
                from: snapshot, expectedPromptPrefix: expectedPromptPrefix, elapsed: elapsed),
            false
        )
    }

    // MARK: - Submission Flows

    private func submitNewChat(req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement) async throws
        -> SubmitResult
    {
        _ = try await ensureSidebarExpandedIfNeeded(in: window)
        var beforeSidebarIDs = Set(
            readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit + 16).map(\.id))
        try await triggerNewChatAction(in: window, appEl: appEl, pid: pid)
        var newChatPolls = 0
        _ = try await Self.awaitCondition(timeout: 0.9, pollNanoseconds: 70_000_000, evaluateFirst: false) {
            () -> Bool? in
            let activePane = ax.findRightPaneElement(in: window) ?? window
            if findActiveExitTempChatButton(in: window) == nil, !hasActiveMessageRows(in: activePane, window: window) {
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
            (req.mode == .task) ? try await ensureTaskFolder(req.folder, in: window, appEl: appEl, pid: pid) : nil
        if let imageGen = req.imageGen {
            try await configureImageGenerationIfNeeded(
                imageGen, promptText: req.prompt, expectedConversationId: nil,
                in: window, appEl: appEl, pid: pid)
        }
        let refImages = req.effectiveReferenceImages
        for imagePath in refImages {
            try await pasteReferenceImage(atPath: imagePath, in: window, appEl: appEl, pid: pid)
        }
        // Re-snapshot pre-existing sidebar conversation IDs right before sending (covers mini-window
        // expansion or delayed sidebar hydration so we never bind an existing conversation as the new chat).
        _ = try? await ensureSidebarExpandedIfNeeded(in: window)
        beforeSidebarIDs.formUnion(
            readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit + 16).map(\.id))
        try await enterPromptAndSend(
            req.prompt, in: window, pid: pid, expectedAttachmentCount: refImages.count)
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
                if let selected = fallback.first(where: { $0.selected && !beforeSidebarIDs.contains($0.id) }) {
                    return selected
                }
                return hasOtherPending ? nil : fallback.first(where: { !beforeSidebarIDs.contains($0.id) })
            }()
        let convRef =
            polled.map { ConversationRef(id: $0.id, title: $0.title) }
            ?? ConversationRef(id: "pending-\(UUID().uuidString.lowercased())", title: nil)
        let trimmedPrompt = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        await state.recordSubmission(
            conversationId: convRef.id,
            promptPrefix: trimmedPrompt.isEmpty ? nil : String(trimmedPrompt.prefix(48)), folder: appliedFolder,
            pid: pid, beforeSidebarIDs: beforeSidebarIDs)
        return SubmitResult(
            conversation: convRef, appliedModel: appliedModel, appliedLevel: appliedLevel, appliedMode: req.mode,
            appliedFolder: appliedFolder, note: modelNote,
            beforeImageCardCount: req.imageGen != nil ? 0 : nil)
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

    private func resolveUniquePendingConversationUnlocked(
        _ conv: ConversationRef, in window: AXUIElement, extraClaimedIds: Set<String> = []
    ) async -> ConversationRef? {
        guard conv.id.hasPrefix("pending-") else { return nil }
        _ = try? await ensureSidebarExpandedIfNeeded(in: window)
        let savedBefore = await state.meta(for: conv.id)?.beforeSidebarIDs
        guard savedBefore != nil || !extraClaimedIds.isEmpty else { return nil }
        let currentConvs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
        let claimed = (await state.registeredConfirmedConversationIds(excluding: conv.id)).union(extraClaimedIds)
        guard
            let discovered = Self.selectUniqueUnclaimedPendingConversation(
                currentConvs: currentConvs.map { ($0.id, $0.title, $0.selected) }, beforeSidebarIDs: savedBefore ?? [],
                registeredConfirmedIDs: claimed)
        else { return nil }
        await state.migrateConversationId(from: conv.id, to: discovered.id)
        return ConversationRef(id: discovered.id, title: discovered.title)
    }

    private func verifyAndSelectWriteTarget(_ conv: ConversationRef, in window: AXUIElement, pid: pid_t) async throws
        -> ConversationRef
    {
        if conv.id.hasPrefix("ephemeral-") {
            throw DriverError.conversationNotFound(
                "Legacy temporary conversation '\(conv.id)' is unsupported in V5.1 (refusing cross-conversation blind action)."
            )
        }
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

    private func submitFollowUp(
        _ conv: ConversationRef, req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws -> SubmitResult {
        let resolvedConv = try await verifyAndSelectWriteTarget(conv, in: window, pid: pid)
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let detectedMode =
            (try? await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)).flatMap
        { GeminiSelectors.detectMode(in: $0) } ?? req.mode
        if detectedMode == .task && (req.imageGen != nil || !req.referenceImages.isEmpty) {
            throw DriverError.submissionFailed(
                "Reference images ('input_files') and image generation parameters ('aspect_ratio') "
                    + "are not supported on Task conversations.")
        }
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(
            mode: detectedMode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid)
        let appliedFolder: String? =
            (detectedMode == .task) ? (await state.meta(for: resolvedConv.id)?.lastFolder ?? req.folder) : nil
        let preMsgRoot =
            ax.findAllElements(
                in: rightPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { $0.role == "AXScrollArea" }
            ).last ?? rightPane
        var preSnapshot = try? await ax.snapshotTree(
            preMsgRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)
        if preSnapshot == nil {
            preSnapshot = try? await ax.snapshotTree(
                window, maxDepth: 16, outlineRowLimit: 4, skipMessageListRows: false, maxAttempts: 1)
        }
        let beforeImageCardCount: Int? = preSnapshot.map { GeminiSelectors.countAllImageCards(in: $0) }
        if let imageGen = req.imageGen {
            try await configureImageGenerationIfNeeded(
                imageGen, promptText: req.prompt, expectedConversationId: resolvedConv.id,
                in: window, appEl: appEl, pid: pid)
        } else if req.clearImageGenTool {
            await clearActiveImageGenToolIfPresent(in: window)
        }
        let refImages = req.effectiveReferenceImages
        for imagePath in refImages {
            try await pasteReferenceImage(atPath: imagePath, in: window, appEl: appEl, pid: pid)
        }
        var mountGate = preSnapshot.flatMap { GeminiSelectors.makeFollowupMountGate(from: $0) }
        try await enterPromptAndSend(
            req.prompt, in: window, pid: pid, expectedAttachmentCount: refImages.count)
        if let gate = mountGate {
            var mounted = false
            _ = try? await Self.awaitCondition(timeout: 0.8, pollNanoseconds: 100_000_000, evaluateFirst: true) {
                () -> Bool? in
                let currentPane = ax.findRightPaneElement(in: window) ?? window
                if ax.findFirstElement(
                    in: currentPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                    matching: { GeminiSelectors.isStopGeneratingButton($0) }) != nil
                {
                    return true
                }
                let currentMsgRoot =
                    ax.findAllElements(
                        in: currentPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
                        matching: { $0.role == "AXScrollArea" }
                    ).last ?? currentPane
                if let postSnap = try? await ax.snapshotTree(
                    currentMsgRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1),
                    GeminiSelectors.hasFollowupTurnMounted(in: postSnap, gate: gate)
                {
                    mounted = true
                    return true
                }
                return nil
            }
            if mounted { mountGate = nil }
        }
        let trimmedPrompt = req.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        await state.recordSubmission(
            conversationId: resolvedConv.id,
            promptPrefix: trimmedPrompt.isEmpty ? nil : String(trimmedPrompt.prefix(48)), folder: appliedFolder,
            pid: pid, followupMountGate: mountGate)
        return SubmitResult(
            conversation: resolvedConv, appliedModel: appliedModel, appliedLevel: appliedLevel,
            appliedMode: detectedMode, appliedFolder: appliedFolder, note: modelNote,
            beforeImageCardCount: beforeImageCardCount)
    }

    private func findApprovalButtonInLatestTurn(named buttonName: String, in msgRoot: AXUIElement) async
        -> (button: AXUIElement?, hasActiveRows: Bool)
    {
        let trailingRows = ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 8)
        var activeRows: [AXUIElement] = []
        if !trailingRows.isEmpty {
            var lastUserIdx: Int?
            for (idx, rowEl) in trailingRows.enumerated() {
                let rowSnap =
                    (try? await ax.snapshotTree(
                        rowEl, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1))
                    ?? ax.readShallowNode(rowEl)
                if GeminiSelectors.isUserMessageRow(rowSnap) { lastUserIdx = idx }
            }
            if let lastUserIdx, lastUserIdx + 1 < trailingRows.count {
                activeRows = Array(trailingRows[(lastUserIdx + 1)...])
            } else if lastUserIdx == nil {
                activeRows = trailingRows
            }
            if activeRows.isEmpty { return (nil, false) }
        }
        let button = (trailingRows.isEmpty ? [msgRoot] : activeRows).lazy.compactMap({ root in
            ax.findFirstElement(in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false) {
                $0.role == "AXButton" && $0.enabled != false
                    && GeminiSelectors.matchesExactApprovalButton(
                        candidateLabel: GeminiSelectors.buttonCandidateLabel($0), requestedLabel: buttonName)
            }
        }).first
        return (button, true)
    }

    private func submitApproval(_ buttonName: String, req: SubmitRequest, pid: pid_t, window: AXUIElement) async throws
        -> SubmitResult
    {
        guard let targetConv = req.conversation else {
            throw DriverError.conversationNotFound(
                "Cannot submit approval without a persistent conversation ID (refusing cross-conversation blind action)."
            )
        }
        let resolvedConv = try await verifyAndSelectWriteTarget(targetConv, in: window, pid: pid)
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let msgRoot =
            ax.findAllElements(
                in: rightPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { $0.role == "AXScrollArea" }
            ).last ?? rightPane
        let lookup = await findApprovalButtonInLatestTurn(named: buttonName, in: msgRoot)
        if !lookup.hasActiveRows {
            throw DriverError.submissionFailed(
                "No active assistant rows in latest Gemini turn for approval button '\(buttonName)'.")
        }
        guard let btnEl = lookup.button else {
            throw DriverError.submissionFailed("Exact approval button '\(buttonName)' not found in latest Gemini turn.")
        }
        _ = ax.press(btnEl)
        _ = await TurnObserver.waitForChange(pid: pid, element: rightPane, timeout: 0.35)
        _ = try? await Self.awaitCondition(timeout: 1.0, pollNanoseconds: 60_000_000, evaluateFirst: true) {
            () -> Bool? in
            let currentPane = ax.findRightPaneElement(in: window) ?? window
            if ax.findFirstElement(
                in: currentPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
                matching: { GeminiSelectors.isStopGeneratingButton($0) }) != nil
            {
                return true
            }
            let currentMsgRoot =
                ax.findAllElements(
                    in: currentPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
                    matching: { $0.role == "AXScrollArea" }
                ).last ?? currentPane
            let afterLookup = await findApprovalButtonInLatestTurn(named: buttonName, in: currentMsgRoot)
            return afterLookup.button == nil ? true : nil
        }
        let refreshedPane = ax.findRightPaneElement(in: window) ?? window
        let detectedMode =
            (try? await ax.snapshotTree(refreshedPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true))
            .flatMap { GeminiSelectors.detectMode(in: $0) } ?? req.mode
        let existingMeta = await state.meta(for: resolvedConv.id)
        let appliedFolder: String? = (detectedMode == .task) ? (existingMeta?.lastFolder ?? req.folder) : nil
        await state.recordSubmission(
            conversationId: resolvedConv.id,
            promptPrefix: existingMeta?.promptPrefix, folder: appliedFolder, pid: pid,
            beforeSidebarIDs: existingMeta?.beforeSidebarIDs ?? [])
        return SubmitResult(
            conversation: resolvedConv, appliedModel: req.model, appliedLevel: detectedMode == .task ? nil : req.level,
            appliedMode: detectedMode, appliedFolder: appliedFolder)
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
        recoverBlankChat: @Sendable () async throws -> Void, pressTargetButton: @Sendable () async throws -> Bool,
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
                if ((latest.hasExistingMessageRows || latest.isNonPersistentView) && recoveryCount == 0 && pollIdx >= 1)
                    || pollIdx == 6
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

    private func hasActiveMessageRows(in pane: AXUIElement, window: AXUIElement) -> Bool {
        if let msgRoot = ax.findAllElements(
            in: pane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.role == "AXScrollArea" }
        ).last {
            return !ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 1).isEmpty
        }
        return pane != window ? !ax.findTrailingMessageRowElements(in: pane, trailingCount: 1).isEmpty : false
    }

    private func triggerNewChatAction(in window: AXUIElement, appEl: AXUIElement, pid: pid_t) async throws {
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

    private func ensureModelAndLevel(
        mode: GeminiMode, requestedModel: String, requestedLevel: String?, in window: AXUIElement, pid: pid_t
    ) async throws -> (model: String, level: String?, note: String?) {
        let targetModel = Presets.normalizeModel(requestedModel) ?? requestedModel.lowercased()
        let (targetLevel, levelSkipNote) = Self.effectiveTargetLevel(
            mode: mode, model: targetModel, requestedLevel: requestedLevel)
        let splitGroup = ax.findSplitGroupElement(in: window) ?? window
        guard let msBtn = findModelSelectorLiveButton(in: splitGroup) else {
            throw DriverError.unavailable("Could not find Gemini model selector ('tab_stop_model_selector').")
        }
        let currentParsed = GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn))
        if mode == .task && currentParsed.model == targetModel { return (targetModel, nil, levelSkipNote) }
        if mode != .task && currentParsed.model == targetModel
            && (targetLevel == nil || currentParsed.level == targetLevel)
        {
            return (targetModel, targetModel == "auto" ? nil : (currentParsed.level ?? targetLevel), nil)
        }
        let popoverFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var shouldCleanupPopover = true
        func findPopover() -> AXUIElement? {
            ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) {
                $0.role == "AXPopover"
            }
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
                {
                    break
                }
            }
            shouldCleanupPopover = false
        }
        defer {
            if shouldCleanupPopover, let popover = findPopover(), ax.cancel(popover) != .success { _ = ax.press(msBtn) }
            FocusGuard.restoreIfStolen(popoverFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }
        if currentParsed.model != targetModel {
            guard let popover = try await openPopover() else {
                throw DriverError.unavailable("Failed to open Gemini model selector popover.")
            }
            let options = GeminiSelectors.extractModelOptions(
                from: try await ax.snapshotTree(popover, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true))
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
                throw PresetError.unavailableModel(requested: targetModel, available: options.map(\.canonical))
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
                GeminiSelectors.parseModelSelectorDescription(buttonLabel(msBtn)).model == targetModel ? true : nil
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
            finalParsed.model ?? targetModel, targetModel == "auto" ? nil : (finalParsed.level ?? appliedLevel), note
        )
    }

    private func ensureTaskFolder(_ folder: String?, in window: AXUIElement, appEl: AXUIElement, pid: pid_t)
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

    // MARK: - Native Desktop Image Generation & Extraction (Plan E)

    private func configureImageGenerationIfNeeded(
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

    private func openMenuAndPressMatchedItem(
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

    private func clearActiveImageGenToolIfPresent(in window: AXUIElement) async {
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

    private func ensureGenerateImageToolEnabled(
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

    private func findSafeSidebarImagesNavButton(in window: AXUIElement) -> AXUIElement? {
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

    private func ensureAspectRatioSelected(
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

    private func countComposerAttachments(in window: AXUIElement) async -> Int {
        let pane = ax.findRightPaneElement(in: window) ?? window
        guard let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        else { return 0 }
        return GeminiSelectors.countComposerImageAttachments(in: snap)
    }

    private func hasComposerUploadingOrNewAttachment(in window: AXUIElement, beforeCount: Int) async -> Bool {
        let pane = ax.findRightPaneElement(in: window) ?? window
        guard let snap = try? await ax.snapshotTree(
            pane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        else { return false }
        return GeminiSelectors.countComposerImageAttachments(in: snap) >= beforeCount + 1
            || GeminiSelectors.hasAttachmentUploadingIndicator(in: snap)
    }

    private func pasteReferenceImage(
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
        _ = try await clipboardGuard.withUploadClipboard(imagePath: imagePath) {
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
                guard let fullSnap = try? await ax.snapshotTree(
                    msgRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)
                else {
                    throw DriverError.transientWindowLost(
                        "Failed to verify new image card count before extraction.")
                }
                let trailingCards = GeminiSelectors.countTrailingTurnImageCards(
                    in: fullSnap, expectedPromptPrefix: meta?.promptPrefix)
                if trailingCards == 0 && GeminiSelectors.countAllImageCards(in: fullSnap) <= beforeCardCount {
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
                        minShortEdge: minShortEdge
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
    private func findLatestImageCardElement(in msgRoot: AXUIElement) async -> AXUIElement? {
        let trailingRows = ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 8)
        var activeRows: [AXUIElement] = []
        if !trailingRows.isEmpty {
            var lastUserIdx: Int?
            for (idx, rowEl) in trailingRows.enumerated() {
                let rowSnap = (try? await ax.snapshotTree(
                    rowEl, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1))
                    ?? ax.readShallowNode(rowEl)
                if GeminiSelectors.isUserMessageRow(rowSnap) { lastUserIdx = idx }
            }
            if let lastUserIdx, lastUserIdx + 1 < trailingRows.count {
                activeRows = Array(trailingRows[(lastUserIdx + 1)...])
            } else if lastUserIdx == nil {
                activeRows = trailingRows
            }
            if activeRows.isEmpty { return nil }
        }
        let roots = trailingRows.isEmpty ? [msgRoot] : activeRows
        var cards: [AXUIElement] = []
        for root in roots {
            cards.append(contentsOf: ax.findAllElements(
                in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false,
                matching: GeminiSelectors.isRichImageCard))
        }
        return cards.last
    }

    private func enterPromptAndSend(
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

    // MARK: - Sidebar Selection & Live Element Finders

    private func hasSidebarOutline(in window: AXUIElement) -> Bool {
        ax.findFirstElement(
            in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.role == kAXOutlineRole }) != nil
    }
    @discardableResult
    private func ensureSidebarExpandedIfNeeded(in window: AXUIElement) async throws -> Bool {
        if hasSidebarOutline(in: window) { return true }
        guard
            let toggle = ax.findFirstElement(
                in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true,
                matching: {
                    $0.role == "AXButton"
                        && ($0.identifier == "sidebar_toggle"
                            || ["toggle sidebar", "open/close sidebar", "打开/关闭边栏"].contains(
                                GeminiSelectors.stripShortcutSuffix($0.primaryLabel ?? "").lowercased()))
                })
        else { return false }
        _ = ax.press(toggle)
        _ = try await Self.awaitCondition(timeout: 0.72, pollNanoseconds: 60_000_000, evaluateFirst: false) {
            () -> Bool? in hasSidebarOutline(in: window) ? true : nil
        }
        return hasSidebarOutline(in: window)
    }

    private func readSidebarConversations(in window: AXUIElement, rowLimit: Int = newChatSidebarRowLimit)
        -> [SidebarConversation]
    {
        guard
            let outline = ax.findFirstElement(
                in: window, maxDepth: 6, outlineRowLimit: rowLimit, skipMessageListRows: true,
                matching: { $0.role == kAXOutlineRole }),
            let outlineSnap = buildSyncOutlineSnapshot(outline, rowLimit: rowLimit)
        else { return [] }
        return GeminiSelectors.extractSidebarConversations(from: outlineSnap)
    }

    internal static func mergeSidebarRowSelection(
        inOutlineSelectedRows: Bool, rowSelected: Bool?, cellSelectedStates: [Bool?], buttonSelected: Bool?
    ) -> Bool {
        inOutlineSelectedRows || (rowSelected == true) || cellSelectedStates.contains(where: { $0 == true })
            || (buttonSelected == true)
    }

    private func buildSyncOutlineSnapshot(_ outline: AXUIElement, rowLimit: Int) -> AXNode? {
        let outlineSelectedRows = ax.copyElementArrayAttribute(outline, attribute: kAXSelectedRowsAttribute)
        let rows = ax.findAllElements(in: outline, maxDepth: 2, outlineRowLimit: rowLimit, skipMessageListRows: false) {
            $0.role == "AXRow"
        }
        if !rows.isEmpty {
            var rowNodes: [AXNode] = []
            for rowEl in rows.prefix(rowLimit) {
                let rowShallow = ax.readShallowNode(rowEl)
                let inOutlineSelected = outlineSelectedRows.contains { CFEqual($0, rowEl) }
                let cellSelectedStates = ax.findAllElements(
                    in: rowEl, maxDepth: 2, outlineRowLimit: 4, skipMessageListRows: true,
                    matching: { $0.role == "AXCell" }
                ).map { ax.readShallowNode($0).selected }
                if let btnEl = ax.findFirstElement(
                    in: rowEl, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true,
                    matching: { $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false) })
                {
                    var btnShallow = ax.readShallowNode(btnEl)
                    let combinedSelected = Self.mergeSidebarRowSelection(
                        inOutlineSelectedRows: inOutlineSelected, rowSelected: rowShallow.selected,
                        cellSelectedStates: cellSelectedStates, buttonSelected: btnShallow.selected)
                    if combinedSelected && btnShallow.selected != true { btnShallow.selected = true }
                    rowNodes.append(AXNode(role: "AXRow", selected: combinedSelected, children: [btnShallow]))
                }
            }
            if !rowNodes.isEmpty { return AXNode(role: kAXOutlineRole, children: rowNodes) }
        }
        let buttons = ax.findAllElements(in: outline, maxDepth: 5, outlineRowLimit: rowLimit, skipMessageListRows: true)
        {
            $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false)
        }
        return buttons.isEmpty
            ? nil
            : AXNode(
                role: kAXOutlineRole,
                children: buttons.map { btnEl in
                    let shallow = ax.readShallowNode(btnEl)
                    return AXNode(role: "AXRow", selected: shallow.selected, children: [shallow])
                })
    }

    internal static func verifyAndSelectSidebarConversation(
        convID: String, maxVerifyPolls: Int = 6, pollIntervalNanoseconds: UInt64 = 75_000_000,
        readConversations: @Sendable () async -> [SidebarConversation],
        isRightPanePersistent: @Sendable () async -> Bool = { true },
        expandSidebar: @Sendable () async throws -> Void,
        pressTargetButton: @Sendable () async -> Bool
    ) async throws {
        if convID.hasPrefix("ephemeral-") {
            throw DriverError.conversationNotFound(
                "Legacy temporary conversation '\(convID)' is unsupported in V5.1 (refusing cross-conversation DOM read)."
            )
        }
        guard !convID.isEmpty, !convID.hasPrefix("pending-") else {
            throw DriverError.transientWindowLost(
                "Cannot verify sidebar selection for unconfirmed conversation ID '\(convID)'.")
        }

        func isTargetSelected(_ conversations: [SidebarConversation]) async -> Bool {
            guard conversations.contains(where: { $0.id == convID && $0.selected }) else { return false }
            return await isRightPanePersistent()
        }
        var conversations = await readConversations()
        if conversations.isEmpty {
            try await expandSidebar()
            conversations = await readConversations()
        }
        if await isTargetSelected(conversations) { return }
        var pressed = await pressTargetButton()
        if !pressed {
            try await expandSidebar()
            pressed = await pressTargetButton()
        }
        guard pressed else {
            throw DriverError.conversationNotFound("Conversation '\(convID)' not found in Gemini.app sidebar.")
        }
        let polls = max(1, maxVerifyPolls)
        for idx in 0..<polls {
            try Task.checkCancellation()
            if pollIntervalNanoseconds > 0 { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) }
            conversations = await readConversations()
            if await isTargetSelected(conversations) { return }
            if idx == polls / 2 { _ = await pressTargetButton() }
        }
        throw DriverError.transientWindowLost(
            "Target conversation '\(convID)' could not be confirmed selected in Gemini.app sidebar (refusing cross-conversation DOM read)."
        )
    }

    private func isRightPaneShowingUserTemporaryChat(in window: AXUIElement) -> Bool {
        if findActiveExitTempChatButton(in: window) != nil { return true }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        return ax.findFirstElement(
            in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
            skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isTemporaryChatNode($0) }) != nil
    }

    private func ensureConversationSelected(_ convID: String, in window: AXUIElement, pid: pid_t) async throws {
        try await Self.verifyAndSelectSidebarConversation(
            convID: convID,
            readConversations: {
                self.readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            },
            isRightPanePersistent: { !self.isRightPaneShowingUserTemporaryChat(in: window) },
            expandSidebar: { _ = try await self.ensureSidebarExpandedIfNeeded(in: window) },
            pressTargetButton: {
                guard let btn = self.findSidebarConversationButton(convID, in: window) else { return false }
                let err = self.ax.press(btn)
                if err == .success || err == .attributeUnsupported || err == .cannotComplete {
                    _ = await TurnObserver.waitForChange(pid: pid, element: window, timeout: 0.20)
                }
                return true
            }
        )
    }

    private func buttonLabel(_ element: AXUIElement) -> String { ax.readShallowNode(element).primaryLabel ?? "" }

    private func findNewChatLiveButton(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isPrimaryNewChatNode($0) })
            ?? ax.findFirstElement(
                in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
                matching: { GeminiSelectors.isFallbackNewChatHelpNode($0) })
    }

    private func findActiveExitTempChatButton(in window: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isActiveExitTempChatButton($0) })
    }

    private func findModeLiveButton(_ mode: GeminiMode, in window: AXUIElement) -> AXUIElement? {
        if let rightPane = ax.findRightPaneElement(in: window),
            let inPane = ax.findFirstElement(
                in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true,
                skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isModeButton($0, mode: mode) })
        {
            return inPane
        }
        return ax.findFirstElement(
            in: window, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles,
            matching: { GeminiSelectors.isModeButton($0, mode: mode) })
    }

    private func findModelSelectorLiveButton(in splitGroup: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true,
            matching: { $0.identifier == "tab_stop_model_selector" })
            ?? ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) {
                ($0.role == "AXButton" || $0.role == "AXMenuButton")
                    && GeminiSelectors.modelKeywords.contains(where: ($0.primaryLabel ?? "").lowercased().contains)
            }
    }

    private func findComposerToolbarLiveButton(
        in rightPane: AXUIElement, matching predicate: (AXNode) -> Bool
    ) -> AXUIElement? {
        if let composer = findComposerLiveElement(in: rightPane) {
            var current: AXUIElement? = ax.parentElement(of: composer)
            for _ in 0..<4 {
                guard let container = current, !CFEqual(container, rightPane) else { break }
                if let hit = ax.findFirstElement(
                    in: container, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true, matching: predicate)
                {
                    return hit
                }
                current = ax.parentElement(of: container)
            }
        }
        return ax.findFirstElement(
            in: rightPane, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, matching: predicate)
    }

    private func findComposerLiveElement(in root: AXUIElement) -> AXUIElement? {
        let candidates = ax.findAllElements(in: root, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXTextArea" || $0.role == "AXTextField"
        }
        return candidates.first(where: { el in
            let n = ax.readShallowNode(el)
            let label = (n.description ?? n.title ?? n.value ?? "").lowercased()
            return GeminiSelectors.composerPreferredNames.contains { label.contains($0) }
        }) ?? candidates.first
    }

    private func findSendLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.identifier == "send_button"
                || ($0.role == "AXButton"
                    && ["send", "submit", "提交", "发送"].contains(
                        GeminiSelectors.normalizeControlLabel($0.primaryLabel ?? "")))
        }
    }
}
