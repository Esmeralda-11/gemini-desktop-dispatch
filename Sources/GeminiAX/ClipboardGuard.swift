@preconcurrency import AppKit
import CoreGraphics
import Foundation
import GDDCore
import os

public enum PasteTriggerDisposition: Sendable, Equatable {
    case delivered
    case deliveredSlowSettle(
        fallbackDelaySeconds: TimeInterval = 1.2,
        postFallbackPollBudgetSeconds: TimeInterval = 0.8
    )
    case notDelivered
}

/// Serializes short clipboard critical sections with a strict FIFO non-reentrant mutex
/// while executing image decode/scale/encode/disk-write completely outside the lock.
public actor ClipboardGuard {
    public static let defaultMaxSnapshotBytes = 25 * 1024 * 1024
    public static let defaultIdleThresholdSeconds: TimeInterval = 0.6
    public static let defaultMaxIdleBackoffSeconds: TimeInterval = 2.0
    public static let defaultHarvestBreathingGapSeconds: TimeInterval = 0.4
    public static let defaultCopyPollTimeoutSeconds: TimeInterval = 3.0
    public static let defaultPastePreemptionBackoffSeconds: TimeInterval = 0.18
    public static let defaultPasteMountPollTimeoutSeconds: TimeInterval = 1.5
    public static let defaultPasteUploadingMountTimeoutSeconds: TimeInterval = 3.5
    public static let defaultPastePostMountSettleSeconds: TimeInterval = 0.12
    public static let defaultPasteMountPollIntervalSeconds: TimeInterval = 0.03
    public static let defaultPasteMaxPreemptionRetries = 1

    public typealias IdleTimeProvider = @Sendable () -> TimeInterval
    public typealias SleepFunction = @Sendable (TimeInterval) async throws -> Void

    private final class PasteboardActivityTracker: Sendable {
        struct State {
            var observedChangeCount: Int?
            var lastExternalChangeUptime: TimeInterval?
        }
        private let lock: OSAllocatedUnfairLock<State>
        init(initialChangeCount: Int?) {
            self.lock = OSAllocatedUnfairLock(initialState: State(observedChangeCount: initialChangeCount))
        }
        func recordSelfMutation(_ newCount: Int) { lock.withLock { $0.observedChangeCount = newCount } }
        func externalIdleSeconds(currentCount: Int, nowUptime: TimeInterval) -> TimeInterval {
            lock.withLock { state in
                guard let observed = state.observedChangeCount else {
                    state.observedChangeCount = currentCount
                    return .greatestFiniteMagnitude
                }
                if currentCount != observed {
                    state.observedChangeCount = currentCount
                    state.lastExternalChangeUptime = nowUptime
                    return 0.0
                }
                return state.lastExternalChangeUptime.map { max(0.0, nowUptime - $0) } ?? .greatestFiniteMagnitude
            }
        }
    }

    public enum ScopeError: Error, LocalizedError, Sendable, Equatable {
        case reentrantLockDetected
        public var errorDescription: String? {
            "Reentrant ClipboardGuard lock acquisition is forbidden inside an active clipboard scope."
        }
    }
    public enum PasteDrift: Sendable, Equatable {
        case unchanged, sameOriginEcho(verifiedCount: Int), userPreempted
    }
    private struct PasteSessionState {
        var lastExpectedCount: Int?
        var lastSelfWriteUptime: TimeInterval?
        var restored = false
        var userPreempted = false
    }

    /// Scoped handle passed to `withStagedReferencePasteSession` while the serial clipboard lock is held.
    public final class ClipboardPasteSession: Sendable {
        public let stagedFileURL: URL
        private let owner: ClipboardGuard
        private let initialSnapshot: PasteboardSnapshot
        private let spec: StagedPasteOwnershipSpec
        private let minEchoIdle: TimeInterval
        private let state = OSAllocatedUnfairLock<PasteSessionState>(initialState: PasteSessionState())
        public var imageData: Data { spec.imageData }
        public var imageUTI: String { spec.imageUTI }
        public var nonce: String { spec.nonce }
        fileprivate init(
            owner: ClipboardGuard, initialSnapshot: PasteboardSnapshot,
            stagedFileURL: URL, spec: StagedPasteOwnershipSpec, minEchoIdle: TimeInterval
        ) {
            self.owner = owner
            self.initialSnapshot = initialSnapshot
            self.stagedFileURL = stagedFileURL
            self.spec = spec
            self.minEchoIdle = minEchoIdle
        }

        public func currentChangeCount() -> Int { owner.pasteboard.changeCount }
        public func writeStagedPayload() -> Int {
            let count = owner.recordSelfChangeCount(
                owner.pasteboard.writeTransientReferenceImage(
                    data: imageData, imageUTI: imageUTI, fileURL: stagedFileURL, nonce: nonce))
            let nowUptime = ProcessInfo.processInfo.systemUptime
            state.withLock {
                $0.lastExpectedCount = count
                $0.lastSelfWriteUptime = nowUptime
                $0.restored = false
                $0.userPreempted = false
            }
            return count
        }
        private func inspectEchoSnapshot(expectedCount: Int) -> (isEcho: Bool, verifiedCount: Int) {
            let preCount = owner.pasteboard.changeCount
            let snap = owner.pasteboard.snapshotItems(maxTotalBytes: owner.maxSnapshotBytes)
            let snapCount = snap.capturedChangeCount ?? preCount
            let nowUptime = ProcessInfo.processInfo.systemUptime
            _ = owner.pasteboardTracker.externalIdleSeconds(currentCount: snapCount, nowUptime: nowUptime)
            let elapsed = state.withLock { $0.lastSelfWriteUptime }.map { max(0.0, nowUptime - $0) }
            let isEcho = ClipboardGuard.isSameOriginStagedEcho(
                snap, spec: spec, keyboardIdleSeconds: owner.idleTimeProvider(),
                minKeyboardIdleSeconds: minEchoIdle, mouseIdleSeconds: owner.mouseIdleTimeProvider(),
                verifiedCount: snapCount, expectedCount: expectedCount, elapsedSinceSelfWriteSeconds: elapsed)
            return (isEcho, snapCount)
        }
        public func inspectDrift(expectedCount: Int) -> PasteDrift {
            guard owner.pasteboard.changeCount != expectedCount else { return .unchanged }
            let echo = inspectEchoSnapshot(expectedCount: expectedCount)
            guard echo.verifiedCount != expectedCount else { return .unchanged }
            if echo.isEcho {
                state.withLock { $0.lastExpectedCount = echo.verifiedCount }
                return .sameOriginEcho(verifiedCount: echo.verifiedCount)
            }
            state.withLock { $0.userPreempted = true }
            return .userPreempted
        }
        @discardableResult public func restoreIfOwned(expectedCount: Int) -> Bool {
            if owner.restoreIfUnchanged(initialSnapshot, expectedCount: expectedCount) {
                state.withLock { $0.restored = true }
                return true
            }
            guard case .sameOriginEcho(let verified) = inspectDrift(expectedCount: expectedCount) else {
                return false
            }
            let ok = owner.restoreIfUnchanged(initialSnapshot, expectedCount: verified)
            state.withLock { if ok { $0.restored = true } else { $0.userPreempted = true } }
            return ok
        }
        fileprivate func restoreOnExitIfNeeded() {
            let pending = state.withLock { (!$0.restored && !$0.userPreempted) ? $0.lastExpectedCount : nil }
            if let expectedCount = pending { _ = restoreIfOwned(expectedCount: expectedCount) }
        }
    }

    @TaskLocal private static var activeLockOwnerID: ObjectIdentifier?

    private let pasteboard: any PasteboardAccessing
    public let maxSnapshotBytes: Int
    private let idleThresholdSeconds: TimeInterval
    private let maxIdleBackoffSeconds: TimeInterval
    private let harvestBreathingGapSeconds: TimeInterval
    private let copyPollTimeoutSeconds: TimeInterval
    private let copyPollIntervalSeconds: TimeInterval
    private let stagedReferenceTTLSeconds: TimeInterval
    private let stagingDirectory: URL
    private let idleTimeProvider: IdleTimeProvider
    private let mouseIdleTimeProvider: IdleTimeProvider
    private let sleepFn: SleepFunction
    private let pasteboardTracker: PasteboardActivityTracker
    private let serialGate = AsyncSerialGate()
    private var lastHarvestCompletedAt: Date?

    public init(
        pasteboard: any PasteboardAccessing = SystemPasteboardAccess(),
        maxSnapshotBytes: Int = ClipboardGuard.defaultMaxSnapshotBytes,
        idleThresholdSeconds: TimeInterval = ClipboardGuard.defaultIdleThresholdSeconds,
        maxIdleBackoffSeconds: TimeInterval = ClipboardGuard.defaultMaxIdleBackoffSeconds,
        harvestBreathingGapSeconds: TimeInterval = ClipboardGuard.defaultHarvestBreathingGapSeconds,
        copyPollTimeoutSeconds: TimeInterval = ClipboardGuard.defaultCopyPollTimeoutSeconds,
        copyPollIntervalSeconds: TimeInterval = 0.08,
        stagingDirectory: URL = ImageTranscoder.defaultStagingDirectory,
        stagedReferenceTTLSeconds: TimeInterval = ImageTranscoder.defaultStagedReferenceTTLSeconds,
        idleTimeProvider: @escaping IdleTimeProvider = ClipboardGuard.systemKeyboardIdleSeconds,
        mouseIdleTimeProvider: IdleTimeProvider? = nil,
        sleepFn: @escaping SleepFunction = ClipboardGuard.defaultSleep
    ) {
        let isSystemPB = pasteboard is SystemPasteboardAccess
        self.pasteboard = pasteboard
        self.maxSnapshotBytes = maxSnapshotBytes
        self.idleThresholdSeconds = idleThresholdSeconds
        self.maxIdleBackoffSeconds = maxIdleBackoffSeconds
        self.harvestBreathingGapSeconds = harvestBreathingGapSeconds
        self.copyPollTimeoutSeconds = copyPollTimeoutSeconds
        self.copyPollIntervalSeconds = copyPollIntervalSeconds
        self.stagingDirectory = stagingDirectory
        self.stagedReferenceTTLSeconds = stagedReferenceTTLSeconds
        self.idleTimeProvider = idleTimeProvider
        self.mouseIdleTimeProvider =
            mouseIdleTimeProvider ?? (isSystemPB ? ClipboardGuard.systemMouseButtonIdleSeconds : idleTimeProvider)
        self.sleepFn = sleepFn
        self.pasteboardTracker = PasteboardActivityTracker(
            initialChangeCount: isSystemPB ? nil : pasteboard.changeCount)
    }

    internal static func formatSnapshotLimitLabel(bytes: Int = defaultMaxSnapshotBytes) -> String {
        bytes >= 1_048_576 ? "\(bytes / 1_048_576)MB" : "\(max(1, bytes / 1024))KB"
    }
    public static func systemKeyboardIdleSeconds() -> TimeInterval { GeminiDriver.liveKeyboardIdleSeconds() }
    public static func systemMouseButtonIdleSeconds() -> TimeInterval {
        GeminiDriver.minimumIdleAgeSeconds(for: [.leftMouseDown, .rightMouseDown]) {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }
    }
    public static func defaultSleep(_ seconds: TimeInterval) async throws {
        if seconds > 0 { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    }
    internal nonisolated func currentPasteboardChangeCount() -> Int { pasteboard.changeCount }
    private nonisolated func recordSelfChangeCount(_ count: Int) -> Int {
        pasteboardTracker.recordSelfMutation(count)
        return count
    }

    private nonisolated func restoreIfUnchanged(_ snapshot: PasteboardSnapshot, expectedCount: Int) -> Bool {
        if pasteboard.restoreIfChangeCountMatches(expectedCount, snapshot: snapshot) {
            pasteboardTracker.recordSelfMutation(pasteboard.changeCount)
            return true
        }
        let liveCount = pasteboard.changeCount
        if liveCount != expectedCount {
            _ = pasteboardTracker.externalIdleSeconds(
                currentCount: liveCount, nowUptime: ProcessInfo.processInfo.systemUptime)
        }
        return false
    }

    private func withClipboardLock<T: Sendable>(
        _ body: @Sendable (isolated ClipboardGuard) async throws -> T
    ) async throws -> T {
        let ownerID = ObjectIdentifier(self)
        if Self.activeLockOwnerID == ownerID { throw ScopeError.reentrantLockDetected }
        return try await serialGate.withCancellableLock {
            try await Self.$activeLockOwnerID.withValue(ownerID) { try await body(self) }
        }
    }

    /// Waits for user keyboard and external clipboard (`changeCount`) quietness outside `UIActor`,
    /// ignoring remote desktop `.mouseMoved` micro-jitter while bounding total backoff to `2.0s`.
    public nonisolated func waitForUserIdleBeforeUI() async throws {
        guard idleThresholdSeconds > 0, maxIdleBackoffSeconds > 0 else { return }
        var waited: TimeInterval = 0
        var virtualQuiet = pasteboardTracker.externalIdleSeconds(
            currentCount: pasteboard.changeCount, nowUptime: ProcessInfo.processInfo.systemUptime)
        while waited < maxIdleBackoffSeconds {
            try Task.checkCancellation()
            let liveQuiet = pasteboardTracker.externalIdleSeconds(
                currentCount: pasteboard.changeCount, nowUptime: ProcessInfo.processInfo.systemUptime)
            if liveQuiet == 0.0 { virtualQuiet = 0.0 }
            if idleTimeProvider() >= idleThresholdSeconds && max(liveQuiet, virtualQuiet) >= idleThresholdSeconds {
                return
            }
            let step = min(0.08, maxIdleBackoffSeconds - waited)
            try await sleepFn(step)
            waited += step
            virtualQuiet += step
        }
    }

    private nonisolated func snapshotProtectedClipboard() throws -> PasteboardSnapshot {
        let snapshot = pasteboard.snapshotItems(maxTotalBytes: maxSnapshotBytes)
        if snapshot.truncated || snapshot.hadSkippedLargeOrPromised {
            throw ClipboardGuardError.clipboardProtectedByLargeOrPromisedItem
        }
        return snapshot
    }

    internal struct StagedPasteOwnershipSpec: Sendable, Equatable {
        let nonce: String
        let imageUTI: String
        let rawStagedPath: String
        let canonicalStagedPath: String
        let stagedURLString: String
        let imageData: Data
        var imageByteCount: Int { imageData.count }
        var head64: Data { Data(imageData.prefix(64)) }
        var tail64: Data { Data(imageData.suffix(64)) }
        init(nonce: String, imageData: Data, imageUTI: String, stagedURL: URL) {
            let stdURL = stagedURL.standardizedFileURL
            self.nonce = nonce
            self.imageUTI = imageUTI
            self.rawStagedPath = stdURL.path
            self.canonicalStagedPath = Security.canonicalizePath(stdURL.path)
            self.stagedURLString = stdURL.absoluteString
            self.imageData = imageData
        }
    }

    private static let plainTextPasteboardTypes: Set<String> = [
        "public.utf8-plain-text", "public.plain-text", "NSStringPboardType", "public.rtf", "public.html",
    ]
    private static let pureImageEchoAllowedTypes: Set<String> = Set(
        SystemPasteboardAccess.supportedDirectImageTypes.map(\.rawValue)
            + ["Apple PNG pasteboard type", "NeXT TIFF v4.0 pasteboard type", "public.image"]
    )
    public static let pureImageEchoMaxElapsedSeconds: TimeInterval = 1.5

    /// Same-origin echo check: causal-first nonce/path verification before keyboard idle gating,
    /// followed by a 5-guard pure-image fallback (single item, standard image types only,
    /// keyboard+mouse idle, `verifiedCount == expectedCount + 1` within `1.5s`, and full-byte equality).
    internal static func isSameOriginStagedEcho(
        _ snapshot: PasteboardSnapshot, spec: StagedPasteOwnershipSpec, keyboardIdleSeconds: TimeInterval,
        minKeyboardIdleSeconds: TimeInterval = defaultIdleThresholdSeconds, mouseIdleSeconds: TimeInterval? = nil,
        verifiedCount: Int? = nil, expectedCount: Int? = nil, elapsedSinceSelfWriteSeconds: TimeInterval? = nil
    ) -> Bool {
        guard !snapshot.truncated, !snapshot.hadSkippedLargeOrPromised, snapshot.items.count == 1 else {
            return false
        }
        let fileURLType = NSPasteboard.PasteboardType.fileURL.rawValue
        var matchedNonce = false
        var matchedPath = false
        var matchedImage = false
        var matchedFullImageBytes = false
        var hasStandardImageType = false
        var hasNonStandardImageType = false
        for (rawType, data) in snapshot.items[0].typesAndData {
            if SystemPasteboardAccess.transientPasteboardTypes.contains(rawType)
                || SystemPasteboardAccess.isBenignDynamicType(rawType)
            { continue }
            let isStandardImage = pureImageEchoAllowedTypes.contains(rawType)
            if isStandardImage { hasStandardImageType = true } else { hasNonStandardImageType = true }
            if rawType == SystemPasteboardAccess.stagedPasteNonceType {
                guard String(data: data, encoding: .utf8) == spec.nonce else { return false }
                matchedNonce = true
            } else if rawType == fileURLType {
                let resolved = URL(dataRepresentation: data, relativeTo: nil)
                    .map { Security.canonicalizePath($0.standardizedFileURL.path) }
                guard !spec.canonicalStagedPath.isEmpty, resolved == spec.canonicalStagedPath else { return false }
                matchedPath = true
            } else if plainTextPasteboardTypes.contains(rawType) {
                let txt = String(data: data, encoding: .utf8)?.trimmed ?? ""
                guard !txt.isEmpty,
                    [spec.rawStagedPath, spec.canonicalStagedPath, spec.stagedURLString].contains(txt)
                else { return false }
                matchedPath = true
            } else if spec.imageByteCount > 0 && !data.isEmpty {
                let sliceMatches =
                    data.count == spec.imageByteCount && Data(data.prefix(64)) == spec.head64
                    && Data(data.suffix(64)) == spec.tail64
                if sliceMatches {
                    matchedImage = true
                    if isStandardImage && data == spec.imageData { matchedFullImageBytes = true }
                } else if rawType == spec.imageUTI || isStandardImage { return false }
            }
        }
        if matchedNonce && (spec.imageByteCount == 0 || matchedImage) { return true }
        if matchedPath && (spec.imageByteCount == 0 || matchedImage) { return true }
        guard keyboardIdleSeconds >= minKeyboardIdleSeconds else { return false }
        let effectiveMouseIdle = mouseIdleSeconds ?? keyboardIdleSeconds
        let elapsed = elapsedSinceSelfWriteSeconds ?? 0.0
        let countMatches = verifiedCount.flatMap { v in expectedCount.map { v == $0 + 1 } } ?? false
        return hasStandardImageType && !hasNonStandardImageType && effectiveMouseIdle >= minKeyboardIdleSeconds
            && countMatches && elapsed >= 0.0 && elapsed <= pureImageEchoMaxElapsedSeconds
            && spec.imageByteCount > 0 && matchedFullImageBytes
    }

    /// Structured paste scope holding `AsyncSerialGate` + `@TaskLocal` non-reentrancy guard.
    /// `defer` always restores the user clipboard if still owned; staged file ownership transfers on success
    /// unless `cleanupStagedFileOnExit` is true, and is always cleaned up on thrown errors.
    public nonisolated func withStagedReferencePasteSession<T: Sendable>(
        imagePath: String, maxLongEdge: Int = ImageTranscoder.defaultMaxReferenceLongEdge,
        skipIdleWait: Bool = false, cleanupStagedFileOnExit: Bool = false,
        body: @Sendable (ClipboardPasteSession) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let prepared = try ImageTranscoder.prepareReferenceImage(atPath: imagePath, maxLongEdge: maxLongEdge)
        let stagedURL = try ImageTranscoder.stagePreparedReferenceImage(
            prepared, in: stagingDirectory, pruneOlderThan: stagedReferenceTTLSeconds)
        let nonce = String.lowerUUID()
        let spec = StagedPasteOwnershipSpec(
            nonce: nonce, imageData: prepared.data, imageUTI: prepared.utType.identifier, stagedURL: stagedURL)
        let minEchoIdle =
            idleThresholdSeconds > 0 ? max(Self.defaultIdleThresholdSeconds, idleThresholdSeconds) : 0.0
        do {
            if !skipIdleWait { try await waitForUserIdleBeforeUI() }
            let result = try await withClipboardLock { guardActor in
                let initialSnapshot = try guardActor.snapshotProtectedClipboard()
                let session = ClipboardPasteSession(
                    owner: guardActor, initialSnapshot: initialSnapshot, stagedFileURL: stagedURL,
                    spec: spec, minEchoIdle: minEchoIdle)
                defer { session.restoreOnExitIfNeeded() }
                return try await body(session)
            }
            if cleanupStagedFileOnExit { ImageTranscoder.cleanupStagedReferenceFiles([stagedURL]) }
            return result
        } catch {
            ImageTranscoder.cleanupStagedReferenceFiles([stagedURL])
            throw error
        }
    }

    public nonisolated func executeReferenceImagePasteTransaction(
        imagePath: String, maxLongEdge: Int = ImageTranscoder.defaultMaxReferenceLongEdge,
        skipIdleWait: Bool = false, maxPreemptionRetries: Int = ClipboardGuard.defaultPasteMaxPreemptionRetries,
        preemptionBackoffSeconds: TimeInterval = ClipboardGuard.defaultPastePreemptionBackoffSeconds,
        mountPollTimeoutSeconds: TimeInterval = ClipboardGuard.defaultPasteMountPollTimeoutSeconds,
        uploadingMountTimeoutSeconds: TimeInterval = ClipboardGuard.defaultPasteUploadingMountTimeoutSeconds,
        postMountSettleSeconds: TimeInterval = ClipboardGuard.defaultPastePostMountSettleSeconds,
        mountPollIntervalSeconds: TimeInterval = ClipboardGuard.defaultPasteMountPollIntervalSeconds,
        fallbackTriggerDelaySeconds: TimeInterval = 0.36,
        triggerPaste: @Sendable (_ attempt: Int) async throws -> Bool,
        fallbackPaste: (@Sendable (_ attempt: Int) async throws -> Void)? = nil,
        hasMountedOrUploading: @Sendable () async -> Bool, isUploading: (@Sendable () async -> Bool)? = nil
    ) async throws -> ReferenceImagePasteOutcome {
        try await executeReferenceImagePasteTransaction(
            imagePath: imagePath, maxLongEdge: maxLongEdge, skipIdleWait: skipIdleWait,
            maxPreemptionRetries: maxPreemptionRetries, preemptionBackoffSeconds: preemptionBackoffSeconds,
            mountPollTimeoutSeconds: mountPollTimeoutSeconds,
            uploadingMountTimeoutSeconds: uploadingMountTimeoutSeconds,
            postMountSettleSeconds: postMountSettleSeconds, mountPollIntervalSeconds: mountPollIntervalSeconds,
            fallbackTriggerDelaySeconds: fallbackTriggerDelaySeconds,
            triggerPasteDisposition: { try await triggerPaste($0) ? .delivered : .notDelivered },
            fallbackPaste: fallbackPaste, hasMountedOrUploading: hasMountedOrUploading, isUploading: isUploading)
    }

    public nonisolated func executeReferenceImagePasteTransaction(
        imagePath: String, maxLongEdge: Int = ImageTranscoder.defaultMaxReferenceLongEdge,
        skipIdleWait: Bool = false, maxPreemptionRetries: Int = ClipboardGuard.defaultPasteMaxPreemptionRetries,
        preemptionBackoffSeconds: TimeInterval = ClipboardGuard.defaultPastePreemptionBackoffSeconds,
        mountPollTimeoutSeconds: TimeInterval = ClipboardGuard.defaultPasteMountPollTimeoutSeconds,
        uploadingMountTimeoutSeconds: TimeInterval = ClipboardGuard.defaultPasteUploadingMountTimeoutSeconds,
        postMountSettleSeconds: TimeInterval = ClipboardGuard.defaultPastePostMountSettleSeconds,
        mountPollIntervalSeconds: TimeInterval = ClipboardGuard.defaultPasteMountPollIntervalSeconds,
        fallbackTriggerDelaySeconds: TimeInterval = 0.36,
        triggerPasteDisposition: @Sendable (_ attempt: Int) async throws -> PasteTriggerDisposition,
        fallbackPaste: (@Sendable (_ attempt: Int) async throws -> Void)? = nil,
        hasMountedOrUploading: @Sendable () async -> Bool, isUploading: (@Sendable () async -> Bool)? = nil
    ) async throws -> ReferenceImagePasteOutcome {
        let retryCap = min(1, max(0, maxPreemptionRetries))
        return try await withStagedReferencePasteSession(
            imagePath: imagePath, maxLongEdge: maxLongEdge, skipIdleWait: skipIdleWait
        ) { session in
            var preemptionRetries = 0
            var attemptsExecuted = 0
            var lastEchoCount: Int?
            func makeOutcome(_ mounted: Bool, _ restored: Bool) -> ReferenceImagePasteOutcome {
                ReferenceImagePasteOutcome(
                    mountedOrUploading: mounted, clipboardRestored: restored,
                    preemptionRetries: preemptionRetries, attemptsExecuted: attemptsExecuted,
                    stagedFileURL: session.stagedFileURL)
            }
            func settleAndRestore(_ expectedCount: Int, _ preempted: Bool) async throws -> Bool {
                guard !preempted else { return false }
                if postMountSettleSeconds > 0 { try await self.sleepFn(postMountSettleSeconds) }
                return session.restoreIfOwned(expectedCount: expectedCount)
            }
            for attempt in 0...retryCap {
                try Task.checkCancellation()
                if let prevEcho = lastEchoCount, case .userPreempted = session.inspectDrift(expectedCount: prevEcho) {
                    return makeOutcome(await hasMountedOrUploading(), false)
                }
                attemptsExecuted = attempt + 1
                let expectedCount = session.writeStagedPayload()
                var userPreempted = false
                var firedFallback = (fallbackPaste == nil)
                var echoObservedCount: Int?
                func checkMounted() async throws -> ReferenceImagePasteOutcome? {
                    if !userPreempted, echoObservedCount == nil {
                        switch session.inspectDrift(expectedCount: expectedCount) {
                        case .unchanged: break
                        case .sameOriginEcho(let verified): echoObservedCount = verified
                        case .userPreempted: userPreempted = true
                        }
                    }
                    guard await hasMountedOrUploading() else { return nil }
                    return makeOutcome(true, try await settleAndRestore(expectedCount, userPreempted))
                }
                func tryFallback() async throws -> ReferenceImagePasteOutcome? {
                    guard !userPreempted, !firedFallback, echoObservedCount == nil, let fallbackPaste else {
                        return nil
                    }
                    firedFallback = true
                    try await fallbackPaste(attempt)
                    return try await checkMounted()
                }
                let disposition = try await triggerPasteDisposition(attempt)
                if let done = try await checkMounted() { return done }
                let (effectiveDelay, postFallbackBudget): (TimeInterval, TimeInterval?) =
                    switch disposition {
                    case .delivered: (fallbackTriggerDelaySeconds, nil)
                    case .deliveredSlowSettle(let delay, let postBudget): (delay, postBudget)
                    case .notDelivered: (0, nil)
                    }
                if disposition == .notDelivered, let done = try await tryFallback() { return done }
                if echoObservedCount == nil {
                    var elapsed: TimeInterval = 0
                    var sawUploading = (await isUploading?()) == true
                    let pollStep = max(0.005, mountPollIntervalSeconds)
                    var baseTimeout = mountPollTimeoutSeconds
                    var extTimeout = max(mountPollTimeoutSeconds, uploadingMountTimeoutSeconds)
                    while elapsed < (sawUploading ? extTimeout : baseTimeout) {
                        try Task.checkCancellation()
                        let limit = sawUploading ? extTimeout : baseTimeout
                        let step = min(pollStep, limit - elapsed)
                        try await self.sleepFn(step)
                        elapsed += step
                        if let done = try await checkMounted() { return done }
                        if echoObservedCount != nil { break }
                        if elapsed >= effectiveDelay && !firedFallback {
                            if let done = try await tryFallback() { return done }
                            if firedFallback, let postBudget = postFallbackBudget {
                                baseTimeout = max(baseTimeout, elapsed + postBudget)
                                extTimeout = max(extTimeout, baseTimeout)
                            }
                        }
                        if !sawUploading, (await isUploading?()) == true { sawUploading = true }
                    }
                    if echoObservedCount == nil {
                        let restored = sawUploading
                            ? try await settleAndRestore(expectedCount, userPreempted)
                            : (!userPreempted && session.restoreIfOwned(expectedCount: expectedCount))
                        return makeOutcome(sawUploading, restored)
                    }
                }
                guard let echoCount = echoObservedCount, attempt < retryCap else {
                    return makeOutcome(false, !userPreempted && session.restoreIfOwned(expectedCount: expectedCount))
                }
                lastEchoCount = echoCount
                preemptionRetries += 1
                if preemptionBackoffSeconds > 0 {
                    try Task.checkCancellation()
                    try await self.sleepFn(preemptionBackoffSeconds)
                }
            }
            return makeOutcome(false, false)
        }
    }

    public nonisolated func extractImageToFile(
        outputPath: String, minShortEdge: Int = 1024, skipIdleWait: Bool = false,
        performCopy: @Sendable () async throws -> Void
    ) async throws -> (result: ExtractedImageResult, clipboardRestored: Bool) {
        try Task.checkCancellation()
        let (raw, restored) = try await captureClipboardImage(skipIdleWait: skipIdleWait, performCopy: performCopy)
        return (try ImageTranscoder.transcodeAndSaveImage(
            rawData: raw, outputPath: outputPath, minShortEdge: minShortEdge), restored)
    }

    internal func captureClipboardImage(
        skipIdleWait: Bool, performCopy: @Sendable () async throws -> Void
    ) async throws -> (data: Data, restored: Bool) {
        if !skipIdleWait { try await waitForUserIdleBeforeUI() }
        return try await withClipboardLock { guardActor in
            if self.harvestBreathingGapSeconds > 0, let last = guardActor.lastHarvestCompletedAt,
                let gap = Optional(self.harvestBreathingGapSeconds - Date().timeIntervalSince(last)), gap > 0
            {
                try Task.checkCancellation()
                try await self.sleepFn(gap)
            }
            let snapshot = try self.snapshotProtectedClipboard()
            let preCopyCount = self.recordSelfChangeCount(self.pasteboard.clearContents())
            var copiedData: Data?
            var expectedCount = preCopyCount
            defer { guardActor.lastHarvestCompletedAt = Date() }
            do {
                try await performCopy()
                let deadline = Date().addingTimeInterval(self.copyPollTimeoutSeconds)
                while true {
                    try Task.checkCancellation()
                    let currentCount = self.pasteboard.changeCount
                    if currentCount != preCopyCount, let data = self.pasteboard.readImageData(), !data.isEmpty {
                        copiedData = data
                        expectedCount = self.recordSelfChangeCount(currentCount)
                        break
                    }
                    if Date() >= deadline { break }
                    try await self.sleepFn(self.copyPollIntervalSeconds)
                }
            } catch {
                _ = self.restoreIfUnchanged(snapshot, expectedCount: preCopyCount)
                throw error
            }
            let restored = self.restoreIfUnchanged(snapshot, expectedCount: expectedCount)
            guard let data = copiedData else { throw ClipboardGuardError.emptyClipboardAfterCopy }
            return (data, restored)
        }
    }
}
