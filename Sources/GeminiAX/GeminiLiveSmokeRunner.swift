@preconcurrency import ApplicationServices
import Foundation
import GDDCore

// MARK: - Non-Destructive Live Smoke (`gdd doctor --live-smoke`)

extension GeminiDriver {
    public struct LiveSmokeExecutionHooks: Sendable {
        public var sessionState: @Sendable () async -> SessionInteractiveState
        public var allowsLiveSmoke: @Sendable () async -> Bool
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
            allowsLiveSmoke: (@Sendable () async -> Bool)? = nil,
            isGeminiFrontmost: @escaping @Sendable () -> Bool,
            frontmostPID: @escaping @Sendable () -> Int32?,
            geminiPID: @escaping @Sendable () -> Int32?,
            step1PasteAndRestore:
                @escaping @Sendable () async throws -> (restored: Bool, detail: String),
            step2ImageToolAndAspectRatio: @escaping @Sendable () async throws -> String,
            step3BlankDraftAndSidebarScan: @escaping @Sendable () async throws -> String,
            step4StageAndSessionHealth:
                @escaping @Sendable () async throws -> (
                    snapshot: StageStatusSnapshot?, detail: String
                )
        ) {
            self.sessionState = sessionState
            self.allowsLiveSmoke = allowsLiveSmoke ?? { await sessionState() == .active }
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
        let preAllows = await hooks.allowsLiveSmoke()
        if let gated = LiveSmokeReport.evaluatePreflightGate(
            runningRuns: 0, queuedRuns: 0, needsApprovalRuns: 0, busySlots: 0,
            isGeminiFrontmost: hooks.isGeminiFrontmost(),
            sessionState: preSession,
            allowsLiveSmoke: preAllows)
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
        let postAllows = await hooks.allowsLiveSmoke()
        if focusStolen {
            notes.append("Focus steal detected during live-smoke.")
        }
        let allOK =
            steps.count == 4
            && steps.allSatisfy(\.ok)
            && !focusStolen
            && clipboardRestored
            && postSession == .active
            && postAllows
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
            let detail =
                rpcOutcome.payload["error"]?.stringValue ?? "Timed out waiting for gdd daemon."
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
        let localDriver = GeminiDriver(
            stageController: localStageMgr, stagePrefsStore: stagePrefsStore)
        let localReport: LiveSmokeReport
        if let runLocalFallback {
            localReport = await runLocalFallback(localDriver)
        } else if let exec = try? ToolExecutor(
            driver: localDriver, profileStateDir: customStateDir)
        {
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
        let preCap = await sessionExecutionCapability()
        if let gated = LiveSmokeReport.evaluatePreflightGate(
            runningRuns: 0, queuedRuns: 0, needsApprovalRuns: 0, busySlots: 0,
            isGeminiFrontmost: windowPositioner.isGeminiFrontmost(),
            sessionState: preCap.interactiveState,
            allowsLiveSmoke: preCap.allowsLiveSmoke)
        {
            return gated
        }
        guard ax.isAXTrusted() else {
            return LiveSmokeReport(
                ok: false, exitCode: 1, sessionState: preCap.interactiveState,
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
                window = try await ax.findMainWindow(
                    appEl: ax.appElement(for: pid), maxAttempts: 2)
                await state.setCachedWindow(AXElementHandle(window), pid: pid)
                if !windowPositioner.isGeminiFrontmost() { await parkWindowOnStageIfEnabled() }
            } catch {
                let errCap = await sessionExecutionCapability()
                return LiveSmokeReport(
                    ok: false, exitCode: 1, sessionState: errCap.interactiveState,
                    notes: ["Failed to prepare Gemini.app window: \(error.localizedDescription)"])
            }
            let winHandle = AXElementHandle(window)
            let appHandle = AXElementHandle(ax.appElement(for: pid))
            let resetDraft: @Sendable () async throws -> Void = {
                try await self.resetBlankAskDraftForLiveSmoke(
                    in: winHandle.element, appEl: appHandle.element, pid: pid)
            }
            let hooks = LiveSmokeExecutionHooks(
                sessionState: { (await self.sessionExecutionCapability()).interactiveState },
                allowsLiveSmoke: { (await self.sessionExecutionCapability()).allowsLiveSmoke },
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
                        atPath: tmpURL.path, in: winHandle.element, appEl: appHandle.element,
                        pid: pid)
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
                            "Blank draft cleanup incomplete "
                                + "(attachments=\(remAtt), draft=\(hasDraft)).")
                    }
                    let rows = self.readSidebarConversations(
                        in: winHandle.element, rowLimit: Self.sidebarOutlineRowLimit)
                    let readyCount = rows.filter { $0.ready || $0.needsAttention }.count
                    return "Blank draft clean; scanned \(rows.count) sidebar row(s) "
                        + "(ready=\(readyCount))"
                },
                step4StageAndSessionHealth: {
                    await self.parkWindowOnStageIfEnabled()
                    let liveCap = await self.sessionExecutionCapability()
                    let persistedPrefs =
                        self.stagePrefsStore?.loadPrefs() ?? StageUserPrefs(updatedAtMs: 0)
                    return try await Self.validateLiveSmokeStageHealth(
                        stageController: self.stageController,
                        persistedPrefs: persistedPrefs,
                        liveSession: liveCap.interactiveState,
                        allowsLiveSmoke: liveCap.allowsLiveSmoke)
                }
            )
            return await Self.executeLiveSmokeSteps(hooks: hooks)
        }
    }

    internal static func validateLiveSmokeStageHealth(
        stageController: (any StageControlling)?,
        persistedPrefs: StageUserPrefs,
        liveSession: SessionInteractiveState,
        allowsLiveSmoke: Bool = true
    ) async throws -> (snapshot: StageStatusSnapshot?, detail: String) {
        guard allowsLiveSmoke, liveSession == .active else {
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
