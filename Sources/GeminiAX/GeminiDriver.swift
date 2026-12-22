@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore
import os

internal final class SidebarDeleteActivityTracker: Sendable {
    private let count = OSAllocatedUnfairLock<Int>(initialState: 0)
    var isActive: Bool { count.withLock { $0 > 0 } }
    func begin() { count.withLock { $0 += 1 } }
    func end() { count.withLock { $0 = max(0, $0 - 1) } }
}

/// Single-engine macOS `AXUIElement` driver for `/Applications/Gemini.app`.
public struct GeminiDriver: GeminiDriving {
    public static let driverVersion = Tools.version, sidebarOutlineRowLimit = 250
    public static let foregroundActiveHIDIdleThresholdSeconds: Double = 20.0
    internal static let followupMountGateWindowSeconds: TimeInterval = 30.0
    internal static let capabilityCacheTTL: TimeInterval = 600.0,
        attachedFolderCacheTTL: TimeInterval = 45.0
    internal static let transientReadBackoffNanoseconds: [UInt64] = [
        150_000_000, 300_000_000, 500_000_000,
    ]
    internal static let defaultEmptyTurnRetryBackoffNanoseconds: [UInt64] = [
        400_000_000, 800_000_000,
    ]
    internal static let folderMenuPollIntervalsNanoseconds: [UInt64] = [
        20_000_000, 20_000_000, 25_000_000, 30_000_000, 40_000_000, 50_000_000, 80_000_000, 100_000_000,
        150_000_000,
        200_000_000,
    ]
    internal static let turnSignalNotifications: [String] = [
        kAXUIElementDestroyedNotification, kAXLayoutChangedNotification, kAXValueChangedNotification,
        kAXTitleChangedNotification,
    ]

    internal struct CachedCapabilities: Sendable, Equatable {
        var pid: pid_t, models: [String], levelsByModel: [String: [String]], fetchedAt: Date
    }

    internal actor DriverState {
        struct Meta {
            var startedAt: Date, promptPrefix: String?, promptTail: String?, runNonce: String?,
                lastFolder: String?, submittedPID: pid_t?, beforeSidebarIDs: Set<String>,
                followupMountGate: FollowupMountGate?
        }
        private static let maxMetadataEntries = 256
        private var metadata: [String: Meta] = [:], insertionOrder: [String] = []
        private var cachedWindowEntry: (pid: pid_t, handle: AXElementHandle)?
        private var cachedCapabilities: CachedCapabilities?
        private var attachedFolderEntry: (pid: pid_t, path: String, updatedAt: Date)?

        func recordSubmission(
            conversationId: String, promptPrefix: String?, promptTail: String? = nil,
            runNonce: String? = nil, folder: String? = nil, pid: pid_t? = nil,
            beforeSidebarIDs: Set<String> = [], followupMountGate: FollowupMountGate? = nil
        ) {
            let normalizedNonce = StatusBeacon.normalizeNonce(runNonce)
            let effectiveNonce =
                !normalizedNonce.isEmpty ? normalizedNonce : metadata[conversationId]?.runNonce
            let effectiveTail = promptTail ?? metadata[conversationId]?.promptTail
            if metadata[conversationId] == nil { insertionOrder.append(conversationId) }
            metadata[conversationId] = Meta(
                startedAt: Date(), promptPrefix: promptPrefix, promptTail: effectiveTail,
                runNonce: effectiveNonce, lastFolder: folder, submittedPID: pid,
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
                    !$0.isEmpty && !$0.hasPrefix("pending-") && $0 != convId
                })
        }

        func hasUnresolvedPendingConversation() -> Bool {
            metadata.keys.contains { $0.hasPrefix("pending-") }
        }

        func cachedWindow(for pid: pid_t) -> AXElementHandle? {
            cachedWindowEntry?.pid == pid ? cachedWindowEntry?.handle : nil
        }

        func setCachedWindow(_ handle: AXElementHandle?, pid: pid_t) {
            cachedWindowEntry = handle.map { (pid, $0) }
        }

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
            if pid > 0 {
                if let folderPath, !folderPath.isEmpty {
                    attachedFolderEntry = (pid, folderPath, now)
                } else {
                    attachedFolderEntry = nil
                }
            }
        }

        func capabilities(
            for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL
        )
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

    internal static let supportedModels = ["auto", "hydrogen", "neon", "carbon"]
    internal static let supportedLevelsByModel: [String: [String]] = [
        "auto": [], "hydrogen": ["low", "medium", "high"], "neon": ["low", "medium", "high"],
        "carbon": ["low", "medium", "high"],
    ]
    internal static let trackedHIDEventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp,
        .otherMouseDragged,
        .mouseMoved, .scrollWheel,
    ]
    public static let clipboardConflictHIDEventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged,
    ]
    internal static let popupClickConflictHIDEventTypes: [CGEventType] = [
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
    ]
    internal static let newChatSidebarRowLimit = 12
    internal static let nonControlRoles: Set<String> = [
        kAXOutlineRole, "AXMenuBar", "AXMenuBarItem", "AXScrollBar",
    ]

    internal static func minimumIdleAgeSeconds(
        for eventTypes: [CGEventType], sample: (CGEventType) -> Double
    ) -> Double {
        var best = Double.greatestFiniteMagnitude
        for ev in eventTypes {
            let age = sample(ev)
            if age.isFinite && age >= 0.0 && age < best { best = age }
        }
        return best
    }

    public static func liveKeyboardIdleSeconds() -> Double {
        minimumIdleAgeSeconds(for: clipboardConflictHIDEventTypes) { ev in
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
        }
    }

    internal static func recentGlobalMouseClickSeconds() -> Double {
        minimumIdleAgeSeconds(for: popupClickConflictHIDEventTypes) { ev in
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
        }
    }

    internal static func liveHIDIdleSecondsOrNil() -> Double? {
        var best = Double.greatestFiniteMagnitude
        if let anyType = CGEventType(rawValue: UInt32.max) {
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyType)
            if age.isFinite && age >= 0.0 && age < best { best = age }
        }
        let tracked = minimumIdleAgeSeconds(for: trackedHIDEventTypes) { ev in
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
        }
        if tracked < best { best = tracked }
        return best < Double.greatestFiniteMagnitude ? best : nil
    }

    internal static func liveHIDIdleSeconds() -> Double {
        liveHIDIdleSecondsOrNil() ?? Double.greatestFiniteMagnitude
    }

    internal static func isPressAccepted(_ err: AXError) -> Bool {
        err == .success || err == .cannotComplete
    }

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
            timeout >= Double(UInt64.max / 2) / 1_000_000_000.0
            ? (UInt64.max / 2) : UInt64(timeout * 1_000_000_000.0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ budgetNs
        while DispatchTime.now().uptimeNanoseconds < deadlineNs {
            try Task.checkCancellation()
            if pollNanoseconds > 0 { try await Task.sleep(nanoseconds: pollNanoseconds) }
            try Task.checkCancellation()
            if let hit = try await probe() { return hit }
        }
        return nil
    }

    internal let ax: AXClient, state = DriverState()
    internal let sidebarDeleteTracker = SidebarDeleteActivityTracker()
    internal let clipboardGuard: ClipboardGuard
    internal let folderProvider: @Sendable () -> [AuthorizedFolderEntry]
    internal let displayController: any SystemDisplayControlling,
        windowPositioner: any GeminiWindowPositioning
    internal let stageController: (any StageControlling)?
    internal let stagePrefsStore: StageUserPrefsStore?
    internal let environmentProvider: @Sendable () -> [String: String]
    internal let automationState: StageAutomationState
    internal let screenLockReader: @Sendable () -> Bool
    internal let isParkedOnVirtualStageOverride: (@Sendable () async -> Bool)?

    public init(
        ax: AXClient = AXClient(), clipboardGuard: ClipboardGuard = ClipboardGuard(),
        folderProvider: @escaping @Sendable () -> [AuthorizedFolderEntry] = {
            BookmarkReader.readAuthorizedFolders()
        },
        stageController: (any StageControlling)? = nil, stagePrefsStore: StageUserPrefsStore? = nil,
        automationState: StageAutomationState = .shared
    ) {
        self.init(
            ax: ax, clipboardGuard: clipboardGuard, folderProvider: folderProvider,
            displayController: nil, windowPositioner: nil, stageController: stageController,
            stagePrefsStore: stagePrefsStore, automationState: automationState)
    }

    internal init(
        ax: AXClient = AXClient(), clipboardGuard: ClipboardGuard = ClipboardGuard(),
        folderProvider: @escaping @Sendable () -> [AuthorizedFolderEntry] = {
            BookmarkReader.readAuthorizedFolders()
        },
        displayController: (any SystemDisplayControlling)? = nil,
        windowPositioner: (any GeminiWindowPositioning)? = nil,
        stageController: (any StageControlling)? = nil, stagePrefsStore: StageUserPrefsStore? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        automationState: StageAutomationState = .shared,
        screenLockReader: (@Sendable () -> Bool)? = nil,
        isParkedOnVirtualStageOverride: (@Sendable () async -> Bool)? = nil
    ) {
        let resolvedDisplay = displayController ?? LiveSystemDisplayController()
        let isLiveDisplay = (resolvedDisplay is LiveSystemDisplayController)
        (self.ax, self.clipboardGuard, self.folderProvider) = (ax, clipboardGuard, folderProvider)
        (self.stageController, self.stagePrefsStore) = (stageController, stagePrefsStore)
        self.displayController = resolvedDisplay
        self.windowPositioner = windowPositioner ?? LiveGeminiWindowPositioner(ax: ax)
        (self.environmentProvider, self.automationState) = (environmentProvider, automationState)
        self.screenLockReader =
            screenLockReader
            ?? SystemSessionProbe.defaultScreenLockReader(forLiveDisplay: isLiveDisplay)
        self.isParkedOnVirtualStageOverride = isParkedOnVirtualStageOverride
    }

    public func sessionInteractiveState() async -> SessionInteractiveState {
        if screenLockReader() { return .screenLocked }
        if let stageController {
            let stageState = await stageController.sessionInteractiveState()
            if stageState != .active { return stageState }
        }
        return SystemSessionProbe.resolveInteractiveState(
            isScreenLocked: false,
            displays: displayController.onlineDisplays())
    }

    public static func effectiveTargetLevel(mode: GeminiMode, model: String, requestedLevel: String?)
        -> (
            level: String?, note: String?
        )
    {
        let trimmedRaw = requestedLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyRaw = (trimmedRaw?.isEmpty == false) ? trimmedRaw : nil
        if mode == .task {
            guard let raw = nonEmptyRaw else { return (nil, nil) }
            let lvl = Presets.normalizeLevel(raw) ?? GeminiSelectors.normalizeLocalizedLevel(raw) ?? raw
            return (nil, "Task mode selects model only; thinking level '\(lvl)' skipped")
        }
        let canonicalModel =
            Presets.normalizeModel(model)
            ?? model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return canonicalModel == "auto"
            ? (nil, nil)
            : (
                nonEmptyRaw.flatMap {
                    Presets.normalizeLevel($0) ?? GeminiSelectors.normalizeLocalizedLevel($0)
                }, nil
            )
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
        let sessionState = await sessionInteractiveState()
        var notes: [String] = []
        var windowHandle: AXElementHandle?
        if sessionState != .active {
            notes.append(
                "Session interactive state: \(sessionState.rawValue) (UI automation paused).")
        }
        if !installed { notes.append("Gemini.app not found in /Applications or ~/Applications.") }
        if !trusted {
            notes.append("Accessibility permission is not granted for the current host process.")
        }
        if installed && running == nil {
            notes.append("Gemini.app is not currently running (will launch in background on demand).")
        }
        if let running, trusted, sessionState == .active {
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
                        notes.append(
                            "Current Gemini.app selection: \(m)\(parsed.level.map { " (\($0))" } ?? "").")
                    }
                }
            } catch {
                notes.append(
                    "Gemini.app running but main window not yet accessible: \(error.localizedDescription)")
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
            ok: installed && trusted, version: Self.driverVersion, appInstalled: installed,
            appRunning: running != nil,
            axTrusted: trusted, focusPreserved: true, availableModels: models,
            availableLevelsByModel: levels,
            authorizedFolders: includeFolders ? folderProvider() : [], notes: notes)
    }

    public func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        folderProvider()
    }

    public func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        if req.approvalButton == nil && req.conversation == nil && req.mode == .task,
            let rawFolder = req.folder?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawFolder.isEmpty
        {
            _ = try BookmarkReader.validateAuthorizedFolder(
                rawFolder, authorizedFolders: folderProvider())
        }
        guard ax.isAXTrusted() else {
            throw DriverError.unavailable(
                "Accessibility trust is missing. Grant Accessibility permission to Antigravity/terminal in System Settings."
            )
        }
        return try await withAutomationCriticalSection {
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
                        return try await self.submitApproval(
                            approvalBtnLabel, req: req, pid: pid, window: activeWin)
                    }
                    if let existingConv = req.conversation {
                        return try await self.submitFollowUp(
                            existingConv, req: req, pid: pid, appEl: appEl, window: activeWin)
                    }
                    return try await self.submitNewChat(req: req, pid: pid, appEl: appEl, window: activeWin)
                }
                let result: SubmitResult
                do {
                    result = try await dispatchOnWindow(window)
                } catch DriverError.windowBlockedByModal(let message) {
                    throw DriverError.windowBlockedByModal(message)
                } catch DriverError.transientWindowLost {
                    await rescueWindowIfOffscreen()
                    let refreshed = (try? await ax.findMainWindow(appEl: appEl, maxAttempts: 2)) ?? window
                    await state.setCachedWindow(AXElementHandle(refreshed), pid: pid)
                    result = try await dispatchOnWindow(refreshed)
                }
                await FocusGuard.restoreIfStolenAsync(
                    focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
                return result
            } catch {
                await FocusGuard.restoreIfStolenAsync(
                    focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
                throw error
            }
        }
    }

    // MARK: - Read, Anti-Cross-Talk Protection & Turn Signals

    public func read(_ conv: ConversationRef) async throws -> TurnState {
        guard ax.isAXTrusted() else { throw DriverError.unavailable("Accessibility trust is missing.") }
        return try await withAutomationCriticalSection {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            defer {
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
            }
            return try await Self.executeReadWithTransientReconnect(
                backoffNanoseconds: Self.transientReadBackoffNanoseconds,
                onBeforeRetry: { _ in
                    await state.clearCachedRefs()
                    if let running = ax.runningApp() {
                        try? await ax.tryRecoverWindowInBackground(for: running)
                    }
                }, operation: { try await readOnce(conv) })
        }
    }

    public func resolvePendingConversation(
        _ conv: ConversationRef, knownExistingConversationIds: Set<String>
    )
        async throws -> ConversationRef?
    {
        try Task.checkCancellation()
        guard conv.id.hasPrefix("pending-") else { return conv }
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return nil }
        return try await withAutomationCriticalSection {
            try Task.checkCancellation()
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer {
                FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
            }
            let window: AXUIElement
            do {
                window = try await ax.findMainWindow(
                    appEl: ax.appElement(for: running.processIdentifier), maxAttempts: 1)
            } catch is CancellationError { throw CancellationError() } catch { return nil }
            try Task.checkCancellation()
            await state.setCachedWindow(AXElementHandle(window), pid: running.processIdentifier)
            return await resolveUniquePendingConversationUnlocked(
                conv, in: window, extraClaimedIds: knownExistingConversationIds)
        }
    }

    public func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        let boundedWait = max(0.01, maxWait)
        guard !Task.isCancelled else { return }
        guard ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
            let window = await resolveAccessibleWindow(
                pid: running.processIdentifier, allowUnminimize: false)
        else {
            try? await Task.sleep(nanoseconds: UInt64(boundedWait * 1_000_000_000))
            return
        }
        var targets: [AXUIElement] = []
        if let rightPane = ax.findRightPaneElement(in: window) {
            targets.append(rightPane)
            if let stopBtn = findStopGeneratingButton(in: rightPane) { targets.append(stopBtn) }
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
            pid: running.processIdentifier, elements: targets,
            notifications: Self.turnSignalNotifications,
            timeout: boundedWait) || Task.isCancelled
        {
            return
        }
        let remaining = boundedWait - Date().timeIntervalSince(started)
        if remaining > 0.01 { try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
    }

    internal static func executeReadWithTransientReconnect<T>(
        backoffNanoseconds: [UInt64] = transientReadBackoffNanoseconds,
        onBeforeRetry: @Sendable (Int) async -> Void = { _ in },
        operation: @Sendable () async throws -> T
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
            do { return try await operation() } catch is CancellationError {
                throw CancellationError()
            } catch let err as DriverError {
                switch err {
                case .unavailable:
                    lastTransientError = err
                case .transientWindowLost(let msg) where !msg.contains("while hidden"):
                    lastTransientError = err
                case .windowBlockedByModal:
                    throw err
                default:
                    throw err
                }
            }
        }
        throw DriverError.transientWindowLost(
            "Gemini.app window lost after \(backoffNanoseconds.count) reconnect attempts: \(lastTransientError?.localizedDescription ?? "Gemini.app window unavailable.")"
        )
    }

    public func prepareForClipboardOperation() async throws {
        try await clipboardGuard.waitForUserIdleBeforeUI()
    }

    /// Captures the trailing 8 message rows along with the shallow total `AXRow` count so long
    /// conversations avoid repeated 25-level full-history AX tree scans; falls back to bounded
    /// tree snapshot only when no `AXRow` list is present (e.g. blank or unframed error views).
    internal func snapshotLatestMessageWindow(
        in messageRoot: AXUIElement, window: AXUIElement, trailingCount: Int = 8, maxDepth: Int = 20
    ) async throws -> AXNode {
        let trailing = ax.snapshotTrailingMessageRowsWithTotalCount(
            in: messageRoot, trailingCount: trailingCount, maxDepth: maxDepth)
        if !trailing.trailingRows.isEmpty {
            return AXNode(
                role: "AXGroup",
                identifier: "gdd.trailingRowsWindow",
                value: "\(trailing.totalRowCount)",
                help: trailing.lastUserRowIndex.map { "lastUserRowIndex=\($0)" },
                children: trailing.trailingRows)
        }
        do {
            return try await ax.snapshotTree(
                messageRoot, maxDepth: 16, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return try await ax.snapshotTree(
                window, maxDepth: 16, outlineRowLimit: 4, skipMessageListRows: false, maxAttempts: 1)
        }
    }

    /// Single shared live trailing-assistant row slicer backed by `GeminiSelectors.sliceTrailingAssistantRowIndices`.
    internal func resolveTrailingAssistantRowElements(
        in msgRoot: AXUIElement, rowSnapshotDepth: Int, expectedPromptPrefix: String? = nil
    ) async -> (hasRows: Bool, activeRows: [AXUIElement]) {
        let trailingRows = ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 8)
        guard !trailingRows.isEmpty else { return (false, []) }
        var rowSnaps: [AXNode] = []
        rowSnaps.reserveCapacity(trailingRows.count)
        for rowEl in trailingRows {
            let snap =
                (try? await ax.snapshotTree(
                    rowEl, maxDepth: rowSnapshotDepth, outlineRowLimit: 1, skipMessageListRows: false,
                    maxAttempts: 1))
                ?? ax.readShallowNode(rowEl)
            rowSnaps.append(snap)
        }
        let range = GeminiSelectors.sliceTrailingAssistantRowIndices(
            in: rowSnaps, expectedPromptPrefix: expectedPromptPrefix)
        return (true, Array(trailingRows[range]))
    }

    internal func messageRootElement(in pane: AXUIElement) -> AXUIElement { findLastScrollArea(in: pane) ?? pane }

    internal func findLastScrollArea(in pane: AXUIElement) -> AXUIElement? {
        ax.findAllElements(in: pane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true) {
            $0.role == "AXScrollArea"
        }.last
    }

    internal func findStopGeneratingButton(in pane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(
            in: pane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true,
            matching: GeminiSelectors.isStopGeneratingButton)
    }

    internal func detectPaneMode(in pane: AXUIElement, fallback: GeminiMode) async -> GeminiMode {
        (try? await ax.snapshotTree(pane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true))
            .flatMap(GeminiSelectors.detectMode) ?? fallback
    }

    internal func snapshotOpenModals(appEl: AXUIElement, window: AXUIElement) async -> [AXNode] {
        let openModals = ax.findOpenModalContainers(appEl: appEl, window: window)
        guard !openModals.isEmpty else { return [] }
        var snaps: [AXNode] = []
        for modal in openModals {
            if let snap = try? await ax.snapshotTree(
                modal, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
            {
                snaps.append(snap)
            }
        }
        return snaps
    }

    internal static func resolveWindowModalAttribution(
        modalSnapshots: [AXNode], targetConversationId: String,
        selectedSidebarConversationId: String?, isShowingTemporaryChat: Bool = false
    ) throws -> TurnState? {
        let nonDelete = modalSnapshots.filter { !GeminiSelectors.isSidebarDeleteConfirmationModal($0) }
        guard !nonDelete.isEmpty else { return nil }
        guard !isShowingTemporaryChat && !targetConversationId.isEmpty
            && !targetConversationId.hasPrefix("pending-")
            && selectedSidebarConversationId == targetConversationId
        else {
            throw DriverError.windowBlockedByModal(
                "Gemini.app window is blocked by an open modal dialog for another conversation.")
        }
        return Self.modalApprovalTurnState(from: nonDelete)
    }

    private func checkOpenModalAttribution(
        for convId: String, appEl: AXUIElement, window: AXUIElement
    ) async throws -> TurnState? {
        let modals = await snapshotOpenModals(appEl: appEl, window: window)
        guard !modals.isEmpty else { return nil }
        return try Self.resolveWindowModalAttribution(
            modalSnapshots: modals, targetConversationId: convId,
            selectedSidebarConversationId: readSelectedSidebarConversationId(in: window),
            isShowingTemporaryChat: isRightPaneShowingUserTemporaryChat(in: window))
    }

    internal func readOnce(_ conv: ConversationRef) async throws -> TurnState {
        try Task.checkCancellation()
        guard let running = ax.runningApp() else {
            throw DriverError.unavailable("Gemini.app is not running.")
        }
        let appIsHidden = FocusGuard.isAppHidden(running)
        let pid = running.processIdentifier
        let appEl = ax.appElement(for: pid)
        let window = try await ax.findMainWindow(appEl: appEl, maxAttempts: 1)
        await state.setCachedWindow(AXElementHandle(window), pid: pid)
        if conv.id.isEmpty || conv.id.hasPrefix("pending-") {
            throw DriverError.transientWindowLost(
                "Cannot verify target conversation selection for unconfirmed ID '\(conv.id)' (refusing cross-conversation DOM read)."
            )
        }
        if !sidebarDeleteTracker.isActive,
            !ax.findOpenModalContainers(appEl: appEl, window: window).isEmpty
        {
            _ = await dismissSidebarDeleteModalsInWindow(appEl: appEl, window: window)
        }
        if let modalTurn = try await checkOpenModalAttribution(for: conv.id, appEl: appEl, window: window) {
            return modalTurn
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
        if let modalTurn = try await checkOpenModalAttribution(for: conv.id, appEl: appEl, window: window) {
            return modalTurn
        }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let messageRoot = messageRootElement(in: rightPane)
        if findStopGeneratingButton(in: rightPane) != nil,
            let outerSnap = try? await ax.snapshotTree(
                rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)
        {
            let trailingRows = ax.snapshotTrailingMessageRows(
                in: messageRoot, trailingCount: 8, maxDepth: 20)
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
            if GeminiSelectors.quickTurnProbe(in: combined, expectedPromptPrefix: meta?.promptPrefix)
                == .generating
            {
                return .running(elapsed: elapsed)
            }
        }
        let snapshot = try await snapshotLatestMessageWindow(in: messageRoot, window: window)
        let (turn, shouldClearGate) = Self.evaluateTurnStateWithMountGate(
            snapshot: snapshot, expectedPromptPrefix: meta?.promptPrefix, elapsed: elapsed,
            gate: meta?.followupMountGate)
        if shouldClearGate { await state.clearFollowupMountGate(for: conv.id) }
        if case .running = turn { return .running(elapsed: elapsed) }
        if case .failed(let rawReason) = turn {
            return .failed(
                reason: FailureReasonSanitizer.sanitize(
                    rawReason, stage: "ax_read_turn", conversationId: conv.id))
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
                    "Gemini.app restarted mid-turn (PID \(submittedPID) -> \(pid)), extracted response is empty."
                )
            }
            return try await Self.resolveEmptyDoneTurnWithBackoff(
                conversationId: conv.id, expectedPromptPrefix: meta?.promptPrefix, elapsed: elapsed,
                isHidden: { appIsHidden || FocusGuard.isAppHidden(ax.runningApp()) },
                snapshotter: {
                    guard let liveApp = ax.runningApp() else {
                        throw DriverError.unavailable("Gemini.app is not running.")
                    }
                    let livePID = liveApp.processIdentifier
                    if let submittedPID = meta?.submittedPID, submittedPID != livePID {
                        throw DriverError.emptyResponse(
                            "Gemini.app restarted mid-turn (PID \(submittedPID) -> \(livePID)), response is empty."
                        )
                    }
                    let liveWin = try await ax.findMainWindow(
                        appEl: ax.appElement(for: livePID), maxAttempts: 1)
                    await state.setCachedWindow(AXElementHandle(liveWin), pid: livePID)
                    let livePane = ax.findRightPaneElement(in: liveWin) ?? liveWin
                    return try await snapshotLatestMessageWindow(
                        in: messageRootElement(in: livePane), window: liveWin)
                })
        }
        return turn
    }

    internal static func resolveEmptyDoneTurnWithBackoff(
        conversationId: String, expectedPromptPrefix: String?, elapsed: TimeInterval,
        backoffNanoseconds: [UInt64] = defaultEmptyTurnRetryBackoffNanoseconds,
        isHidden: () -> Bool = { false }, snapshotter: () async throws -> AXNode
    ) async throws -> TurnState {
        var (sawEmptySnapshot, lastSnapshotError): (Bool, Error?) = (false, nil)
        for delayNs in backoffNanoseconds {
            try Task.checkCancellation()
            if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
            try Task.checkCancellation()
            if isHidden() {
                throw DriverError.transientWindowLost("Gemini.app message view unavailable while hidden.")
            }
            let retrySnap: AXNode
            do { retrySnap = try await snapshotter() } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastSnapshotError = error
                continue
            }
            let retried = GeminiSelectors.extractTurnState(
                from: retrySnap, expectedPromptPrefix: expectedPromptPrefix, elapsed: elapsed)
            switch retried {
            case .done(let md2, let steps2, let imageCardCount2):
                if !md2.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !steps2.isEmpty
                    || imageCardCount2 > 0
                {
                    return retried
                }
                sawEmptySnapshot = true
            case .running, .needsApproval: return retried
            case .failed(let retryReason):
                return .failed(
                    reason: FailureReasonSanitizer.sanitize(
                        retryReason, stage: "ax_read_turn_retry", conversationId: conversationId))
            }
        }
        if !sawEmptySnapshot, let lastSnapshotError { throw lastSnapshotError }
        throw DriverError.emptyResponse(
            "Gemini.app completed turn with empty extracted content (refusing to fabricate success).")
    }

    internal static func evaluateTurnStateWithMountGate(
        snapshot: AXNode, expectedPromptPrefix: String?, elapsed: TimeInterval,
        gate: FollowupMountGate?, gateWindowSeconds: TimeInterval = followupMountGateWindowSeconds
    ) -> (turn: TurnState, shouldClearGate: Bool) {
        if let gate {
            if GeminiSelectors.hasFollowupTurnMounted(in: snapshot, gate: gate) {
                return (
                    GeminiSelectors.extractTurnState(
                        from: snapshot, expectedPromptPrefix: expectedPromptPrefix, elapsed: elapsed), true
                )
            }
            if elapsed < gateWindowSeconds { return (.running(elapsed: elapsed), false) }
            let msg = "Follow-up turn did not mount in Gemini.app within \(Int(gateWindowSeconds))s."
            return (.failed(reason: msg), true)
        }
        return (
            GeminiSelectors.extractTurnState(
                from: snapshot, expectedPromptPrefix: expectedPromptPrefix, elapsed: elapsed), false
        )
    }

    // MARK: - Non-Destructive Live Smoke (`gdd doctor --live-smoke`)

    public struct LiveSmokeExecutionHooks: Sendable {
        public var sessionState: @Sendable () async -> SessionInteractiveState
        public var isGeminiFrontmost: @Sendable () -> Bool
        public var frontmostPID: @Sendable () -> Int32?
        public var geminiPID: @Sendable () -> Int32?
        public var step1PasteAndRestore: @Sendable () async throws -> (restored: Bool, detail: String)
        public var step2ImageToolAndAspectRatio: @Sendable () async throws -> String
        public var step3BlankDraftAndSidebarScan: @Sendable () async throws -> String
        public var step4StageAndSessionHealth:
            @Sendable () async throws -> (snapshot: StageStatusSnapshot?, detail: String)

        public init(
            sessionState: @escaping @Sendable () async -> SessionInteractiveState,
            isGeminiFrontmost: @escaping @Sendable () -> Bool,
            frontmostPID: @escaping @Sendable () -> Int32?,
            geminiPID: @escaping @Sendable () -> Int32?,
            step1PasteAndRestore:
                @escaping @Sendable () async throws -> (restored: Bool, detail: String),
            step2ImageToolAndAspectRatio: @escaping @Sendable () async throws -> String,
            step3BlankDraftAndSidebarScan: @escaping @Sendable () async throws -> String,
            step4StageAndSessionHealth:
                @escaping @Sendable () async throws -> (snapshot: StageStatusSnapshot?, detail: String)
        ) {
            self.sessionState = sessionState
            self.isGeminiFrontmost = isGeminiFrontmost
            self.frontmostPID = frontmostPID
            self.geminiPID = geminiPID
            self.step1PasteAndRestore = step1PasteAndRestore
            self.step2ImageToolAndAspectRatio = step2ImageToolAndAspectRatio
            self.step3BlankDraftAndSidebarScan = step3BlankDraftAndSidebarScan
            self.step4StageAndSessionHealth = step4StageAndSessionHealth
        }
    }

    public static func executeLiveSmokeSteps(
        hooks: LiveSmokeExecutionHooks
    ) async -> LiveSmokeReport {
        let preSession = await hooks.sessionState()
        if let gated = LiveSmokeReport.evaluatePreflightGate(
            runningRuns: 0, queuedRuns: 0, needsApprovalRuns: 0, busySlots: 0,
            isGeminiFrontmost: hooks.isGeminiFrontmost(), sessionState: preSession)
        {
            return gated
        }
        let initialPID = hooks.frontmostPID()
        var focusStolen = false
        var clipboardRestored = false
        var steps: [LiveSmokeStepResult] = []
        var stageSnap: StageStatusSnapshot?
        var notes: [String] = []

        func probeFocusIntact() -> Bool {
            let curPID = hooks.frontmostPID()
            let gemPID = hooks.geminiPID()
            if let initialPID, let curPID, curPID != initialPID {
                focusStolen = true
                return false
            }
            if hooks.isGeminiFrontmost() && (initialPID == nil || initialPID != gemPID) {
                focusStolen = true
                return false
            }
            return true
        }

        func runStep(
            _ name: String,
            _ body: () async throws -> (extraOK: Bool, detail: String)
        ) async {
            do {
                let res = try await body()
                let stepOK = res.extraOK && probeFocusIntact()
                steps.append(LiveSmokeStepResult(name: name, ok: stepOK, detail: res.detail))
            } catch {
                _ = probeFocusIntact()
                steps.append(
                    LiveSmokeStepResult(name: name, ok: false, detail: error.localizedDescription))
            }
        }

        await runStep("clipboard_image_paste_and_restore") {
            let s1 = try await hooks.step1PasteAndRestore()
            clipboardRestored = s1.restored
            return (s1.restored, s1.detail)
        }
        if steps.allSatisfy(\.ok) {
            await runStep("image_tool_and_aspect_ratio_16x9") {
                (true, try await hooks.step2ImageToolAndAspectRatio())
            }
        }
        await runStep("blank_draft_cleanup_and_sidebar_scan") {
            (true, try await hooks.step3BlankDraftAndSidebarScan())
        }
        await runStep("virtual_stage_and_session_health") {
            let s4 = try await hooks.step4StageAndSessionHealth()
            stageSnap = s4.snapshot
            return (true, s4.detail)
        }

        let finalPID = hooks.frontmostPID()
        _ = probeFocusIntact()
        let postSession = await hooks.sessionState()
        if focusStolen {
            notes.append("Focus steal detected during live-smoke.")
        }
        let allOK =
            steps.count == 4
            && steps.allSatisfy(\.ok)
            && !focusStolen
            && clipboardRestored
            && postSession == .active
        return LiveSmokeReport(
            ok: allOK,
            skipped: false,
            exitCode: allOK ? 0 : 1,
            sessionState: postSession,
            initialFrontmostPID: initialPID,
            finalFrontmostPID: finalPID,
            focusStolen: focusStolen,
            clipboardRestored: clipboardRestored,
            sendClicked: false,
            steps: steps,
            stageStatus: stageSnap,
            notes: notes)
    }

    private func resetBlankAskDraftForLiveSmoke(
        in window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        _ = try? await ensureSidebarExpandedIfNeeded(in: window)
        try await triggerNewChatAction(in: window, appEl: appEl, pid: pid)
        _ = try? await Self.awaitCondition(
            timeout: 0.8, pollNanoseconds: 60_000_000, evaluateFirst: true
        ) { () -> Bool? in
            let pane = self.ax.findRightPaneElement(in: window) ?? window
            return !self.hasActiveMessageRows(in: pane, window: window) ? true : nil
        }
        await clearActiveImageGenToolIfPresent(in: window)
        await removeComposerAttachmentsIfPresent(in: window)
        let pane = ax.findRightPaneElement(in: window) ?? window
        if let comp = findComposerLiveElement(in: pane) ?? findComposerLiveElement(in: window) {
            _ = ax.setFocused(comp)
            _ = try? ax.setValue("", on: comp)
        }
    }

    public static func resolveCLILiveSmokePayload(
        rpcOutcome: ToolCallOutcome,
        customStateDir: URL? = nil,
        runLocalFallback: ((GeminiDriver) async -> LiveSmokeReport)? = nil
    ) async -> JSONValue {
        let rpcCode = rpcOutcome.payload["error_code"]?.stringValue ?? ""
        if rpcCode == "daemon_timeout" {
            let detail = rpcOutcome.payload["error"]?.stringValue ?? "Timed out waiting for gdd daemon."
            return LiveSmokeReport(
                ok: false, exitCode: 1,
                notes: ["daemon_timeout_live_smoke_aborted: \(detail)"]
            ).toJSON(version: Tools.version, executionMode: "daemon")
        }
        if rpcCode != "daemon_unavailable" {
            if rpcOutcome.payload["live_smoke"]?.boolValue == true { return rpcOutcome.payload }
            let detail =
                rpcOutcome.payload["error"]?.stringValue
                ?? "Online gdd daemon does not support live_smoke; restart daemon to upgrade."
            return LiveSmokeReport(
                ok: false, exitCode: LiveSmokeReport.skippedExitCode,
                notes: ["daemon_live_smoke_unsupported: \(detail)"]
            ).toJSON(version: Tools.version, executionMode: "daemon")
        }
        let stagePrefsStore = StageUserPrefsStore(stateDir: customStateDir)
        let stagePrefs = stagePrefsStore.loadPrefs()
        let localStageMgr: VirtualStageManager? =
            stagePrefs.backend != .none
            ? VirtualStageManager(
                prefsStore: StageWindowPrefsStore(stateDir: customStateDir),
                stagePrefsStore: stagePrefsStore)
            : nil
        let localDriver = GeminiDriver(stageController: localStageMgr, stagePrefsStore: stagePrefsStore)
        let localReport: LiveSmokeReport
        if let runLocalFallback {
            localReport = await runLocalFallback(localDriver)
        } else if let exec = try? ToolExecutor(driver: localDriver, profileStateDir: customStateDir) {
            localReport = await exec.pipeline.runDoctorLiveSmoke()
        } else {
            localReport = await localDriver.runLiveSmoke()
        }
        if let localStageMgr {
            _ = await localStageMgr.shutdown(reason: "live_smoke_local_cleanup")
        }
        return localReport.toJSON(version: Tools.version, executionMode: "local_fallback")
    }

    public func runLiveSmoke() async -> LiveSmokeReport {
        let preSession = await sessionInteractiveState()
        if let gated = LiveSmokeReport.evaluatePreflightGate(
            runningRuns: 0, queuedRuns: 0, needsApprovalRuns: 0, busySlots: 0,
            isGeminiFrontmost: windowPositioner.isGeminiFrontmost(), sessionState: preSession)
        {
            return gated
        }
        guard ax.isAXTrusted() else {
            return LiveSmokeReport(
                ok: false, exitCode: 1, sessionState: preSession,
                notes: ["Accessibility trust is missing for live-smoke."])
        }
        return await withAutomationCriticalSection {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            defer {
                FocusGuard.restoreIfStolen(
                    focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
            }
            let pid: pid_t
            let window: AXUIElement
            do {
                pid = try await ax.ensureRunningInBackground()
                window = try await ax.findMainWindow(appEl: ax.appElement(for: pid), maxAttempts: 2)
                await state.setCachedWindow(AXElementHandle(window), pid: pid)
                if !windowPositioner.isGeminiFrontmost() { await parkWindowOnStageIfEnabled() }
            } catch {
                return LiveSmokeReport(
                    ok: false, exitCode: 1, sessionState: await sessionInteractiveState(),
                    notes: ["Failed to prepare Gemini.app window: \(error.localizedDescription)"])
            }
            let winHandle = AXElementHandle(window)
            let appHandle = AXElementHandle(ax.appElement(for: pid))
            let resetDraft: @Sendable () async throws -> Void = {
                try await self.resetBlankAskDraftForLiveSmoke(
                    in: winHandle.element, appEl: appHandle.element, pid: pid)
            }
            let hooks = LiveSmokeExecutionHooks(
                sessionState: { await self.sessionInteractiveState() },
                isGeminiFrontmost: { self.windowPositioner.isGeminiFrontmost() },
                frontmostPID: { FocusGuard.liveFrontmostApp()?.processIdentifier },
                geminiPID: { self.ax.runningApp()?.processIdentifier },
                step1PasteAndRestore: {
                    try await resetDraft()
                    let tmpURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("gdd-smoke-\(UUID().uuidString.lowercased()).png")
                    defer { try? FileManager.default.removeItem(at: tmpURL) }
                    let pngData = try ImageTranscoder.makeSmokeTestPNGData(width: 64, height: 64)
                    try GDDPaths.atomicWritePrivate(
                        pngData, to: tmpURL, preserveExistingParentPermissions: true)
                    let beforeAtt = await self.countComposerAttachments(in: winHandle.element)
                    let pasted = try await self.pasteReferenceImageWithOutcome(
                        atPath: tmpURL.path, in: winHandle.element, appEl: appHandle.element, pid: pid)
                    defer { ImageTranscoder.cleanupStagedReferenceFiles(pasted.stagedURLs) }
                    let afterAtt = await self.countComposerAttachments(in: winHandle.element)
                    try? await resetDraft()
                    guard afterAtt >= beforeAtt + 1 else {
                        throw DriverError.submissionFailed(
                            "Expected attachment count >= \(beforeAtt + 1), got \(afterAtt).")
                    }
                    return (
                        pasted.clipboardRestored,
                        "64x64 PNG mounted (\(beforeAtt)->\(afterAtt)), "
                            + "clipboard_restored=\(pasted.clipboardRestored)"
                    )
                },
                step2ImageToolAndAspectRatio: {
                    try await self.configureImageGenerationIfNeeded(
                        ImageGenerationOptions(aspectRatio: "16:9"), promptText: "gdd-live-smoke",
                        expectedConversationId: nil, in: winHandle.element,
                        appEl: appHandle.element, pid: pid)
                    let openMenus = self.ax.findOpenPopupMenus(
                        appEl: appHandle.element, window: winHandle.element, anchor: nil)
                    if !openMenus.isEmpty {
                        _ = self.ax.cancelOpenMenus(
                            appEl: appHandle.element, window: winHandle.element, anchor: nil)
                        let lingering = self.ax.findOpenPopupMenus(
                            appEl: appHandle.element, window: winHandle.element, anchor: nil)
                        guard lingering.isEmpty else {
                            throw DriverError.submissionFailed(
                                "Popup menu remained open after 16:9 aspect ratio selection.")
                        }
                    }
                    await self.clearActiveImageGenToolIfPresent(in: winHandle.element)
                    return "Generate image enabled, 16:9 verified, 0 leftover open menus"
                },
                step3BlankDraftAndSidebarScan: {
                    try await resetDraft()
                    let remAtt = await self.countComposerAttachments(in: winHandle.element)
                    let hasDraft = self.hasUnsentUserComposerDraft(in: winHandle.element)
                    guard remAtt == 0 && !hasDraft else {
                        throw DriverError.submissionFailed(
                            "Blank draft cleanup incomplete (attachments=\(remAtt), draft=\(hasDraft)).")
                    }
                    let rows = self.readSidebarConversations(
                        in: winHandle.element, rowLimit: Self.sidebarOutlineRowLimit)
                    let readyCount = rows.filter { $0.ready || $0.needsAttention }.count
                    return "Blank draft clean; scanned \(rows.count) sidebar row(s) "
                        + "(ready=\(readyCount))"
                },
                step4StageAndSessionHealth: {
                    await self.parkWindowOnStageIfEnabled()
                    let liveSession = await self.sessionInteractiveState()
                    let persistedPrefs =
                        self.stagePrefsStore?.loadPrefs() ?? StageUserPrefs(updatedAtMs: 0)
                    return try await Self.validateLiveSmokeStageHealth(
                        stageController: self.stageController,
                        persistedPrefs: persistedPrefs,
                        liveSession: liveSession)
                }
            )
            return await Self.executeLiveSmokeSteps(hooks: hooks)
        }
    }

    internal static func validateLiveSmokeStageHealth(
        stageController: (any StageControlling)?,
        persistedPrefs: StageUserPrefs,
        liveSession: SessionInteractiveState
    ) async throws -> (snapshot: StageStatusSnapshot?, detail: String) {
        guard liveSession == .active else {
            throw DriverError.unavailable(
                "Session became '\(liveSession.rawValue)' during live-smoke.")
        }
        if stageController == nil && persistedPrefs.backend != .none {
            throw DriverError.unavailable(
                "daemon_unavailable_stage_unverified: stageController is nil while "
                    + "stage backend is '\(persistedPrefs.backend.rawValue)'.")
        }
        let snap = await stageController?.statusSnapshot(daemonRunning: true)
        if let snap {
            if let deg = snap.degradedReason, deg != "manual_stage_off" {
                throw DriverError.unavailable(
                    "Virtual stage reported degradedReason='\(deg)'.")
            }
            if snap.virtualDisplayAvailable,
                snap.stagePrefs?.backend != StageBackendPreference.none,
                !snap.isHeadless, snap.recallHoldReason == nil,
                !(snap.activeMode == .virtualStage && snap.isGeminiParked)
            {
                throw DriverError.unavailable(
                    "Expected parked virtual_stage, got mode=\(snap.activeMode.rawValue) "
                        + "parked=\(snap.isGeminiParked).")
            }
        }
        let modeDesc = snap?.activeMode.rawValue ?? "standalone"
        let parkedDesc = snap?.isGeminiParked ?? false
        return (
            snap,
            "session=\(liveSession.rawValue), stage_mode=\(modeDesc), parked=\(parkedDesc)"
        )
    }
}
