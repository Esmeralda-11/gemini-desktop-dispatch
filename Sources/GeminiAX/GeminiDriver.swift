@preconcurrency import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import GDDCore

/// Single-engine macOS `AXUIElement` driver for `/Applications/Gemini.app`.
public struct GeminiDriver: GeminiDriving {
    public static let driverVersion = "5.0.0"
    public static let sidebarOutlineRowLimit: Int = 50
    internal static let capabilityCacheTTL: TimeInterval = 600.0
    internal static let attachedFolderCacheTTL: TimeInterval = 45.0
    internal static let transientReadBackoffNanoseconds: [UInt64] = [150_000_000, 300_000_000, 500_000_000]
    public static let foregroundActiveHIDIdleThresholdSeconds: Double = 20.0
    internal static let folderMenuPollIntervalsNanoseconds: [UInt64] = [
        20_000_000, 20_000_000, 25_000_000, 30_000_000, 40_000_000,
        50_000_000, 80_000_000, 100_000_000, 150_000_000, 200_000_000,
    ]
    internal static let turnSignalNotifications: [String] = [
        kAXUIElementDestroyedNotification, kAXLayoutChangedNotification,
        kAXValueChangedNotification, kAXTitleChangedNotification,
    ]

    internal struct CachedCapabilities: Sendable, Equatable {
        var pid: pid_t
        var models: [String]
        var levelsByModel: [String: [String]]
        var fetchedAt: Date
    }

    internal typealias CapabilityProbe = @Sendable (_ pid: pid_t) async -> (models: [String], levelsByModel: [String: [String]])?
    internal typealias StageDirectiveHook = @Sendable (_ directive: StageDirective) async -> StageOutcome?

    public enum TemporaryConversationTrackingState: Sendable, Equatable {
        case unknownAfterRestart
        case active(String)
        case exitedToPersistent
    }

    private actor DriverState {
        struct Meta {
            var startedAt: Date
            var promptPrefix: String?
            var lastFolder: String?
            var submittedPID: pid_t?
            var beforeSidebarIDs: Set<String>
        }
        private struct CachedAttachedFolder: Sendable { let path: String; let updatedAt: Date }

        private static let maxMetadataEntries = 256
        private var metadata: [String: Meta] = [:]
        private var insertionOrder: [String] = []
        private var cachedWindowEntry: (pid: pid_t, handle: AXElementHandle)?
        private var cachedCapabilities: CachedCapabilities?
        private var lastAttachedFolderByPID: [pid_t: CachedAttachedFolder] = [:]
        private var temporaryTrackingState: TemporaryConversationTrackingState = .unknownAfterRestart

        func recordSubmission(
            conversationId: String, isTemporary: Bool = false, promptPrefix: String?,
            folder: String? = nil, pid: pid_t? = nil, beforeSidebarIDs: Set<String> = []
        ) {
            if metadata[conversationId] == nil { insertionOrder.append(conversationId) }
            metadata[conversationId] = Meta(
                startedAt: Date(), promptPrefix: promptPrefix, lastFolder: folder,
                submittedPID: pid, beforeSidebarIDs: beforeSidebarIDs
            )
            temporaryTrackingState = isTemporary ? .active(conversationId) : .exitedToPersistent
            while insertionOrder.count > Self.maxMetadataEntries {
                metadata.removeValue(forKey: insertionOrder.removeFirst())
            }
        }

        func notePersistentConversationActive() {
            temporaryTrackingState = .exitedToPersistent
        }

        func currentTemporaryTrackingState() -> TemporaryConversationTrackingState {
            temporaryTrackingState
        }

        func migrateConversationId(from oldId: String, to newId: String) {
            temporaryTrackingState = .exitedToPersistent
            guard oldId != newId, let existing = metadata.removeValue(forKey: oldId) else { return }
            if let idx = insertionOrder.firstIndex(of: oldId) { insertionOrder[idx] = newId }
            else if metadata[newId] == nil { insertionOrder.append(newId) }
            metadata[newId] = existing
        }

        func meta(for conversationId: String) -> Meta? { metadata[conversationId] }
        func registeredConfirmedConversationIds(excluding convId: String) -> Set<String> {
            Set(metadata.keys.filter { !$0.isEmpty && !$0.hasPrefix("pending-") && !$0.hasPrefix("ephemeral-") && $0 != convId })
        }
        func cachedWindow(for pid: pid_t) -> AXElementHandle? { cachedWindowEntry?.pid == pid ? cachedWindowEntry?.handle : nil }
        func setCachedWindow(_ handle: AXElementHandle?, pid: pid_t) { cachedWindowEntry = handle.map { (pid, $0) } }
        func clearCachedRefs() { cachedWindowEntry = nil }

        func lastAttachedFolder(for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.attachedFolderCacheTTL) -> String? {
            guard pid > 0 else { return nil }
            if lastAttachedFolderByPID.keys.contains(where: { $0 != pid }) {
                let current = lastAttachedFolderByPID[pid]
                lastAttachedFolderByPID.removeAll(keepingCapacity: true)
                if let current { lastAttachedFolderByPID[pid] = current }
            }
            guard let entry = lastAttachedFolderByPID[pid] else { return nil }
            let age = now.timeIntervalSince(entry.updatedAt)
            if age < 0 || age >= ttl { lastAttachedFolderByPID.removeValue(forKey: pid); return nil }
            return entry.path
        }

        func setLastAttachedFolder(_ folderPath: String?, for pid: pid_t, now: Date = Date()) {
            guard pid > 0 else { return }
            lastAttachedFolderByPID.removeAll(keepingCapacity: true)
            if let folderPath, !folderPath.isEmpty {
                lastAttachedFolderByPID[pid] = CachedAttachedFolder(path: folderPath, updatedAt: now)
            }
        }

        func capabilities(for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL) -> CachedCapabilities? {
            guard let cached = cachedCapabilities else { return nil }
            let age = now.timeIntervalSince(cached.fetchedAt)
            if cached.pid != pid || age < 0 || age >= ttl { cachedCapabilities = nil; return nil }
            return cached
        }
        func storeCapabilities(_ capabilities: CachedCapabilities) { cachedCapabilities = capabilities }
        func clearCapabilities() { cachedCapabilities = nil }
    }

    private static let supportedModels: [String] = ["auto", "hydrogen", "neon", "carbon"]
    private static let supportedLevelsByModel: [String: [String]] = [
        "auto": [], "hydrogen": ["low", "medium", "high"],
        "neon": ["low", "medium", "high"], "carbon": ["low", "medium", "high"],
    ]
    private static let trackedHIDEventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp,
        .otherMouseDragged, .mouseMoved, .scrollWheel,
    ]

    internal static func liveHIDIdleSeconds() -> Double {
        var shortest = Double.greatestFiniteMagnitude
        for eventType in trackedHIDEventTypes {
            let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: eventType)
            if age.isFinite && age >= 0.0 && age < shortest { shortest = age }
        }
        return shortest
    }

    private let ax: AXClient
    private let state = DriverState()
    private let folderProvider: @Sendable () -> [AuthorizedFolderEntry]
    private let capabilityProbeOverride: CapabilityProbe?
    private let displayController: any SystemDisplayControlling
    private let windowPositioner: any GeminiWindowPositioning
    private let stageController: (any StageControlling)?
    private let stageDirectiveOverride: StageDirectiveHook?
    private let environmentProvider: @Sendable () -> [String: String]
    private let runningPIDOverride: (@Sendable () -> pid_t?)?
    private let passiveAttachedChipProbeOverride: (@Sendable () -> String?)?
    private let stageMoveVerifyDelayNanoseconds: UInt64
    private let automationState: StageAutomationState
    private let hidIdleSecondsProvider: (@Sendable () -> Double)?
    private let composerHasDraftOverride: (@Sendable () -> Bool)?
    private let visibleAreaRatioOverride: (@Sendable () -> Double?)?

    public init(
        ax: AXClient = AXClient(),
        folderProvider: @escaping @Sendable () -> [AuthorizedFolderEntry] = { BookmarkReader.readAuthorizedFolders() },
        stageController: (any StageControlling)? = nil,
        automationState: StageAutomationState = .shared
    ) {
        self.init(
            ax: ax, folderProvider: folderProvider, capabilityProbeOverride: nil,
            displayController: nil, windowPositioner: nil, stageController: stageController,
            stageDirectiveOverride: nil, environmentProvider: { ProcessInfo.processInfo.environment },
            runningPIDOverride: nil, passiveAttachedChipProbeOverride: nil,
            stageMoveVerifyDelayNanoseconds: 30_000_000, automationState: automationState,
            hidIdleSecondsProvider: nil, composerHasDraftOverride: nil, visibleAreaRatioOverride: nil
        )
    }

    internal init(
        ax: AXClient = AXClient(),
        folderProvider: @escaping @Sendable () -> [AuthorizedFolderEntry] = { BookmarkReader.readAuthorizedFolders() },
        capabilityProbeOverride: CapabilityProbe? = nil,
        displayController: (any SystemDisplayControlling)? = nil,
        windowPositioner: (any GeminiWindowPositioning)? = nil,
        stageController: (any StageControlling)? = nil,
        stageDirectiveOverride: StageDirectiveHook? = nil,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        runningPIDOverride: (@Sendable () -> pid_t?)? = nil,
        passiveAttachedChipProbeOverride: (@Sendable () -> String?)? = nil,
        stageMoveVerifyDelayNanoseconds: UInt64 = 30_000_000,
        automationState: StageAutomationState = .shared,
        hidIdleSecondsProvider: (@Sendable () -> Double)? = nil,
        composerHasDraftOverride: (@Sendable () -> Bool)? = nil,
        visibleAreaRatioOverride: (@Sendable () -> Double?)? = nil
    ) {
        self.ax = ax
        self.folderProvider = folderProvider
        self.capabilityProbeOverride = capabilityProbeOverride
        self.displayController = displayController ?? LiveSystemDisplayController()
        self.windowPositioner = windowPositioner ?? LiveGeminiWindowPositioner(ax: ax)
        self.stageController = stageController
        self.stageDirectiveOverride = stageDirectiveOverride
        self.environmentProvider = environmentProvider
        self.runningPIDOverride = runningPIDOverride
        self.passiveAttachedChipProbeOverride = passiveAttachedChipProbeOverride
        self.stageMoveVerifyDelayNanoseconds = stageMoveVerifyDelayNanoseconds
        self.automationState = automationState
        self.hidIdleSecondsProvider = hidIdleSecondsProvider
        self.composerHasDraftOverride = composerHasDraftOverride
        self.visibleAreaRatioOverride = visibleAreaRatioOverride
    }

    public static func effectiveTargetLevel(mode: GeminiMode, model: String, requestedLevel: String?) -> (level: String?, note: String?) {
        let trimmedRaw = requestedLevel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyRaw = (trimmedRaw?.isEmpty == false) ? trimmedRaw : nil
        if mode == .task {
            if let raw = nonEmptyRaw {
                let lvl = Presets.normalizeLevel(raw) ?? GeminiSelectors.normalizeLocalizedLevel(raw) ?? raw
                return (nil, "Task mode selects model only; thinking level '\(lvl)' skipped")
            }
            return (nil, nil)
        }
        let canonicalModel = Presets.normalizeModel(model) ?? model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if canonicalModel == "auto" { return (nil, nil) }
        return (nonEmptyRaw.flatMap { Presets.normalizeLevel($0) ?? GeminiSelectors.normalizeLocalizedLevel($0) }, nil)
    }

    internal func resolveModelCapabilities(
        for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL,
        probe: @Sendable () async -> (models: [String], levelsByModel: [String: [String]])?
    ) async -> (models: [String], levelsByModel: [String: [String]], fromCache: Bool) {
        if let cached = await state.capabilities(for: pid, now: now, ttl: ttl) {
            return (cached.models, cached.levelsByModel, true)
        }
        if let probed = await probe(), !probed.models.isEmpty {
            let entry = CachedCapabilities(pid: pid, models: probed.models, levelsByModel: probed.levelsByModel, fetchedAt: now)
            await state.storeCapabilities(entry)
            return (entry.models, entry.levelsByModel, false)
        }
        return (Self.supportedModels, Self.supportedLevelsByModel, false)
    }

    internal func cachedCapabilities(for pid: pid_t, now: Date = Date(), ttl: TimeInterval = GeminiDriver.capabilityCacheTTL) async -> CachedCapabilities? {
        await state.capabilities(for: pid, now: now, ttl: ttl)
    }
    internal func clearCachedCapabilities() async { await state.clearCapabilities() }

    // MARK: - GeminiDriving: Doctor & Submit

    public func doctor(includeModels: Bool, includeFolders: Bool = false) async -> DoctorReport {
        let installed = ax.isAppInstalled(), running = ax.runningApp(), trusted = ax.isAXTrusted()
        var notes: [String] = []
        if !installed { notes.append("Gemini.app not found in /Applications or ~/Applications.") }
        if !trusted { notes.append("Accessibility permission is not granted for the current host process.") }
        if installed && running == nil { notes.append("Gemini.app is not currently running (will launch in background on demand).") }

        var windowHandle: AXElementHandle? = nil
        if let running, trusted {
            await rescueWindowIfOffscreen()
            let pid = running.processIdentifier, appEl = ax.appElement(for: pid)
            do {
                let win = try await ax.findMainWindow(appEl: appEl)
                windowHandle = AXElementHandle(win)
                await state.setCachedWindow(windowHandle, pid: pid)
                let rightPane = ax.findRightPaneElement(in: win) ?? win
                if let msBtn = ax.findFirstElement(in: rightPane, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.identifier == "tab_stop_model_selector" }) {
                    let parsed = GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn))
                    if let m = parsed.model { notes.append("Current Gemini.app selection: \(m)\(parsed.level.map { " (\($0))" } ?? "").") }
                }
            } catch {
                notes.append("Gemini.app running but main window not yet accessible: \(error.localizedDescription)")
            }
        }

        let models: [String], levels: [String: [String]]
        if includeModels {
            let probeOverride = capabilityProbeOverride
            if let running, trusted {
                let pid = running.processIdentifier, capturedWindow = windowHandle
                let resolved = await resolveModelCapabilities(for: pid) {
                    if let probeOverride { return await probeOverride(pid) }
                    return nil
                }
                if !resolved.fromCache, probeOverride == nil, let passive = capturedWindow.flatMap({ self.probePassiveModelCapabilities(windowHandle: $0) }) {
                    (models, levels) = (passive.models, passive.levelsByModel)
                } else {
                    (models, levels) = (resolved.models, resolved.levelsByModel)
                }
            } else if let probeOverride, let overridden = await probeOverride(running?.processIdentifier ?? 0), !overridden.models.isEmpty {
                (models, levels) = (overridden.models, overridden.levelsByModel)
            } else {
                (models, levels) = (Self.supportedModels, Self.supportedLevelsByModel)
            }
        } else {
            (models, levels) = ([], [:])
        }

        return DoctorReport(
            ok: installed && trusted, version: Self.driverVersion, appInstalled: installed,
            appRunning: running != nil, axTrusted: trusted, focusPreserved: true,
            availableModels: models, availableLevelsByModel: levels,
            authorizedFolders: includeFolders ? folderProvider() : [], notes: notes
        )
    }

    private func probePassiveModelCapabilities(windowHandle: AXElementHandle) -> (models: [String], levelsByModel: [String: [String]])? {
        let splitGroup = ax.findSplitGroupElement(in: windowHandle.element) ?? windowHandle.element
        guard let msBtn = findModelSelectorLiveButton(in: splitGroup) else { return nil }
        let parsed = GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn))
        if let activeModel = parsed.model, !Self.supportedModels.contains(activeModel) {
            var mergedModels = Self.supportedModels; mergedModels.append(activeModel)
            var mergedLevels = Self.supportedLevelsByModel
            mergedLevels[activeModel] = (activeModel == "auto") ? [] : ["low", "medium", "high"]
            return (mergedModels, mergedLevels)
        }
        return nil
    }

    public func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        if req.approvalButton == nil && req.conversation == nil && req.mode == .task,
           let rawFolder = req.folder?.trimmingCharacters(in: .whitespacesAndNewlines), !rawFolder.isEmpty {
            _ = try BookmarkReader.validateAuthorizedFolder(rawFolder, authorizedFolders: folderProvider())
        }
        guard ax.isAXTrusted() else {
            throw DriverError.unavailable("Accessibility trust is missing. Grant Accessibility permission to Antigravity/terminal in System Settings.")
        }
        let opLabel = req.approvalButton != nil ? "submit_approval" : (req.conversation != nil ? "submit_followup" : "submit_\(req.mode.rawValue)")

        return try await withAutomationCriticalSection(op: opLabel) {
            let focusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
            do {
                let pid = try await ax.ensureRunningInBackground()
                let appEl = ax.appElement(for: pid)
                let window: AXUIElement
                do {
                    window = try await ax.findMainWindow(appEl: appEl)
                } catch let err as DriverError where err.isRecoverableTransient {
                    await rescueWindowIfOffscreen()
                    window = try await ax.findMainWindow(appEl: appEl, maxAttempts: 2)
                }
                await state.setCachedWindow(AXElementHandle(window), pid: pid)
                if req.approvalButton == nil && !windowPositioner.isGeminiFrontmost() {
                    await parkWindowOnStageIfEnabled()
                }

                let runSubmission: (AXUIElement) async throws -> SubmitResult = { activeWindow in
                    if let approvalBtnLabel = req.approvalButton {
                        return try await self.submitApproval(approvalBtnLabel, req: req, pid: pid, appEl: appEl, window: activeWindow)
                    } else if let existingConv = req.conversation {
                        return try await self.submitFollowUp(existingConv, req: req, pid: pid, appEl: appEl, window: activeWindow)
                    } else {
                        return try await self.submitNewChat(req: req, pid: pid, appEl: appEl, window: activeWindow, focusSnap: focusSnap)
                    }
                }

                let result: SubmitResult
                do {
                    result = try await runSubmission(window)
                } catch let err as DriverError {
                    if Self.shouldLazyUnhideRetryOnHiddenSubmitError(err, isHidden: FocusGuard.isAppHidden(ax.runningApp())) {
                        try await unhidePreservingFocusIfNeeded(appEl: appEl, focusSnap: focusSnap)
                        await rescueWindowIfOffscreen()
                        let refreshedWindow = (try? await ax.findMainWindow(appEl: appEl, maxAttempts: 2)) ?? window
                        await state.setCachedWindow(AXElementHandle(refreshedWindow), pid: pid)
                        result = try await runSubmission(refreshedWindow)
                    } else if case .transientWindowLost = err {
                        await rescueWindowIfOffscreen()
                        let refreshedWindow = (try? await ax.findMainWindow(appEl: appEl, maxAttempts: 2)) ?? window
                        await state.setCachedWindow(AXElementHandle(refreshedWindow), pid: pid)
                        result = try await runSubmission(refreshedWindow)
                    } else {
                        throw err
                    }
                }
                await FocusGuard.restoreIfStolenAsync(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
                return result
            } catch {
                await FocusGuard.restoreIfStolenAsync(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: true)
                throw error
            }
        }
    }

    internal func withAutomationCriticalSection<T>(op: String, _ body: () async throws -> T) async rethrows -> T {
        _ = op
        return try await automationState.withAutomation(body)
    }

    internal static func shouldLazyUnhideRetryOnHiddenSubmitError(_ error: DriverError, isHidden: Bool) -> Bool {
        guard isHidden else { return false }
        switch error {
        case .conversationNotFound, .unavailable, .transientWindowLost: return true
        case .submissionFailed, .unauthorizedFolder, .notImplemented, .emptyResponse: return false
        }
    }

    public func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await FocusGuard.withBatchScope(geminiApp: ax.runningApp()) { try await body() }
    }

    // MARK: - Slot Folder Affinity, Stage Directives & Foreground / Unread-Dot Primitives

    internal static func resolveUnambiguousAuthorizedPath(forAttachedChipName chipName: String?, authorizedFolders: [AuthorizedFolderEntry]) -> String? {
        guard let trimmed = chipName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let matches = authorizedFolders.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        return matches.count == 1 ? BookmarkReader.normalizePath(matches[0].path) : nil
    }

    internal func recordAttachedFolderForTesting(_ folderPath: String?, pid: pid_t) async {
        await state.setLastAttachedFolder(folderPath, for: pid)
    }

    internal func cachedAttachedFolder(for pid: pid_t) async -> String? {
        await state.lastAttachedFolder(for: pid)
    }

    public func currentAttachedFolderHint() async -> String? {
        let pid = runningPIDOverride != nil ? runningPIDOverride!() : ax.runningApp()?.processIdentifier
        guard let pid, pid > 0 else { return nil }
        if let cached = await state.lastAttachedFolder(for: pid) { return cached }
        if let passiveProbe = passiveAttachedChipProbeOverride {
            if let resolved = Self.resolveUnambiguousAuthorizedPath(forAttachedChipName: passiveProbe(), authorizedFolders: folderProvider()) {
                await state.setLastAttachedFolder(resolved, for: pid)
                return resolved
            }
            return nil
        }
        guard ax.isAXTrusted(), let running = ax.runningApp(), running.processIdentifier == pid, !FocusGuard.isAppHidden(running) else { return nil }
        guard let window = await resolveAccessibleWindow(pid: pid) else { return nil }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        guard let paneSnap = try? await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1),
              let resolved = Self.resolveUnambiguousAuthorizedPath(forAttachedChipName: GeminiSelectors.detectAttachedFolderName(in: paneSnap), authorizedFolders: folderProvider()) else {
            return nil
        }
        await state.setLastAttachedFolder(resolved, for: pid)
        return resolved
    }

    private func resolveAccessibleWindow(pid: pid_t) async -> AXUIElement? {
        if let cachedWin = await state.cachedWindow(for: pid), ax.isWindowElementAlive(cachedWin.element) {
            return cachedWin.element
        }
        let appEl = ax.appElement(for: pid)
        guard let found = try? await ax.findMainWindow(appEl: appEl, maxAttempts: 1) else { return nil }
        await state.setCachedWindow(AXElementHandle(found), pid: pid)
        return found
    }

    private func dispatchStageDirective(_ directive: StageDirective) async -> StageOutcome? {
        if let stageController { return await stageController.handle(directive) }
        if let stageDirectiveOverride { return await stageDirectiveOverride(directive) }
        return nil
    }

    public func isGeminiWindowFrontmost() async -> Bool {
        windowPositioner.isGeminiFrontmost()
    }

    public func hasRecallHold() async -> Bool {
        (await dispatchStageDirective(.status))?.status?.recallHoldReason != nil
    }

    public func hasActiveTemporaryConversation() async -> Bool {
        if case .active = await state.currentTemporaryTrackingState() { return true }
        guard ax.isAXTrusted(),
              let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
              let window = await resolveAccessibleWindow(pid: running.processIdentifier) else { return false }
        return (try? await detectTempChatActive(in: window)) ?? false
    }

    private func canPerformBackgroundSidebarCleanupLocked(in window: AXUIElement) async -> Bool {
        guard !windowPositioner.isGeminiFrontmost() else { return false }
        if (await dispatchStageDirective(.status))?.status?.recallHoldReason != nil { return false }
        if case .active = await state.currentTemporaryTrackingState() { return false }
        if (try? await detectTempChatActive(in: window)) == true { return false }
        return true
    }

    public func isUserActivelyUsingGeminiForeground() async -> Bool {
        guard windowPositioner.isGeminiFrontmost() else { return false }
        let idleSeconds = hidIdleSecondsProvider?() ?? Self.liveHIDIdleSeconds()
        if idleSeconds.isFinite && idleSeconds >= 0.0 && idleSeconds < Self.foregroundActiveHIDIdleThresholdSeconds {
            return true
        }
        if let composerHasDraftOverride { return composerHasDraftOverride() }
        return await probeLiveComposerHasDraft()
    }

    private func probeLiveComposerHasDraft() async -> Bool {
        guard windowPositioner is LiveGeminiWindowPositioner, ax.isAXTrusted(),
              let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
              let window = await resolveAccessibleWindow(pid: running.processIdentifier) else { return false }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        guard let composer = findComposerLiveElement(in: rightPane) ?? findComposerLiveElement(in: window) else { return false }
        return GeminiSelectors.hasUnsentComposerDraft(ax.readShallowNode(composer))
    }

    public func readSidebarConversationDescription(_ conversationId: String) async -> String? {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, ax.isAXTrusted(),
              let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
              let window = await resolveAccessibleWindow(pid: running.processIdentifier) else { return nil }
        let ident = "sidebar.conversation.\(clean)"
        if let btn = ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == ident }) {
            let node = ax.readShallowNode(btn)
            return node.description ?? node.title
        }
        guard !hasSidebarOutline(in: window), !windowPositioner.isGeminiFrontmost() else { return nil }
        return await withAutomationCriticalSection(op: "read_sidebar_desc_expand") {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            let pid = running.processIdentifier
            guard let liveWin = await resolveAccessibleWindow(pid: pid),
                  await canPerformBackgroundSidebarCleanupLocked(in: liveWin) else { return nil }
            _ = try? await ensureSidebarExpandedIfNeeded(in: liveWin, pid: pid)
            guard let btn = ax.findFirstElement(in: liveWin, maxDepth: 8, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == ident }) else {
                return nil
            }
            let node = ax.readShallowNode(btn)
            return node.description ?? node.title
        }
    }

    public func pressSidebarConversation(_ conversationId: String) async -> Bool {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, ax.isAXTrusted(),
              let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
              !windowPositioner.isGeminiFrontmost() else { return false }
        return await withAutomationCriticalSection(op: "clear_unread_press") {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            let pid = running.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid),
                  await canPerformBackgroundSidebarCleanupLocked(in: window) else { return false }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window, pid: pid)
            let ident = "sidebar.conversation.\(clean)"
            guard let btn = ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == ident }) else {
                return false
            }
            let err = ax.press(btn)
            let ok = (err == .success || err == .attributeUnsupported || err == .cannotComplete)
            if ok { await state.notePersistentConversationActive() }
            return ok
        }
    }

    internal static func selectSafeManagedBounceSibling(
        excluding targetConvId: String,
        allowedManagedConvIds: Set<String>,
        sidebarRows: [(id: String, descriptionOrTitle: String)]
    ) -> String? {
        guard !allowedManagedConvIds.isEmpty else { return nil }
        for row in sidebarRows {
            guard row.id != targetConvId, allowedManagedConvIds.contains(row.id) else { continue }
            if !UnreadSidebarInspector.hasUnreadReadySuffix(row.descriptionOrTitle) {
                return row.id
            }
        }
        return nil
    }

    public func pressBounceAwayForUnreadClear(excluding conversationId: String) async -> Bool {
        false
    }

    public func pressBounceAwayForUnreadClear(excluding conversationId: String, allowedManagedConvIds: Set<String>) async -> Bool {
        guard !allowedManagedConvIds.isEmpty, ax.isAXTrusted(),
              let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
              !windowPositioner.isGeminiFrontmost() else { return false }
        return await withAutomationCriticalSection(op: "clear_unread_bounce") {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            let pid = running.processIdentifier
            guard let window = await resolveAccessibleWindow(pid: pid),
                  await canPerformBackgroundSidebarCleanupLocked(in: window) else { return false }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window, pid: pid)
            let convs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            var candidateRows: [(id: String, descriptionOrTitle: String)] = []
            var buttonsById: [String: AXUIElement] = [:]
            for conv in convs where conv.id != conversationId && allowedManagedConvIds.contains(conv.id) {
                if let btn = ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == "sidebar.conversation.\(conv.id)" }) {
                    let shallow = ax.readShallowNode(btn)
                    buttonsById[conv.id] = btn
                    candidateRows.append((conv.id, shallow.description ?? shallow.title ?? conv.title))
                }
            }
            guard let chosenId = Self.selectSafeManagedBounceSibling(excluding: conversationId, allowedManagedConvIds: allowedManagedConvIds, sidebarRows: candidateRows),
                  let sibBtn = buttonsById[chosenId] else {
                return false
            }
            let err = ax.press(sibBtn)
            let ok = (err == .success || err == .attributeUnsupported || err == .cannotComplete)
            if ok { await state.notePersistentConversationActive() }
            return ok
        }
    }

    internal static func isDeleteMenuActionLabel(_ rawLabel: String?) -> Bool {
        let label = GeminiSelectors.stripShortcutSuffix(rawLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return label == "delete" || label == "delete chat" || label == "delete conversation" || label == "删除" || label == "删除对话"
    }

    internal static func isModalConfirmDeleteButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton", node.enabled != false else { return false }
        let label = GeminiSelectors.stripShortcutSuffix(node.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return label == "delete" || label == "delete chat" || label == "confirm" || label == "删除" || label == "删除对话" || label == "确认删除"
    }

    internal static func driveManagedDeleteModalConfirmation(
        pollCount: Int = 6,
        pollIntervalNanoseconds: UInt64 = 50_000_000,
        pollAndPressConfirmInModal: @Sendable () async -> (modalPresent: Bool, confirmed: Bool),
        dismissResidualModal: @Sendable () async -> Void
    ) async -> Bool {
        for _ in 0..<max(1, pollCount) {
            if pollIntervalNanoseconds > 0 { try? await Task.sleep(nanoseconds: pollIntervalNanoseconds) }
            if (await pollAndPressConfirmInModal()).confirmed { return true }
        }
        await dismissResidualModal()
        return false
    }

    public func deleteManagedConversation(_ conversationId: String) async -> Bool {
        let clean = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("pending-"), !clean.hasPrefix("ephemeral-"),
              ax.isAXTrusted(), let running = ax.runningApp(), !FocusGuard.isAppHidden(running),
              !windowPositioner.isGeminiFrontmost() else { return false }
        return await withAutomationCriticalSection(op: "delete_managed_conv") {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            let pid = running.processIdentifier, appEl = ax.appElement(for: pid)
            guard let window = await resolveAccessibleWindow(pid: pid),
                  await canPerformBackgroundSidebarCleanupLocked(in: window) else { return false }
            _ = try? await ensureSidebarExpandedIfNeeded(in: window, pid: pid)
            _ = await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: 30_000_000)
            let ident = "sidebar.conversation.\(clean)"
            guard let btn = ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == ident }) else {
                return false
            }
            let menuToken = ax.showMenuAsync(btn, timeout: 1.5)
            var deleteItem: AXUIElement?
            for _ in 0..<8 {
                try? await Task.sleep(nanoseconds: 35_000_000)
                let menus = ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn)
                if let hit = ax.findPopupMenuItems(in: menus, requirePathValue: false).first(where: { Self.isDeleteMenuActionLabel($0.node.primaryLabel) })?.element {
                    deleteItem = hit
                    break
                }
                if menuToken.isFinished && menus.isEmpty { break }
            }
            guard let deleteItem else {
                ax.dismissMenuSafely(appEl: appEl, window: window, anchor: btn, pid: pid, alwaysSendEscapeFallback: true)
                return false
            }
            ax.setMessagingTimeout(deleteItem, seconds: 1.0)
            guard ax.press(deleteItem) == .success else {
                ax.dismissMenuSafely(appEl: appEl, window: window, anchor: btn, pid: pid, alwaysSendEscapeFallback: true)
                return false
            }
            return await Self.driveManagedDeleteModalConfirmation(
                pollCount: 6,
                pollIntervalNanoseconds: 50_000_000,
                pollAndPressConfirmInModal: {
                    let modals = self.ax.findOpenModalContainers(appEl: appEl, window: window)
                    guard !modals.isEmpty else { return (false, false) }
                    for modal in modals {
                        if let confirmBtn = self.ax.findFirstElement(in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, matching: { Self.isModalConfirmDeleteButton($0) }) {
                            self.ax.setMessagingTimeout(confirmBtn, seconds: 1.0)
                            if self.ax.press(confirmBtn) == .success {
                                return (true, true)
                            }
                        }
                    }
                    return (true, false)
                },
                dismissResidualModal: {
                    for modal in self.ax.findOpenModalContainers(appEl: appEl, window: window) {
                        self.ax.setMessagingTimeout(modal, seconds: 0.8)
                        if self.ax.cancel(modal) != .success,
                           let cancelBtn = self.ax.findFirstElement(in: modal, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, matching: {
                               guard $0.role == "AXButton" else { return false }
                               let lbl = ($0.primaryLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                               return lbl == "cancel" || lbl == "取消"
                           }) {
                            _ = self.ax.press(cancelBtn)
                        }
                    }
                    self.ax.dismissMenuSafely(appEl: appEl, window: window, anchor: btn, pid: pid, alwaysSendEscapeFallback: true)
                }
            )
        }
    }

    public func releaseRecallHold(reason: String?) async {
        if let out = await dispatchStageDirective(.releaseHold(reason: reason)), let snap = out.status {
            FocusGuard.updateVirtualStageActiveCache(snap.daemonRunning && snap.activeMode == .virtualStage)
        } else {
            FocusGuard.updateVirtualStageActiveCache(false)
        }
    }

    private func computeMainDisplayVisibleAreaRatioIfApplicable(statusSnapshot: StageStatusSnapshot) -> Double? {
        let displays = displayController.onlineDisplays()
        guard let mainDisp = displays.first(where: \.isMain) ?? displays.first ?? statusSnapshot.mainDisplay,
              mainDisp.frame.width > 0, mainDisp.frame.height > 0 else { return nil }
        if let winFrame = windowPositioner.readGeminiWindowFrame() ?? statusSnapshot.geminiWindowFrame {
            guard mainDisp.frame.contains(winFrame.center) else { return nil }
        }
        if let override = visibleAreaRatioOverride?() { return override }
        let isHookedOrLive = (FocusGuard.testHooks != nil) || (runningPIDOverride != nil) || (windowPositioner is LiveGeminiWindowPositioner)
        guard isHookedOrLive,
              let pid = runningPIDOverride?() ?? FocusGuard.currentGeminiPIDFromHooks() ?? ax.runningApp()?.processIdentifier,
              pid > 0 else { return nil }
        let entries = FocusGuard.currentLayerZeroWindowEntries()
        return entries.isEmpty ? nil : FocusGuard.visibleAreaRatioOnMainDisplay(forPID: pid, in: entries, mainFrame: mainDisp.frame.cgRect)
    }

    public func parkWindowOnStageIfEnabled() async {
        if await isUserActivelyUsingGeminiForeground() { return }
        guard let snap = await dispatchStageDirective(.status)?.status, snap.daemonRunning else {
            FocusGuard.updateVirtualStageActiveCache(false)
            return
        }
        FocusGuard.updateVirtualStageActiveCache(snap.activeMode == .virtualStage)
        if snap.recallHoldReason != nil { return }
        let stageEligible = (snap.activeMode == .virtualStage) || (snap.virtualDisplayAvailable && snap.degradedReason == nil)
        let strategy = FocusGuard.backgroundWindowStrategy(environment: environmentProvider(), virtualStageActive: stageEligible)
        guard strategy == .virtualStage, !snap.isGeminiParked else { return }
        let visibleRatio = computeMainDisplayVisibleAreaRatioIfApplicable(statusSnapshot: snap)
        if let parkSnap = await dispatchStageDirective(.park(respectRecallHold: true, visibleAreaRatio: visibleRatio))?.status {
            FocusGuard.updateVirtualStageActiveCache(parkSnap.daemonRunning && parkSnap.activeMode == .virtualStage)
        }
    }

    public func recallWindowToMainDisplay(reason: String) async {
        if (reason == "needs_approval" || reason == "setup"), let running = ax.runningApp(), running.isHidden {
            _ = running.unhide()
        }
        if let out = await dispatchStageDirective(.recall(reason: reason)) {
            if let snap = out.status { FocusGuard.updateVirtualStageActiveCache(snap.daemonRunning && snap.activeMode == .virtualStage) }
            return
        }
        FocusGuard.updateVirtualStageActiveCache(false)
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0, winFrame.height > 0,
              let mainDisplay = displayController.onlineDisplays().first(where: \.isMain) ?? displayController.onlineDisplays().first,
              !StageTopologyPlanner.isWindowFullyContained(winFrame, within: mainDisplay.frame, inset: 0.0) else { return }
        let origin = StageTopologyPlanner.computeRecallWindowOrigin(mainFrame: mainDisplay.frame, windowSize: winFrame.size)
        _ = windowPositioner.setGeminiWindowOrigin(origin)
    }

    public func rescueWindowIfOffscreen() async {
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0, winFrame.height > 0 else { return }
        let onlineFrames = displayController.onlineDisplays().map(\.frame).filter { $0.width > 0 && $0.height > 0 }
        guard !onlineFrames.isEmpty, StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: onlineFrames) else { return }
        await recallWindowToMainDisplay(reason: "offscreen_rescue")
    }

    // MARK: - Read, Temporary Chat Anti-Cross-Talk Protection & Turn Signals

    internal static func validateTemporaryConversationView(
        requestedConvId: String,
        trackedState: TemporaryConversationTrackingState,
        isTempChatUIActive: Bool,
        selectedSidebarConvId: String?
    ) throws {
        switch trackedState {
        case .exitedToPersistent:
            throw DriverError.conversationNotFound(
                "Temporary conversation '\(requestedConvId)' was exited to a persistent conversation; refusing blind DOM read."
            )
        case .active(let tracked) where !tracked.isEmpty:
            if requestedConvId != "ephemeral-current" && tracked != requestedConvId {
                throw DriverError.conversationNotFound(
                    "Temporary conversation '\(requestedConvId)' was superseded by '\(tracked)'; refusing blind DOM read."
                )
            }
            if !isTempChatUIActive {
                throw DriverError.conversationNotFound(
                    "Temporary conversation '\(requestedConvId)' is no longer active in Gemini.app (view switched away); refusing blind DOM read."
                )
            }
        case .unknownAfterRestart, .active:
            if let selectedId = selectedSidebarConvId, !selectedId.isEmpty {
                throw DriverError.conversationNotFound(
                    "Temporary conversation '\(requestedConvId)' lost view focus to sidebar conversation '\(selectedId)'; refusing blind DOM read."
                )
            }
            if !isTempChatUIActive {
                throw DriverError.conversationNotFound(
                    "Temporary conversation '\(requestedConvId)' is no longer active in Gemini.app (view switched away); refusing blind DOM read."
                )
            }
        }
    }

    private func verifyTemporaryConversationViewIsActive(_ convId: String, in window: AXUIElement) async throws {
        let trackedState = await state.currentTemporaryTrackingState()
        let tempActive = (try? await detectTempChatActive(in: window)) ?? false
        let selectedSidebar = readSidebarConversations(in: window, rowLimit: Self.newChatSidebarRowLimit).first(where: \.selected)?.id
        try Self.validateTemporaryConversationView(
            requestedConvId: convId,
            trackedState: trackedState,
            isTempChatUIActive: tempActive,
            selectedSidebarConvId: selectedSidebar
        )
    }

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
                },
                operation: { try await readOnce(conv) }
            )
        }
    }

    public func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>) async throws -> ConversationRef? {
        guard !conv.isTemporary, conv.id.hasPrefix("pending-") else { return conv }
        guard ax.isAXTrusted(), let running = ax.runningApp() else { return nil }
        return await withAutomationCriticalSection(op: "resolve_pending_conv") {
            let focusSnap = FocusGuard.capture(geminiApp: running)
            defer { FocusGuard.restoreIfStolen(focusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false) }
            let pid = running.processIdentifier
            guard let window = try? await ax.findMainWindow(appEl: ax.appElement(for: pid), maxAttempts: 1) else { return nil }
            await state.setCachedWindow(AXElementHandle(window), pid: pid)
            _ = try? await ensureSidebarExpandedIfNeeded(in: window, pid: pid)

            let savedBefore = await state.meta(for: conv.id)?.beforeSidebarIDs ?? []
            let baselineIDs = savedBefore.union(knownExistingConversationIds)
            let currentConvs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
            guard let discovered = currentConvs.first(where: { $0.selected && !baselineIDs.contains($0.id) })
                ?? currentConvs.first(where: { !baselineIDs.contains($0.id) }) else { return nil }
            await state.migrateConversationId(from: conv.id, to: discovered.id)
            return ConversationRef(id: discovered.id, title: discovered.title, isTemporary: false)
        }
    }

    public func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        let boundedWait = max(0.01, maxWait)
        guard !Task.isCancelled else { return }
        guard ax.isAXTrusted(), let running = ax.runningApp() else {
            try? await Task.sleep(nanoseconds: UInt64(boundedWait * 1_000_000_000))
            return
        }
        let pid = running.processIdentifier
        guard let window = await resolveAccessibleWindow(pid: pid) else {
            try? await Task.sleep(nanoseconds: UInt64(boundedWait * 1_000_000_000))
            return
        }
        var targets: [AXUIElement] = []
        if let rightPane = ax.findRightPaneElement(in: window) {
            targets.append(rightPane)
            if let stopBtn = findStopLiveButton(in: rightPane) { targets.append(stopBtn) }
        }
        targets.append(window)

        let started = Date()
        let changed = await TurnObserver.waitForChange(pid: pid, elements: targets, notifications: Self.turnSignalNotifications, timeout: boundedWait)
        if changed || Task.isCancelled { return }
        let remaining = boundedWait - Date().timeIntervalSince(started)
        if remaining > 0.01 { try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
    }

    internal static func executeReadWithTransientReconnect<T>(
        backoffNanoseconds: [UInt64] = transientReadBackoffNanoseconds,
        onBeforeRetry: @Sendable (Int) async -> Void = { _ in },
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        var lastTransientError: Error?
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as DriverError where isTransientReadFailure(err) {
            lastTransientError = err
        } catch {
            throw error
        }

        for (idx, delayNs) in backoffNanoseconds.enumerated() {
            try Task.checkCancellation()
            if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
            try Task.checkCancellation()
            await onBeforeRetry(idx + 1)
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as DriverError where isTransientReadFailure(err) {
                lastTransientError = err
            } catch {
                throw error
            }
        }
        let detail = lastTransientError?.localizedDescription ?? "Gemini.app window unavailable."
        throw DriverError.transientWindowLost("Gemini.app window lost after \(backoffNanoseconds.count) reconnect attempts: \(detail)")
    }

    private static func isTransientReadFailure(_ error: DriverError) -> Bool {
        switch error {
        case .transientWindowLost(let msg) where msg.contains("while hidden"): return false
        case .unavailable, .transientWindowLost: return true
        case .notImplemented, .submissionFailed, .unauthorizedFolder, .conversationNotFound, .emptyResponse: return false
        }
    }

    private func readOnce(_ conv: ConversationRef) async throws -> TurnState {
        try Task.checkCancellation()
        guard let running = ax.runningApp() else { throw DriverError.unavailable("Gemini.app is not running.") }
        let appIsHidden = FocusGuard.isAppHidden(running)
        let pid = running.processIdentifier
        let window = try await ax.findMainWindow(appEl: ax.appElement(for: pid), maxAttempts: 1)
        await state.setCachedWindow(AXElementHandle(window), pid: pid)

        if !conv.isTemporary {
            if conv.id.isEmpty || conv.id.hasPrefix("pending-") {
                throw DriverError.transientWindowLost("Cannot verify target conversation selection for unconfirmed ID '\(conv.id)'; refusing cross-conversation DOM read.")
            }
            do {
                try await ensureConversationSelected(conv.id, in: window, pid: pid)
            } catch DriverError.conversationNotFound(let message) {
                if appIsHidden || FocusGuard.isAppHidden(ax.runningApp()) {
                    throw DriverError.transientWindowLost("Gemini.app sidebar unavailable while hidden.")
                }
                throw DriverError.conversationNotFound(message)
            }
        } else {
            if appIsHidden || FocusGuard.isAppHidden(ax.runningApp()) {
                throw DriverError.transientWindowLost("Gemini.app temporary chat view unavailable while hidden.")
            }
            try await verifyTemporaryConversationViewIsActive(conv.id, in: window)
        }

        let meta = await state.meta(for: conv.id)
        let elapsed = meta.map { Date().timeIntervalSince($0.startedAt) } ?? 0
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let messageRoot = findMessageScrollAreaElement(in: rightPane) ?? rightPane

        if let shallowSnap = await buildShallowTurnProbeSnapshot(rightPane: rightPane, messageRoot: messageRoot),
           GeminiSelectors.quickTurnProbe(in: shallowSnap, expectedPromptPrefix: meta?.promptPrefix) == .generating {
            return .running(elapsed: elapsed)
        }

        let snapshot: AXNode
        do {
            snapshot = try await ax.snapshotTree(messageRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            snapshot = try await ax.snapshotTree(window, maxDepth: 16, outlineRowLimit: 4, skipMessageListRows: false, maxAttempts: 1)
        }

        let turn = GeminiSelectors.extractTurnState(from: snapshot, expectedPromptPrefix: meta?.promptPrefix, elapsed: elapsed)
        if case .running = turn { return .running(elapsed: elapsed) }
        if case .failed(let rawReason) = turn {
            return .failed(reason: FailureReasonSanitizer.sanitize(rawReason, stage: "ax_read_turn", conversationId: conv.id))
        }
        if case .done(let md, let steps) = turn, md.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, steps.isEmpty {
            if appIsHidden || FocusGuard.isAppHidden(ax.runningApp()) {
                throw DriverError.transientWindowLost("Gemini.app message view unavailable while hidden.")
            }
            if let submittedPID = meta?.submittedPID, submittedPID != pid {
                throw DriverError.emptyResponse("Gemini.app restarted mid-turn (PID \(submittedPID) -> \(pid)); extracted response is empty.")
            }
            try await Task.sleep(nanoseconds: 400_000_000)
            if let retrySnap = try? await ax.snapshotTree(messageRoot, maxDepth: 25, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1) {
                let retried = GeminiSelectors.extractTurnState(from: retrySnap, expectedPromptPrefix: meta?.promptPrefix, elapsed: elapsed)
                if case .done(let md2, let steps2) = retried, (!md2.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !steps2.isEmpty) { return retried }
                if case .running = retried { return retried }
                if case .needsApproval = retried { return retried }
                if case .failed(let retryReason) = retried {
                    return .failed(reason: FailureReasonSanitizer.sanitize(retryReason, stage: "ax_read_turn_retry", conversationId: conv.id))
                }
            }
            throw DriverError.emptyResponse("Gemini.app completed turn with empty extracted content (refusing to fabricate success).")
        }
        return turn
    }

    private func buildShallowTurnProbeSnapshot(rightPane: AXUIElement, messageRoot: AXUIElement) async -> AXNode? {
        guard findStopLiveButton(in: rightPane) != nil,
              let outerSnap = try? await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1) else { return nil }
        let trailingRows = ax.snapshotTrailingMessageRows(in: messageRoot, trailingCount: 4, maxDepth: 8)
        guard !trailingRows.isEmpty else { return outerSnap }
        var combinedChildren = outerSnap.children ?? []
        combinedChildren.append(AXNode(role: "AXGroup", identifier: "gdd.shallowTrailingRows", children: trailingRows))
        return AXNode(
            role: outerSnap.role, subrole: outerSnap.subrole, identifier: outerSnap.identifier,
            title: outerSnap.title, description: outerSnap.description, value: outerSnap.value,
            enabled: outerSnap.enabled, selected: outerSnap.selected, help: outerSnap.help, children: combinedChildren
        )
    }

    // MARK: - Submission Flows

    private func submitNewChat(
        req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement, focusSnap: FocusSnapshot
    ) async throws -> SubmitResult {
        let shouldUseTemporaryChat = (req.mode == .ask) && !req.keepHistory
        _ = try await ensureSidebarExpandedIfNeeded(in: window, pid: pid)
        let beforeSidebarIDs: Set<String> = shouldUseTemporaryChat ? [] : Set(readSidebarConversations(in: window).map(\.id))

        try await openNewChatAndAwaitBlankComposer(for: req.mode, in: window, appEl: appEl, pid: pid, focusSnap: focusSnap)
        try await ensureMode(req.mode, in: window, appEl: appEl, pid: pid, focusSnap: focusSnap)
        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(mode: req.mode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid)
        if req.mode == .ask { try await ensureTemporaryChat(active: shouldUseTemporaryChat, in: window, pid: pid) }

        var appliedFolder: String? = nil
        if req.mode == .task { appliedFolder = try await ensureTaskFolder(req.folder, in: window, appEl: appEl, pid: pid) }

        let promptPrefix = makePromptPrefix(req.prompt)
        try await enterPromptAndSend(req.prompt, in: window, pid: pid)

        let convRef: ConversationRef
        if shouldUseTemporaryChat {
            convRef = ConversationRef(id: "ephemeral-\(UUID().uuidString.lowercased())", title: nil, isTemporary: true)
        } else {
            _ = try await ensureSidebarExpandedIfNeeded(in: window, pid: pid)
            if let discovered = try await pollNewSidebarConversation(in: window, previousIDs: beforeSidebarIDs, timeout: 12.0) {
                convRef = ConversationRef(id: discovered.id, title: discovered.title, isTemporary: false)
            } else {
                convRef = ConversationRef(id: "pending-\(UUID().uuidString.lowercased())", title: nil, isTemporary: false)
            }
        }

        await state.recordSubmission(
            conversationId: convRef.id, isTemporary: shouldUseTemporaryChat, promptPrefix: promptPrefix,
            folder: appliedFolder, pid: pid, beforeSidebarIDs: beforeSidebarIDs
        )
        return SubmitResult(conversation: convRef, appliedModel: appliedModel, appliedLevel: appliedLevel, appliedMode: req.mode, appliedFolder: appliedFolder, note: modelNote)
    }

    internal static func validateWriteTargetConversation(
        _ conv: ConversationRef,
        inlinePendingResolver: @Sendable (ConversationRef) async throws -> ConversationRef?
    ) async throws -> ConversationRef {
        if conv.isTemporary { return conv }
        var resolved = conv
        if resolved.id.isEmpty || resolved.id.hasPrefix("pending-") {
            if !resolved.id.isEmpty, let candidate = try await inlinePendingResolver(resolved),
               !candidate.id.isEmpty, !candidate.id.hasPrefix("pending-") {
                resolved = candidate
            } else {
                throw DriverError.transientWindowLost(
                    "Cannot submit follow-up or approval for unconfirmed conversation ID '\(conv.id)'; refusing cross-conversation blind action."
                )
            }
        }
        return resolved
    }

    internal static func selectUniqueUnclaimedPendingConversation(
        currentConvs: [(id: String, title: String?, selected: Bool)],
        beforeSidebarIDs: Set<String>,
        registeredConfirmedIDs: Set<String>
    ) -> (id: String, title: String?)? {
        let unclaimed = currentConvs.filter { !beforeSidebarIDs.contains($0.id) && !registeredConfirmedIDs.contains($0.id) }
        guard unclaimed.count == 1 else { return nil }
        return (unclaimed[0].id, unclaimed[0].title)
    }

    private func tryResolvePendingConversationUnlocked(_ conv: ConversationRef, in window: AXUIElement, pid: pid_t) async -> ConversationRef? {
        guard !conv.isTemporary, conv.id.hasPrefix("pending-") else { return nil }
        _ = try? await ensureSidebarExpandedIfNeeded(in: window, pid: pid)
        guard let savedBefore = await state.meta(for: conv.id)?.beforeSidebarIDs else { return nil }
        let currentConvs = readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
        let registered = await state.registeredConfirmedConversationIds(excluding: conv.id)
        guard let discovered = Self.selectUniqueUnclaimedPendingConversation(
            currentConvs: currentConvs.map { ($0.id, $0.title, $0.selected) }, beforeSidebarIDs: savedBefore, registeredConfirmedIDs: registered
        ) else { return nil }
        await state.migrateConversationId(from: conv.id, to: discovered.id)
        return ConversationRef(id: discovered.id, title: discovered.title, isTemporary: false)
    }

    private func verifyAndSelectWriteTarget(_ conv: ConversationRef, in window: AXUIElement, pid: pid_t) async throws -> ConversationRef {
        let resolved = try await Self.validateWriteTargetConversation(conv) { pending in
            await self.tryResolvePendingConversationUnlocked(pending, in: window, pid: pid)
        }
        if resolved.isTemporary {
            try await verifyTemporaryConversationViewIsActive(resolved.id, in: window)
        } else {
            try await ensureConversationSelected(resolved.id, in: window, pid: pid)
        }
        return resolved
    }

    private func submitFollowUp(
        _ conv: ConversationRef, req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws -> SubmitResult {
        let resolvedConv = try await verifyAndSelectWriteTarget(conv, in: window, pid: pid)

        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = try? await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)
        let detectedMode = paneSnap.flatMap { GeminiSelectors.detectMode(in: $0) } ?? req.mode

        let (appliedModel, appliedLevel, modelNote) = try await ensureModelAndLevel(mode: detectedMode, requestedModel: req.model, requestedLevel: req.level, in: window, pid: pid)
        let priorMeta = await state.meta(for: resolvedConv.id)
        let appliedFolder: String? = (detectedMode == .task) ? (priorMeta?.lastFolder ?? req.folder) : nil

        try await enterPromptAndSend(req.prompt, in: window, pid: pid)
        await state.recordSubmission(conversationId: resolvedConv.id, isTemporary: resolvedConv.isTemporary, promptPrefix: makePromptPrefix(req.prompt), folder: appliedFolder, pid: pid)
        return SubmitResult(conversation: resolvedConv, appliedModel: appliedModel, appliedLevel: appliedLevel, appliedMode: detectedMode, appliedFolder: appliedFolder, note: modelNote)
    }

    private func submitApproval(
        _ buttonName: String, req: SubmitRequest, pid: pid_t, appEl: AXUIElement, window: AXUIElement
    ) async throws -> SubmitResult {
        let target = req.conversation ?? ConversationRef(id: "ephemeral-current", isTemporary: true)
        let resolvedConv = try await verifyAndSelectWriteTarget(target, in: window, pid: pid)

        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let msgRoot = findMessageScrollAreaElement(in: rightPane) ?? rightPane
        let trailingRows = ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 8)
        var activeRowElements: [AXUIElement] = []
        if !trailingRows.isEmpty {
            var lastUserIdx: Int? = nil
            for (idx, rowEl) in trailingRows.enumerated() {
                let rowSnap = (try? await ax.snapshotTree(rowEl, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)) ?? ax.readShallowNode(rowEl)
                if GeminiSelectors.isUserMessageRow(rowSnap) { lastUserIdx = idx }
            }
            if let lastUserIdx, lastUserIdx + 1 < trailingRows.count { activeRowElements = Array(trailingRows[(lastUserIdx + 1)...]) }
            else if lastUserIdx == nil { activeRowElements = trailingRows }
        }

        let searchRoots: [AXUIElement]
        if trailingRows.isEmpty { searchRoots = [msgRoot] }
        else if activeRowElements.isEmpty { throw DriverError.submissionFailed("No active assistant rows in latest Gemini turn for approval button '\(buttonName)'.") }
        else { searchRoots = activeRowElements }

        var btnEl: AXUIElement? = nil
        for root in searchRoots {
            if let matched = ax.findFirstElement(in: root, maxDepth: 20, outlineRowLimit: 1, skipMessageListRows: false, matching: { node in
                guard node.role == "AXButton", node.enabled != false else { return false }
                return GeminiSelectors.matchesExactApprovalButton(candidateLabel: node.title ?? node.description ?? "", requestedLabel: buttonName)
            }) { btnEl = matched; break }
        }
        guard let btnEl else { throw DriverError.submissionFailed("Exact approval button '\(buttonName)' not found in latest Gemini turn.") }

        _ = ax.press(btnEl)
        await settleAfterAction(pid: pid, element: rightPane, duration: 0.4)

        let refreshedPane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = try? await ax.snapshotTree(refreshedPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)
        let detectedMode = paneSnap.flatMap { GeminiSelectors.detectMode(in: $0) } ?? req.mode
        let appliedFolder: String? = (detectedMode == .task) ? (await state.meta(for: resolvedConv.id)?.lastFolder ?? req.folder) : nil
        await state.recordSubmission(conversationId: resolvedConv.id, isTemporary: resolvedConv.isTemporary, promptPrefix: nil, folder: appliedFolder, pid: pid)

        return SubmitResult(conversation: resolvedConv, appliedModel: req.model, appliedLevel: detectedMode == .task ? nil : req.level, appliedMode: detectedMode, appliedFolder: appliedFolder)
    }

    // MARK: - Mode, Model, Temporary Chat & Folder Controls

    internal struct ModeInspectionSnapshot: Sendable, Equatable {
        var detectedMode: GeminiMode?
        var targetButtonAvailable: Bool
        var anyModeToggleAvailable: Bool
        var hasExistingMessageRows: Bool

        init(detectedMode: GeminiMode?, targetButtonAvailable: Bool, anyModeToggleAvailable: Bool, hasExistingMessageRows: Bool) {
            (self.detectedMode, self.targetButtonAvailable, self.anyModeToggleAvailable, self.hasExistingMessageRows) = (detectedMode, targetButtonAvailable, anyModeToggleAvailable, hasExistingMessageRows)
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
        var latest = try await inspect()
        if latest.detectedMode == targetMode && !latest.hasExistingMessageRows { return }
        if targetMode == .ask && !latest.anyModeToggleAvailable && !latest.hasExistingMessageRows { return }

        var recoveryCount = 0
        if !latest.targetButtonAvailable || latest.hasExistingMessageRows {
            for pollIdx in 0..<max(1, maxDiscoveryPolls) {
                try Task.checkCancellation()
                if (latest.hasExistingMessageRows && recoveryCount == 0 && pollIdx >= 1) || pollIdx == 6 {
                    recoveryCount += 1; try await recoverBlankChat()
                } else if pollDelayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: pollDelayNanoseconds)
                }
                latest = try await inspect()
                if latest.detectedMode == targetMode && !latest.hasExistingMessageRows { return }
                if latest.targetButtonAvailable && !latest.hasExistingMessageRows { break }
            }
        }
        if !latest.targetButtonAvailable {
            if targetMode == .ask && !latest.anyModeToggleAvailable && !latest.hasExistingMessageRows { return }
            throw DriverError.unavailable("Could not find Gemini mode button for '\(targetMode.rawValue)'. [\(await diagnostics())]")
        }

        let pressBudget = max(1, maxPressAttempts), verifyBudget = max(1, maxActivationPollsPerPress)
        var anyPressDelivered = false
        for pressAttempt in 0..<pressBudget {
            try Task.checkCancellation()
            guard try await pressTargetButton() else {
                try await recoverBlankChat()
                latest = try await inspect()
                if latest.detectedMode == targetMode && !latest.hasExistingMessageRows { return }
                continue
            }
            anyPressDelivered = true
            for _ in 0..<verifyBudget {
                try Task.checkCancellation()
                if pollDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: pollDelayNanoseconds) }
                latest = try await inspect()
                if latest.detectedMode == targetMode && !latest.hasExistingMessageRows { return }
                if targetMode == .ask && !latest.anyModeToggleAvailable && !latest.hasExistingMessageRows { return }
            }
            if pressAttempt + 1 < pressBudget && latest.hasExistingMessageRows { try await recoverBlankChat() }
        }
        if targetMode == .task {
            let diag = await diagnostics()
            if !anyPressDelivered { throw DriverError.unavailable("Could not find Gemini mode button for '\(targetMode.rawValue)'. [\(diag)]") }
            throw DriverError.unavailable("Failed to switch Gemini.app into Task mode ('chat-input-mode-assign' did not become selected). [\(diag)]")
        }
    }

    private func unhidePreservingFocusIfNeeded(appEl: AXUIElement, focusSnap: FocusSnapshot?, delayNanoseconds: UInt64 = 120_000_000) async throws {
        if let app = ax.runningApp(), FocusGuard.isAppHidden(app) {
            _ = AXUIElementSetAttributeValue(appEl, kAXHiddenAttribute as CFString, kCFBooleanFalse)
            _ = app.unhide()
            if let focusSnap { FocusGuard.restoreIfStolen(focusSnap, geminiApp: app, rehideIfWasHidden: false) }
            if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
            if let focusSnap { FocusGuard.restoreIfStolen(focusSnap, geminiApp: app, rehideIfWasHidden: false) }
        }
    }

    private func hasActiveMessageRows(in pane: AXUIElement, window: AXUIElement) -> Bool {
        if let msgRoot = findMessageScrollAreaElement(in: pane) { return !ax.findTrailingMessageRowElements(in: msgRoot, trailingCount: 1).isEmpty }
        return pane != window ? !ax.findTrailingMessageRowElements(in: pane, trailingCount: 1).isEmpty : false
    }

    private func dismissStrayPopoversAndMenus(in window: AXUIElement, appEl: AXUIElement) {
        _ = ax.cancelOpenMenus(appEl: appEl, window: window)
        let splitGroup = ax.findSplitGroupElement(in: window) ?? window
        if let popover = findOpenPopover(in: splitGroup) { _ = ax.cancel(popover) }
    }

    private func triggerNewChatAction(in window: AXUIElement, appEl: AXUIElement, pid: pid_t, focusSnap: FocusSnapshot, allowUnhide: Bool = false) async throws {
        dismissStrayPopoversAndMenus(in: window, appEl: appEl)
        if allowUnhide { try await unhidePreservingFocusIfNeeded(appEl: appEl, focusSnap: focusSnap) }
        if ax.findSplitGroupElement(in: window) == nil, findNewChatLiveButton(in: window) == nil, findModeLiveButton(.task, in: window) == nil,
           let miniCollapseBtn = ax.findFirstElement(in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == "collapse_button" }) {
            _ = ax.press(miniCollapseBtn)
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if !hasSidebarOutline(in: window) { _ = try await ensureSidebarExpandedIfNeeded(in: window, pid: pid) }
        if let newChatBtn = findNewChatLiveButton(in: window) { _ = ax.press(newChatBtn) }
        else if ax.runningApp()?.processIdentifier == pid { ax.postNewChatShortcutToPid(pid) }
    }

    private func openNewChatAndAwaitBlankComposer(for mode: GeminiMode, in window: AXUIElement, appEl: AXUIElement, pid: pid_t, focusSnap: FocusSnapshot) async throws {
        try await triggerNewChatAction(in: window, appEl: appEl, pid: pid, focusSnap: focusSnap, allowUnhide: false)
        for pollIdx in 0..<12 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 70_000_000)
            let activePane = ax.findRightPaneElement(in: window) ?? window
            if !hasActiveMessageRows(in: activePane, window: window) {
                if mode == .task && findModeLiveButton(.task, in: window) != nil { return }
                if let snap = try? await ax.snapshotTree(activePane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1),
                   GeminiSelectors.isBlankNewChatReady(in: snap, for: mode) { return }
            }
            if pollIdx == 5 { try await triggerNewChatAction(in: window, appEl: appEl, pid: pid, focusSnap: focusSnap, allowUnhide: true) }
        }
    }

    private func inspectLiveModeState(targetMode: GeminiMode, in window: AXUIElement) async -> ModeInspectionSnapshot {
        let pane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = (try? await ax.snapshotTree(pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1)) ?? ax.readShallowNode(pane)
        let hasRows = hasActiveMessageRows(in: pane, window: window)
        let otherMode: GeminiMode = (targetMode == .task) ? .ask : .task
        var detected = GeminiSelectors.detectMode(in: paneSnap)
        var targetBtnFound = GeminiSelectors.findModeButton(in: paneSnap, mode: targetMode) != nil
        var otherBtnFound = GeminiSelectors.findModeButton(in: paneSnap, mode: otherMode) != nil

        if (detected == nil || (detected != targetMode && !targetBtnFound)), pane != window,
           let winSnap = try? await ax.snapshotTree(window, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, maxAttempts: 1) {
            detected = detected ?? GeminiSelectors.detectMode(in: winSnap)
            targetBtnFound = targetBtnFound || (GeminiSelectors.findModeButton(in: winSnap, mode: targetMode) != nil)
            otherBtnFound = otherBtnFound || (GeminiSelectors.findModeButton(in: winSnap, mode: otherMode) != nil)
        }
        return ModeInspectionSnapshot(detectedMode: detected, targetButtonAvailable: targetBtnFound, anyModeToggleAvailable: targetBtnFound || otherBtnFound, hasExistingMessageRows: hasRows)
    }

    private func ensureMode(_ mode: GeminiMode, in window: AXUIElement, appEl: AXUIElement, pid: pid_t, focusSnap: FocusSnapshot) async throws {
        try await Self.driveModeTransition(
            targetMode: mode,
            inspect: { await self.inspectLiveModeState(targetMode: mode, in: window) },
            recoverBlankChat: { try await self.triggerNewChatAction(in: window, appEl: appEl, pid: pid, focusSnap: focusSnap, allowUnhide: true) },
            pressTargetButton: {
                guard let modeBtn = self.findModeLiveButton(mode, in: window) else { return false }
                _ = self.ax.press(modeBtn); return true
            },
            diagnostics: {
                let hidden = FocusGuard.isAppHidden(self.ax.runningApp())
                let hasSplit = self.ax.findSplitGroupElement(in: window) != nil
                let pane = self.ax.findRightPaneElement(in: window) ?? window
                let snap = (try? await self.ax.snapshotTree(pane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: false, maxAttempts: 1)) ?? self.ax.readShallowNode(pane)
                return GeminiSelectors.summarizeModeDiagnostics(in: snap, hidden: hidden, hasSplitGroup: hasSplit)
            }
        )
    }

    private func ensureModelAndLevel(
        mode: GeminiMode, requestedModel: String, requestedLevel: String?, in window: AXUIElement, pid: pid_t
    ) async throws -> (model: String, level: String?, note: String?) {
        let targetModel = Presets.normalizeModel(requestedModel) ?? requestedModel.lowercased()
        let (targetLevel, levelSkipNote) = Self.effectiveTargetLevel(mode: mode, model: targetModel, requestedLevel: requestedLevel)
        let splitGroup = ax.findSplitGroupElement(in: window) ?? window
        guard let msBtn = findModelSelectorLiveButton(in: splitGroup) else {
            throw DriverError.unavailable("Could not find Gemini model selector ('tab_stop_model_selector').")
        }

        let currentParsed = GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn))
        if mode == .task {
            if currentParsed.model == targetModel { return (targetModel, nil, levelSkipNote) }
        } else if currentParsed.model == targetModel && (targetLevel == nil || currentParsed.level == targetLevel) {
            return (targetModel, targetModel == "auto" ? nil : (currentParsed.level ?? targetLevel), nil)
        }

        let popoverFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var shouldCleanupPopover = true
        defer {
            if shouldCleanupPopover { dismissModelPopoverSync(msBtn: msBtn, in: splitGroup) }
            FocusGuard.restoreIfStolen(popoverFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }

        if currentParsed.model != targetModel {
            guard let popover = try await openModelPopover(msBtn: msBtn, in: splitGroup, pid: pid, focusSnap: popoverFocusSnap) else {
                throw DriverError.unavailable("Failed to open Gemini model selector popover.")
            }
            let popSnap = try await ax.snapshotTree(popover, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true)
            let options = GeminiSelectors.extractModelOptions(from: popSnap)
            if mode == .ask, !options.isEmpty, await state.capabilities(for: pid) == nil {
                var discoveredModels: [String] = [], seen: Set<String> = []
                for opt in options where seen.insert(opt.canonical).inserted { discoveredModels.append(opt.canonical) }
                var discoveredLevels: [String: [String]] = [:]
                for m in discoveredModels { discoveredLevels[m] = (m == "auto") ? [] : (Self.supportedLevelsByModel[m] ?? ["low", "medium", "high"]) }
                await state.storeCapabilities(CachedCapabilities(pid: pid, models: discoveredModels, levelsByModel: discoveredLevels, fetchedAt: Date()))
            }
            guard let targetOpt = options.first(where: { $0.canonical == targetModel }) else {
                throw PresetError.unavailableModel(requested: targetModel, available: options.map(\.canonical))
            }
            guard let modelBtnEl = ax.findFirstElement(in: popover, maxDepth: 4, matching: { $0.role == "AXButton" && ($0.description == targetOpt.description || $0.title == targetOpt.description) }) else {
                throw DriverError.unavailable("Model option button '\(targetOpt.description)' disappeared.")
            }
            _ = ax.press(modelBtnEl)
            try await waitForModelDescriptionChange(msBtn: msBtn, targetModel: targetModel, timeout: 2.0)
        }

        if mode == .task {
            await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
            shouldCleanupPopover = false
            return (GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn)).model ?? targetModel, nil, levelSkipNote)
        }

        var appliedLevel: String? = nil, note: String? = nil
        if targetModel != "auto" {
            let refreshedParsed = GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn))
            appliedLevel = refreshedParsed.level
            if let targetLevel, refreshedParsed.level != targetLevel {
                guard let popover = try await openModelPopover(msBtn: msBtn, in: splitGroup, pid: pid, focusSnap: popoverFocusSnap) else {
                    throw DriverError.unavailable("Failed to reopen Gemini model popover for thinking level.")
                }
                guard let tlBtnEl = ax.findFirstElement(in: popover, maxDepth: 5, matching: { node in
                    guard node.role == "AXButton" else { return false }
                    let label = (node.description ?? node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    return label == "thinking level" || label == "思考等级"
                }) else {
                    await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
                    shouldCleanupPopover = false
                    return (targetModel, nil, "\(targetLevel) unavailable → none")
                }

                if let tlVal = ax.readShallowNode(tlBtnEl).value, let normVal = GeminiSelectors.normalizeLocalizedLevel(tlVal), normVal == targetLevel {
                    appliedLevel = normVal
                } else {
                    _ = ax.press(tlBtnEl)
                    if let nestedPop = try await waitForNestedPopover(inside: tlBtnEl, timeout: 1.8) {
                        let nestedSnap = try await ax.snapshotTree(nestedPop, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true)
                        let levelOptions = GeminiSelectors.extractThinkingLevelOptions(from: nestedSnap)
                        if let match = levelOptions.first(where: { $0.canonical == targetLevel }),
                           let lvlBtnEl = ax.findFirstElement(in: nestedPop, maxDepth: 4, matching: { $0.role == "AXButton" && ($0.description == match.description || $0.title == match.description) }) {
                            _ = ax.press(lvlBtnEl)
                            try await waitForModelLevelChange(msBtn: msBtn, targetLevel: match.canonical, timeout: 0.6)
                            appliedLevel = match.canonical
                        } else {
                            let retained = refreshedParsed.level ?? levelOptions.first(where: \.selected)?.canonical ?? "default"
                            note = "\(targetLevel) unavailable → kept \(retained)"
                        }
                    } else {
                        note = "Thinking level popover did not open; kept \(refreshedParsed.level ?? "default")"
                    }
                }
            }
        }

        await closeModelPopoverIfOpen(msBtn: msBtn, in: splitGroup)
        shouldCleanupPopover = false
        let finalParsed = GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn))
        return (finalParsed.model ?? targetModel, targetModel == "auto" ? nil : (finalParsed.level ?? appliedLevel), note)
    }

    private func detectTempChatActive(in window: AXUIElement) async throws -> Bool {
        if let tempBtn = findTempChatLiveButton(in: window) {
            let btnNode = ax.readShallowNode(tempBtn)
            if btnNode.selected == true { return true }
            let label = (btnNode.primaryLabel ?? "").lowercased()
            if label == "关闭临时对话" || label == "exit temporary chat" { return true }
        }
        let rightPane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = try await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)
        return GeminiSelectors.isTempChatActive(in: paneSnap)
    }

    private func ensureTemporaryChat(active: Bool, in window: AXUIElement, pid: pid_t) async throws {
        if try await detectTempChatActive(in: window) == active { return }
        guard let tempBtn = findTempChatLiveButton(in: window) else {
            if !active { return }
            throw DriverError.unavailable("Could not find Gemini Temporary Chat button ('tempChat_button'); refusing to fall back to persistent chat.")
        }
        _ = ax.press(tempBtn)
        await settleAfterAction(pid: pid, element: window, duration: 0.15)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            try Task.checkCancellation()
            let updatedPane = ax.findRightPaneElement(in: window) ?? window
            if (try? await detectTempChatActive(in: window)) == active, findComposerLiveElement(in: updatedPane) != nil { return }
            try await Task.sleep(nanoseconds: 75_000_000)
        }
        throw DriverError.unavailable(active ? "Temporary Chat failed to activate in Gemini.app; refusing to send prompt to persistent history." : "Failed to exit Temporary Chat in Gemini.app.")
    }

    private func ensureTaskFolder(_ folder: String?, in window: AXUIElement, appEl: AXUIElement, pid: pid_t) async throws -> String? {
        let trimmedFolder = folder?.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorizedFolders = folderProvider()
        var targetEntry: AuthorizedFolderEntry? = nil
        if let trimmedFolder, !trimmedFolder.isEmpty {
            targetEntry = try BookmarkReader.validateAuthorizedFolder(trimmedFolder, authorizedFolders: authorizedFolders)
        }

        var rightPane = ax.findRightPaneElement(in: window) ?? window
        let paneSnap = try await ax.snapshotTree(rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true)
        let currentAttached = GeminiSelectors.detectAttachedFolderName(in: paneSnap)

        if let targetEntry, GeminiSelectors.canFastSkipAttachedFolder(currentAttachedName: currentAttached, targetFolder: targetEntry, authorizedFolders: authorizedFolders) {
            await state.setLastAttachedFolder(targetEntry.path, for: pid)
            return targetEntry.path
        }
        if currentAttached != nil {
            await state.setLastAttachedFolder(nil, for: pid)
            if let removeBtn = ax.findFirstElement(in: rightPane, maxDepth: 6, skipMessageListRows: true, matching: {
                $0.role == "AXButton" && (($0.primaryLabel ?? "").lowercased() == "remove" || ($0.primaryLabel ?? "") == "移除")
            }) {
                _ = ax.press(removeBtn)
                await settleAfterAction(pid: pid, element: rightPane, duration: 0.3)
                rightPane = ax.findRightPaneElement(in: window) ?? window
            }
        }
        guard let targetEntry else { return nil }
        guard let folderBtn = ax.findFirstElement(in: rightPane, maxDepth: 6, skipMessageListRows: true, matching: {
            $0.role == "AXButton" && ["folder", "folders", "文件夹"].contains(($0.primaryLabel ?? "").lowercased())
        }) else {
            throw DriverError.unavailable("Gemini task-mode folder attach button not found.")
        }

        try await selectFolderFromPopupMenu(targetEntry: targetEntry, folderBtn: folderBtn, window: window, appEl: appEl, pid: pid)

        let chipDeadline = Date().addingTimeInterval(1.8)
        while Date() < chipDeadline {
            try Task.checkCancellation()
            let updatedPane = ax.findRightPaneElement(in: window) ?? window
            if let snap = try? await ax.snapshotTree(updatedPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true),
               let attachedChip = GeminiSelectors.detectAttachedFolderName(in: snap),
               GeminiSelectors.canFastSkipAttachedFolder(currentAttachedName: attachedChip, targetFolder: targetEntry, authorizedFolders: authorizedFolders) {
                await state.setLastAttachedFolder(targetEntry.path, for: pid)
                return targetEntry.path
            }
            try await Task.sleep(nanoseconds: 75_000_000)
        }
        throw DriverError.submissionFailed("Selected folder '\(targetEntry.path)' in menu but attached folder chip did not appear.")
    }

    private static func intersectionArea(_ a: StageRect, _ b: StageRect) -> Double {
        let ix0 = max(a.minX, b.minX), iy0 = max(a.minY, b.minY), ix1 = min(a.maxX, b.maxX), iy1 = min(a.maxY, b.maxY)
        return (ix1 > ix0 && iy1 > iy0) ? (ix1 - ix0) * (iy1 - iy0) : 0
    }

    @discardableResult
    internal func clampWindowForPopupMenuIfNeeded(force: Bool = false, settleNanoseconds: UInt64 = 40_000_000) async -> Bool {
        guard let winFrame = windowPositioner.readGeminiWindowFrame(), winFrame.width > 0, winFrame.height > 0 else { return false }
        let displays = displayController.onlineDisplays().filter { $0.frame.width > 0 && $0.frame.height > 0 }
        guard !displays.isEmpty else { return false }
        let onlineFrames = displays.map(\.frame)

        var lockedVirtualStageDisplay: DisplayInfo? = nil
        if let stageController {
            let snap = await stageController.statusSnapshot(daemonRunning: true)
            if snap.activeMode == .virtualStage, snap.recallHoldReason == nil, !windowPositioner.isGeminiFrontmost(),
               let sDisp = snap.stageDisplay, let liveStage = displays.first(where: { $0.id == sDisp.id }) {
                lockedVirtualStageDisplay = liveStage
            }
        }

        let visibleMainFrame = windowPositioner.visibleMainDisplayFrame()
        func effectiveBoundsAndInset(for disp: DisplayInfo) -> (bounds: StageRect, requiredInset: Double) {
            let bounds: StageRect
            if disp.isMain, let vm = visibleMainFrame, vm.width > 0, vm.height > 0, disp.frame.intersects(vm) {
                bounds = vm
            } else {
                bounds = disp.frame
            }
            let fitsSafeInset = bounds.width >= StageWindowPrefsStore.minimumValidWidth + StageTopologyPlanner.safeWindowInset * 2.0
                && bounds.height >= StageWindowPrefsStore.minimumValidHeight + StageTopologyPlanner.safeWindowInset * 2.0
            return (bounds, fitsSafeInset ? StageTopologyPlanner.safeWindowInset : 0.0)
        }

        let isOffscreen = StageTopologyPlanner.isWindowOffscreen(windowFrame: winFrame, onlineDisplayFrames: onlineFrames)
        let isSafelyContained: Bool
        if let lockedStage = lockedVirtualStageDisplay {
            isSafelyContained = !isOffscreen && StageTopologyPlanner.isWindowFullyContained(winFrame, within: lockedStage.frame, inset: StageTopologyPlanner.safeWindowInset)
        } else {
            isSafelyContained = !isOffscreen && displays.contains { disp in
                let (bounds, reqInset) = effectiveBoundsAndInset(for: disp)
                return StageTopologyPlanner.isWindowFullyContained(winFrame, within: bounds, inset: reqInset)
            }
        }
        guard force || !isSafelyContained else { return false }

        let resolvedTarget = lockedVirtualStageDisplay
            ?? displays.first(where: { $0.frame.contains(winFrame.center) })
            ?? displays.map({ (disp: $0, area: Self.intersectionArea(winFrame, $0.frame)) }).filter({ $0.area > 0 }).max(by: { $0.area < $1.area })?.disp
        guard let targetDisplay = resolvedTarget ?? displays.first(where: \.isMain) ?? displays.first else { return false }

        let (clampBounds, inset) = effectiveBoundsAndInset(for: targetDisplay)
        let requiredInset = inset
        let maxSafeWidth = max(StageWindowPrefsStore.minimumValidWidth, clampBounds.width - inset * 2.0)
        let maxSafeHeight = max(StageWindowPrefsStore.minimumValidHeight, clampBounds.height - inset * 2.0)
        let fittedSize = StageSize(width: min(winFrame.size.width, maxSafeWidth), height: min(winFrame.size.height, maxSafeHeight))
        let needsResize = (winFrame.size.width > maxSafeWidth + 0.5 || winFrame.size.height > maxSafeHeight + 0.5)

        if needsResize { _ = windowPositioner.setGeminiWindowSize(fittedSize) }
        let clampedOrigin = StageTopologyPlanner.clampWindowOrigin(fittedSize, within: clampBounds, preferredOrigin: winFrame.origin, inset: inset)
        _ = windowPositioner.setGeminiWindowOrigin(clampedOrigin)
        if settleNanoseconds > 0 { try? await Task.sleep(nanoseconds: settleNanoseconds) }

        guard let afterFrame = windowPositioner.readGeminiWindowFrame() else { return false }
        if StageTopologyPlanner.isWindowFullyContained(afterFrame, within: clampBounds, inset: requiredInset) { return true }

        var retriedSize = afterFrame.size
        if afterFrame.size.width > maxSafeWidth + 0.5 || afterFrame.size.height > maxSafeHeight + 0.5 {
            if windowPositioner.setGeminiWindowSize(fittedSize) { retriedSize = fittedSize }
        }
        let retryOrigin = StageTopologyPlanner.clampWindowOrigin(retriedSize, within: clampBounds, preferredOrigin: clampedOrigin, inset: inset)
        _ = windowPositioner.setGeminiWindowOrigin(retryOrigin)
        if settleNanoseconds > 0 { try? await Task.sleep(nanoseconds: settleNanoseconds) }
        guard let finalFrame = windowPositioner.readGeminiWindowFrame() else { return false }
        return StageTopologyPlanner.isWindowFullyContained(finalFrame, within: clampBounds, inset: requiredInset)
    }

    internal func driveFolderPopupSelection<Button, Item>(
        initialButton: Button,
        pollIntervalsNanoseconds: [UInt64] = folderMenuPollIntervalsNanoseconds,
        preOpenSettleNanoseconds: UInt64 = 40_000_000,
        retrySettleNanoseconds: UInt64 = 60_000_000,
        refreshButton: () -> Button?,
        openMenu: (Button) -> AXAsyncPressToken,
        pollMenu: (Button) -> (menuCount: Int, matchedItem: Item?),
        cleanupFailedAttempt: (Button, AXAsyncPressToken) -> Void
    ) async throws -> (matchedItem: Item?, finalButton: Button, finalToken: AXAsyncPressToken?) {
        var activeButton = initialButton
        if await clampWindowForPopupMenuIfNeeded(force: false, settleNanoseconds: preOpenSettleNanoseconds), let refreshed = refreshButton() {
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
                if token.isFinished && menuCount == 0 { break }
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

    private func findFolderAttachLiveButton(in window: AXUIElement) -> AXUIElement? {
        let refreshedPane = ax.findRightPaneElement(in: window) ?? window
        return ax.findFirstElement(in: refreshedPane, maxDepth: 6, skipMessageListRows: true, matching: {
            $0.role == "AXButton" && ["folder", "folders", "文件夹"].contains(($0.primaryLabel ?? "").lowercased())
        })
    }

    private func selectFolderFromPopupMenu(
        targetEntry: AuthorizedFolderEntry, folderBtn: AXUIElement, window: AXUIElement, appEl: AXUIElement, pid: pid_t
    ) async throws {
        let normalizedTarget = BookmarkReader.normalizePath(targetEntry.path)
        let menuFocusSnap = FocusGuard.capture(geminiApp: ax.runningApp())
        var activeFolderBtn = folderBtn
        if let app = ax.runningApp(), FocusGuard.isAppHidden(app) {
            try await unhidePreservingFocusIfNeeded(appEl: appEl, focusSnap: menuFocusSnap, delayNanoseconds: 100_000_000)
            if let refreshedBtn = findFolderAttachLiveButton(in: window) { activeFolderBtn = refreshedBtn }
        }

        var activePressToken: AXAsyncPressToken?
        var menuClosedCleanly = false
        defer {
            if activePressToken != nil {
                if !menuClosedCleanly || !(activePressToken?.isFinished ?? true) {
                    ax.dismissMenuSafely(appEl: appEl, window: window, anchor: activeFolderBtn, pid: pid, alwaysSendEscapeFallback: true)
                } else {
                    _ = ax.cancelOpenMenus(appEl: appEl, window: window, anchor: activeFolderBtn)
                }
            }
            FocusGuard.restoreIfStolen(menuFocusSnap, geminiApp: ax.runningApp(), rehideIfWasHidden: false)
        }

        let selection = try await driveFolderPopupSelection(
            initialButton: activeFolderBtn,
            refreshButton: { findFolderAttachLiveButton(in: window) },
            openMenu: { btn in activeFolderBtn = btn; let tok = ax.pressAsync(btn, timeout: 2.0); activePressToken = tok; return tok },
            pollMenu: { btn in
                let popupMenus = ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: btn)
                let matched = ax.findPopupMenuItems(in: popupMenus).first(where: { GeminiSelectors.matchFolderMenuItem($0.node, normalizedTargetPath: normalizedTarget) })?.element
                return (popupMenus.count, matched)
            },
            cleanupFailedAttempt: { btn, _ in
                ax.dismissMenuSafely(appEl: appEl, window: window, anchor: btn, pid: pid, alwaysSendEscapeFallback: true)
                activePressToken = nil
            }
        )
        activeFolderBtn = selection.finalButton
        activePressToken = selection.finalToken
        guard let matchedElement = selection.matchedItem else {
            throw DriverError.unauthorizedFolder("Folder '\(targetEntry.path)' was not found in Gemini.app's Folder attach menu.")
        }
        ax.setMessagingTimeout(matchedElement, seconds: 1.0)
        let pressErr = ax.press(matchedElement)
        if pressErr != .success {
            throw DriverError.submissionFailed("Failed to select folder '\(targetEntry.path)' in Gemini.app menu (AXError \(pressErr.rawValue)).")
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        if (activePressToken?.isFinished ?? true) && ax.findOpenPopupMenus(appEl: appEl, window: window, anchor: activeFolderBtn).isEmpty {
            menuClosedCleanly = true
        }
    }

    private func enterPromptAndSend(_ prompt: String, in window: AXUIElement, pid: pid_t) async throws {
        var composer: AXUIElement? = nil
        var activeRightPane = ax.findRightPaneElement(in: window) ?? window
        let composerDeadline = Date().addingTimeInterval(3.0)
        while Date() < composerDeadline {
            try Task.checkCancellation()
            activeRightPane = ax.findRightPaneElement(in: window) ?? window
            if let hit = findComposerLiveElement(in: activeRightPane) ?? findComposerLiveElement(in: window) { composer = hit; break }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        guard let composer else { throw DriverError.unavailable("Could not find Gemini composer input ('AXTextArea').") }

        let writeDisposition = try ax.setValue(prompt, on: composer)
        if case .deliveredUnverified = writeDisposition {
            var sendReady = false
            for _ in 0..<4 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 350_000_000)
                activeRightPane = ax.findRightPaneElement(in: window) ?? window
                if let sendBtn = findSendLiveButton(in: activeRightPane), ax.readShallowNode(sendBtn).enabled != false { sendReady = true; break }
            }
            if !sendReady { throw DriverError.submissionFailed("Prompt delivery could not be verified (send button stayed disabled).") }
        }

        var sendBtn: AXUIElement?
        let sendDeadline = Date().addingTimeInterval(1.8)
        while Date() < sendDeadline {
            try Task.checkCancellation()
            activeRightPane = ax.findRightPaneElement(in: window) ?? window
            if let candidate = findSendLiveButton(in: activeRightPane), ax.readShallowNode(candidate).enabled != false { sendBtn = candidate; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let sendBtn else { throw DriverError.submissionFailed("Gemini send button ('send_button') not found or disabled.") }

        let pressErr = ax.press(sendBtn)
        if pressErr != .success {
            var confirmed = false
            for _ in 0..<8 {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 200_000_000)
                activeRightPane = ax.findRightPaneElement(in: window) ?? window
                if findStopLiveButton(in: activeRightPane) != nil || findSendLiveButton(in: activeRightPane) == nil { confirmed = true; break }
            }
            if !confirmed { throw DriverError.submissionFailed("Failed to click Gemini send button (AXError \(pressErr.rawValue)).") }
        } else {
            _ = await TurnObserver.waitForChange(pid: pid, element: activeRightPane, timeout: 0.4)
        }
    }

    // MARK: - Sidebar Selection & Polling

    private func hasSidebarOutline(in window: AXUIElement) -> Bool {
        ax.findFirstElement(in: window, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.role == kAXOutlineRole }) != nil
    }

    @discardableResult
    private func ensureSidebarExpandedIfNeeded(in window: AXUIElement, pid: pid_t) async throws -> Bool {
        if hasSidebarOutline(in: window) { return true }
        guard let toggle = ax.findFirstElement(in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true, matching: { node in
            guard node.role == "AXButton" else { return false }
            if node.identifier == "sidebar_toggle" { return true }
            let label = GeminiSelectors.stripShortcutSuffix(node.primaryLabel ?? "").lowercased()
            return label == "toggle sidebar" || label == "open/close sidebar" || label == "打开/关闭边栏"
        }) else { return false }
        _ = ax.press(toggle)
        for _ in 0..<12 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 60_000_000)
            if hasSidebarOutline(in: window) { return true }
        }
        return hasSidebarOutline(in: window)
    }

    private static let newChatSidebarRowLimit: Int = 12

    private func readSidebarConversations(in window: AXUIElement, rowLimit: Int = newChatSidebarRowLimit) -> [SidebarConversation] {
        guard let outline = ax.findFirstElement(in: window, maxDepth: 6, outlineRowLimit: rowLimit, skipMessageListRows: true, matching: { $0.role == kAXOutlineRole }),
              let outlineSnap = try? buildSyncOutlineSnapshot(outline, rowLimit: rowLimit) else { return [] }
        return GeminiSelectors.extractSidebarConversations(from: outlineSnap)
    }

    internal static func mergeSidebarRowSelection(
        inOutlineSelectedRows: Bool, rowSelected: Bool?, cellSelectedStates: [Bool?], buttonSelected: Bool?
    ) -> Bool {
        inOutlineSelectedRows || (rowSelected == true) || cellSelectedStates.contains(where: { $0 == true }) || (buttonSelected == true)
    }

    private func buildSyncOutlineSnapshot(_ outline: AXUIElement, rowLimit: Int) throws -> AXNode? {
        let outlineSelectedRows = ax.copyElementArrayAttribute(outline, attribute: kAXSelectedRowsAttribute)
        let rows = ax.findAllElements(in: outline, maxDepth: 2, outlineRowLimit: rowLimit, skipMessageListRows: false) { $0.role == "AXRow" }
        if !rows.isEmpty {
            var rowNodes: [AXNode] = []
            for rowEl in rows.prefix(rowLimit) {
                let rowShallow = ax.readShallowNode(rowEl)
                let inOutlineSelected = outlineSelectedRows.contains { CFEqual($0, rowEl) }
                let cellSelectedStates = ax.findAllElements(in: rowEl, maxDepth: 2, outlineRowLimit: 4, skipMessageListRows: true, matching: { $0.role == "AXCell" }).map { ax.readShallowNode($0).selected }
                if let btnEl = ax.findFirstElement(in: rowEl, maxDepth: 4, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false) }) {
                    var btnShallow = ax.readShallowNode(btnEl)
                    let combinedSelected = Self.mergeSidebarRowSelection(inOutlineSelectedRows: inOutlineSelected, rowSelected: rowShallow.selected, cellSelectedStates: cellSelectedStates, buttonSelected: btnShallow.selected)
                    if combinedSelected && btnShallow.selected != true { btnShallow.selected = true }
                    rowNodes.append(AXNode(role: "AXRow", selected: combinedSelected, children: [btnShallow]))
                }
            }
            if !rowNodes.isEmpty { return AXNode(role: kAXOutlineRole, children: rowNodes) }
        }
        let buttons = ax.findAllElements(in: outline, maxDepth: 5, outlineRowLimit: rowLimit, skipMessageListRows: true) {
            $0.role == "AXButton" && ($0.identifier?.hasPrefix("sidebar.conversation.") ?? false)
        }
        if buttons.isEmpty { return nil }
        return AXNode(role: kAXOutlineRole, children: buttons.map { let b = ax.readShallowNode($0); return AXNode(role: "AXRow", selected: b.selected, children: [b]) })
    }

    private func pollNewSidebarConversation(in window: AXUIElement, previousIDs: Set<String>, timeout: TimeInterval) async throws -> SidebarConversation? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let current = readSidebarConversations(in: window, rowLimit: Self.newChatSidebarRowLimit)
            if let newlyAdded = current.first(where: { !previousIDs.contains($0.id) }) { return newlyAdded }
            if let selected = current.first(where: \.selected), !previousIDs.contains(selected.id) { return selected }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        return readSidebarConversations(in: window, rowLimit: Self.newChatSidebarRowLimit).first { !previousIDs.contains($0.id) }
    }

    internal static func verifyAndSelectSidebarConversation(
        convID: String, maxVerifyPolls: Int = 6, pollIntervalNanoseconds: UInt64 = 75_000_000,
        readState: @Sendable () async -> (conversations: [SidebarConversation], tempChatActive: Bool),
        expandSidebar: @Sendable () async throws -> Void,
        exitTemporaryChatIfActive: @Sendable () async throws -> Void,
        pressTargetButton: @Sendable () async -> Bool
    ) async throws {
        guard !convID.isEmpty, !convID.hasPrefix("pending-") else {
            throw DriverError.transientWindowLost("Cannot verify sidebar selection for unconfirmed conversation ID '\(convID)'.")
        }
        var stateSnap = await readState()
        if stateSnap.conversations.isEmpty { try await expandSidebar(); stateSnap = await readState() }
        if let existing = stateSnap.conversations.first(where: { $0.id == convID }), existing.selected, !stateSnap.tempChatActive { return }
        if stateSnap.tempChatActive {
            try? await exitTemporaryChatIfActive()
            stateSnap = await readState()
            if let existing = stateSnap.conversations.first(where: { $0.id == convID }), existing.selected, !stateSnap.tempChatActive { return }
        }
        var pressed = await pressTargetButton()
        if !pressed { try await expandSidebar(); pressed = await pressTargetButton() }
        guard pressed else { throw DriverError.conversationNotFound("Conversation '\(convID)' not found in Gemini.app sidebar.") }
        let polls = max(1, maxVerifyPolls)
        for idx in 0..<polls {
            try Task.checkCancellation()
            if pollIntervalNanoseconds > 0 { try await Task.sleep(nanoseconds: pollIntervalNanoseconds) }
            stateSnap = await readState()
            if let hit = stateSnap.conversations.first(where: { $0.id == convID }), hit.selected, !stateSnap.tempChatActive { return }
            if idx == polls / 2 {
                if stateSnap.tempChatActive { try? await exitTemporaryChatIfActive() }
                _ = await pressTargetButton()
            }
        }
        throw DriverError.transientWindowLost("Target conversation '\(convID)' could not be confirmed selected in Gemini.app sidebar (refusing cross-conversation DOM read).")
    }

    private func ensureConversationSelected(_ convID: String, in window: AXUIElement, pid: pid_t) async throws {
        let targetIdent = "sidebar.conversation.\(convID)"
        try await Self.verifyAndSelectSidebarConversation(
            convID: convID,
            readState: {
                let convs = self.readSidebarConversations(in: window, rowLimit: Self.sidebarOutlineRowLimit)
                let tempActive = (try? await self.detectTempChatActive(in: window)) ?? false
                return (convs, tempActive)
            },
            expandSidebar: { _ = try await self.ensureSidebarExpandedIfNeeded(in: window, pid: pid) },
            exitTemporaryChatIfActive: { try await self.ensureTemporaryChat(active: false, in: window, pid: pid) },
            pressTargetButton: {
                guard let btn = self.ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: Self.sidebarOutlineRowLimit, skipMessageListRows: true, matching: { $0.role == "AXButton" && $0.identifier == targetIdent }) else {
                    return false
                }
                let err = self.ax.press(btn)
                if err == .success || err == .attributeUnsupported || err == .cannotComplete {
                    await self.settleAfterAction(pid: pid, element: window, duration: 0.20)
                }
                return true
            }
        )
        await state.notePersistentConversationActive()
    }

    // MARK: - Live Element Finders & Popover Helpers

    private func readButtonLabel(_ element: AXUIElement) -> String {
        let node = ax.readShallowNode(element)
        return node.description ?? node.title ?? ""
    }

    private static let nonControlRoles: Set<String> = [kAXOutlineRole, "AXMenuBar", "AXMenuBarItem", "AXScrollBar"]

    private func findNewChatLiveButton(in window: AXUIElement) -> AXUIElement? {
        if let primary = ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isPrimaryNewChatNode($0) }) {
            return primary
        }
        return ax.findFirstElement(in: window, maxDepth: 8, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isFallbackNewChatHelpNode($0) })
    }

    private func findTempChatLiveButton(in window: AXUIElement) -> AXUIElement? {
        if let byID = ax.findFirstElement(in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.identifier == "tempChat_button" }) {
            return byID
        }
        return ax.findFirstElement(in: window, maxDepth: 7, outlineRowLimit: 1, skipMessageListRows: true) { node in
            guard node.role == "AXButton", node.identifier != "collapse_button" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return ["temporary chat", "exit temporary chat", "开启临时对话", "关闭临时对话"].contains(label)
        }
    }

    private func findModeLiveButton(_ mode: GeminiMode, in window: AXUIElement) -> AXUIElement? {
        if let rightPane = ax.findRightPaneElement(in: window),
           let inPane = ax.findFirstElement(in: rightPane, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isModeButton($0, mode: mode) }) {
            return inPane
        }
        return ax.findFirstElement(in: window, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true, skipRoles: Self.nonControlRoles, matching: { GeminiSelectors.isModeButton($0, mode: mode) })
    }

    private func findModelSelectorLiveButton(in splitGroup: AXUIElement) -> AXUIElement? {
        if let byID = ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.identifier == "tab_stop_model_selector" }) {
            return byID
        }
        return ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) { node in
            guard node.role == "AXButton" || node.role == "AXMenuButton" else { return false }
            let label = (node.primaryLabel ?? "").lowercased()
            return label.contains("choose model") || label.contains("select model") || label.contains("选择模型")
        }
    }

    private func findComposerLiveElement(in root: AXUIElement) -> AXUIElement? {
        let candidates = ax.findAllElements(in: root, maxDepth: 10, outlineRowLimit: 1, skipMessageListRows: true) { $0.role == "AXTextArea" || $0.role == "AXTextField" }
        return candidates.first(where: { el in
            let n = ax.readShallowNode(el)
            let label = (n.description ?? n.title ?? n.value ?? "").lowercased()
            return GeminiSelectors.composerPreferredNames.contains { label.contains($0) }
        }) ?? candidates.first
    }

    private func findSendLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) { node in
            if node.identifier == "send_button" { return true }
            guard node.role == "AXButton" else { return false }
            return ["send", "submit", "提交", "发送"].contains((node.primaryLabel ?? "").lowercased())
        }
    }

    private func findStopLiveButton(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: rightPane, maxDepth: 6, outlineRowLimit: 1, skipMessageListRows: true) { GeminiSelectors.isStopGeneratingButton($0) }
    }

    private func findMessageScrollAreaElement(in rightPane: AXUIElement) -> AXUIElement? {
        ax.findAllElements(in: rightPane, maxDepth: 2, outlineRowLimit: 1, skipMessageListRows: true) { $0.role == "AXScrollArea" }.last
    }

    private func findOpenPopover(in splitGroup: AXUIElement) -> AXUIElement? {
        ax.findFirstElement(in: splitGroup, maxDepth: 5, outlineRowLimit: 1, skipMessageListRows: true) { $0.role == "AXPopover" }
    }

    private func openModelPopover(msBtn: AXUIElement, in splitGroup: AXUIElement, pid: pid_t, allowUnhide: Bool = true, focusSnap: FocusSnapshot? = nil) async throws -> AXUIElement? {
        if let existing = findOpenPopover(in: splitGroup) { return existing }
        if allowUnhide, let app = ax.runningApp(), FocusGuard.isAppHidden(app) {
            try await unhidePreservingFocusIfNeeded(appEl: ax.appElement(for: app.processIdentifier), focusSnap: focusSnap)
        }
        _ = ax.press(msBtn)
        _ = await TurnObserver.waitForChange(pid: pid, element: splitGroup, timeout: 0.2)
        if let pop = findOpenPopover(in: splitGroup) { return pop }
        for _ in 0..<20 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 60_000_000)
            if let pop = findOpenPopover(in: splitGroup) { return pop }
        }
        return nil
    }

    private func waitForNestedPopover(inside tlBtn: AXUIElement, timeout: TimeInterval) async throws -> AXUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let pop = ax.findFirstElement(in: tlBtn, maxDepth: 3, outlineRowLimit: 1, skipMessageListRows: true, matching: { $0.role == "AXPopover" }) { return pop }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }

    private func waitForModelDescriptionChange(msBtn: AXUIElement, targetModel: String, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn)).model == targetModel { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func waitForModelLevelChange(msBtn: AXUIElement, targetLevel: String, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if GeminiSelectors.parseModelSelectorDescription(readButtonLabel(msBtn)).level == targetLevel { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func dismissModelPopoverSync(msBtn: AXUIElement, in splitGroup: AXUIElement) {
        if let popover = findOpenPopover(in: splitGroup), ax.cancel(popover) != .success { _ = ax.press(msBtn) }
    }

    private func closeModelPopoverIfOpen(msBtn: AXUIElement, in splitGroup: AXUIElement) async {
        for _ in 0..<2 {
            guard let popover = findOpenPopover(in: splitGroup) else { break }
            if ax.cancel(popover) != .success { _ = ax.press(msBtn) }
            for _ in 0..<4 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                if findOpenPopover(in: splitGroup) == nil { return }
            }
        }
    }

    private func settleAfterAction(pid: pid_t, element: AXUIElement, duration: TimeInterval) async {
        _ = await TurnObserver.waitForChange(pid: pid, element: element, timeout: duration)
    }

    private func makePromptPrefix(_ prompt: String) -> String? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(48))
    }
}
