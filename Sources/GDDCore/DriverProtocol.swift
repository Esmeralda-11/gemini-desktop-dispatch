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

public struct SubmitRequest: Codable, Sendable, Equatable {
    public var prompt: String
    public var mode: GeminiMode
    public var model: String
    public var level: String?
    public var folder: String?
    public var conversation: ConversationRef?
    public var approvalButton: String?

    public init(
        prompt: String,
        mode: GeminiMode = .ask,
        model: String = "hydrogen",
        level: String? = "low",
        folder: String? = nil,
        conversation: ConversationRef? = nil,
        approvalButton: String? = nil
    ) {
        self.prompt = prompt
        self.mode = mode
        self.model = model
        self.level = level
        self.folder = folder
        self.conversation = conversation
        self.approvalButton = approvalButton
    }
}

public struct SubmitResult: Codable, Sendable, Equatable {
    public var conversation: ConversationRef, appliedModel: String, appliedLevel: String?, appliedMode: GeminiMode,
        appliedFolder: String?, note: String?
    public init(
        conversation: ConversationRef, appliedModel: String, appliedLevel: String? = nil,
        appliedMode: GeminiMode = .ask, appliedFolder: String? = nil, note: String? = nil
    ) {
        self.conversation = conversation
        self.appliedModel = appliedModel
        self.appliedLevel = appliedLevel
        self.appliedMode = appliedMode
        self.appliedFolder = appliedFolder
        self.note = note
    }
}

public struct AuthorizedFolderEntry: Codable, Sendable, Hashable, Equatable {
    public var path, name: String
    public init(path: String, name: String? = nil) {
        self.path = path
        self.name = name ?? URL(fileURLWithPath: path).lastPathComponent
    }
}

public enum TurnState: Codable, Sendable, Equatable {
    case running(elapsed: TimeInterval)
    case needsApproval(prompt: String, buttons: [String])
    case done(markdown: String, steps: [String])
    case failed(reason: String)
}

public struct DoctorReport: Codable, Sendable, Equatable {
    public var ok: Bool, version: String, appInstalled, appRunning, axTrusted, focusPreserved: Bool
    public var availableModels: [String], availableLevelsByModel: [String: [String]],
        authorizedFolders: [AuthorizedFolderEntry], notes: [String]
    public init(
        ok: Bool, version: String = "5.2.0", appInstalled: Bool, appRunning: Bool, axTrusted: Bool,
        focusPreserved: Bool = true, availableModels: [String] = [], availableLevelsByModel: [String: [String]] = [:],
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

public enum DriverError: Error, LocalizedError, Sendable, Equatable {
    case notImplemented(String)
    case unavailable(String)
    case submissionFailed(String)
    case transientWindowLost(String)
    case unauthorizedFolder(String)
    case conversationNotFound(String)
    case emptyResponse(String)
    public var isRecoverableTransient: Bool { if case .transientWindowLost = self { true } else { false } }
    public var errorCode: String {
        switch self {
        case .notImplemented: "NOT_IMPLEMENTED"
        case .unavailable: "UNAVAILABLE"
        case .submissionFailed: "SUBMISSION_FAILED"
        case .transientWindowLost: "WINDOW_NOT_FOUND"
        case .unauthorizedFolder: "FOLDER_NOT_AUTHORIZED"
        case .conversationNotFound: "CONVERSATION_NOT_FOUND"
        case .emptyResponse: "EMPTY_RESPONSE"
        }
    }
    public var errorDescription: String? {
        switch self {
        case .notImplemented(let m), .unavailable(let m), .submissionFailed(let m), .transientWindowLost(let m),
            .unauthorizedFolder(let m), .conversationNotFound(let m), .emptyResponse(let m):
            m
        }
    }
}

public enum UnreadSidebarInspector {
    private static let trailingReadyRegex = try? NSRegularExpression(
        pattern: #"(?:^|[,，]\s*)(?:准备就绪|ready)$"#, options: [.caseInsensitive])
    public static func stripTrailingShortcutSuffix(_ raw: String) -> String {
        var cleaned = raw.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["，键盘快捷键为", ", 键盘快捷键为", ", keyboard shortcut", "，keyboard shortcut"] {
            if let r = cleaned.range(of: marker, options: [.caseInsensitive, .backwards]) {
                cleaned = String(cleaned[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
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
    func submit(_ req: SubmitRequest) async throws -> SubmitResult
    func read(_ conv: ConversationRef) async throws -> TurnState
    func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>) async throws
        -> ConversationRef?
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async
    func currentAttachedFolderHint() async -> String?
    func isUserActivelyUsingGeminiForeground() async -> Bool
    func isGeminiWindowFrontmost() async -> Bool
    func hasRecallHold() async -> Bool
    func shouldDeferBackgroundSidebarCleanup() async -> Bool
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

extension GeminiDriving {
    public func doctor(includeModels: Bool) async -> DoctorReport {
        await doctor(includeModels: includeModels, includeFolders: false)
    }

    public func resolvePendingConversation(_ conv: ConversationRef, knownExistingConversationIds: Set<String>)
        async throws
        -> ConversationRef?
    { nil }

    public func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0.01, maxWait) * 1_000_000_000))
    }

    public func withBatchFocusScope<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await body()
    }

    public func currentAttachedFolderHint() async -> String? { nil }

    public func isUserActivelyUsingGeminiForeground() async -> Bool { false }

    public func isGeminiWindowFrontmost() async -> Bool { await isUserActivelyUsingGeminiForeground() }

    public func hasRecallHold() async -> Bool { false }

    public func shouldDeferBackgroundSidebarCleanup() async -> Bool { false }

    public func recallWindowToMainDisplay(reason: String) async {}

    public func releaseRecallHold(reason: String?) async {}

    public func parkWindowOnStageIfEnabled() async {}

    public func rescueWindowIfOffscreen() async {}

    public func readSidebarConversationDescription(_ convId: String) async -> String? { nil }

    public func pressSidebarConversation(_ convId: String) async -> Bool { false }

    public func pressBounceAwayForUnreadClear(excluding targetConvId: String) async -> Bool { false }

    public func pressBounceAwayForUnreadClear(excluding targetConvId: String, allowedManagedConvIds: Set<String>) async
        -> Bool
    { await pressBounceAwayForUnreadClear(excluding: targetConvId) }

    public func deleteManagedConversation(_ convId: String) async -> Bool { false }
}

public enum FailureReasonSanitizer {
    private static let vagueOrIconTokens: Set<String> = [
        "warning", "warnings", "warn", "error", "errors", "err", "alert", "info", "caution", "failed", "failure",
        "fail", "unknown", "none", "null", "nil", "n/a", "warning icon", "error icon", "alert icon", "info icon",
        "retry", "try again", "regenerate", "警告", "错误", "信息", "提示", "注意", "失败", "异常", "未知", "警告图标", "错误图标", "提示图标",
        "重试", "再试一次", "请重试", "重新生成",
    ]
    private static let sfSymbolPrefixes = [
        "exclamationmark.", "xmark.", "info.circle", "bolt.slash", "wifi.exclamationmark", "nosign",
    ]
    private static let vagueStripSet: CharacterSet = .whitespacesAndNewlines.union(.punctuationCharacters).union(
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
        let cleaned =
            raw?.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleaned.isEmpty && !isVagueOrIconOnly(cleaned) { return cleaned }
        let st = stage.trimmingCharacters(in: .whitespacesAndNewlines)
        let ex = extraContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fields = [
            st.isEmpty ? nil : "stage=\(st)",
            (slotId?.isEmpty == false && slotId != "claiming") ? "slot=\(slotId!)" : nil,
            (runId?.isEmpty == false) ? "job=\(runId!)" : nil,
            (conversationId?.isEmpty == false) ? "conv=\(conversationId!)" : nil, ex.isEmpty ? nil : ex,
        ].compactMap { $0 }
        return
            "Gemini.app reported a failure with no readable error text (桌面端错误视图无可读文案\(fields.isEmpty ? "" : "; " + fields.joined(separator: ", ")))."
    }
}
