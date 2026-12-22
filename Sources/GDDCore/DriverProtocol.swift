import Foundation

public enum GeminiMode: String, Codable, Sendable, CaseIterable, Equatable { case ask, task }

public struct ConversationRef: Codable, Sendable, Hashable, Equatable {
    public var id: String
    public var title: String?

    public init(id: String, title: String? = nil) {
        self.id = id
        self.title = title
    }
}

public struct ImageGenerationOptions: Codable, Sendable, Equatable {
    public var aspectRatio: String?
    public var inputFiles: [String]

    public init(
        aspectRatio: String? = nil,
        inputFiles: [String] = []
    ) {
        self.aspectRatio = aspectRatio
        self.inputFiles = inputFiles
    }
}

public struct SidebarReadySnapshot: Codable, Sendable, Equatable {
    public var readyIds: Set<String>
    public var selectedId: String?

    public init(readyIds: Set<String> = [], selectedId: String? = nil) {
        self.readyIds = readyIds
        self.selectedId = selectedId
    }
}

public struct ExtractedImageResult: Codable, Sendable, Equatable {
    public var savedTo: String
    public var width: Int
    public var height: Int
    public var byteCount: Int
    public var sha256Prefix: String

    public init(
        savedTo: String,
        width: Int,
        height: Int,
        byteCount: Int,
        sha256Prefix: String
    ) {
        self.savedTo = savedTo
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.sha256Prefix = sha256Prefix
    }
}

public struct SidebarSweepOutcome: Codable, Sendable, Equatable {
    public var deletedIds: [String]
    public var alreadyMissingIds: [String]
    public var notVisibleInSidebarIds: [String]
    public var failedOrYieldedIds: [String]

    public init(
        deletedIds: [String] = [],
        alreadyMissingIds: [String] = [],
        notVisibleInSidebarIds: [String] = [],
        failedOrYieldedIds: [String] = []
    ) {
        self.deletedIds = deletedIds
        self.alreadyMissingIds = alreadyMissingIds
        self.notVisibleInSidebarIds = notVisibleInSidebarIds
        self.failedOrYieldedIds = failedOrYieldedIds
    }
}

public struct SubmitRequest: Codable, Sendable, Equatable {
    public var prompt: String
    public var mode: GeminiMode
    public var model: String
    public var level: String?
    public var folder: String?
    public var conversation: ConversationRef?
    public var approvalButton: String?
    public var imageGen: ImageGenerationOptions?
    public var referenceImages: [String]
    public var clearImageGenTool: Bool
    public var connectedApp: String?

    public var effectiveReferenceImages: [String] {
        var combined: [String] = []
        var seen: Set<String> = []
        for path in (imageGen?.inputFiles ?? []) + referenceImages {
            if seen.insert(path).inserted { combined.append(path) }
        }
        return combined
    }

    public init(
        prompt: String,
        mode: GeminiMode = .ask,
        model: String = "hydrogen",
        level: String? = "low",
        folder: String? = nil,
        conversation: ConversationRef? = nil,
        approvalButton: String? = nil,
        imageGen: ImageGenerationOptions? = nil,
        referenceImages: [String] = [],
        clearImageGenTool: Bool = false,
        connectedApp: String? = nil
    ) {
        self.prompt = prompt
        self.mode = mode
        self.model = model
        self.level = level
        self.folder = folder
        self.conversation = conversation
        self.approvalButton = approvalButton
        self.imageGen = imageGen
        self.referenceImages = referenceImages
        self.clearImageGenTool = clearImageGenTool
        self.connectedApp = connectedApp
    }
}

public struct SubmitResult: Codable, Sendable, Equatable {
    public var conversation: ConversationRef
    public var appliedModel: String
    public var appliedLevel: String?
    public var appliedMode: GeminiMode
    public var appliedFolder: String?
    public var note: String?
    public var beforeImageCardCount: Int?

    public init(
        conversation: ConversationRef,
        appliedModel: String,
        appliedLevel: String? = nil,
        appliedMode: GeminiMode = .ask,
        appliedFolder: String? = nil,
        note: String? = nil,
        beforeImageCardCount: Int? = nil
    ) {
        self.conversation = conversation
        self.appliedModel = appliedModel
        self.appliedLevel = appliedLevel
        self.appliedMode = appliedMode
        self.appliedFolder = appliedFolder
        self.note = note
        self.beforeImageCardCount = beforeImageCardCount
    }
}

public struct AuthorizedFolderEntry: Codable, Sendable, Hashable, Equatable {
    public var path: String
    public var name: String

    public init(path: String, name: String? = nil) {
        self.path = path
        self.name = name ?? path.fileURL.lastPathComponent
    }
}

public enum TurnState: Codable, Sendable, Equatable {
    case running(elapsed: TimeInterval)
    case needsApproval(prompt: String, buttons: [String])
    case done(markdown: String, steps: [String], imageCardCount: Int = 0)
    case failed(reason: String)
}

public enum SessionInteractiveState: String, Codable, Sendable, Equatable {
    case active
    case displayAsleepUnlocked = "display_asleep_unlocked"
    case screenLocked = "screen_locked"
}

public struct SessionExecutionCapability: Codable, Sendable, Equatable {
    public var readiness: StageSessionReadiness

    public init(readiness: StageSessionReadiness = StageSessionReadiness()) {
        self.readiness = readiness
    }

    public init(
        interactiveState: SessionInteractiveState,
        isSystemSleepingOrDarkWake: Bool = false,
        isStageParkedForHeadlessOrAsleepUI: Bool = false
    ) {
        self.readiness = StageSessionReadiness(
            interactiveState: interactiveState,
            isSystemSleepingOrDarkWake: isSystemSleepingOrDarkWake,
            isStageParkedForHeadlessOrAsleepUI: isStageParkedForHeadlessOrAsleepUI
        )
    }

    public var interactiveState: SessionInteractiveState { readiness.interactiveState }
    private var isInteractiveActive: Bool {
        !readiness.isSystemSleepingOrDarkWake && readiness.interactiveState == .active
    }
    public var allowsFileBusHarvest: Bool {
        !readiness.isSystemSleepingOrDarkWake && readiness.interactiveState != .screenLocked
    }
    public var allowsUIAutomation: Bool {
        guard !readiness.isSystemSleepingOrDarkWake else { return false }
        return switch readiness.interactiveState {
        case .active: true
        case .displayAsleepUnlocked: readiness.isStageParkedForHeadlessOrAsleepUI
        case .screenLocked: false
        }
    }
    public var allowsDisplayTopologyMutation: Bool { isInteractiveActive }
    public var allowsStaleReap: Bool { isInteractiveActive }
    public var allowsLiveSmoke: Bool { isInteractiveActive }

    public func uiAutomationBlockedError(
        context: String, detail: String? = nil
    ) -> (error: DriverError, skippedReason: String)? {
        let suffix = detail.map { "; \($0)" } ?? "."
        if readiness.interactiveState == .screenLocked {
            return (
                .sessionScreenLocked("\(context) paused while macOS session is locked\(suffix)"),
                "session_screen_locked"
            )
        }
        if readiness.isSystemSleepingOrDarkWake {
            return (
                .sessionSystemSleep(
                    "\(context) paused while macOS is in system sleep or DarkWake\(suffix)"),
                "session_system_sleep"
            )
        }
        if !allowsUIAutomation {
            return (
                .sessionDisplayAsleepUnparked(
                    "\(context) paused while displays are asleep without an online virtual stage\(suffix)"
                ),
                "session_display_asleep_unparked"
            )
        }
        return nil
    }
}

public enum LiveSmokeSkipReason: String, Codable, Sendable, Equatable {
    case skippedBusySlots = "skipped_busy_slots"
    case skippedUserFrontmost = "skipped_user_frontmost"
    case skippedSessionInactive = "skipped_session_inactive"
}

public struct LiveSmokeStepResult: Codable, Sendable, Equatable {
    public var name: String
    public var ok: Bool
    public var detail: String?

    public init(name: String, ok: Bool, detail: String? = nil) {
        self.name = name
        self.ok = ok
        self.detail = detail
    }
}

public struct LiveSmokeReport: Codable, Sendable, Equatable {
    public static let skippedExitCode: Int32 = 2
    public var ok: Bool
    public var skipped: Bool
    public var skipReason: LiveSmokeSkipReason?
    public var exitCode: Int32
    public var sessionState: SessionInteractiveState
    public var initialFrontmostPID: Int32?
    public var finalFrontmostPID: Int32?
    public var focusStolen: Bool
    public var clipboardRestored: Bool
    public var sendClicked: Bool
    public var steps: [LiveSmokeStepResult]
    public var stageStatus: StageStatusSnapshot?
    public var notes: [String]

    public init(
        ok: Bool,
        skipped: Bool = false,
        skipReason: LiveSmokeSkipReason? = nil,
        exitCode: Int32? = nil,
        sessionState: SessionInteractiveState = .active,
        initialFrontmostPID: Int32? = nil,
        finalFrontmostPID: Int32? = nil,
        focusStolen: Bool = false,
        clipboardRestored: Bool = false,
        sendClicked: Bool = false,
        steps: [LiveSmokeStepResult] = [],
        stageStatus: StageStatusSnapshot? = nil,
        notes: [String] = []
    ) {
        self.ok = ok
        self.skipped = skipped
        self.skipReason = skipReason
        self.exitCode = exitCode ?? (skipped ? Self.skippedExitCode : (ok ? 0 : 1))
        self.sessionState = sessionState
        self.initialFrontmostPID = initialFrontmostPID
        self.finalFrontmostPID = finalFrontmostPID
        self.focusStolen = focusStolen
        self.clipboardRestored = clipboardRestored
        self.sendClicked = sendClicked
        self.steps = steps
        self.stageStatus = stageStatus
        self.notes = notes
    }

    public static func evaluatePreflightGate(
        runningRuns: Int, queuedRuns: Int, needsApprovalRuns: Int, busySlots: Int,
        isGeminiFrontmost: Bool, sessionState: SessionInteractiveState, allowsLiveSmoke: Bool = true
    ) -> LiveSmokeReport? {
        func skip(_ reason: LiveSmokeSkipReason, _ note: String) -> LiveSmokeReport {
            LiveSmokeReport(
                ok: false, skipped: true, skipReason: reason, exitCode: skippedExitCode,
                sessionState: sessionState, notes: [note])
        }
        if !allowsLiveSmoke || sessionState != .active {
            return skip(.skippedSessionInactive, "Skipped live-smoke: session state is '\(sessionState.rawValue)'.")
        }
        if runningRuns > 0 || queuedRuns > 0 || needsApprovalRuns > 0 || busySlots > 0 {
            let counts =
                "running=\(runningRuns), queued=\(queuedRuns), "
                + "needs_approval=\(needsApprovalRuns), busy_slots=\(busySlots)"
            return skip(.skippedBusySlots, "Skipped live-smoke due to active workload or busy slots (\(counts)).")
        }
        if isGeminiFrontmost {
            return skip(.skippedUserFrontmost, "Skipped live-smoke because Gemini.app is frontmost.")
        }
        return nil
    }

    public func toJSON(version: String, executionMode: String) -> JSONValue {
        var obj: [String: JSONValue] = [
            "ok": .bool(ok),
            "skipped": .bool(skipped),
            "skip_reason": skipReason.map { .string($0.rawValue) } ?? .null,
            "exit_code": .int(Int(exitCode)),
            "version": .string(version),
            "scope": "doctor",
            "live_smoke": true,
            "execution_mode": .string(executionMode),
            "session_state": .string(sessionState.rawValue),
            "initial_frontmost_pid": initialFrontmostPID.map { .int(Int($0)) } ?? .null,
            "final_frontmost_pid": finalFrontmostPID.map { .int(Int($0)) } ?? .null,
            "focus_stolen": .bool(focusStolen),
            "clipboard_restored": .bool(clipboardRestored),
            "send_clicked": .bool(sendClicked),
            "steps": .array(
                steps.map { step in
                    .object([
                        "name": .string(step.name),
                        "ok": .bool(step.ok),
                        "detail": step.detail.map(JSONValue.string) ?? .null,
                    ])
                }),
            "notes": .strings(notes.map(Security.scrubSecrets)),
        ]
        if let stageStatus, let stageJSON = try? JSONValue.fromEncodable(stageStatus) {
            obj["stage_status"] = stageJSON
        }
        return .object(obj)
    }
}

public struct DoctorReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String
    public var appInstalled: Bool
    public var appRunning: Bool
    public var axTrusted: Bool
    public var focusPreserved: Bool
    public var availableModels: [String]
    public var availableLevelsByModel: [String: [String]]
    public var authorizedFolders: [AuthorizedFolderEntry]
    public var notes: [String]

    public init(
        ok: Bool, version: String = Tools.version, appInstalled: Bool, appRunning: Bool, axTrusted: Bool,
        focusPreserved: Bool = true, availableModels: [String] = [],
        availableLevelsByModel: [String: [String]] = [:],
        authorizedFolders: [AuthorizedFolderEntry] = [], notes: [String] = []
    ) {
        self.ok = ok
        self.version = version
        self.appInstalled = appInstalled
        self.appRunning = appRunning
        self.axTrusted = axTrusted
        self.focusPreserved = focusPreserved
        self.availableModels = availableModels
        self.availableLevelsByModel = availableLevelsByModel
        self.authorizedFolders = authorizedFolders
        self.notes = notes
    }
}

public protocol RetryableImageExtractError: Error {
    var isRetryableImageExtract: Bool { get }
}

public enum DriverError: Error, LocalizedError, RetryableImageExtractError, Sendable, Equatable {
    case notImplemented(String)
    case unavailable(String)
    case submissionFailed(String)
    case transientWindowLost(String)
    case windowBlockedByModal(String)
    case unauthorizedFolder(String)
    case conversationNotFound(String)
    case emptyResponse(String)
    case connectedAppUnavailable(String)
    case sessionScreenLocked(String)
    case sessionSystemSleep(String)
    case sessionDisplayAsleepUnparked(String)

    public var isRecoverableTransient: Bool {
        switch self {
        case .transientWindowLost, .windowBlockedByModal: true
        default: false
        }
    }

    public var isRecoverableSessionPause: Bool {
        switch self {
        case .sessionScreenLocked, .sessionSystemSleep, .sessionDisplayAsleepUnparked: true
        default: false
        }
    }

    public var isRetryableImageExtract: Bool {
        guard case .submissionFailed(let message) = self else { return false }
        let lower = message.lowercased()
        return lower.contains("clipboard did not receive image data after copy action")
            || lower.contains("copy image menu item not found")
            || lower.contains("smaller than minimum short edge")
    }

    public var errorCode: String {
        switch self {
        case .notImplemented: "NOT_IMPLEMENTED"
        case .unavailable: "UNAVAILABLE"
        case .submissionFailed: "SUBMISSION_FAILED"
        case .transientWindowLost: "WINDOW_NOT_FOUND"
        case .windowBlockedByModal: "WINDOW_BLOCKED_BY_MODAL"
        case .unauthorizedFolder: "FOLDER_NOT_AUTHORIZED"
        case .conversationNotFound: "CONVERSATION_NOT_FOUND"
        case .emptyResponse: "EMPTY_RESPONSE"
        case .connectedAppUnavailable: "CONNECTED_APP_UNAVAILABLE"
        case .sessionScreenLocked: "SESSION_SCREEN_LOCKED"
        case .sessionSystemSleep: "SESSION_SYSTEM_SLEEP"
        case .sessionDisplayAsleepUnparked: "SESSION_DISPLAY_ASLEEP_UNPARKED"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let m), .unavailable(let m), .submissionFailed(let m),
            .transientWindowLost(let m), .windowBlockedByModal(let m),
            .unauthorizedFolder(let m), .conversationNotFound(let m), .emptyResponse(let m),
            .connectedAppUnavailable(let m), .sessionScreenLocked(let m),
            .sessionSystemSleep(let m), .sessionDisplayAsleepUnparked(let m):
            m
        }
    }
}

public enum UnreadSidebarInspector {
    private static let trailingReadyRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,，]\s*)(?:准备就绪|ready)$"#, options: [.caseInsensitive])
    public static func stripTrailingShortcutSuffix(_ raw: String) -> String {
        var cleaned = raw.replacingOccurrences(of: "\u{FFFC}", with: "").trimmed
        for marker in ["，键盘快捷键为", ", 键盘快捷键为", ", keyboard shortcut", "，keyboard shortcut"] {
            if let r = cleaned.range(of: marker, options: [.caseInsensitive, .backwards]) {
                cleaned = String(cleaned[..<r.lowerBound]).trimmed
            }
        }
        return cleaned
    }

    public static func hasUnreadReadySuffix(_ description: String) -> Bool {
        let cleaned = stripTrailingShortcutSuffix(description)
        return !cleaned.isEmpty
            && (trailingReadyRegex?.firstMatch(
                in: cleaned, range: NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)) != nil)
    }
}

public protocol GeminiDriving: Sendable {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport
    func readAuthorizedFolders() async -> [AuthorizedFolderEntry]
    func submit(_ req: SubmitRequest) async throws -> SubmitResult
    func read(_ conv: ConversationRef) async throws -> TurnState
    func resolvePendingConversation(
        _ conv: ConversationRef, knownExistingConversationIds: Set<String>
    ) async throws
        -> ConversationRef?
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async
    func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T
    func currentAttachedFolderHint() async -> String?
    func isUserActivelyUsingGeminiForeground() async -> Bool
    func isGeminiWindowFrontmost() async -> Bool
    func hasRecallHold() async -> Bool
    func hasOpenBlockingWindowModal() async -> Bool
    func hasBlockingWindowModalOrRecallHold() async -> Bool
    func isGeminiParkedOnVirtualStage() async -> Bool
    func isWindowUnparkedOnMainWithStageEnabled() async -> Bool
    func recallWindowToMainDisplay(reason: String) async
    func releaseRecallHold(reason: String?) async
    func parkWindowOnStageIfEnabled() async
    func rescueWindowIfOffscreen() async
    func sweepManagedConversationsInSidebar(
        targetIds: [String],
        allowScroll: Bool,
        maxDeletes: Int?,
        canDelete: (@Sendable (String) async -> Bool)?,
        shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarSweepOutcome
    func extractLatestImage(
        _ conv: ConversationRef,
        beforeCardCount: Int,
        outputPath: String,
        minShortEdge: Int
    ) async throws -> ExtractedImageResult
    func listReadySidebarConversationIds() async throws -> Set<String>
    func readSidebarReadySnapshot() async -> SidebarReadySnapshot
    func prepareForClipboardOperation() async throws
    func stopTurn(_ conversationId: String) async -> Bool
    func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool
    func isConversationGenerating(_ conversationId: String) async -> Bool
    func probeConversationGeneration(_ conversationId: String) async -> ConversationGenerationProbe
    func dismissOrphanSidebarDeleteModals() async -> Int
    func sessionInteractiveState() async -> SessionInteractiveState
    func sessionExecutionCapability() async -> SessionExecutionCapability
    func runLiveSmoke() async -> LiveSmokeReport
}

public enum ConversationGenerationProbe: Sendable, Equatable {
    case generating
    case notGenerating
    case deferredForeground
    case indeterminate(reason: String)
}

extension GeminiDriving {
    public func doctor(includeModels: Bool) async -> DoctorReport {
        await doctor(includeModels: includeModels, includeFolders: false)
    }

    public func readAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        await doctor(includeModels: false, includeFolders: true).authorizedFolders
    }

    public func resolvePendingConversation(
        _ conv: ConversationRef, knownExistingConversationIds: Set<String>
    ) async throws -> ConversationRef? { nil }

    public func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0.01, maxWait) * 1_000_000_000))
    }

    public func withBatchFocusScope<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async throws -> T { try await body() }

    public func currentAttachedFolderHint() async -> String? { nil }
    public func isUserActivelyUsingGeminiForeground() async -> Bool { false }
    public func isGeminiWindowFrontmost() async -> Bool { await isUserActivelyUsingGeminiForeground() }
    public func hasRecallHold() async -> Bool { false }
    public func hasOpenBlockingWindowModal() async -> Bool { false }

    public func hasBlockingWindowModalOrRecallHold() async -> Bool {
        if await hasRecallHold() { return true }
        return await hasOpenBlockingWindowModal()
    }

    public func isGeminiParkedOnVirtualStage() async -> Bool { false }
    public func isWindowUnparkedOnMainWithStageEnabled() async -> Bool { false }
    public func recallWindowToMainDisplay(reason: String) async {}
    public func releaseRecallHold(reason: String?) async {}
    public func parkWindowOnStageIfEnabled() async {}
    public func rescueWindowIfOffscreen() async {}

    public func sweepManagedConversationsInSidebar(
        targetIds: [String], allowScroll: Bool, maxDeletes: Int?,
        canDelete: (@Sendable (String) async -> Bool)?, shouldAbort: (@Sendable () async -> Bool)?
    ) async -> SidebarSweepOutcome { SidebarSweepOutcome(failedOrYieldedIds: targetIds) }

    public func extractLatestImage(
        _ conv: ConversationRef, beforeCardCount: Int, outputPath: String, minShortEdge: Int
    ) async throws -> ExtractedImageResult {
        throw DriverError.notImplemented("Image extraction is not supported by this driver.")
    }

    public func listReadySidebarConversationIds() async throws -> Set<String> { [] }

    public func readSidebarReadySnapshot() async -> SidebarReadySnapshot {
        SidebarReadySnapshot(readyIds: (try? await listReadySidebarConversationIds()) ?? [], selectedId: nil)
    }

    public func prepareForClipboardOperation() async throws {}
    public func stopTurn(_ conversationId: String) async -> Bool { true }
    public func stopTurn(_ conversationId: String, allowUnminimize: Bool) async -> Bool {
        await stopTurn(conversationId)
    }
    public func isConversationGenerating(_ conversationId: String) async -> Bool { false }
    public func probeConversationGeneration(_ conversationId: String) async -> ConversationGenerationProbe {
        await isConversationGenerating(conversationId) ? .generating : .notGenerating
    }
    public func dismissOrphanSidebarDeleteModals() async -> Int { 0 }
    public func sessionInteractiveState() async -> SessionInteractiveState { .active }
    public func sessionExecutionCapability() async -> SessionExecutionCapability {
        SessionExecutionCapability(interactiveState: await sessionInteractiveState())
    }
    public func runLiveSmoke() async -> LiveSmokeReport {
        LiveSmokeReport(ok: false, exitCode: 1, notes: ["Live smoke is not implemented by this driver."])
    }
}

public enum FailureReasonSanitizer {
    private static let vagueOrIconTokens: Set<String> = [
        "warning", "warnings", "warn", "error", "errors", "err", "alert", "info", "caution", "failed",
        "failure",
        "fail", "unknown", "none", "null", "nil", "n/a", "warning icon", "error icon", "alert icon",
        "info icon",
        "retry", "try again", "regenerate", "警告", "错误", "信息", "提示", "注意", "失败", "异常", "未知", "警告图标",
        "错误图标", "提示图标",
        "重试", "再试一次", "请重试", "重新生成",
    ]
    private static let sfSymbolPrefixes = [
        "exclamationmark.", "xmark.", "info.circle", "bolt.slash", "wifi.exclamationmark", "nosign",
    ]
    private static let vagueStripSet: CharacterSet = .whitespacesAndNewlines.union(
        .punctuationCharacters
    ).union(
        .symbols
    ).union(.controlCharacters).union(.nonBaseCharacters)
    public static func isVagueOrIconOnly(_ raw: String) -> Bool {
        let withoutObj = UnreadSidebarInspector.stripTrailingShortcutSuffix(raw)
        let lowerFull = withoutObj.lowercased()
        if withoutObj.isEmpty || vagueOrIconTokens.contains(lowerFull)
            || sfSymbolPrefixes.contains(where: { lowerFull == $0 || lowerFull.hasPrefix($0) })
        {
            return true
        }
        let core = ["\u{FE0F}", "\u{FE0E}", "\u{200B}", "\u{200D}"].reduce(withoutObj) {
            $0.replacingOccurrences(of: $1, with: "")
        }.trimmingCharacters(in: vagueStripSet)
        let lc = core.lowercased()
        return core.count <= 1 || vagueOrIconTokens.contains(lc)
            || sfSymbolPrefixes.contains(where: { lc == $0 || lc.hasPrefix($0) })
    }

    public static func sanitize(
        _ raw: String?, stage: String = "turn", runId: String? = nil, slotId: String? = nil,
        conversationId: String? = nil, extraContext: String? = nil
    ) -> String {
        let cleaned = raw?.replacingOccurrences(of: "\u{FFFC}", with: "").trimmed ?? ""
        if !cleaned.isEmpty && !isVagueOrIconOnly(cleaned) { return cleaned }
        let st = stage.trimmed
        let ex = extraContext?.trimmed ?? ""
        let fields = [
            st.isEmpty ? nil : "stage=\(st)",
            slotId.flatMap { (!$0.isEmpty && $0 != "claiming") ? "slot=\($0)" : nil },
            runId.flatMap { !$0.isEmpty ? "job=\($0)" : nil },
            conversationId.flatMap { !$0.isEmpty ? "conv=\($0)" : nil },
            ex.isEmpty ? nil : ex,
        ].compactMap { $0 }
        return
            "Gemini.app reported a failure with no readable error text (桌面端错误视图无可读文案\(fields.isEmpty ? "" : "; " + fields.joined(separator: ", ")))."
    }
}
