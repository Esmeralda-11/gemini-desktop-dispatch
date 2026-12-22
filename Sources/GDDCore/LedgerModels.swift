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
    public var slotMode: String
    public var verifyProfile: String
    public var model: String
    public var files: [ContextFileSpec]
    public var reviewGate: Bool
    public var attachDiff: Bool
    public var repoDir: String?
    public var sourceRepo: String?
    public var diff: String?
    public var roleLabel: String?
    public var outputFile: String?
    public var note: String?
    public var restoreSnapshotPath: String?
    public var level: String?
    public var folder: String?
    public var aspectRatio: String?
    public var batchOutputDir: String?
    public var batchId: String?
    public var batchOutputFile: String?
    public var connectedApp: String?
    public var inputFiles: [String]?
    public var trackIndex: Int?
    public var mode: GeminiMode
    public var strategy: RunStrategyKind

    public init(
        prompt: String, files: [ContextFileSpec] = [], repoDir: String? = nil, sourceRepo: String? = nil,
        diff: String? = nil, slotMode: String = "pack", verifyProfile: String = "none", reviewGate: Bool = false,
        roleLabel: String? = nil, attachDiff: Bool = false, model: String = "carbon", mode: GeminiMode = .task,
        strategy: RunStrategyKind = .slotPack, outputFile: String? = nil, note: String? = nil,
        restoreSnapshotPath: String? = nil, level: String? = nil, folder: String? = nil,
        aspectRatio: String? = nil, inputFiles: [String]? = nil, batchOutputDir: String? = nil,
        trackIndex: Int? = nil, batchId: String? = nil, batchOutputFile: String? = nil,
        connectedApp: String? = nil
    ) {
        self.prompt = prompt
        self.files = files
        self.repoDir = repoDir
        self.sourceRepo = sourceRepo
        self.diff = diff
        self.slotMode = slotMode
        self.verifyProfile = verifyProfile
        self.reviewGate = reviewGate
        self.roleLabel = roleLabel
        self.attachDiff = attachDiff
        self.model = model
        self.mode = mode
        self.strategy = strategy
        self.outputFile = outputFile
        self.note = note
        self.restoreSnapshotPath = restoreSnapshotPath
        self.level = level
        self.folder = folder
        self.aspectRatio = aspectRatio
        self.inputFiles = inputFiles
        self.batchOutputDir = batchOutputDir
        self.trackIndex = trackIndex
        self.batchId = batchId
        self.batchOutputFile = batchOutputFile
        self.connectedApp = connectedApp
    }
}

public struct RunRecord: Codable, Sendable, Equatable {
    public var runId: String
    public var conversationId: String
    public var model: String
    public var stage: String
    public var runNonce: String
    public var mode: GeminiMode
    public var strategy: RunStrategyKind
    public var status: RunStatus
    public var deliveryState: DeliveryState
    public var sessionId: String?
    public var batchId: String?
    public var batchOutputFile: String?
    public var title: String?
    public var roleLabel: String?
    public var level: String?
    public var slotId: String?
    public var leaseId: String?
    public var branch: String?
    public var baseCommit: String?
    public var folder: String?
    public var sourceRepo: String?
    public var workDir: String?
    public var outputFile: String?
    public var savedTo: String?
    public var approvalPrompt: String?
    public var markdown: String?
    public var errorReason: String?
    public var note: String?
    public var requestedVerifyProfile: String?
    public var verifyJSON: String?
    public var reviewJSON: String?
    public var harvestJSON: String?
    public var queuedSpecJSON: String?
    public var partialSnapshotPath: String?
    public var ownerClientKind: String?
    public var reworkCount: Int
    public var maxRework: Int
    public var autoResumeCount: Int
    public var maxAutoResume: Int
    public var ignoredDomDoneCount: Int
    public var consecutiveTransientCount: Int
    public var reviewGate: Bool
    public var detach: Bool
    public var approvalButtons: [String]
    public var steps: [String]
    public var createdAt: Double
    public var updatedAt: Double
    public var elapsedSeconds: Double
    public var lastProgressAt: Double?
    public var ownerClientPID: Int32?
    public var batchOutputDir: String?
    public var trackIndex: Int?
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

    public init(
        runId: String = "job-\(UUID().uuidString.prefix(12).lowercased())", conversationId: String = "",
        sessionId: String? = nil, batchId: String? = nil, batchOutputFile: String? = nil,
        batchOutputDir: String? = nil, trackIndex: Int? = nil, title: String? = nil,
        roleLabel: String? = nil, mode: GeminiMode = .ask, strategy: RunStrategyKind = .ask,
        model: String = "carbon", level: String? = nil, status: RunStatus = .running,
        deliveryState: DeliveryState? = nil, stage: String = "primary", reworkCount: Int = 0, maxRework: Int = 1,
        reviewGate: Bool = false, detach: Bool = false,
        slotId: String? = nil, leaseId: String? = nil, branch: String? = nil, baseCommit: String? = nil,
        folder: String? = nil, sourceRepo: String? = nil, workDir: String? = nil, outputFile: String? = nil,
        savedTo: String? = nil, runNonce: String = UUID().uuidString.lowercased(), approvalPrompt: String? = nil,
        approvalButtons: [String] = [], markdown: String? = nil, steps: [String] = [], errorReason: String? = nil,
        note: String? = nil, requestedVerifyProfile: String? = nil, verifyJSON: String? = nil,
        reviewJSON: String? = nil, harvestJSON: String? = nil, createdAt: Double = Date().timeIntervalSince1970,
        updatedAt: Double = Date().timeIntervalSince1970, elapsedSeconds: Double = 0, queuedSpecJSON: String? = nil,
        autoResumeCount: Int = 0, maxAutoResume: Int = 2, partialSnapshotPath: String? = nil,
        lastProgressAt: Double? = nil, ownerClientKind: String? = nil, ownerClientPID: Int32? = nil,
        ignoredDomDoneCount: Int = 0, consecutiveTransientCount: Int = 0, imageGenerated: Bool? = nil,
        imageWidth: Int? = nil, imageHeight: Int? = nil, imageByteCount: Int? = nil, imageSha256Prefix: String? = nil,
        aspectRatio: String? = nil, beforeImageCardCount: Int? = nil,
        connectedApp: String? = nil,
        sidebarCleanedAt: Double? = nil, sidebarCleanupState: String? = nil
    ) {
        self.runId = runId
        self.conversationId = conversationId
        self.sessionId = sessionId
        self.batchId = batchId
        self.batchOutputFile = batchOutputFile
        self.batchOutputDir = batchOutputDir
        self.trackIndex = trackIndex
        self.title = title
        self.roleLabel = roleLabel
        self.mode = mode
        self.strategy = strategy
        self.model = model
        self.level = level
        self.status = status
        self.deliveryState = deliveryState ?? (status == .done ? .pendingDelivery : .running)
        self.stage = stage
        self.reworkCount = reworkCount
        self.maxRework = maxRework
        self.reviewGate = reviewGate
        self.detach = detach
        self.slotId = slotId
        self.leaseId = leaseId
        self.branch = branch
        self.baseCommit = baseCommit
        self.folder = folder
        self.sourceRepo = sourceRepo
        self.workDir = workDir
        self.outputFile = outputFile
        self.savedTo = savedTo
        self.runNonce = runNonce
        self.approvalPrompt = approvalPrompt
        self.approvalButtons = approvalButtons
        self.markdown = markdown
        self.steps = steps
        self.errorReason = errorReason
        self.note = note
        self.requestedVerifyProfile = requestedVerifyProfile
        self.verifyJSON = verifyJSON
        self.reviewJSON = reviewJSON
        self.harvestJSON = harvestJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.elapsedSeconds = elapsedSeconds
        self.queuedSpecJSON = queuedSpecJSON
        self.autoResumeCount = autoResumeCount
        self.maxAutoResume = maxAutoResume
        self.partialSnapshotPath = partialSnapshotPath
        self.lastProgressAt = lastProgressAt
        self.ownerClientKind = ownerClientKind
        self.ownerClientPID = ownerClientPID
        self.ignoredDomDoneCount = ignoredDomDoneCount
        self.consecutiveTransientCount = consecutiveTransientCount
        self.imageGenerated = imageGenerated
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.imageByteCount = imageByteCount
        self.imageSha256Prefix = imageSha256Prefix
        self.aspectRatio = aspectRatio
        self.beforeImageCardCount = beforeImageCardCount
        self.connectedApp = connectedApp
        self.sidebarCleanedAt = sidebarCleanedAt
        self.sidebarCleanupState = sidebarCleanupState
    }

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
        self.runNonce = try val(.runNonce, UUID().uuidString.lowercased())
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

    public init(
        slotId: String, path: String, inode: UInt64? = nil, status: String, leaseId: String? = nil, mode: String? = nil,
        owner: String? = nil, runId: String? = nil, convId: String? = nil, sourceRepo: String? = nil,
        baseRef: String? = nil, baseCommit: String? = nil, branch: String? = nil, workDir: String? = nil,
        acquiredAt: Double? = nil, expiresAt: Double? = nil, quarantinedAt: Double? = nil,
        accumulatedActiveSeconds: Double? = nil
    ) {
        self.slotId = slotId
        self.path = path
        self.inode = inode
        self.status = status
        self.leaseId = leaseId
        self.mode = mode
        self.owner = owner
        self.runId = runId
        self.convId = convId
        self.sourceRepo = sourceRepo
        self.baseRef = baseRef
        self.baseCommit = baseCommit
        self.branch = branch
        self.workDir = workDir
        self.acquiredAt = acquiredAt
        self.expiresAt = expiresAt
        self.quarantinedAt = quarantinedAt
        self.accumulatedActiveSeconds = accumulatedActiveSeconds
    }

    public func isExpired(at now: Double = Date().timeIntervalSince1970) -> Bool {
        status != "idle" && expiresAt.map { $0 <= now } ?? false
    }

    public func isClaimable(at now: Double = Date().timeIntervalSince1970) -> Bool {
        if status == "idle" { return true }
        if status == "quarantined" {
            let qStart = quarantinedAt ?? acquiredAt ?? now
            return (now - qStart) >= WorkspaceEngine.maxQuarantineDurationSeconds
        }
        return isExpired(at: now)
    }

    public func effectiveState(at now: Double = Date().timeIntervalSince1970) -> String {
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

    public init(
        conversationId: String, allowDowngrade: Bool, explicitModel: String? = nil, explicitLevel: String? = nil,
        updatedAt: Double, expiresAt: Double
    ) {
        self.conversationId = conversationId
        self.allowDowngrade = allowDowngrade
        self.explicitModel = explicitModel
        self.explicitLevel = explicitLevel
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
    }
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

    public init(
        conversationId: String, stickyActive: Bool, lastRunId: String? = nil, lastSlotId: String? = nil,
        lastDigest: String? = nil, lastGlobalDigest: String? = nil, lastStopDigest: String? = nil, phase: String? = nil,
        midTurnKey: String? = nil, updatedAt: Double
    ) {
        self.conversationId = conversationId
        self.stickyActive = stickyActive
        self.lastRunId = lastRunId
        self.lastSlotId = lastSlotId
        self.lastDigest = lastDigest
        self.lastGlobalDigest = lastGlobalDigest
        self.lastStopDigest = lastStopDigest
        self.phase = phase
        self.midTurnKey = midTurnKey
        self.updatedAt = updatedAt
    }
}

public struct LedgerSummary: Sendable, Equatable {
    public var totalRuns: Int
    public var queuedRuns: Int
    public var runningRuns: Int
    public var needsApprovalRuns: Int
    public var pendingDeliveryRuns: Int
    public var recentRuns: [RunRecord]
    public var approvalRuns: [RunRecord]

    public init(
        totalRuns: Int, queuedRuns: Int = 0, runningRuns: Int, needsApprovalRuns: Int, pendingDeliveryRuns: Int,
        recentRuns: [RunRecord], approvalRuns: [RunRecord]
    ) {
        self.totalRuns = totalRuns
        self.queuedRuns = queuedRuns
        self.runningRuns = runningRuns
        self.needsApprovalRuns = needsApprovalRuns
        self.pendingDeliveryRuns = pendingDeliveryRuns
        self.recentRuns = recentRuns
        self.approvalRuns = approvalRuns
    }
}

public struct QuickAttentionSummary: Sendable, Equatable {
    public var approvalRuns: [RunRecord]
    public var pendingDeliveryRuns: Int
    public var pendingDeliveryRunIds: [String]

    public init(approvalRuns: [RunRecord], pendingDeliveryRuns: Int, pendingDeliveryRunIds: [String] = []) {
        self.approvalRuns = approvalRuns
        self.pendingDeliveryRuns = pendingDeliveryRuns
        self.pendingDeliveryRunIds = pendingDeliveryRunIds
    }
}
