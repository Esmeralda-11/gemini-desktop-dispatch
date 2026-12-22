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
    public static let maxConcurrentDesktopImageRuns = 6
    public static let maxConcurrentDesktopAskRuns = 6
    internal struct PendingBindPauseEntry: Sendable {
        var lastActiveAt: Double?
        var inactiveSince: Double?
        var accumulatedPausedSeconds: Double = 0
    }
    internal struct AutoDrainGateState: Sendable {
        var provider: @Sendable () -> Bool
        var onQueueEnqueued: (@Sendable () -> Void)? = nil
        var pendingBindPauses: [String: PendingBindPauseEntry] = [:]
        var asleepOrphanNotGeneratingCounts: [String: Int] = [:]
    }
    internal let autoDrainGate: OSAllocatedUnfairLock<AutoDrainGateState>
    internal static let snapshotGCQueue = DispatchQueue(label: "com.gdd.snapshot-gc", qos: .utility)
    @TaskLocal internal static var currentPollApprovalReleaseFlag: OSAllocatedUnfairLock<Bool>? = nil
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
        autoDrainGate.withLock { state in
            if state.pendingBindPauses.count > 256, state.pendingBindPauses[runId] == nil {
                state.pendingBindPauses = state.pendingBindPauses.filter { _, existing in
                    let lastSeen = max(existing.lastActiveAt ?? 0, existing.inactiveSince ?? 0)
                    return (now - lastSeen) <= 3600.0
                }
            }
            var entry = state.pendingBindPauses[runId] ?? PendingBindPauseEntry()
            if isActive {
                if let since = entry.inactiveSince {
                    entry.accumulatedPausedSeconds += max(0, now - since)
                    entry.inactiveSince = nil
                }
                entry.lastActiveAt = now
            } else if entry.inactiveSince == nil {
                entry.inactiveSince = entry.lastActiveAt ?? min(now, createdAt)
            }
            state.pendingBindPauses[runId] = entry
            let extraPaused = entry.inactiveSince.map { max(0, now - $0) } ?? 0
            return max(0, (now - createdAt) - entry.accumulatedPausedSeconds - extraPaused)
        }
    }

    internal func clearPendingBindTracking(runId: String) {
        autoDrainGate.withLock {
            _ = $0.pendingBindPauses.removeValue(forKey: runId)
            _ = $0.asleepOrphanNotGeneratingCounts.removeValue(forKey: runId)
        }
    }

    internal func recordAsleepOrphanNotGenerating(runId: String) -> Int {
        autoDrainGate.withLock { state in
            if state.asleepOrphanNotGeneratingCounts.count > 256,
                state.asleepOrphanNotGeneratingCounts[runId] == nil
            {
                state.asleepOrphanNotGeneratingCounts.removeAll()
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
        driver: any GeminiDriving, uiActor: UIActor = UIActor(), ledger: LedgerStore, workspace: WorkspaceEngine? = nil,
        automationState: StageAutomationState = .shared,
        pollIntervalNanoseconds: UInt64 = 400_000_000,
        relayRetryDelayNanoseconds: UInt64 = 350_000_000, deadlineOverrideSeconds: TimeInterval? = nil,
        progressHeartbeatSeconds: TimeInterval? = nil, maxIgnoredDomDoneChecks: Int = 3,
        maxConsecutiveTransientFailures: Int = 6,
        pendingConversationTimeoutSeconds: TimeInterval = 20.0,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        nowProvider: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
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
        self.maxIgnoredDomDoneChecks = max(1, maxIgnoredDomDoneChecks)
        self.maxConsecutiveTransientFailures = max(1, maxConsecutiveTransientFailures)
        self.pendingConversationTimeoutSeconds = max(0.05, pendingConversationTimeoutSeconds)
        self.autoDrainGate = OSAllocatedUnfairLock(initialState: AutoDrainGateState(provider: shouldAutoDrainProvider))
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
        return rec
    }

    internal func sleepNs(_ ns: UInt64) async { if ns > 0 { try? await Task.sleep(nanoseconds: ns) } }

    internal func autoDrainIfAllowed(_ enabled: Bool = true) async {
        if enabled && shouldAutoDrainProvider() { _ = await drainQueueIfPossible() }
    }

    internal func finishOrAwait(_ rec: RunRecord, noWait: Bool, waitSeconds: Int) async throws -> RunRecord {
        noWait
            ? rec
            : (try await awaitRuns(runIds: [rec.runId], waitMode: "all", waitSeconds: waitSeconds).runs.first ?? rec)
    }

    internal func withClaimedHarvest(_ current: RunRecord, _ body: () async throws -> RunRecord) async throws
        -> RunRecord
    {
        try Task.checkCancellation()
        guard await uiActor.tryClaimHarvest(current.runId) else { return ledger.getRun(current.runId) ?? current }
        defer { uiActor.releaseHarvestSync(current.runId) }
        try Task.checkCancellation()
        return try await body()
    }

    internal func tryAcquireIfIdle(
        sessionId: String?, authorizedFolders: [AuthorizedFolderEntry],
        _ acquire: (String?) async throws -> AcquiredWorkspace
    ) async throws -> AcquiredWorkspace? {
        guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else { return nil }
        let preferred = await resolvePreferredSlotId(sessionId: sessionId, authorizedFolders: authorizedFolders)
        do { return try await acquire(preferred) } catch  where WorkspaceEngine.isAllSlotsBusyError(error) {
            return nil
        }
    }

    internal func resolvePreferredSlotId(sessionId: String?, authorizedFolders: [AuthorizedFolderEntry]) async -> String?
    {
        let now = nowProvider()
        let idleIds = Set(
            workspace.slotStatus(authorizedFolders: authorizedFolders)
                .filter { workspace.isSlotClaimable($0, at: now) }
                .map(\.slotId)
        )
        guard !idleIds.isEmpty else { return nil }
        if let hint = await driver.currentAttachedFolderHint(),
            let hot = workspace.slotId(matchingFolderHint: hint, authorizedFolders: authorizedFolders),
            idleIds.contains(hot)
        {
            return hot
        }
        if let sessionId, !sessionId.isEmpty, let sticky = ledger.getStickySession(sessionId)?.lastSlotId,
            idleIds.contains(sticky),
            workspace.slotId(
                matchingFolderHint: workspace.slotsRoot.appendingPathComponent(sticky, isDirectory: true).path,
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
        else {
            return
        }
        await driver.parkWindowOnStageIfEnabled()
    }

    private func evaluateLiveSmokeGateNow() async -> LiveSmokeReport? {
        let now = nowProvider()
        let sum = ledger.summary(limit: 10, sessionId: nil)
        let leasedBusy = workspace.slotStatus().filter { !workspace.isSlotClaimable($0, at: now) }.count
        let busySlots = leasedBusy + uiActor.inFlightHarvestRunIds().count
        let cap = await driver.sessionExecutionCapability()
        let isWinFront = await driver.isGeminiWindowFrontmost()
        let frontmost =
            isWinFront ? true : await driver.isUserActivelyUsingGeminiForeground()
        return LiveSmokeReport.evaluatePreflightGate(
            runningRuns: sum.runningRuns,
            queuedRuns: sum.queuedRuns,
            needsApprovalRuns: sum.needsApprovalRuns,
            busySlots: busySlots,
            isGeminiFrontmost: frontmost,
            sessionState: cap.interactiveState,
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
        return ["rate limit", "rate_limit", "quota", "429"].contains(where: { lower.contains($0) })
            || message.contains("限流") || message.contains("额度")
    }
    internal var configStateDir: URL { ledger.databaseURL.deletingLastPathComponent() }
    internal func loadConfig() -> GDDConfig { GDDConfigStore.load(stateDir: configStateDir) }


    internal func submitBoundSlotRequest<T: Sendable>(
        _ req: SubmitRequest, workspace acq: AcquiredWorkspace, onSubmitted: @Sendable (SubmitResult) throws -> T
    ) async throws -> T {
        do {
            return try await uiActor.withSerialUI {
                let sub = try await driver.submit(req)
                workspace.bindConversation(slotId: acq.slotId, convId: sub.conversation.id)
                return try onSubmitted(sub)
            }
        } catch {
            _ = try? workspace.releaseSlot(acq.leaseId, force: true)
            throw error
        }
    }

    internal static func deriveFollowupImageOutputPath(
        previousOutputFile: String?, batchOutputDir: String?
    ) -> String? {
        let fm = FileManager.default
        if let prev = previousOutputFile?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            let prevURL = URL(fileURLWithPath: prev)
            if prevURL.pathExtension.isEmpty || Security.isSupportedDesktopImageOutputExtension(prev) {
                let dirURL = prevURL.deletingLastPathComponent()
                let ext = prevURL.pathExtension.isEmpty ? "png" : prevURL.pathExtension
                let rawStem = prevURL.deletingPathExtension().lastPathComponent
                let baseStem: String
                if let range = rawStem.range(of: #"_edit\d+$"#, options: .regularExpression) {
                    baseStem = String(rawStem[..<range.lowerBound])
                } else {
                    baseStem = rawStem
                }
                for idx in 1...999 {
                    let candidate = dirURL.appendingPathComponent("\(baseStem)_edit\(idx).\(ext)").path
                    if !fm.fileExists(atPath: candidate),
                        let valid = try? Security.validateOutputPath(candidate)
                    {
                        return valid
                    }
                }
            }
        }
        if let dir = batchOutputDir?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
            for idx in 1...999 {
                let candidate = dirURL.appendingPathComponent("edit-\(idx).png").path
                if !fm.fileExists(atPath: candidate),
                    let valid = try? Security.validateOutputPath(candidate)
                {
                    return valid
                }
            }
        }
        return nil
    }

    internal static func validateOptionalOutputFile(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        if raw.contains("\0") || raw.contains("\n") || raw.contains("\r") {
            return try Security.validateOutputPath(raw)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : try Security.validateOutputPath(raw)
    }

    public static func buildImageArtifactJSON(_ r: RunRecord, index: Int) -> JSONValue {
        let trackIdx = r.trackIndex ?? (index + 1)
        let candId = String(format: "cand-%02d", trackIdx)
        var item: [String: JSONValue] = [
            "index": .int(trackIdx),
            "candidate_id": .string(candId),
            "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId),
            "status": .string(r.status.rawValue),
            "image_generated": .bool(r.imageGenerated ?? false),
        ]
        if let role = r.roleLabel { item["role"] = .string(role) }
        if let saved = r.savedTo { item["saved_to"] = .string(saved) }
        if let w = r.imageWidth { item["width"] = .int(w) }
        if let h = r.imageHeight { item["height"] = .int(h) }
        if let bc = r.imageByteCount { item["byte_count"] = .int(bc) }
        if let sha = r.imageSha256Prefix { item["sha256_prefix"] = .string(sha) }
        if let ar = r.aspectRatio { item["aspect_ratio"] = .string(ar) }
        if let note = r.note { item["note"] = .string(note) }
        if let err = r.errorReason { item["error"] = .string(err) }
        return .object(item)
    }

    public func writeImageBatchManifestIfReady(runs: [RunRecord], outputDir: String?) -> String? {
        guard let rawDir = outputDir?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDir.isEmpty,
            let validDir = try? Security.validateOutputDirectoryPath(rawDir)
        else { return nil }
        let manifestRuns: [RunRecord]
        if let batchId = runs.compactMap(\.batchId).first {
            let fullBatch = ledger.findRuns(byBatchId: batchId)
            manifestRuns = (fullBatch.isEmpty ? runs : fullBatch).sorted {
                ($0.trackIndex ?? Int.max) < ($1.trackIndex ?? Int.max)
            }
        } else {
            manifestRuns = runs.sorted { ($0.trackIndex ?? Int.max) < ($1.trackIndex ?? Int.max) }
        }
        guard !manifestRuns.isEmpty,
            manifestRuns.allSatisfy({ $0.strategy == .askImage && $0.status.isTerminal })
        else { return nil }
        let dirURL = URL(fileURLWithPath: validDir, isDirectory: true)
        guard (try? Security.ensureExplicitOutputDirectory(dirURL)) != nil else { return nil }
        let manifestPath = dirURL.appendingPathComponent("manifest.json").path
        let artifacts = manifestRuns.enumerated().map { Self.buildImageArtifactJSON($1, index: $0) }
        let iso = ISO8601DateFormatter().string(from: Date())
        let manifest: JSONValue = .object([
            "schema": .string("gdd-image-batch/v1"),
            "generated_at": .string(iso),
            "output_dir": .string(validDir),
            "all_terminal": .bool(true),
            "artifacts": .array(artifacts),
        ])
        return try? Security.writeExplicitOutput(to: manifestPath, content: manifest.prettyPrintedJSONString() + "\n")
    }

    /// Writes combined Markdown `batchOutputFile` when all sibling `.ask` tracks in a detached batch finish.
    internal func writeAskBatchOutputIfReady(for run: RunRecord) {
        guard run.strategy == .ask, let batchId = run.batchId, !batchId.isEmpty,
            let batchOut = run.batchOutputFile, !batchOut.isEmpty,
            !WorkspaceEngine.isKnownBinaryExtension(batchOut)
        else { return }
        let peers = ledger.findRuns(byBatchId: batchId)
        guard peers.count > 1, peers.allSatisfy({ $0.status.isTerminal }) else { return }
        let combined = peers.enumerated().map { idx, r in
            let heading = r.roleLabel ?? r.title ?? "Track \(idx + 1)"
            let body = (r.markdown?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? r.errorReason ?? "(no output)"
            return "## \(heading)\n\n\(body)"
        }.joined(separator: "\n\n---\n\n")
        _ = Self.writeExplicitOutputSafely(to: batchOut, existingSavedTo: nil, content: combined)
    }

    internal static func writeExplicitOutputSafely(to rawPath: String?, existingSavedTo: String?, content: String) -> (
        savedTo: String?, writeError: String?
    ) {
        guard existingSavedTo == nil, let out = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty
        else { return (existingSavedTo, nil) }
        if WorkspaceEngine.isKnownBinaryExtension(out) {
            return (nil, "output_write_failed: refusing to write plain text to binary path '\(out)'")
        }
        do { return (try Security.writeExplicitOutput(to: out, content: content), nil) } catch {
            return (nil, "output_write_failed: \(Security.scrubSecrets(error.localizedDescription))")
        }
    }

    internal static func resolveExplicitSlotOutputPath(
        targetPath: String, harvest: HarvestReport
    ) -> String? {
        guard !harvest.outputFiles.isEmpty else { return nil }
        let targetURL = URL(fileURLWithPath: targetPath)
        let targetName = targetURL.lastPathComponent.lowercased()
        let targetExt = targetURL.pathExtension.lowercased()
        let declaredNorms: [String] = (harvest.beacon?.outputs ?? []).compactMap { raw in
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
            while s.hasPrefix("./") { s = String(s.dropFirst(2)) }
            if s.lowercased().hasPrefix("outputs/") { s = String(s.dropFirst(8)) }
            return s.isEmpty ? nil : s.lowercased()
        }
        let beaconFiles = harvest.outputFiles.filter { path in
            declaredNorms.contains {
                path.lowercased().hasSuffix("/" + $0) || URL(fileURLWithPath: path.lowercased()).lastPathComponent == $0
            }
        }
        let byName = (beaconFiles + harvest.outputFiles).first {
            URL(fileURLWithPath: $0).lastPathComponent.lowercased() == targetName
        }
        let byExt =
            targetExt.isEmpty
            ? nil
            : (beaconFiles + harvest.outputFiles).first {
                URL(fileURLWithPath: $0).pathExtension.lowercased() == targetExt
            }
        let sole =
            beaconFiles.count == 1 ? beaconFiles[0] : (harvest.outputFiles.count == 1 ? harvest.outputFiles[0] : nil)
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
            let targetURL = URL(fileURLWithPath: validTarget)
            try GDDPaths.atomicCopyPrivate(
                from: URL(fileURLWithPath: sourcePath), to: targetURL, preserveExistingParentPermissions: true)
            return (validTarget, nil)
        } catch {
            return (existingSavedTo, "output_file_write_failed: \(Security.scrubSecrets(error.localizedDescription))")
        }
    }

    internal func convergePendingConversationBeforeNextTrack(_ initial: RunRecord) async -> RunRecord {
        var rec = initial
        guard rec.conversationId.hasPrefix("pending-") else { return rec }
        let budget = min(4.0, pendingConversationTimeoutSeconds)
        let deadline = Date().addingTimeInterval(budget)
        let tickNs = max(10_000_000, min(250_000_000, pollIntervalNanoseconds))
        while rec.conversationId.hasPrefix("pending-"), Date() < deadline, !Task.isCancelled {
            let knownIds = ledger.allKnownManagedConversationIds(excludingRunId: rec.runId)
                .union(
                    workspace.slotStatus().filter { $0.runId != rec.runId }.compactMap(\.convId).filter {
                        !$0.isEmpty && !$0.hasPrefix("pending-")
                    })
            let pendingRef = rec.conversationRef
            if let resolved = try? await uiActor.withSerialUI({
                try await driver.resolvePendingConversation(pendingRef, knownExistingConversationIds: knownIds)
            }), !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") {
                if let sid = rec.slotId { workspace.bindConversation(slotId: sid, convId: resolved.id) }
                if let updated = try? ledger.mutateRun(
                    rec.runId,
                    {
                        $0.conversationId = resolved.id
                        if let t = resolved.title, $0.title == nil || $0.title?.isEmpty == true {
                            $0.title = t
                        }
                    })
                {
                    rec = updated
                } else {
                    rec.conversationId = resolved.id
                }
                break
            }
            try? await Task.sleep(nanoseconds: tickNs)
        }
        return rec
    }
}
