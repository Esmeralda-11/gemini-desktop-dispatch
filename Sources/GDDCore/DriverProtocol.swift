import Foundation

/// Execution mode inside Gemini.app.
public enum GeminiMode: String, Codable, Sendable, CaseIterable, Equatable {
    case ask
    case task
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
    public var appInstalled: Bool
    public var appRunning: Bool
    public var axTrusted: Bool
    public var focusPreserved: Bool
    public var availableModels: [String]
    public var availableLevelsByModel: [String: [String]]
    public var authorizedFolders: [AuthorizedFolderEntry]
    public var notes: [String]

    public init(
        ok: Bool,
        version: String = "4.1.0",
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
        switch self {
        case .transientWindowLost:
            return true
        default:
            return false
        }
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
        case .notImplemented(let msg),
             .unavailable(let msg),
             .submissionFailed(let msg),
             .transientWindowLost(let msg),
             .unauthorizedFolder(let msg),
             .conversationNotFound(let msg),
             .emptyResponse(let msg):
            return msg
        }
    }
}

/// Interface between `GDDCore` routing/MCP layers and the macOS `GeminiAX` driver.
public protocol GeminiDriving: Sendable {
    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport
    func submit(_ req: SubmitRequest) async throws -> SubmitResult
    func read(_ conv: ConversationRef) async throws -> TurnState
    func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>) async throws -> ConversationRef?
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async
    func currentAttachedFolderHint() async -> String?
    func isUserActivelyUsingGeminiForeground() async -> Bool
    func recallWindowToMainDisplay(reason: String) async
    func releaseRecallHold(reason: String?) async
    func parkWindowOnStageIfEnabled() async
    func rescueWindowIfOffscreen() async
}

public extension GeminiDriving {
    func doctor(includeModels: Bool) async -> DoctorReport {
        await doctor(includeModels: includeModels, includeFolders: false)
    }

    /// Resolves a temporary `"pending-..."` conversation ID against newly appeared sidebar conversation items.
    func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>) async throws -> ConversationRef? {
        nil
    }

    /// Default signal wait falls back to sleeping `maxWait`; `GeminiDriver` overrides this
    /// with a real `AXObserver` wakeup so waiting catches completion in <50ms with minimal CPU.
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        let ns = UInt64(max(0.01, maxWait) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: ns)
    }

    /// Default no-op batch focus scope; concrete drivers may override to coalesce focus/hide handling across batch launches.
    func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await body()
    }

    /// Zero-popover read-only hint of the folder currently attached in Gemini.app's Task composer.
    func currentAttachedFolderHint() async -> String? {
        nil
    }

    /// Returns `true` when the user is actively interacting with `Gemini.app` in the foreground
    /// (recent HID input or unsent draft text in the visible composer), signaling background tasks to yield.
    func isUserActivelyUsingGeminiForeground() async -> Bool {
        false
    }

    /// Recalls Gemini.app's primary window back onto the user's main display when human attention is required.
    func recallWindowToMainDisplay(reason: String) async {}

    /// Releases an active primary-display recall hold when its trigger clears (e.g. `"needs_approval"`).
    func releaseRecallHold(reason: String?) async {}

    /// Parks Gemini.app's primary window onto the active virtual stage display if enabled and online.
    func parkWindowOnStageIfEnabled() async {}

    /// Rescues Gemini.app's primary window onto the main display if its center drifted off all online screens.
    func rescueWindowIfOffscreen() async {}
}

/// Shared sanitizer preventing bare icon/status tokens (`"warning"`, `"error"`, `"警告"`, `"错误"`, SF Symbols,
/// or 1-char noise) from ever leaking into `TurnState.failed(reason:)` or `RunRecord.errorReason`.
public enum FailureReasonSanitizer {
    private static let vagueOrIconTokens: Set<String> = [
        "warning", "warnings", "warn",
        "error", "errors", "err",
        "alert", "info", "caution",
        "failed", "failure", "fail",
        "unknown", "none", "null", "nil", "n/a",
        "warning icon", "error icon", "alert icon", "info icon",
        "retry", "try again", "regenerate",
        "警告", "错误", "信息", "提示", "注意", "失败", "异常", "未知",
        "警告图标", "错误图标", "提示图标",
        "重试", "再试一次", "请重试", "重新生成",
    ]

    private static let sfSymbolPrefixes: [String] = [
        "exclamationmark.",
        "xmark.",
        "info.circle",
        "bolt.slash",
        "wifi.exclamationmark",
        "nosign",
    ]

    private static let vagueStripCharacterSet: CharacterSet = CharacterSet.whitespacesAndNewlines
        .union(.punctuationCharacters)
        .union(.symbols)
        .union(.controlCharacters)
        .union(.nonBaseCharacters)

    /// Returns `true` when `raw` carries zero actionable error substance (empty, pure symbols/punctuation,
    /// 1-character token, SF Symbol identifier, or bare icon/chrome label such as `"warning"` / `"警告"` / `"error"`).
    public static func isVagueOrIconOnly(_ raw: String) -> Bool {
        var withoutObj = raw
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["，键盘快捷键为", ", keyboard shortcut"] {
            if let range = withoutObj.range(of: marker, options: .caseInsensitive) {
                withoutObj = String(withoutObj[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard !withoutObj.isEmpty else { return true }

        let lowerFull = withoutObj.lowercased()
        if vagueOrIconTokens.contains(lowerFull) {
            return true
        }
        if sfSymbolPrefixes.contains(where: { lowerFull == $0 || lowerFull.hasPrefix($0) }) {
            return true
        }

        let core = withoutObj
            .replacingOccurrences(of: "\u{FE0F}", with: "")
            .replacingOccurrences(of: "\u{FE0E}", with: "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .trimmingCharacters(in: Self.vagueStripCharacterSet)
        guard !core.isEmpty else { return true }

        if core.count <= 1 {
            return true
        }

        let lowerCore = core.lowercased()
        if vagueOrIconTokens.contains(lowerCore) {
            return true
        }
        if sfSymbolPrefixes.contains(where: { lowerCore == $0 || lowerCore.hasPrefix($0) }) {
            return true
        }
        return false
    }

    /// Normalizes a failure reason string, replacing nil/empty/icon-only values with an actionable
    /// diagnostic fallback carrying stage and run/conversation context (never bare `"warning"` / `"error"`).
    public static func sanitize(
        _ raw: String?,
        stage: String = "turn",
        runId: String? = nil,
        slotId: String? = nil,
        conversationId: String? = nil,
        extraContext: String? = nil
    ) -> String {
        let cleaned = raw?
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleaned.isEmpty && !isVagueOrIconOnly(cleaned) {
            return cleaned
        }

        var fields: [String] = []
        let cleanStage = stage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanStage.isEmpty {
            fields.append("stage=\(cleanStage)")
        }
        if let slotId, !slotId.isEmpty, slotId != "claiming" {
            fields.append("slot=\(slotId)")
        }
        if let runId, !runId.isEmpty {
            fields.append("job=\(runId)")
        }
        if let conversationId, !conversationId.isEmpty {
            fields.append("conv=\(conversationId)")
        }
        if let extraContext, !extraContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fields.append(extraContext.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let suffix = fields.isEmpty ? "" : "; " + fields.joined(separator: ", ")
        return "Gemini.app reported a failure with no readable error text (桌面端错误视图无可读文案\(suffix))."
    }
}
