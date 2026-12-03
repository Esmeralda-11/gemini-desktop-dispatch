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
    public var note: String?

    public init(
        conversation: ConversationRef,
        appliedModel: String,
        appliedLevel: String? = nil,
        note: String? = nil
    ) {
        self.conversation = conversation
        self.appliedModel = appliedModel
        self.appliedLevel = appliedLevel
        self.note = note
    }
}

/// Observed state of the active turn in a Gemini.app conversation.
public enum TurnState: Codable, Sendable, Equatable {
    case running(elapsed: TimeInterval)
    case needsApproval(prompt: String, buttons: [String])
    case done(markdown: String, steps: [String])
    case failed(reason: String)
}

/// Diagnostic report returned by `GeminiDriving.doctor(includeModels:)`.
public struct DoctorReport: Codable, Sendable, Equatable {
    public var ok: Bool
    public var appInstalled: Bool
    public var appRunning: Bool
    public var axTrusted: Bool
    public var availableModels: [String]
    public var availableLevelsByModel: [String: [String]]
    public var notes: [String]

    public init(
        ok: Bool,
        appInstalled: Bool,
        appRunning: Bool,
        axTrusted: Bool,
        availableModels: [String] = [],
        availableLevelsByModel: [String: [String]] = [:],
        notes: [String] = []
    ) {
        self.ok = ok
        self.appInstalled = appInstalled
        self.appRunning = appRunning
        self.axTrusted = axTrusted
        self.availableModels = availableModels
        self.availableLevelsByModel = availableLevelsByModel
        self.notes = notes
    }
}

/// Errors raised by `GeminiDriving` implementations.
public enum DriverError: Error, LocalizedError, Sendable, Equatable {
    case notImplemented(String)
    case unavailable(String)
    case submissionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let msg),
             .unavailable(let msg),
             .submissionFailed(let msg):
            return msg
        }
    }
}

/// Interface between `GDDCore` routing/MCP layers and the macOS `GeminiAX` driver.
public protocol GeminiDriving: Sendable {
    func doctor(includeModels: Bool) async -> DoctorReport
    func submit(_ req: SubmitRequest) async throws -> SubmitResult
    func read(_ conv: ConversationRef) async throws -> TurnState
}

/// Wave 1 placeholder driver used until `ax-author` wires `GeminiDriver` from `GeminiAX` in Wave 2.
public struct PlaceholderDriver: GeminiDriving {
    public init() {}

    public func doctor(includeModels: Bool) async -> DoctorReport {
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
            availableModels: models,
            availableLevelsByModel: levelsByModel,
            notes: [
                "Wave 1 PlaceholderDriver active; GeminiAX Accessibility driver will be wired in Wave 2."
            ]
        )
    }

    public func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        throw DriverError.notImplemented(
            "GeminiAX Accessibility driver is not wired yet (Wave 1 PlaceholderDriver)."
        )
    }

    public func read(_ conv: ConversationRef) async throws -> TurnState {
        throw DriverError.notImplemented(
            "GeminiAX Accessibility driver is not wired yet (Wave 1 PlaceholderDriver)."
        )
    }
}
