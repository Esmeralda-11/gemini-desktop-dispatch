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
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async
}

public extension GeminiDriving {
    func doctor(includeModels: Bool) async -> DoctorReport {
        await doctor(includeModels: includeModels, includeFolders: false)
    }

    /// Default signal wait falls back to sleeping `maxWait`; `GeminiDriver` overrides this
    /// with a real `AXObserver` wakeup so waiting catches completion in <50ms with minimal CPU.
    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        let ns = UInt64(max(0.01, maxWait) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: ns)
    }
}

/// Wave 1 placeholder driver used in headless tests.
public struct PlaceholderDriver: GeminiDriving {
    public init() {}

    public func doctor(includeModels: Bool, includeFolders: Bool = false) async -> DoctorReport {
        let appInstalled = FileManager.default.fileExists(atPath: "/Applications/Gemini.app")
            || FileManager.default.fileExists(
                atPath: NSString(string: "~/Applications/Gemini.app").expandingTildeInPath
            )
        let models = includeModels ? ["auto", "hydrogen", "neon", "carbon"] : []
        let levelsByModel: [String: [String]] = includeModels
            ? [
                "auto": [],
                "hydrogen": ["low", "medium", "high"],
                "neon": ["low", "medium", "high"],
                "carbon": ["low", "medium", "high"],
            ]
            : [:]
        return DoctorReport(
            ok: false,
            appInstalled: appInstalled,
            appRunning: false,
            axTrusted: false,
            focusPreserved: true,
            availableModels: models,
            availableLevelsByModel: levelsByModel,
            authorizedFolders: [],
            notes: [
                "PlaceholderDriver active."
            ]
        )
    }

    public func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        throw DriverError.notImplemented(
            "GeminiAX Accessibility driver is not wired yet (PlaceholderDriver)."
        )
    }

    public func read(_ conv: ConversationRef) async throws -> TurnState {
        throw DriverError.notImplemented(
            "GeminiAX Accessibility driver is not wired yet (PlaceholderDriver)."
        )
    }
}
