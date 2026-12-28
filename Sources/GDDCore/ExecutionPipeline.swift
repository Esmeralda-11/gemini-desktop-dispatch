import Darwin
import Foundation
import os

/// Core execution orchestrator managing serial UI submissions (`UIActor`), parallel 6-slot execution,
/// SQLite FIFO auto-queueing, `kqueue` File Bus waiting, 2x tiered auto-resume, and approval hard-stops.
public struct ExecutionPipeline: Sendable {
    public let driver: any GeminiDriving
    public let uiActor: UIActor
    public let ledger: LedgerStore
    public let workspace: WorkspaceEngine
    public let automationState: StageAutomationState
    public let pollIntervalNanoseconds: UInt64
    public let relayRetryDelayNanoseconds: UInt64
    public let deadlineOverrideSeconds: TimeInterval?
    public let progressHeartbeatSeconds: TimeInterval?
    public let maxIgnoredDomDoneChecks: Int
    public let maxConsecutiveTransientFailures: Int
    public let pendingConversationTimeoutSeconds: TimeInterval
    public let environmentProvider: @Sendable () -> [String: String]
    public let nowProvider: @Sendable () -> Double
    public let loopUptimeProvider: @Sendable () -> Double
    public static let maxConcurrentDesktopImageRuns = 6
    public static let maxConcurrentDesktopAskRuns = 6

    internal struct PendingBindPauseEntry: Sendable {
        var lastActiveUptime: Double?
        var lastWallSeenAt: Double
        var isPaused: Bool = false
        var accumulatedActiveSeconds: Double = 0
    }

    internal struct AskAwakeActivityEntry: Sendable {
        var lastActiveUptime: Double
        var lastWallProgressAt: Double
    }

    internal struct AutoDrainGateState: Sendable {
        var provider: @Sendable () -> Bool
        var onQueueEnqueued: (@Sendable () -> Void)?
        var pendingBindPauses: [String: PendingBindPauseEntry] = [:]
        var asleepOrphanNotGeneratingCounts: [String: Int] = [:]
        var askAwakeActivity: [String: AskAwakeActivityEntry] = [:]
    }

    internal var uptimeNow: Double { workspace.uptimeProvider() }
    internal var loopUptimeNow: Double { loopUptimeProvider() }

    internal let autoDrainGate: OSAllocatedUnfairLock<AutoDrainGateState>
    internal static let snapshotGCQueue = DispatchQueue(label: "com.gdd.snapshot-gc", qos: .utility)
    @TaskLocal internal static var currentPollApprovalReleaseFlag: OSAllocatedUnfairLock<Bool>?
    public var shouldAutoDrainProvider: @Sendable () -> Bool {
        get { autoDrainGate.withLock { $0.provider } }
        nonmutating set { autoDrainGate.withLock { $0.provider = newValue } }
    }

    public func setShouldAutoDrainProvider(_ provider: @escaping @Sendable () -> Bool) {
        autoDrainGate.withLock { $0.provider = provider }
    }

    public func setOnQueueEnqueued(_ handler: (@Sendable () -> Void)?) {
        autoDrainGate.withLock { $0.onQueueEnqueued = handler }
    }

    internal func notifyQueueEnqueued() {
        autoDrainGate.withLock { $0.onQueueEnqueued }?()
    }

    @discardableResult
    internal func observePendingBindElapsed(
        runId: String, createdAt: Double, now: Double, isActive: Bool
    ) -> Double {
        let up = uptimeNow
        return autoDrainGate.withLock { state in
            if state.pendingBindPauses.count > 256, state.pendingBindPauses[runId] == nil {
                state.pendingBindPauses = state.pendingBindPauses.filter { _, e in
                    (now - e.lastWallSeenAt) <= 3600.0
                }
            }
            if var entry = state.pendingBindPauses[runId] {
                if isActive {
                    if !entry.isPaused, let lastUp = entry.lastActiveUptime {
                        entry.accumulatedActiveSeconds += max(0, up - lastUp)
                    }
                    entry.isPaused = false
                    entry.lastActiveUptime = up
                } else {
                    entry.isPaused = true
                }
                entry.lastWallSeenAt = now
                state.pendingBindPauses[runId] = entry
                return entry.accumulatedActiveSeconds
            }
            let initialCap = min(5.0, pendingConversationTimeoutSeconds * 0.5)
            let seededActive = min(max(0, now - createdAt), initialCap)
            let entry = PendingBindPauseEntry(
                lastActiveUptime: isActive ? up : nil, lastWallSeenAt: now,
                isPaused: !isActive, accumulatedActiveSeconds: seededActive)
            state.pendingBindPauses[runId] = entry
            return seededActive
        }
    }

    internal func recordAskRunMonotonicActivity(runId: String, wallProgressAt: Double) {
        let up = uptimeNow
        autoDrainGate.withLock { state in
            if state.askAwakeActivity.count > 256, state.askAwakeActivity[runId] == nil {
                state.askAwakeActivity = state.askAwakeActivity.filter { _, e in
                    (up - e.lastActiveUptime) <= 7200.0
                }
            }
            state.askAwakeActivity[runId] = AskAwakeActivityEntry(
                lastActiveUptime: up, lastWallProgressAt: wallProgressAt)
        }
    }

    internal func isAskRunAwakeWithinStaleBudget(
        runId: String, wallProgressAt: Double, staleAskSeconds: TimeInterval
    ) -> Bool {
        let up = uptimeNow
        return autoDrainGate.withLock { state in
            guard var entry = state.askAwakeActivity[runId] else { return false }
            if wallProgressAt > entry.lastWallProgressAt {
                entry.lastActiveUptime = up
                entry.lastWallProgressAt = wallProgressAt
                state.askAwakeActivity[runId] = entry
                return true
            }
            return (up - entry.lastActiveUptime) < max(1.0, staleAskSeconds)
        }
    }

    internal func clearPendingBindTracking(runId: String) {
        autoDrainGate.withLock {
            _ = $0.pendingBindPauses.removeValue(forKey: runId)
            _ = $0.asleepOrphanNotGeneratingCounts.removeValue(forKey: runId)
            _ = $0.askAwakeActivity.removeValue(forKey: runId)
        }
    }

    internal func recordAsleepOrphanNotGenerating(runId: String) -> Int {
        let needsPrune = autoDrainGate.withLock { state in
            state.asleepOrphanNotGeneratingCounts.count > 256
                && state.asleepOrphanNotGeneratingCounts[runId] == nil
        }
        let activeRunIds: Set<String>? =
            needsPrune
            ? Set(ledger.listActiveSlotRuns(limit: 256).map(\.runId))
                .union(ledger.loadAllSlots().compactMap(\.runId))
            : nil
        return autoDrainGate.withLock { state in
            if let activeRunIds, state.asleepOrphanNotGeneratingCounts.count > 256 {
                state.asleepOrphanNotGeneratingCounts = state.asleepOrphanNotGeneratingCounts.filter {
                    activeRunIds.contains($0.key)
                }
            }
            let next = (state.asleepOrphanNotGeneratingCounts[runId] ?? 0) + 1
            state.asleepOrphanNotGeneratingCounts[runId] = next
            return next
        }
    }

    internal func clearAsleepOrphanNotGenerating(runId: String) {
        autoDrainGate.withLock { _ = $0.asleepOrphanNotGeneratingCounts.removeValue(forKey: runId) }
    }

    public init(
        driver: any GeminiDriving, uiActor: UIActor = UIActor(), ledger: LedgerStore,
        workspace: WorkspaceEngine? = nil, automationState: StageAutomationState = .shared,
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        relayRetryDelayNanoseconds: UInt64 = 350_000_000,
        deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil, maxIgnoredDomDoneChecks: Int = 3,
        maxConsecutiveTransientFailures: Int = 6,
        pendingConversationTimeoutSeconds: TimeInterval = 20.0,
        environmentProvider: @escaping @Sendable () -> [String: String] = {
            ProcessInfo.processInfo.environment
        },
        nowProvider: @escaping @Sendable () -> Double = { Date.nowUnix },
        loopUptimeProvider: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        shouldAutoDrainProvider: @escaping @Sendable () -> Bool = { true }
    ) {
        self.driver = driver
        self.uiActor = uiActor
        self.ledger = ledger
        self.workspace = workspace ?? WorkspaceEngine(ledger: ledger)
        self.automationState = automationState
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        self.relayRetryDelayNanoseconds = relayRetryDelayNanoseconds
        self.deadlineOverrideSeconds = deadlineOverrideSeconds
        self.progressHeartbeatSeconds = progressHeartbeatSeconds
        self.environmentProvider = environmentProvider
        self.nowProvider = nowProvider
        self.loopUptimeProvider = loopUptimeProvider
        self.maxIgnoredDomDoneChecks = max(1, maxIgnoredDomDoneChecks)
        self.maxConsecutiveTransientFailures = max(1, maxConsecutiveTransientFailures)
        self.pendingConversationTimeoutSeconds = max(0.05, pendingConversationTimeoutSeconds)
        self.autoDrainGate = OSAllocatedUnfairLock(
            initialState: AutoDrainGateState(provider: shouldAutoDrainProvider))
    }

    public func currentAuthorizedFolders() async -> [AuthorizedFolderEntry] {
        await driver.readAuthorizedFolders()
    }

    internal static func slotMode(for strategy: RunStrategyKind) -> String {
        strategy == .slotGit ? "git" : (strategy == .slotReadOnly ? "readonly" : "pack")
    }

    internal static func slotOwnsRun(_ slot: SlotLeaseRecord, _ run: RunRecord) -> Bool {
        slot.runId == run.runId && (run.leaseId == nil || slot.leaseId == run.leaseId)
    }

    internal static func encodeSpec(_ spec: QueuedTaskSpec) throws -> String {
        String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
    }

    internal static func withElapsed(_ rec: RunRecord, _ sec: Double) -> RunRecord {
        var copy = rec
        copy.elapsedSeconds = sec
        return copy
    }

    internal static func joinNotes(_ parts: String?...) -> String? {
        let joined = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "; ")
        return joined.isEmpty ? nil : joined
    }

    internal func upsertAndReturn(_ rec: RunRecord) throws -> RunRecord {
        try ledger.upsertRun(rec)
        if rec.status == .running && !rec.strategy.usesSlot {
            recordAskRunMonotonicActivity(
                runId: rec.runId, wallProgressAt: max(rec.updatedAt, rec.lastProgressAt ?? rec.createdAt))
        }
        return rec
    }

    internal func sleepNs(_ ns: UInt64) async {
        if ns > 0 { try? await Task.sleep(nanoseconds: ns) }
    }

    internal func autoDrainIfAllowed(_ enabled: Bool = true) async {
        if enabled && shouldAutoDrainProvider() { _ = await drainQueueIfPossible() }
    }

    internal func finishOrAwait(
        _ rec: RunRecord, noWait: Bool, waitSeconds: Int
    ) async throws -> RunRecord {
        noWait
            ? rec
            : (try await awaitRuns(
                runIds: [rec.runId], waitMode: "all", waitSeconds: waitSeconds
            ).runs.first ?? rec)
    }

    internal func withClaimedHarvest(
        _ current: RunRecord, _ body: () async throws -> RunRecord
    ) async throws -> RunRecord {
        try Task.checkCancellation()
        guard await uiActor.tryClaimHarvest(current.runId) else {
            return ledger.getRun(current.runId) ?? current
        }
        defer { uiActor.releaseHarvestSync(current.runId) }
        try Task.checkCancellation()
        return try await body()
    }

    internal func knownConversationIds(excludingRunId runId: String) -> Set<String> {
        ledger.allKnownManagedConversationIds(excludingRunId: runId).union(
            workspace.slotStatus().filter { $0.runId != runId }.compactMap(\.convId)
                .filter { !$0.isEmpty && !$0.hasPrefix("pending-") })
    }

    internal func applyResolvedPendingConversation(
        _ resolved: ConversationRef?, to rec: inout RunRecord, slotId: String? = nil
    ) -> Bool {
        guard let resolved, !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") else {
            return false
        }
        if let sid = slotId ?? rec.slotId {
            workspace.bindConversation(slotId: sid, convId: resolved.id, expectedLeaseId: rec.leaseId)
        }
        if let updated = try? ledger.mutateRun(rec.runId, {
            $0.conversationId = resolved.id
            if let t = resolved.title, $0.title?.isEmpty != false { $0.title = t }
        }) {
            rec = updated
        } else {
            rec.conversationId = resolved.id
        }
        return true
    }

    internal func rotateSlotBeacon(
        slotPath: String, oldNonce: String, newNonce: String
    ) -> (url: URL, data: Data?) {
        let beaconURL = slotPath.dirURL.appendingPathComponent("STATUS.json")
        let backup =
            !Security.isSymlink(beaconURL.path)
            ? GDDPaths.readPrivateRegularFile(atPath: beaconURL.path) : nil
        workspace.removeStaleBeacon(slotPath: slotPath)
        workspace.updateBriefNonce(slotPath: slotPath, oldNonce: oldNonce, newNonce: newNonce)
        return (beaconURL, backup)
    }

    internal func restoreRotatedSlotBeacon(
        slotPath: String, oldNonce: String, newNonce: String,
        backup: (url: URL, data: Data?)
    ) {
        workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: oldNonce)
        if let data = backup.data, !Security.isSymlink(backup.url.path) {
            try? GDDPaths.atomicWritePrivate(data, to: backup.url)
        }
    }

    internal func isForeignSlotOwner(for run: RunRecord) -> Bool {
        run.slotId.flatMap { sid in ledger.loadAllSlots().first { $0.slotId == sid } }
            .map { $0.status != "idle" && !Self.slotOwnsRun($0, run) } ?? false
    }

    internal func restoreRotatedSlotBeaconIfSafe(
        for run: RunRecord, slotPath: String, oldNonce: String, newNonce: String,
        backup: (url: URL, data: Data?)
    ) {
        guard ownsActiveSlotLease(for: run, allowHarvested: true) else { return }
        restoreRotatedSlotBeacon(
            slotPath: slotPath, oldNonce: oldNonce, newNonce: newNonce, backup: backup)
    }

    internal func tryAcquireIfIdle(
        sessionId: String?, authorizedFolders: [AuthorizedFolderEntry],
        _ acquire: (String?) async throws -> AcquiredWorkspace
    ) async throws -> AcquiredWorkspace? {
        guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else { return nil }
        let pref = await resolvePreferredSlotId(
            sessionId: sessionId, authorizedFolders: authorizedFolders)
        do {
            return try await acquire(pref)
        } catch where WorkspaceEngine.isAllSlotsBusyError(error) {
            return nil
        }
    }

    internal func resolvePreferredSlotId(
        sessionId: String?, authorizedFolders: [AuthorizedFolderEntry]
    ) async -> String? {
        let now = nowProvider()
        let idleIds = Set(
            workspace.slotStatus(authorizedFolders: authorizedFolders)
                .filter { workspace.isSlotClaimable($0, at: now) }.map(\.slotId))
        guard !idleIds.isEmpty else { return nil }
        if let hint = await driver.currentAttachedFolderHint(),
            let hot = workspace.slotId(matchingFolderHint: hint, authorizedFolders: authorizedFolders),
            idleIds.contains(hot)
        {
            return hot
        }
        if let sessionId, !sessionId.isEmpty,
            let sticky = ledger.getStickySession(sessionId)?.lastSlotId, idleIds.contains(sticky),
            workspace.slotId(
                matchingFolderHint: workspace.slotsRoot.appendingPathComponent(
                    sticky, isDirectory: true
                ).path,
                authorizedFolders: authorizedFolders) == sticky
        {
            return sticky
        }
        return nil
    }

    internal func hasPendingApprovalRuns() -> Bool { ledger.hasPendingApprovalRuns() }

    internal func releaseApprovalHoldIfCleared(wasNeedsApproval: Bool) async {
        guard wasNeedsApproval, !hasPendingApprovalRuns() else { return }
        if let flag = Self.currentPollApprovalReleaseFlag,
            flag.withLock({ prev in
                defer { prev = true }
                return prev
            })
        {
            return
        }
        await driver.releaseRecallHold(reason: "needs_approval")
        if (await driver.sessionExecutionCapability()).allowsDisplayTopologyMutation {
            await driver.parkWindowOnStageIfEnabled()
        }
    }

    internal func parkStageUnlessApprovalPending() async {
        guard !hasPendingApprovalRuns(),
            (await driver.sessionExecutionCapability()).allowsDisplayTopologyMutation
        else { return }
        await driver.parkWindowOnStageIfEnabled()
    }

    private func evaluateLiveSmokeGateNow() async -> LiveSmokeReport? {
        let now = nowProvider()
        let counts = ledger.statusCounts(sessionId: nil)
        let leasedBusy = workspace.slotStatus().filter { !workspace.isSlotClaimable($0, at: now) }.count
        let busySlots = leasedBusy + uiActor.inFlightHarvestRunIds().count
        let cap = await driver.sessionExecutionCapability()
        let isFront =
            (await driver.isGeminiWindowFrontmost())
            ? true : await driver.isUserActivelyUsingGeminiForeground()
        return LiveSmokeReport.evaluatePreflightGate(
            runningRuns: counts.running, queuedRuns: counts.queued,
            needsApprovalRuns: counts.needsApproval, busySlots: busySlots,
            isGeminiFrontmost: isFront, sessionState: cap.interactiveState,
            allowsLiveSmoke: cap.allowsLiveSmoke)
    }

    public func runDoctorLiveSmoke() async -> LiveSmokeReport {
        if let gated = await evaluateLiveSmokeGateNow() { return gated }
        if await uiActor.hasPendingSerialWaiters() {
            let cap = await driver.sessionExecutionCapability()
            return LiveSmokeReport(
                ok: false, skipped: true, skipReason: .skippedBusySlots,
                exitCode: LiveSmokeReport.skippedExitCode, sessionState: cap.interactiveState,
                notes: ["Skipped live-smoke due to pending serial UI waiters."])
        }
        do {
            return try await uiActor.withSerialUI {
                if let gated = await self.evaluateLiveSmokeGateNow() { return gated }
                return await self.driver.runLiveSmoke()
            }
        } catch {
            let cap = await driver.sessionExecutionCapability()
            return LiveSmokeReport(
                ok: false, exitCode: 1, sessionState: cap.interactiveState,
                notes: ["Live smoke aborted: \(Security.scrubSecrets(error.localizedDescription))"])
        }
    }

    public static func isQuotaOrRateLimitError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return ["rate limit", "rate_limit", "quota", "429"].contains(where: lower.contains)
            || message.contains("限流") || message.contains("额度")
    }

    internal var configStateDir: URL { ledger.databaseURL.deletingLastPathComponent() }
    internal func loadConfig() -> GDDConfig { GDDConfigStore.load(stateDir: configStateDir) }

    internal enum BoundSlotSubmitAbort: Error {
        case cancelledOrLeaseLost
    }

    internal func ownsActiveSlotLease(
        for run: RunRecord, allowHarvested: Bool = false
    ) -> Bool {
        guard let sid = run.slotId, let live = ledger.getRun(run.runId),
            Self.isSameActiveSlotGeneration(live, as: run),
            let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            Self.slotOwnsRun(slot, live)
        else { return false }
        return slot.status == "leased" || (allowHarvested && slot.status == "harvested")
    }

    internal func mutateActiveSlotGeneration(
        _ target: RunRecord, allowHarvested: Bool = false, _ body: (inout RunRecord) -> Void
    ) throws -> (record: RunRecord, mutated: Bool) {
        try withoutActuallyEscaping(body) { fn in
            try ledger.withSlotAndRunTransaction { map, readRun, editRun in
                guard let live = readRun(target.runId),
                    Self.isSameActiveSlotGeneration(live, as: target),
                    let sid = live.slotId, let slot = map[sid], Self.slotOwnsRun(slot, live),
                    slot.status == "leased" || (allowHarvested && slot.status == "harvested"),
                    let updated = try editRun(target.runId, fn)
                else { return (readRun(target.runId) ?? target, false) }
                return (updated, true)
            }
        }
    }

    internal func submitFencedSlotPrompt(
        _ req: SubmitRequest, for run: RunRecord, allowHarvested: Bool = false
    ) async throws -> SubmitResult {
        guard ownsActiveSlotLease(for: run, allowHarvested: allowHarvested) else {
            throw BoundSlotSubmitAbort.cancelledOrLeaseLost
        }
        let sub = try await uiActor.withSerialUI {
            guard self.ownsActiveSlotLease(for: run, allowHarvested: allowHarvested) else {
                throw BoundSlotSubmitAbort.cancelledOrLeaseLost
            }
            return try await self.driver.submit(req)
        }
        if let sid = run.slotId, !sub.conversation.id.isEmpty, sub.conversation.id != run.conversationId {
            workspace.bindConversation(
                slotId: sid, convId: sub.conversation.id, expectedLeaseId: run.leaseId)
        }
        return sub
    }

    internal func submitBoundSlotRequest<T: Sendable>(
        _ req: SubmitRequest, workspace acq: AcquiredWorkspace,
        preSubmitCheck: (@Sendable () -> Bool)? = nil,
        onSubmitted: @Sendable (SubmitResult) async throws -> T
    ) async throws -> T {
        let submittedConv = OSAllocatedUnfairLock<String?>(initialState: nil)
        do {
            return try await uiActor.withSerialUI {
                let leaseValid = ledger.loadAllSlots().contains {
                    $0.slotId == acq.slotId && $0.status == "leased" && $0.leaseId == acq.leaseId
                }
                guard leaseValid, preSubmitCheck?() ?? true else {
                    throw BoundSlotSubmitAbort.cancelledOrLeaseLost
                }
                let sub = try await driver.submit(req)
                submittedConv.withLock { $0 = sub.conversation.id }
                workspace.bindConversation(
                    slotId: acq.slotId, convId: sub.conversation.id, expectedLeaseId: acq.leaseId)
                return try await onSubmitted(sub)
            }
        } catch {
            if let convId = submittedConv.withLock({ $0 }) {
                _ = workspace.quarantineSlot(
                    acq.slotId, expectedLeaseId: acq.leaseId, convId: convId, now: nowProvider(),
                    ttlSec: WorkspaceEngine.quarantineRetrySeconds)
            } else {
                _ = try? workspace.releaseSlot(acq.leaseId, force: true)
            }
            throw error
        }
    }

    internal static func deriveFollowupImageOutputPath(
        previousOutputFile: String?, batchOutputDir: String?
    ) -> String? {
        func firstUnused(in dirURL: URL, name: (Int) -> String) -> String? {
            for idx in 1...999 {
                let cand = dirURL.appendingPathComponent(name(idx)).path
                if !FileManager.default.fileExists(atPath: cand), let valid = try? Security.validateOutputPath(cand) {
                    return valid
                }
            }
            return nil
        }
        if let prev = previousOutputFile?.nonEmptyTrimmed {
            let prevURL = prev.fileURL
            if prevURL.pathExtension.isEmpty || Security.isSupportedDesktopImageOutputExtension(prev) {
                let ext = prevURL.pathExtension.isEmpty ? "png" : prevURL.pathExtension
                let rawStem = prevURL.deletingPathExtension().lastPathComponent
                let baseStem =
                    rawStem.range(of: #"_edit\d+$"#, options: .regularExpression).map {
                        String(rawStem[..<$0.lowerBound])
                    } ?? rawStem
                let parentDir = prevURL.deletingLastPathComponent()
                if let hit = firstUnused(in: parentDir, name: { "\(baseStem)_edit\($0).\(ext)" }) {
                    return hit
                }
            }
        }
        return batchOutputDir?.nonEmptyTrimmed.flatMap { firstUnused(in: $0.dirURL, name: { "edit-\($0).png" }) }
    }

    internal static func validateOptionalOutputFile(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        if raw.contains("\0") || raw.contains("\n") || raw.contains("\r") {
            return try Security.validateOutputPath(raw)
        }
        return try raw.nonEmptyTrimmed.map(Security.validateOutputPath)
    }

    public static func buildImageArtifactJSON(_ r: RunRecord, index: Int) -> JSONValue {
        let trackIdx = r.trackIndex ?? (index + 1)
        var item: [String: JSONValue] = [
            "index": .int(trackIdx),
            "candidate_id": .string(String(format: "cand-%02d", trackIdx)),
            "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId),
            "status": .string(r.status.rawValue),
            "image_generated": .bool(r.imageGenerated ?? false),
        ]
        for (k, v) in [
            ("role", r.roleLabel), ("saved_to", r.savedTo), ("sha256_prefix", r.imageSha256Prefix),
            ("aspect_ratio", r.aspectRatio), ("note", r.note), ("error", r.errorReason),
        ] { if let v { item[k] = .string(v) } }
        for (k, v) in [
            ("width", r.imageWidth), ("height", r.imageHeight), ("byte_count", r.imageByteCount),
        ] { if let v { item[k] = .int(v) } }
        return .object(item)
    }

    public func writeImageBatchManifestIfReady(runs: [RunRecord], outputDir: String?) -> String? {
        guard let rawDir = outputDir?.nonEmptyTrimmed,
            let validDir = try? Security.validateOutputDirectoryPath(rawDir)
        else { return nil }
        let sourceRuns: [RunRecord] =
            runs.compactMap(\.batchId).first.map { bid in
                let full = ledger.findRuns(byBatchId: bid)
                return full.isEmpty ? runs : full
            } ?? runs
        let manifestRuns = sourceRuns.sorted {
            ($0.trackIndex ?? Int.max) < ($1.trackIndex ?? Int.max)
        }
        guard !manifestRuns.isEmpty,
            manifestRuns.allSatisfy({ $0.strategy == .askImage && $0.status.isTerminal })
        else { return nil }
        let dirURL = validDir.dirURL
        guard (try? Security.ensureExplicitOutputDirectory(dirURL)) != nil else { return nil }
        let manifest: JSONValue = .object([
            "schema": "gdd-image-batch/v1",
            "generated_at": .string(ISO8601DateFormatter().string(from: Date())),
            "output_dir": .string(validDir),
            "all_terminal": true,
            "artifacts": .array(
                manifestRuns.enumerated().map { Self.buildImageArtifactJSON($1, index: $0) }),
        ])
        return try? Security.writeExplicitOutput(
            to: dirURL.appendingPathComponent("manifest.json").path,
            content: manifest.prettyPrintedJSONString() + "\n")
    }

    /// Writes combined Markdown `batchOutputFile` when all sibling `.ask` tracks in a detached batch finish.
    internal func writeAskBatchOutputIfReady(for run: RunRecord) {
        guard run.strategy == .ask, let batchId = run.batchId, !batchId.isEmpty,
            let batchOut = run.batchOutputFile, !batchOut.isEmpty,
            !WorkspaceEngine.isKnownBinaryExtension(batchOut)
        else { return }
        let peers = ledger.findRuns(byBatchId: batchId)
        guard peers.count > 1, peers.allSatisfy(\.status.isTerminal) else { return }
        let combined = peers.enumerated().map { idx, r in
            let heading = r.roleLabel ?? r.title ?? "Track \(idx + 1)"
            let body = r.markdown?.nonEmptyTrimmed ?? r.errorReason ?? "(no output)"
            return "## \(heading)\n\n\(body)"
        }.joined(separator: "\n\n---\n\n")
        _ = Self.writeExplicitOutputSafely(to: batchOut, existingSavedTo: nil, content: combined)
    }

    internal static func writeExplicitOutputSafely(
        to rawPath: String?, existingSavedTo: String?, content: String
    ) -> (savedTo: String?, error: String?) {
        guard existingSavedTo == nil, let out = rawPath?.nonEmptyTrimmed else {
            return (existingSavedTo, nil)
        }
        if WorkspaceEngine.isKnownBinaryExtension(out) {
            return (nil, "output_write_failed: refusing to write plain text to binary path '\(out)'")
        }
        do {
            return (try Security.writeExplicitOutput(to: out, content: content), nil)
        } catch {
            return (nil, "output_write_failed: \(Security.scrubSecrets(error.localizedDescription))")
        }
    }

    internal static func resolveExplicitSlotOutputPath(
        targetPath: String, harvest: HarvestReport
    ) -> String? {
        guard !harvest.outputFiles.isEmpty else { return nil }
        let targetURL = targetPath.fileURL
        let targetName = targetURL.lastPathComponent.lowercased()
        let targetExt = targetURL.pathExtension.lowercased()
        let declared: [String] = (harvest.beacon?.outputs ?? []).compactMap { raw in
            var s = raw.trimmed.replacingOccurrences(of: "\\", with: "/")
            while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
            if s.lowercased().hasPrefix("outputs/") { s = String(s.dropFirst(8)) }
            return s.isEmpty ? nil : s.lowercased()
        }
        let beaconFiles = harvest.outputFiles.filter { path in
            let lp = path.lowercased()
            return declared.contains { lp.hasSuffix("/" + $0) || lp.fileURL.lastPathComponent == $0 }
        }
        let pool = beaconFiles + harvest.outputFiles
        let byName = pool.first { $0.fileURL.lastPathComponent.lowercased() == targetName }
        let byExt = targetExt.isEmpty ? nil : pool.first { $0.fileURL.pathExtension.lowercased() == targetExt }
        let sole =
            beaconFiles.count == 1
            ? beaconFiles[0] : (harvest.outputFiles.count == 1 ? harvest.outputFiles[0] : nil)
        guard let matched = byName ?? byExt ?? sole, !Security.isSymlink(matched) else { return nil }
        return matched
    }

    internal static func resolveExplicitSlotOutputContent(
        targetPath: String, harvest: HarvestReport, fallbackMarkdown: String
    ) -> String {
        guard let matched = resolveExplicitSlotOutputPath(targetPath: targetPath, harvest: harvest),
            !WorkspaceEngine.isBinaryFile(atPath: matched),
            let text = try? String(contentsOfFile: matched, encoding: .utf8)
        else { return fallbackMarkdown }
        return Security.scrubSecrets(text)
    }

    internal static func copyExplicitBinaryOutputSafely(
        from sourcePath: String, to targetPath: String, existingSavedTo: String?
    ) -> (savedTo: String?, error: String?) {
        guard existingSavedTo == nil else { return (existingSavedTo, nil) }
        do {
            let validTarget = try Security.validateOutputPath(targetPath)
            try GDDPaths.atomicCopyPrivate(
                from: sourcePath.fileURL, to: validTarget.fileURL,
                preserveExistingParentPermissions: true)
            return (validTarget, nil)
        } catch {
            return (
                existingSavedTo,
                "output_file_write_failed: \(Security.scrubSecrets(error.localizedDescription))"
            )
        }
    }

    internal func convergePendingConversationBeforeNextTrack(_ initial: RunRecord) async -> RunRecord {
        var rec = initial
        guard rec.conversationId.hasPrefix("pending-") else { return rec }
        let deadlineUptime = loopUptimeNow + min(4.0, pendingConversationTimeoutSeconds)
        let tickNs = max(10_000_000, min(250_000_000, pollIntervalNanoseconds))
        while rec.conversationId.hasPrefix("pending-"), loopUptimeNow < deadlineUptime, !Task.isCancelled {
            let knownIds = knownConversationIds(excludingRunId: rec.runId)
            let pendingRef = rec.conversationRef
            let resolved = try? await uiActor.withSerialUI {
                try await driver.resolvePendingConversation(
                    pendingRef, knownExistingConversationIds: knownIds)
            }
            if applyResolvedPendingConversation(resolved, to: &rec) { break }
            try? await Task.sleep(nanoseconds: tickNs)
        }
        return rec
    }

    internal func stopOrQuarantineSlotBeforeRelease(
        for current: RunRecord, slotId: String?, requiresTurnStop: Bool
    ) async {
        guard requiresTurnStop, let sid = slotId ?? current.slotId, sid != "claiming" else {
            releaseOwnedSlotLease(for: current, slotId: slotId)
            return
        }
        guard
            let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            slot.status != "idle", Self.slotOwnsRun(slot, current)
        else { return }
        let initialConv = !current.conversationId.isEmpty ? current.conversationId : (slot.convId ?? "")
        let stopOutcome: (stopped: Bool, convId: String)
        if !initialConv.isEmpty, (await driver.sessionExecutionCapability()).allowsUIAutomation {
            stopOutcome =
                (await withSerialUIIfAutomationAllowed {
                    let cid = await self.resolvePendingSlotConversationLocked(current, slotId: sid)
                    return (await self.driver.stopTurn(cid, allowUnminimize: false), cid)
                }) ?? (false, initialConv)
        } else {
            stopOutcome = (initialConv.isEmpty, initialConv)
        }
        if stopOutcome.stopped {
            releaseOwnedSlotLease(for: current, slotId: sid)
        } else {
            _ = workspace.quarantineSlot(
                sid, expectedLeaseId: slot.leaseId ?? current.leaseId, runId: current.runId,
                convId: stopOutcome.convId, now: nowProvider(),
                ttlSec: WorkspaceEngine.quarantineRetrySeconds)
        }
    }

    public static func utf8BoundarySafePrefix(of data: Data, maxBytes: Int) -> Data {
        guard maxBytes > 0, !data.isEmpty else { return Data() }
        guard data.count > maxBytes else { return data }
        return data.withUnsafeBytes { rawBuf -> Data in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return Data() }
            var cut = maxBytes
            var probe = cut - 1
            let floorIdx = max(0, cut - 4)
            while probe >= floorIdx && (base[probe] & 0xC0) == 0x80 {
                if probe == 0 { break }
                probe -= 1
            }
            if (base[probe] & 0xC0) == 0x80 {
                cut = probe
            } else {
                let lead = base[probe]
                let seqLen =
                    lead < 0x80
                    ? 1
                    : ((lead & 0xE0) == 0xC0
                        ? 2 : ((lead & 0xF0) == 0xE0 ? 3 : ((lead & 0xF8) == 0xF0 ? 4 : 1)))
                if probe + seqLen > cut { cut = probe }
            }
            return cut > 0 ? Data(bytes: base, count: cut) : Data()
        }
    }

    public static func formatUTF8SafeReviewPatch(
        _ patchData: Data, changedFiles: [String], maxBytes: Int = 40_000
    ) -> String {
        guard !patchData.isEmpty, maxBytes > 0 else { return "" }
        guard patchData.count > maxBytes else {
            return Security.scrubSecrets(String(decoding: patchData, as: UTF8.self))
        }
        let safeSlice = utf8BoundarySafePrefix(of: patchData, maxBytes: maxBytes)
        let filesList = changedFiles.isEmpty ? "(none)" : changedFiles.joined(separator: ", ")
        let banner =
            "[TRUNCATED: original \(patchData.count) bytes, showing first \(safeSlice.count) UTF-8-safe bytes]\n"
            + "Changed files (\(changedFiles.count)): \(filesList)\n"
        return Security.scrubSecrets(banner + String(decoding: safeSlice, as: UTF8.self))
    }

    internal static func buildSlotIgnitionPrompt(nonce: String) -> String {
        "请读取当前关联文件夹根目录的 `BRIEF.md`，严格按其中要求在隔离目录内完成任务（运行校验令牌 `run_nonce`: `\(nonce)`）。\n"
            + "长任务请按阶段及时将已完成进展写入 `outputs/` 或 `workspace/`（20 分钟内完成阶段落盘）；所有交付产物请写入 `outputs/`"
            + "（代码改动直接提交/写入 `workspace/`），最后一步务必原子写入包含相同 `run_nonce` 的 `STATUS.json`。"
    }

    internal static func buildPartialRestoreIgnitionPrompt(
        nonce: String, extraPrompt: String?
    ) -> String {
        let extra = extraPrompt?.trimmed ?? ""
        return "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(nonce)`）。\n"
            + "注意：当前槽位已从上次中断保存的半成品快照完整恢复，请先检查 `outputs/` 与 `workspace/` 中已有进度直接从断点接力完成，切勿重头重做！"
            + (extra.isEmpty ? "" : "\n补充续跑要求：\(extra)")
            + "\n完成后最后一步务必在槽位根目录原子写入包含最新 `run_nonce`（`\(nonce)`）的 `STATUS.json`。"
    }
}
