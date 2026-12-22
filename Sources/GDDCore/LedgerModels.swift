import Foundation

public enum RunStatus: String, Codable, Sendable, Equatable {
    case queued, running
    case needsApproval = "needs_approval"
    case done, failed, cancelled
    public var isTerminal: Bool { self == .done || self == .failed || self == .cancelled }
}

public enum DeliveryState: String, Codable, Sendable, Equatable {
    case running = "running"
    case pendingDelivery = "pending_delivery"
    case delivered = "delivered"
}

public enum RunStrategyKind: String, Codable, Sendable, Equatable {
    case ask = "ask"
    case askImage = "ask_image"
    case slotGit = "slot_git"
    case slotPack = "slot_pack"
    case slotReadOnly = "slot_readonly"
    public var usesSlot: Bool { self == .slotGit || self == .slotPack || self == .slotReadOnly }
}

public struct QueuedTaskSpec: Codable, Sendable, Equatable {
    public var prompt: String
    public var files: [ContextFileSpec] = []
    public var repoDir: String?
    public var sourceRepo: String?
    public var diff: String?
    public var slotMode: String = "pack"
    public var verifyProfile: String = "none"
    public var reviewGate: Bool = false
    public var roleLabel: String?
    public var attachDiff: Bool = false
    public var model: String = "carbon"
    public var mode: GeminiMode = .task
    public var strategy: RunStrategyKind = .slotPack
    public var outputFile: String?
    public var note: String?
    public var restoreSnapshotPath: String?
    public var level: String?
    public var folder: String?
    public var aspectRatio: String?
    public var inputFiles: [String]?
    public var batchOutputDir: String?
    public var trackIndex: Int?
    public var batchId: String?
    public var batchOutputFile: String?
    public var connectedApp: String?
}

public struct RunRecord: Sendable, Equatable {
    public var runId: String = "job-\(String.lowerUUID(prefix: 12))"
    public var conversationId: String = ""
    public var sessionId: String?
    public var batchId: String?
    public var batchOutputFile: String?
    public var batchOutputDir: String?
    public var trackIndex: Int?
    public var title: String?
    public var roleLabel: String?
    public var mode: GeminiMode = .ask
    public var strategy: RunStrategyKind = .ask
    public var model: String = "carbon"
    public var level: String?
    public var status: RunStatus = .running
    public var deliveryState: DeliveryState = .running
    public var stage: String = "primary"
    public var reworkCount: Int = 0
    public var maxRework: Int = 1
    public var reviewGate: Bool = false
    public var detach: Bool = false
    public var slotId: String?
    public var leaseId: String?
    public var branch: String?
    public var baseCommit: String?
    public var folder: String?
    public var sourceRepo: String?
    public var workDir: String?
    public var outputFile: String?
    public var savedTo: String?
    public var runNonce: String = String.lowerUUID()
    public var approvalPrompt: String?
    public var approvalButtons: [String] = []
    public var markdown: String?
    public var steps: [String] = []
    public var errorReason: String?
    public var note: String?
    public var requestedVerifyProfile: String?
    public var verifyJSON: String?
    public var reviewJSON: String?
    public var harvestJSON: String?
    public var createdAt: Double = Date.nowUnix
    public var updatedAt: Double = Date.nowUnix
    public var elapsedSeconds: Double = 0
    public var queuedSpecJSON: String?
    public var autoResumeCount: Int = 0
    public var maxAutoResume: Int = 2
    public var partialSnapshotPath: String?
    public var lastProgressAt: Double?
    public var ownerClientKind: String?
    public var ownerClientPID: Int32?
    public var ignoredDomDoneCount: Int = 0
    public var consecutiveTransientCount: Int = 0
    public var imageGenerated: Bool?
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var imageByteCount: Int?
    public var imageSha256Prefix: String?
    public var aspectRatio: String?
    public var beforeImageCardCount: Int?
    public var connectedApp: String?
    public var sidebarCleanedAt: Double?
    public var sidebarCleanupState: String?

    public var conversationRef: ConversationRef {
        ConversationRef(id: conversationId, title: title)
    }

    internal mutating func clearApproval() {
        approvalPrompt = nil
        approvalButtons = []
    }

    internal mutating func clearTransientAndApproval(clearError: Bool = false) {
        clearApproval()
        ignoredDomDoneCount = 0
        consecutiveTransientCount = 0
        if clearError { errorReason = nil }
    }
}

extension RunRecord: Codable {
    enum CodingKeys: String, CodingKey {
        case runId, conversationId, sessionId, batchId, batchOutputFile, batchOutputDir, trackIndex, title,
            roleLabel, mode, strategy, model, level, status, deliveryState, stage, reworkCount, maxRework,
            reviewGate, detach, slotId, leaseId, branch, baseCommit, folder, sourceRepo, workDir
        case outputFile, savedTo, runNonce, approvalPrompt, approvalButtons, markdown, steps, errorReason, note,
            requestedVerifyProfile, verifyJSON, reviewJSON, harvestJSON, createdAt, updatedAt, elapsedSeconds,
            queuedSpecJSON, autoResumeCount, maxAutoResume, partialSnapshotPath, lastProgressAt, ownerClientKind,
            ownerClientPID, ignoredDomDoneCount, consecutiveTransientCount
        case imageGenerated, imageWidth, imageHeight, imageByteCount, imageSha256Prefix, aspectRatio,
            beforeImageCardCount, connectedApp, sidebarCleanedAt, sidebarCleanupState
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func opt<T: Decodable>(_ k: CodingKeys) throws -> T? { try c.decodeIfPresent(T.self, forKey: k) }

        func val<T: Decodable>(_ k: CodingKeys, _ d: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? d }
        let st: RunStatus = try val(.status, .running)
        let hj: String? = try opt(.harvestJSON)
        self.runId = try c.decode(String.self, forKey: .runId)
        self.conversationId = try val(.conversationId, "")
        self.sessionId = try opt(.sessionId)
        self.batchId = try opt(.batchId)
        self.batchOutputFile = try opt(.batchOutputFile)
        self.title = try opt(.title)
        self.roleLabel = try opt(.roleLabel)
        self.mode = try val(.mode, .ask)
        self.strategy = (try? c.decodeIfPresent(RunStrategyKind.self, forKey: .strategy)) ?? .ask
        self.model = try val(.model, "carbon")
        self.level = try opt(.level)
        self.status = st
        self.stage = try val(.stage, "primary")
        self.reworkCount = try val(.reworkCount, 0)
        self.maxRework = try val(.maxRework, 1)
        self.reviewGate = try val(.reviewGate, false)
        self.detach = try val(.detach, false)
        // Historical pre-v5.4 SQLite rows may still carry legacy `keepHistory` / `isTemporary` keys;
        // KeyedDecodingContainer safely ignores unknown keys so all runs decode as unified persistent records.
        self.slotId = try opt(.slotId)
        self.leaseId = try opt(.leaseId)
        self.branch = try opt(.branch)
        self.baseCommit = try opt(.baseCommit)
        self.folder = try opt(.folder)
        self.sourceRepo = try opt(.sourceRepo)
        self.workDir = try opt(.workDir)
        self.outputFile = try opt(.outputFile)
        self.savedTo = try opt(.savedTo)
        self.runNonce = try val(.runNonce, String.lowerUUID())
        self.approvalPrompt = try opt(.approvalPrompt)
        self.approvalButtons = try val(.approvalButtons, [])
        self.markdown = try opt(.markdown)
        self.steps = try val(.steps, [])
        self.errorReason = try opt(.errorReason)
        self.note = try opt(.note)
        self.requestedVerifyProfile = try opt(.requestedVerifyProfile)
        self.verifyJSON = try opt(.verifyJSON)
        self.reviewJSON = try opt(.reviewJSON)
        self.harvestJSON = hj
        self.createdAt = try val(.createdAt, 0)
        self.updatedAt = try val(.updatedAt, 0)
        self.elapsedSeconds = try val(.elapsedSeconds, 0)
        self.queuedSpecJSON = try opt(.queuedSpecJSON)
        self.autoResumeCount = try val(.autoResumeCount, 0)
        self.maxAutoResume = try val(.maxAutoResume, 2)
        self.partialSnapshotPath = try opt(.partialSnapshotPath)
        self.lastProgressAt = try opt(.lastProgressAt)
        self.ownerClientKind = try opt(.ownerClientKind)
        self.ownerClientPID = try opt(.ownerClientPID)
        self.ignoredDomDoneCount = try val(.ignoredDomDoneCount, 0)
        self.consecutiveTransientCount = try val(.consecutiveTransientCount, 0)
        self.batchOutputDir = try opt(.batchOutputDir)
        self.trackIndex = try opt(.trackIndex)
        self.imageGenerated = try opt(.imageGenerated)
        self.imageWidth = try opt(.imageWidth)
        self.imageHeight = try opt(.imageHeight)
        self.imageByteCount = try opt(.imageByteCount)
        self.imageSha256Prefix = try opt(.imageSha256Prefix)
        self.aspectRatio = try opt(.aspectRatio)
        self.beforeImageCardCount = try opt(.beforeImageCardCount)
        self.connectedApp = try opt(.connectedApp)
        self.sidebarCleanedAt = try opt(.sidebarCleanedAt)
        self.sidebarCleanupState = try opt(.sidebarCleanupState)

        enum LegacyKeys: String, CodingKey { case backgroundCompleted, notifiedStop, harvested }
        if let explicit: DeliveryState = try opt(.deliveryState) {
            self.deliveryState = st == .done ? explicit : .running
        } else if st != .done {
            self.deliveryState = .running
        } else {
            let leg = try? decoder.container(keyedBy: LegacyKeys.self)
            let ns = (try? leg?.decodeIfPresent(Bool.self, forKey: .notifiedStop)) ?? nil
            let bg = (try? leg?.decodeIfPresent(Bool.self, forKey: .backgroundCompleted)) ?? nil
            let hv = (try? leg?.decodeIfPresent(Bool.self, forKey: .harvested)) ?? nil
            self.deliveryState =
                (ns == true)
                ? .delivered
                : ((bg == true)
                    ? .pendingDelivery
                    : (self.strategy.usesSlot
                        ? (hv.map { $0 ? .delivered : .pendingDelivery }
                            ?? ((hj == nil && self.savedTo == nil) ? .pendingDelivery : .delivered))
                        : ((ns == false && self.detach && bg == nil) ? .pendingDelivery : .delivered)))
        }
    }
}

public struct SlotLeaseRecord: Codable, Sendable, Equatable {
    public var slotId: String
    public var path: String
    public var inode: UInt64?
    public var status: String
    public var leaseId: String?
    public var mode: String?
    public var owner: String?
    public var runId: String?
    public var convId: String?
    public var sourceRepo: String?
    public var baseRef: String?
    public var baseCommit: String?
    public var branch: String?
    public var workDir: String?
    public var acquiredAt: Double?
    public var expiresAt: Double?
    public var quarantinedAt: Double?
    public var accumulatedActiveSeconds: Double?

    public func isExpired(at now: Double = Date.nowUnix) -> Bool {
        status != "idle" && expiresAt.map { $0 <= now } ?? false
    }

    public func isClaimable(at now: Double = Date.nowUnix) -> Bool {
        if status == "idle" { return true }
        if status == "quarantined" {
            let qStart = quarantinedAt ?? acquiredAt ?? now
            return (now - qStart) >= WorkspaceEngine.maxQuarantineDurationSeconds
        }
        return isExpired(at: now)
    }

    public func effectiveState(at now: Double = Date.nowUnix) -> String {
        if status == "idle" { return "idle" }
        if status == "quarantined" {
            return isClaimable(at: now) ? "expired" : "quarantined"
        }
        return isExpired(at: now) ? "expired" : "busy"
    }
}

public struct TurnIntentRecord: Codable, Sendable, Equatable {
    public var conversationId: String
    public var allowDowngrade: Bool
    public var explicitModel: String?
    public var explicitLevel: String?
    public var updatedAt: Double
    public var expiresAt: Double
}

public struct SessionStickyRecord: Codable, Sendable, Equatable {
    public var conversationId: String
    public var stickyActive: Bool
    public var lastRunId: String?
    public var lastSlotId: String?
    public var lastDigest: String?
    public var lastGlobalDigest: String?
    public var lastStopDigest: String?
    public var phase: String?
    public var midTurnKey: String?
    public var updatedAt: Double
}

public struct LedgerSummary: Sendable, Equatable {
    public var totalRuns: Int
    public var queuedRuns: Int = 0
    public var runningRuns: Int
    public var needsApprovalRuns: Int
    public var pendingDeliveryRuns: Int
    public var recentRuns: [RunRecord]
    public var approvalRuns: [RunRecord]
}

public struct QuickAttentionSummary: Sendable, Equatable {
    public var approvalRuns: [RunRecord]
    public var pendingDeliveryRuns: Int
    public var pendingDeliveryRunIds: [String] = []
}
