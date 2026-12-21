import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@testable import GDDCore

/// Shared programmable mock `GeminiDriving` fixture deduplicating `ConnectedAppsPipelineTests`,
/// `V560FixSlotARegressionTests`, and `AuditBugFixesTests`.
actor SharedMockGeminiDriver: GeminiDriving {
    var submittedRequests: [SubmitRequest] = []
    var extractedCalls: [(convId: String, beforeCount: Int, outputPath: String, minShortEdge: Int)] = []
    var readOutcomesByConv: [String: [Result<TurnState, Error>]] = [:]
    var extractErrorsByConv: [String: [Error]] = [:]
    var persistentExtractErrorByConv: [String: Error] = [:]
    var readySidebarIds: Set<String> = []
    var authorizedFolders: [AuthorizedFolderEntry]
    var defaultTurnState: TurnState
    var conversationPrefix: String
    var submitErrorOnce: Error?
    var submitErrorByApp: [String: Error] = [:]
    var beforeCardCountForFollowup: Int?
    var openBlockingModal = false
    var recallHoldActive = false
    var submitHook: (@Sendable (SubmitRequest, Int) async throws -> SubmitResult?)?
    var readHook: (@Sendable (ConversationRef) async throws -> TurnState?)?
    var pendingResolveHook: (@Sendable (ConversationRef) async throws -> ConversationRef?)?
    private var seq = 0

    init(
        conversationPrefix: String = "conv-shared",
        defaultTurnState: TurnState = .done(markdown: "ok", steps: [], imageCardCount: 0),
        authorizedFolders: [AuthorizedFolderEntry] = []
    ) {
        self.conversationPrefix = conversationPrefix
        self.defaultTurnState = defaultTurnState
        self.authorizedFolders = authorizedFolders
    }

    func setAuthorizedFolders(_ folders: [AuthorizedFolderEntry]) { authorizedFolders = folders }
    func setDefaultTurnState(_ state: TurnState) { defaultTurnState = state }
    func setOpenBlockingModal(_ blocked: Bool) { openBlockingModal = blocked }
    func setRecallHoldActive(_ active: Bool) { recallHoldActive = active }
    func hasOpenBlockingWindowModal() async -> Bool { openBlockingModal }
    func hasRecallHold() async -> Bool { recallHoldActive }
    func setResponses(for convId: String, states: [TurnState]) {
        readOutcomesByConv[convId] = states.map(Result.success)
    }
    func setReadOutcomes(for convId: String, _ outcomes: [Result<TurnState, Error>]) {
        readOutcomesByConv[convId] = outcomes
    }
    func setReadySidebarIds(_ ids: Set<String>) { readySidebarIds = ids }
    func setSubmitErrorOnce(_ error: Error?) { submitErrorOnce = error }
    func setSubmitError(forApp appName: String, error: Error?) { submitErrorByApp[appName] = error }
    func setBeforeCardCountForFollowup(_ count: Int?) { beforeCardCountForFollowup = count }
    func setExtractError(for convId: String, error: Error?) { persistentExtractErrorByConv[convId] = error }
    func setExtractErrors(for convId: String, _ errors: [Error]) { extractErrorsByConv[convId] = errors }
    func setSubmitHook(_ hook: (@Sendable (SubmitRequest, Int) async throws -> SubmitResult?)?) { submitHook = hook }
    func setReadHook(_ hook: (@Sendable (ConversationRef) async throws -> TurnState?)?) { readHook = hook }
    func setPendingResolveHook(_ hook: (@Sendable (ConversationRef) async throws -> ConversationRef?)?) {
        pendingResolveHook = hook
    }
    func getSubmittedRequests() -> [SubmitRequest] { submittedRequests }
    func getExtractedCalls() -> [(convId: String, beforeCount: Int, outputPath: String, minShortEdge: Int)] {
        extractedCalls
    }
    func getExtractCalls() -> Int { extractedCalls.count }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        let levels = ["low", "medium", "high"]
        return DoctorReport(
            ok: true, appInstalled: true, appRunning: true, axTrusted: true, focusPreserved: true,
            availableModels: includeModels ? ["auto", "hydrogen", "neon", "carbon"] : [],
            availableLevelsByModel: includeModels
                ? ["auto": [], "hydrogen": levels, "neon": levels, "carbon": levels] : [:],
            authorizedFolders: includeFolders ? authorizedFolders : [])
    }

    func submit(_ request: SubmitRequest) async throws -> SubmitResult {
        if let err = submitErrorOnce {
            submitErrorOnce = nil
            throw err
        }
        if let app = request.connectedApp, let err = submitErrorByApp[app] {
            submittedRequests.append(request)
            throw err
        }
        let idx = seq
        seq += 1
        if let hook = submitHook, let custom = try await hook(request, idx) {
            submittedRequests.append(request)
            return custom
        }
        submittedRequests.append(request)
        let convId = request.conversation?.id ?? "\(conversationPrefix)-\(idx + 1)"
        let tracksCards =
            request.imageGen != nil || request.connectedApp != nil || !request.effectiveReferenceImages.isEmpty
        let beforeCards: Int? =
            request.conversation != nil
            ? (beforeCardCountForFollowup ?? (tracksCards ? 1 : nil))
            : (tracksCards ? 0 : nil)
        return SubmitResult(
            conversation: ConversationRef(id: convId, title: "Shared \(idx + 1)"),
            appliedModel: request.model, appliedLevel: request.mode == .task ? nil : request.level,
            appliedMode: request.mode, appliedFolder: request.folder, beforeImageCardCount: beforeCards)
    }

    func resolvePendingConversation(
        _ conv: ConversationRef, knownExistingConversationIds: Set<String>
    ) async throws -> ConversationRef? {
        try Task.checkCancellation()
        if let hook = pendingResolveHook { return try await hook(conv) }
        return nil
    }

    func read(_ conversation: ConversationRef) async throws -> TurnState {
        if let hook = readHook, let custom = try await hook(conversation) { return custom }
        if var seq = readOutcomesByConv[conversation.id], !seq.isEmpty {
            let first = seq.removeFirst()
            readOutcomesByConv[conversation.id] = seq
            return try first.get()
        }
        return defaultTurnState
    }

    func waitForTurnSignal(_ conversation: ConversationRef, maxWait: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(min(maxWait, 0.01) * 1_000_000_000))
    }

    func listReadySidebarConversationIds() async throws -> Set<String> { readySidebarIds }

    func extractLatestImage(
        _ conv: ConversationRef, beforeCardCount: Int, outputPath: String, minShortEdge: Int
    ) async throws -> ExtractedImageResult {
        extractedCalls.append((conv.id, beforeCardCount, outputPath, minShortEdge))
        if var errs = extractErrorsByConv[conv.id], !errs.isEmpty {
            let nextErr = errs.removeFirst()
            extractErrorsByConv[conv.id] = errs
            throw nextErr
        }
        if let err = persistentExtractErrorByConv[conv.id] { throw err }
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xCA, 0xFE])
        let url = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pngBytes.write(to: url, options: .atomic)
        return ExtractedImageResult(
            savedTo: url.standardizedFileURL.path, width: 1536, height: 1024,
            byteCount: pngBytes.count, sha256Prefix: "cafebabe87654321")
    }
}

func writeSharedTestPNG(at url: URL, marker: UInt8 = 0x55) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let cs = CGColorSpaceCreateDeviceRGB()
    let buf = NSMutableData()
    guard
        let ctx = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let dest = CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil)
    else {
        throw NSError(domain: "SharedMockPNG", code: 1)
    }
    ctx.setFillColor(red: CGFloat(marker) / 255.0, green: 0.35, blue: 0.6, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    guard let img = ctx.makeImage() else { throw NSError(domain: "SharedMockPNG", code: 2) }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "SharedMockPNG", code: 3) }
    try (buf as Data).write(to: url, options: .atomic)
}
