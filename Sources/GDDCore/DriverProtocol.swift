import Foundation

/// Execution mode inside Gemini.app.
public enum GeminiMode: String, Codable, Sendable, CaseIterable, Equatable {
    case ask, task
}

/// Reference to a Gemini.app conversation.
public struct ConversationRef: Codable, Sendable, Hashable, Equatable {
    public var id: String
    public var title: String?
    public var isTemporary: Bool

    public init(id: String, title: String? = nil, isTemporary: Bool = true) {
        self.id = id
        self.title = title
        self.isTemporary = isTemporary
    }
}

/// Request sent to a `GeminiDriving` implementation.
public struct SubmitRequest: Codable, Sendable, Equatable {
    public var prompt: String
    public var mode: GeminiMode
    public var model: String
    public var level: String?
    public var keepHistory: Bool
    public var folder: String?
    public var conversation: ConversationRef?
    public var approvalButton: String?

    public init(
        prompt: String,
        mode: GeminiMode = .ask,
        model: String = "hydrogen",
        level: String? = "low",
        keepHistory: Bool = false,
        folder: String? = nil,
        conversation: ConversationRef? = nil,
        approvalButton: String? = nil
    ) {
        self.prompt = prompt
        self.mode = mode
        self.model = model
        self.level = level
        self.keepHistory = keepHistory
        self.folder = folder
        self.conversation = conversation
        self.approvalButton = approvalButton
    }
}

/// Result returned when a prompt or reply is submitted to Gemini.app.
public struct SubmitResult: Codable, Sendable, Equatable {
    public var conversation: ConversationRef
    public var appliedModel: String
    public var appliedLevel: String?
    public var appliedMode: GeminiMode
    public var appliedFolder: String?
    public var note: String?

    public init(
        conversation: ConversationRef,
        appliedModel: String,
        appliedLevel: String? = nil,
        appliedMode: GeminiMode = .ask,
        appliedFolder: String? = nil,
        note: String? = nil
    ) {
        self.conversation = conversation
        self.appliedModel = appliedModel
        self.appliedLevel = appliedLevel
        self.appliedMode = appliedMode
        self.appliedFolder = appliedFolder
        self.note = note
    }
}

/// Authorized folder entry read zero-UI from macOS Gemini.app security-scoped bookmarks.
public struct AuthorizedFolderEntry: Codable, Sendable, Hashable, Equatable {
    public var path: String
    public var name: String

    public init(path: String, name: String? = nil) {
        self.path = path
        self.name = name ?? URL(fileURLWithPath: path).lastPathComponent
    }
}

/// Observed state of the active turn in a Gemini.app conversation.
public enum TurnState: Codable, Sendable, Equatable {
    case running(elapsed: TimeInterval)
    case needsApproval(prompt: String, buttons: [String])
    case done(markdown: String, steps: [String])
    case failed(reason: String)
}

/// Diagnostic report returned by `GeminiDriving.doctor(includeModels:includeFolders:)`.
public struct DoctorReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var version: String
    public var appInstalled, appRunning, axTrusted, focusPreserved: Bool
    public var availableModels: [String]
    public var availableLevelsByModel: [String: [String]]
    public var authorizedFolders: [AuthorizedFolderEntry]
    public var notes: [String]

    public init(
        ok: Bool,
        version: String = "5.0.0",
        appInstalled: Bool,
        appRunning: Bool,
        axTrusted: Bool,
        focusPreserved: Bool = true,
        availableModels: [String] = [],
        availableLevelsByModel: [String: [String]] = [:],
        authorizedFolders: [AuthorizedFolderEntry] = [],
        notes: [String] = []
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

/// Errors raised by `GeminiDriving` implementations.
public enum DriverError: Error, LocalizedError, Sendable, Equatable {
    case notImplemented(String)
    case unavailable(String)
    case submissionFailed(String)
    case transientWindowLost(String)
    case unauthorizedFolder(String)
    case conversationNotFound(String)
    case emptyResponse(String)

    public var isRecoverableTransient: Bool {
        if case .transientWindowLost = self { return true }
        return false
    }

    public var errorCode: String {
        switch self {
        case .notImplemented: return "NOT_IMPLEMENTED"
        case .unavailable: return "UNAVAILABLE"
        case .submissionFailed: return "SUBMISSION_FAILED"
        case .transientWindowLost: return "WINDOW_NOT_FOUND"
        case .unauthorizedFolder: return "FOLDER_NOT_AUTHORIZED"
        case .conversationNotFound: return "CONVERSATION_NOT_FOUND"
        case .emptyResponse: return "EMPTY_RESPONSE"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let msg), .unavailable(let msg), .submissionFailed(let msg),
             .transientWindowLost(let msg), .unauthorizedFolder(let msg),
             .conversationNotFound(let msg), .emptyResponse(let msg):
            return msg
        }
    }
}

/// Pure machine check for Gemini.app sidebar unread blue-dot suffix (`准备就绪` / `ready`).
public enum UnreadSidebarInspector {
    private static let trailingReadyRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,，]\s*)(?:准备就绪|ready)$"#,
        options: [.caseInsensitive]
    )

    public static func stripTrailingShortcutSuffix(_ raw: String) -> String {
        var cleaned = raw.replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["，键盘快捷键为", ", 键盘快捷键为", ", keyboard shortcut", "，keyboard shortcut"] {
            if let range = cleaned.range(of: marker, options: [.caseInsensitive, .backwards]) {
                cleaned = String(cleaned[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return cleaned
    }

    public static func hasUnreadReadySuffix(_ description: String) -> Bool {
        let cleaned = stripTrailingShortcutSuffix(description)
        guard !cleaned.isEmpty, let regex = trailingReadyRegex else { return false }
        let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        return regex.firstMatch(in: cleaned, options: [], range: range) != nil
    }
}

/// Interface between `GDDCore` routing/engine layers and the macOS `GeminiAX` driver.
public protocol GeminiDriving: Sendable {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport
    func submit(_ req: SubmitRequest) async throws -> SubmitResult
    func read(_ conv: ConversationRef) async throws -> TurnState
    func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>) async throws -> ConversationRef?
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async
    func currentAttachedFolderHint() async -> String?
    func isUserActivelyUsingGeminiForeground() async -> Bool
    func isGeminiWindowFrontmost() async -> Bool
    func hasRecallHold() async -> Bool
    func hasActiveTemporaryConversation() async -> Bool
    func recallWindowToMainDisplay(reason: String) async
    func releaseRecallHold(reason: String?) async
    func parkWindowOnStageIfEnabled() async
    func rescueWindowIfOffscreen() async
    func readSidebarConversationDescription(_ convId: String) async -> String?
    func pressSidebarConversation(_ convId: String) async -> Bool
    func pressBounceAwayForUnreadClear(excluding targetConvId: String) async -> Bool
    func pressBounceAwayForUnreadClear(excluding targetConvId: String, allowedManagedConvIds: Set<String>) async -> Bool
    func deleteManagedConversation(_ convId: String) async -> Bool
}

public extension GeminiDriving {
    func doctor(includeModels: Bool) async -> DoctorReport {
        await doctor(includeModels: includeModels, includeFolders: false)
    }

    func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>) async throws -> ConversationRef? {
        nil
    }

    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0.01, maxWait) * 1_000_000_000))
    }

    func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await body()
    }

    func currentAttachedFolderHint() async -> String? { nil }
    func isUserActivelyUsingGeminiForeground() async -> Bool { false }
    func isGeminiWindowFrontmost() async -> Bool { await isUserActivelyUsingGeminiForeground() }
    func hasRecallHold() async -> Bool { false }
    func hasActiveTemporaryConversation() async -> Bool { false }
    func recallWindowToMainDisplay(reason: String) async {}
    func releaseRecallHold(reason: String?) async {}
    func parkWindowOnStageIfEnabled() async {}
    func rescueWindowIfOffscreen() async {}
    func readSidebarConversationDescription(_ convId: String) async -> String? { nil }
    func pressSidebarConversation(_ convId: String) async -> Bool { false }
    func pressBounceAwayForUnreadClear(excluding targetConvId: String) async -> Bool { false }
    func pressBounceAwayForUnreadClear(excluding targetConvId: String, allowedManagedConvIds: Set<String>) async -> Bool {
        await pressBounceAwayForUnreadClear(excluding: targetConvId)
    }
    func deleteManagedConversation(_ convId: String) async -> Bool { false }
}

/// Shared sanitizer preventing bare icon/status tokens (`"warning"`, `"error"`, `"警告"`, `"错误"`, SF Symbols,
/// or 1-char noise) from ever leaking into `TurnState.failed(reason:)` or `RunRecord.errorReason`.
public enum FailureReasonSanitizer {
    private static let vagueOrIconTokens: Set<String> = [
        "warning", "warnings", "warn", "error", "errors", "err", "alert", "info", "caution",
        "failed", "failure", "fail", "unknown", "none", "null", "nil", "n/a",
        "warning icon", "error icon", "alert icon", "info icon", "retry", "try again", "regenerate",
        "警告", "错误", "信息", "提示", "注意", "失败", "异常", "未知",
        "警告图标", "错误图标", "提示图标", "重试", "再试一次", "请重试", "重新生成",
    ]
    private static let sfSymbolPrefixes = ["exclamationmark.", "xmark.", "info.circle", "bolt.slash", "wifi.exclamationmark", "nosign"]
    private static let vagueStripCharacterSet: CharacterSet = .whitespacesAndNewlines
        .union(.punctuationCharacters).union(.symbols).union(.controlCharacters).union(.nonBaseCharacters)

    public static func isVagueOrIconOnly(_ raw: String) -> Bool {
        let withoutObj = UnreadSidebarInspector.stripTrailingShortcutSuffix(raw)
        guard !withoutObj.isEmpty else { return true }
        let lowerFull = withoutObj.lowercased()
        if vagueOrIconTokens.contains(lowerFull) || sfSymbolPrefixes.contains(where: { lowerFull == $0 || lowerFull.hasPrefix($0) }) {
            return true
        }
        let core = withoutObj
            .replacingOccurrences(of: "\u{FE0F}", with: "")
            .replacingOccurrences(of: "\u{FE0E}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .trimmingCharacters(in: vagueStripCharacterSet)
        guard core.count > 1 else { return true }
        let lowerCore = core.lowercased()
        return vagueOrIconTokens.contains(lowerCore) || sfSymbolPrefixes.contains(where: { lowerCore == $0 || lowerCore.hasPrefix($0) })
    }

    public static func sanitize(
        _ raw: String?,
        stage: String = "turn",
        runId: String? = nil,
        slotId: String? = nil,
        conversationId: String? = nil,
        extraContext: String? = nil
    ) -> String {
        let cleaned = raw?.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleaned.isEmpty && !isVagueOrIconOnly(cleaned) { return cleaned }
        var fields: [String] = []
        let cleanStage = stage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanStage.isEmpty { fields.append("stage=\(cleanStage)") }
        if let slotId, !slotId.isEmpty, slotId != "claiming" { fields.append("slot=\(slotId)") }
        if let runId, !runId.isEmpty { fields.append("job=\(runId)") }
        if let conversationId, !conversationId.isEmpty { fields.append("conv=\(conversationId)") }
        if let extraContext, !extraContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fields.append(extraContext.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let suffix = fields.isEmpty ? "" : "; " + fields.joined(separator: ", ")
        return "Gemini.app reported a failure with no readable error text (桌面端错误视图无可读文案\(suffix))."
    }
}
