import Darwin
import Foundation
import os

private enum QueueDrainOutcome: Sendable {
    case started(RunRecord?)
    case retryLater
}

extension ExecutionPipeline {
    private static let inFlightClaimingByLedger =
        OSAllocatedUnfairLock<[ObjectIdentifier: Set<String>]>(initialState: [:])

    internal func markClaimingInFlight(_ runId: String) {
        let key = ObjectIdentifier(ledger)
        Self.inFlightClaimingByLedger.withLock { _ = $0[key, default: []].insert(runId) }
    }

    internal func unmarkClaimingInFlight(_ runId: String) {
        let key = ObjectIdentifier(ledger)
        Self.inFlightClaimingByLedger.withLock { map in
            map[key]?.remove(runId)
            if map[key]?.isEmpty == true { map.removeValue(forKey: key) }
        }
    }

    internal func isClaimingInFlight(_ runId: String) -> Bool {
        Self.inFlightClaimingByLedger.withLock { $0[ObjectIdentifier(ledger)]?.contains(runId) == true }
    }

    internal func clearIdleSlotConvIfNeeded(slotId: String) {
        _ = try? ledger.withSlotTransaction { map in
            if var s = map[slotId], s.status == "idle", s.convId != nil {
                s.convId = nil
                map[slotId] = s
            }
        }
    }

    internal func rollbackCancelledSlotClaim(acq: AcquiredWorkspace) {
        _ = try? workspace.releaseSlot(acq.leaseId, force: true)
        clearIdleSlotConvIfNeeded(slotId: acq.slotId)
    }

    private static func clearSlotBindingFields(_ rec: inout RunRecord, clearSpec: Bool = false) {
        rec.slotId = nil
        rec.leaseId = nil
        rec.folder = nil
        rec.workDir = nil
        if clearSpec { rec.queuedSpecJSON = nil }
    }

    /// Returns `nil` when UI submission is permitted right now, or the exact queue-deferral note tag otherwise.
    private func checkUIQueueBlockTag() async -> String? {
        guard (await driver.sessionExecutionCapability()).allowsUIAutomation else {
            return "queued_waiting_for_session_active"
        }
        return await driver.hasBlockingWindowModalOrRecallHold() ? "queued_waiting_for_window_unblock" : nil
    }

    private func demoteClaimingRunToQueued(
        runId: String, baseNote: String?, tag: String
    ) throws -> (record: RunRecord?, didQueue: Bool) {
        var didQueue = false
        let rec = try ledger.mutateRun(runId) {
            guard $0.status == .queued else { return }
            didQueue = true
            Self.clearSlotBindingFields(&$0)
            $0.note = Self.joinNotes(baseNote, tag)
        }
        return (rec, didQueue)
    }

    internal func releaseSlotsOwnedByRun(
        runId: String, knownLeaseId: String?, allSlots: [SlotLeaseRecord]? = nil
    ) {
        if let knownLeaseId { _ = try? workspace.releaseSlot(knownLeaseId, force: true) }
        for slot in (allSlots ?? ledger.loadAllSlots())
        where slot.status != "idle" && (slot.runId == runId || (knownLeaseId != nil && slot.leaseId == knownLeaseId)) {
            _ = try? workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true)
        }
    }

    internal func reconcileStaleClaimingRuns(now: Double) {
        let claiming = ledger.listQueuedRuns(limit: 32).filter { $0.status == .queued && $0.slotId == "claiming" }
        guard !claiming.isEmpty else { return }
        let allSlots = workspace.slotStatus()
        let activeIds = Set(allSlots.compactMap { !workspace.isSlotClaimable($0, at: now) ? $0.runId : nil })
        for c in claiming where !isClaimingInFlight(c.runId) {
            let bound = allSlots.filter { $0.runId == c.runId && $0.status != "idle" }
            guard (now - c.updatedAt) > 180 || bound.contains(where: { workspace.isSlotClaimable($0, at: now) })
                || !activeIds.contains(c.runId)
            else { continue }
            for slot in bound { _ = try? workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true) }
            _ = try? ledger.mutateRun(c.runId) {
                if $0.status == .queued && $0.slotId == "claiming" {
                    $0.slotId = nil
                    $0.leaseId = nil
                }
            }
        }
    }

    private func validateLaunchPlanInputs(
        tracks: [CompiledTrack], files: [ContextFileSpec], repoDir: String?, diff: String?
    ) throws {
        for i in 0..<tracks.count {
            guard let folderI = tracks[i].folder else { continue }
            for j in (i + 1)..<tracks.count {
                if let folderJ = tracks[j].folder, Security.pathsOverlap(folderI, folderJ) {
                    throw SecurityError.forbiddenMountPath(
                        "Concurrent tasks mount overlapping folders ('\(folderI)' vs '\(folderJ)').")
                }
            }
        }
        try files.forEach { _ = try Security.validateInputFile($0.path) }
        if let repoDir, !repoDir.isEmpty { _ = try Security.validateMountFolderPath(repoDir) }
        if let diff, !diff.isEmpty { _ = try Security.validateDiffSpec(diff) }
        for track in tracks {
            if let sr = track.sourceRepo, !sr.isEmpty {
                let validSR = try Security.validateMountFolderPath(sr)
                if track.strategy == .slotGit
                    && !FileManager.default.fileExists(atPath: (validSR as NSString).appendingPathComponent(".git"))
                {
                    throw SecurityError.invalidPath("Not a git repo: \(validSR)")
                }
            }
            if let ef = track.folder, !ef.isEmpty { _ = try Security.validateMountFolderPath(ef) }
            if let out = track.outputFile, !out.isEmpty { _ = try Security.validateOutputPath(out) }
            if let imgs = track.inputFiles, !imgs.isEmpty { _ = try Security.validateReferenceImageFiles(imgs) }
        }
    }

    private static func resetRunningState(_ rec: inout RunRecord, sub: SubmitResult, startedAt: Double, note: String?) {
        rec.status = .running
        rec.deliveryState = .running
        rec.conversationId = sub.conversation.id
        rec.model = sub.appliedModel
        rec.queuedSpecJSON = nil
        rec.errorReason = nil
        rec.note = note
        rec.createdAt = startedAt
        rec.lastProgressAt = startedAt
        rec.elapsedSeconds = 0
        rec.ignoredDomDoneCount = 0
        rec.consecutiveTransientCount = 0
    }

    internal static func activateSlotRun(
        _ rec: inout RunRecord, acq: AcquiredWorkspace, sub: SubmitResult, nonce: String, startedAt: Double,
        note: String?
    ) {
        resetRunningState(&rec, sub: sub, startedAt: startedAt, note: note)
        rec.slotId = acq.slotId
        rec.leaseId = acq.leaseId
        rec.folder = acq.slotPath
        rec.workDir = acq.workDir
        rec.branch = acq.branch ?? rec.branch
        rec.baseCommit = acq.baseCommit ?? rec.baseCommit
        rec.sourceRepo = acq.sourceRepo ?? rec.sourceRepo
        rec.runNonce = nonce
        rec.sidebarCleanedAt = nil
        rec.sidebarCleanupState = nil
    }

    private static func activateNonSlotRun(
        _ rec: inout RunRecord, sub: SubmitResult, appliedMode: GeminiMode, isImage: Bool, fallbackFolder: String?,
        connectedApp: String?, trackCards: Bool, startedAt: Double, note: String?
    ) {
        resetRunningState(&rec, sub: sub, startedAt: startedAt, note: note)
        rec.level = (appliedMode == .task) ? nil : sub.appliedLevel
        rec.slotId = nil
        rec.folder = isImage ? nil : (sub.appliedFolder ?? fallbackFolder)
        if !isImage, let connectedApp { rec.connectedApp = connectedApp }
        if trackCards { rec.beforeImageCardCount = sub.beforeImageCardCount ?? 0 }
    }

    /// Binds an acquired physical slot lease onto a `.queued` run, submits the Task ignition request inside
    /// `submitBoundSlotRequest`, and rolls back lease + slot conversation binding cleanly if cancelled mid-flight.
    internal func activateAndLaunchSlotRun(
        runId: String, acq: AcquiredWorkspace, ignitionPrompt: String, model: String, slotTitle: String, nonce: String,
        startedAt: Double? = nil, baseNote: String?, extraNote: String? = nil
    ) async throws -> (activated: Bool, record: RunRecord?) {
        var stillQueued = false
        let preRec: RunRecord?
        do {
            preRec = try ledger.mutateRun(runId) { rec in
                guard rec.status == .queued else { return }
                stillQueued = true
                rec.leaseId = acq.leaseId
                rec.folder = acq.slotPath
                rec.workDir = acq.workDir
            }
        } catch {
            rollbackCancelledSlotClaim(acq: acq)
            throw error
        }
        guard stillQueued else {
            rollbackCancelledSlotClaim(acq: acq)
            return (false, preRec ?? ledger.getRun(runId))
        }
        let req = SubmitRequest(prompt: ignitionPrompt, mode: .task, model: model, level: nil, folder: acq.slotPath)
        do {
            return try await submitBoundSlotRequest(req, workspace: acq) { sub in
                var activated = false
                let ts = startedAt ?? Date().timeIntervalSince1970
                let mergedNote = Self.joinNotes(baseNote, sub.note, extraNote)
                let mutated = try self.ledger.mutateRun(runId) { rec in
                    guard rec.status == .queued else { return }
                    activated = true
                    rec.title = slotTitle
                    Self.activateSlotRun(&rec, acq: acq, sub: sub, nonce: nonce, startedAt: ts, note: mergedNote)
                }
                if !activated {
                    self.rollbackCancelledSlotClaim(acq: acq)
                    return (false, mutated ?? self.ledger.getRun(runId))
                }
                return (true, mutated)
            }
        } catch {
            clearIdleSlotConvIfNeeded(slotId: acq.slotId)
            _ = try? ledger.mutateRun(runId) { rec in
                if rec.status == .queued && rec.leaseId == acq.leaseId {
                    rec.leaseId = nil
                    rec.folder = nil
                    rec.workDir = nil
                }
            }
            throw error
        }
    }

    /// Prepares clipboard state outside `UIActor` and submits a non-slot `.ask` or `.askImage` request serially.
    internal func launchClaimedNonSlotRun(
        prompt: String, strategy: RunStrategyKind, mode: GeminiMode, model: String, level: String?, folder: String?,
        aspectRatio: String?, inputFiles: [String], connectedApp: String?, batchOutputDir: String?,
        requireQueuedRunId: String? = nil, onSubmitted: @Sendable (SubmitResult, GeminiMode, Bool) throws -> RunRecord?
    ) async throws -> RunRecord? {
        let isImage = strategy == .askImage
        let effMode: GeminiMode = isImage ? .ask : mode
        let effLevel: String? = (effMode == .task) ? nil : level
        let tracksCards = isImage || connectedApp != nil || !inputFiles.isEmpty || batchOutputDir != nil
        if let qid = requireQueuedRunId, ledger.getRun(qid)?.status != .queued { return nil }
        if !inputFiles.isEmpty { try await driver.prepareForClipboardOperation() }
        if let qid = requireQueuedRunId, ledger.getRun(qid)?.status != .queued { return nil }
        let req = SubmitRequest(
            prompt: prompt, mode: effMode, model: model, level: effLevel, folder: isImage ? nil : folder,
            imageGen: isImage ? ImageGenerationOptions(aspectRatio: aspectRatio, inputFiles: inputFiles) : nil,
            referenceImages: isImage ? [] : inputFiles, connectedApp: isImage ? nil : connectedApp)
        return try await uiActor.withSerialUI {
            if let qid = requireQueuedRunId, self.ledger.getRun(qid)?.status != .queued { return nil }
            return try onSubmitted(try await self.driver.submit(req), effMode, tracksCards)
        }
    }

    private func rollbackFailedBatchLaunch(_ launched: [RunRecord]) async {
        let allSlots = ledger.loadAllSlots()
        let now = nowProvider()
        for prev in launched {
            let live = ledger.getRun(prev.runId) ?? prev
            var needsQuarantine = false
            if !live.conversationId.isEmpty && live.strategy.usesSlot {
                let stopped = (try? await uiActor.withSerialUI { await self.driver.stopTurn(live.conversationId) })
                    ?? false
                needsQuarantine = !stopped
            }
            var quarantined = false
            if needsQuarantine {
                for slot in allSlots where slot.status != "idle" && Self.slotOwnsRun(slot, live) {
                    if workspace.quarantineSlot(
                        slot.slotId, expectedLeaseId: slot.leaseId, runId: live.runId, convId: live.conversationId,
                        now: now, ttlSec: WorkspaceEngine.quarantineRetrySeconds) != nil
                    {
                        quarantined = true
                    }
                }
            }
            if !quarantined {
                releaseSlotsOwnedByRun(
                    runId: prev.runId, knownLeaseId: live.leaseId ?? prev.leaseId, allSlots: allSlots)
            }
            _ = try? ledger.mutateRun(prev.runId) {
                if !$0.status.isTerminal {
                    $0.status = .cancelled
                    $0.errorReason = "Rolled back after sibling track launch failed."
                }
                Self.clearSlotBindingFields(&$0, clearSpec: true)
            }
        }
    }

    public func launchPlan(
        tracks: [CompiledTrack], files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil,
        verifyProfile: VerifyProfile = .none, reviewGate: Bool = false, outputFile: String? = nil,
        sessionId: String? = nil, detach: Bool = false, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> (runs: [RunRecord], warnings: [String]) {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        try validateLaunchPlanInputs(tracks: tracks, files: files, repoDir: repoDir, diff: diff)
        let purelyDeferred = detach && tracks.count > 1 && tracks.allSatisfy { !$0.strategy.usesSlot }

        let executeBody: @Sendable () async throws -> (runs: [RunRecord], warnings: [String]) = {
            try await self.runLaunchBatch(
                tracks: tracks, files: files, repoDir: repoDir, diff: diff, verifyProfile: verifyProfile,
                reviewGate: reviewGate, validatedOut: validatedOut, sessionId: sessionId, detach: detach,
                purelyDeferred: purelyDeferred, providedAuthorizedFolders: authorizedFolders)
        }
        if purelyDeferred { return try await executeBody() }
        guard (await driver.sessionExecutionCapability()).allowsUIAutomation else { return try await executeBody() }
        if !(await driver.hasBlockingWindowModalOrRecallHold()) { await parkStageUnlessApprovalPending() }
        return try await driver.withBatchFocusScope(executeBody)
    }

    private func runLaunchBatch(
        tracks: [CompiledTrack], files: [ContextFileSpec], repoDir: String?, diff: String?,
        verifyProfile: VerifyProfile, reviewGate: Bool, validatedOut: String?, sessionId: String?, detach: Bool,
        purelyDeferred: Bool, providedAuthorizedFolders: [AuthorizedFolderEntry]?
    ) async throws -> (runs: [RunRecord], warnings: [String]) {
        let authFolders: [AuthorizedFolderEntry]
        if purelyDeferred {
            authFolders = []
        } else {
            if let providedAuthorizedFolders {
                authFolders = providedAuthorizedFolders
            } else {
                authFolders = await currentAuthorizedFolders()
            }
            refreshGraceProtectedLeases(now: nowProvider())
            if shouldAutoDrainProvider(), (await driver.sessionExecutionCapability()).allowsUIAutomation {
                _ = await drainQueueCore(authorizedFolders: authFolders)
            }
        }
        let reqVerifyRaw = verifyProfile != .none ? verifyProfile.rawValue : nil
        let verifyReqJSON = reqVerifyRaw.map { JSONValue.object(["requested": .string($0)]).prettyPrintedJSONString() }
        let batchId = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
        let batchOut = tracks.count > 1 ? validatedOut : nil
        let baseNow = Date().timeIntervalSince1970

        @Sendable func makeSeed(
            runId: String, nonce: String, orderedAt: Double, track: CompiledTrack, singleOut: String?, title: String?,
            mode: GeminiMode, level: String?, status: RunStatus, verifyReq: Bool = false,
            mutate: (inout RunRecord) -> Void = { _ in }
        ) -> RunRecord {
            var rec = RunRecord(
                runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId, batchOutputFile: batchOut,
                title: title, roleLabel: track.roleLabel, mode: mode, strategy: track.strategy, model: track.model,
                level: level, status: status, deliveryState: .running, detach: detach, outputFile: singleOut,
                runNonce: nonce, requestedVerifyProfile: verifyReq ? reqVerifyRaw : nil,
                verifyJSON: verifyReq ? verifyReqJSON : nil, createdAt: orderedAt, updatedAt: orderedAt,
                lastProgressAt: orderedAt)
            mutate(&rec)
            return rec
        }

        var launched: [RunRecord] = []
        var warnings: [String] = []
        var queuedCount = 0
        do {
            for (idx, track) in tracks.enumerated() {
                let singleOut = try track.outputFile.map(Security.validateOutputPath)
                    ?? (tracks.count == 1 ? validatedOut : nil)
                let resolvedRepo = track.sourceRepo ?? repoDir
                let effDiff = diff ?? (track.attachDiff && resolvedRepo != nil ? "working" : nil)
                let orderedAt = baseNow + Double(idx) * 0.0001
                let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                let nonce = UUID().uuidString.lowercased()
                var rec: RunRecord?
                var didQueue = false

                if track.strategy.usesSlot {
                    let slotMode = Self.slotMode(for: track.strategy)
                    let specJSON = try Self.encodeSpec(
                        QueuedTaskSpec(
                            prompt: Security.scrubSecrets(track.prompt), files: files, repoDir: repoDir,
                            sourceRepo: resolvedRepo, diff: effDiff, slotMode: slotMode,
                            verifyProfile: verifyProfile.rawValue, reviewGate: reviewGate, roleLabel: track.roleLabel,
                            attachDiff: track.attachDiff, model: track.model, mode: .task, strategy: track.strategy,
                            outputFile: singleOut, note: track.note.map(Security.scrubSecrets)))
                    let queuedTitle = track.roleLabel ?? "Queued Slot (\(slotMode))"
                    let slotStage = reviewGate ? "build" : "primary"
                    let hasPriorQueued = ledger.listQueuedRuns(limit: 32).contains {
                        $0.strategy.usesSlot && $0.slotId == nil
                    }
                    let uiBlockTag = await checkUIQueueBlockTag()
                    if uiBlockTag != nil || hasPriorQueued
                        || workspace.idleSlotCount(authorizedFolders: authFolders) == 0
                    {
                        let tag = uiBlockTag ?? "queued_waiting_for_slot"
                        rec = try upsertAndReturn(
                            makeSeed(
                                runId: runId, nonce: nonce, orderedAt: orderedAt, track: track, singleOut: singleOut,
                                title: queuedTitle, mode: .task, level: nil, status: .queued, verifyReq: true
                            ) {
                                $0.stage = slotStage
                                $0.reviewGate = reviewGate
                                $0.sourceRepo = resolvedRepo
                                $0.note = Self.joinNotes(track.note, tag)
                                $0.queuedSpecJSON = specJSON
                            })
                        didQueue = true
                    } else {
                        markClaimingInFlight(runId)
                        defer { unmarkClaimingInFlight(runId) }
                        var acquiredLeaseId: String?
                        _ = try upsertAndReturn(
                            makeSeed(
                                runId: runId, nonce: nonce, orderedAt: orderedAt, track: track, singleOut: singleOut,
                                title: queuedTitle, mode: .task, level: nil, status: .queued, verifyReq: true
                            ) {
                                $0.stage = slotStage
                                $0.reviewGate = reviewGate
                                $0.slotId = "claiming"
                                $0.sourceRepo = resolvedRepo
                                $0.queuedSpecJSON = specJSON
                                $0.note = Self.joinNotes(track.note, "claiming_slot")
                            })
                        do {
                            if let acq = try await tryAcquireIfIdle(
                                sessionId: sessionId, authorizedFolders: authFolders,
                                {
                                    try await self.workspace.acquireSlot(
                                        mode: slotMode, runId: runId, runNonce: nonce, brief: track.prompt,
                                        sourceRepo: resolvedRepo, inputFiles: files, diff: effDiff,
                                        preferredSlot: $0, authorizedFolders: authFolders)
                                })
                            {
                                acquiredLeaseId = acq.leaseId
                                warnings.append(contentsOf: acq.warnings)
                                if let deferTag = await checkUIQueueBlockTag() {
                                    rollbackCancelledSlotClaim(acq: acq)
                                    acquiredLeaseId = nil
                                    let dem = try demoteClaimingRunToQueued(
                                        runId: runId, baseNote: track.note, tag: deferTag)
                                    rec = dem.record
                                    didQueue = dem.didQueue
                                } else {
                                    let title = track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))"
                                    let out = try await activateAndLaunchSlotRun(
                                        runId: runId, acq: acq,
                                        ignitionPrompt: Self.buildSlotIgnitionPrompt(nonce: nonce),
                                        model: track.model, slotTitle: title, nonce: nonce, startedAt: orderedAt,
                                        baseNote: track.note)
                                    acquiredLeaseId = nil
                                    rec = out.record
                                        ?? makeSeed(
                                            runId: runId, nonce: nonce, orderedAt: orderedAt, track: track,
                                            singleOut: singleOut, title: title, mode: .task, level: nil,
                                            status: .cancelled
                                        ) { $0.errorReason = "Cancelled during slot launch." }
                                }
                            } else {
                                let dem = try demoteClaimingRunToQueued(
                                    runId: runId, baseNote: track.note, tag: "queued_waiting_for_slot")
                                rec = dem.record
                                didQueue = dem.didQueue
                            }
                        } catch DriverError.windowBlockedByModal {
                            releaseSlotsOwnedByRun(runId: runId, knownLeaseId: acquiredLeaseId)
                            let dem = try demoteClaimingRunToQueued(
                                runId: runId, baseNote: track.note, tag: "queued_waiting_for_window_unblock")
                            rec = dem.record
                            didQueue = dem.didQueue
                        } catch {
                            releaseSlotsOwnedByRun(runId: runId, knownLeaseId: acquiredLeaseId)
                            _ = try? ledger.mutateRun(runId) { row in
                                if !row.status.isTerminal {
                                    row.status = .cancelled
                                    let msg = Security.scrubSecrets(error.localizedDescription)
                                    row.errorReason = error is CancellationError
                                        ? "Cancelled during slot launch." : "Slot launch failed: \(msg)"
                                }
                                Self.clearSlotBindingFields(&row, clearSpec: true)
                            }
                            throw error
                        }
                    }
                } else {
                    let isImage = track.strategy == .askImage
                    let imgs = track.inputFiles ?? []
                    if !isImage && !imgs.isEmpty && track.mode == .task {
                        throw SecurityError.invalidPath(
                            "Reference images ('input_files') are not supported on Task runs; use 'files'.")
                    }
                    let submitPrompt: String
                    let packWarn: String?
                    if isImage {
                        submitPrompt = track.prompt
                        packWarn = nil
                    } else {
                        let packed = try await WorkspaceEngine.packSmallContext(
                            basePrompt: track.prompt, files: files, repoDir: repoDir, diff: effDiff)
                        if let w = packed.warning { warnings.append(w) }
                        submitPrompt = packed.prompt
                        packWarn = packed.warning
                    }
                    let trackIdx = track.trackIndex ?? (idx + 1)
                    let fbLabel = isImage ? "Image \(idx + 1)" : "Track \(idx + 1)"
                    let runTitle = track.roleLabel ?? (tracks.count > 1 ? fbLabel : nil)
                    let effMode: GeminiMode = isImage ? .ask : track.mode
                    let effLevel: String? = (effMode == .task) ? nil : track.level
                    let effFolder = isImage ? nil : track.folder
                    let effRatio = isImage ? track.aspectRatio : nil
                    let effApp = isImage ? nil : track.connectedApp
                    let tracksCards = isImage || effApp != nil || !imgs.isEmpty || track.batchOutputDir != nil

                    @Sendable func makeNonSlot(
                        title: String?, mode: GeminiMode, status: RunStatus,
                        mutate: (inout RunRecord) -> Void = { _ in }
                    ) -> RunRecord {
                        makeSeed(
                            runId: runId, nonce: nonce, orderedAt: orderedAt, track: track, singleOut: singleOut,
                            title: title, mode: mode, level: effLevel, status: status
                        ) {
                            $0.folder = effFolder
                            $0.batchOutputDir = track.batchOutputDir
                            $0.trackIndex = trackIdx
                            $0.aspectRatio = effRatio
                            $0.connectedApp = effApp
                            mutate(&$0)
                        }
                    }

                    @Sendable func enqueueNonSlot(tag: String) throws -> RunRecord {
                        let mergedNote = Self.joinNotes(track.note, packWarn)
                        let specJSON = try Self.encodeSpec(
                            QueuedTaskSpec(
                                prompt: Security.scrubSecrets(submitPrompt), slotMode: "none",
                                roleLabel: track.roleLabel, model: track.model, mode: effMode,
                                strategy: track.strategy, outputFile: singleOut,
                                note: mergedNote.map(Security.scrubSecrets), level: effLevel, folder: effFolder,
                                aspectRatio: effRatio, inputFiles: imgs.isEmpty ? nil : imgs,
                                batchOutputDir: track.batchOutputDir, trackIndex: trackIdx, batchId: batchId,
                                batchOutputFile: batchOut, connectedApp: effApp))
                        return try self.upsertAndReturn(makeNonSlot(title: runTitle, mode: effMode, status: .queued) {
                            $0.queuedSpecJSON = specJSON
                            $0.beforeImageCardCount = tracksCards ? 0 : nil
                            $0.note = Self.joinNotes(mergedNote, tag)
                        })
                    }

                    let cap = isImage ? Self.maxConcurrentDesktopImageRuns : Self.maxConcurrentDesktopAskRuns
                    let needsGate = isImage || tracks.count > 1 || effApp != nil
                    let saturated = ledger.activeAndClaimingCount(strategy: track.strategy) >= cap
                    let uiBlockTag = await checkUIQueueBlockTag()
                    if uiBlockTag != nil || (detach && tracks.count > 1) || (needsGate && saturated) {
                        let tag = uiBlockTag
                            ?? (isImage ? "queued_waiting_for_image_slot" : "queued_for_background_dispatch")
                        rec = try enqueueNonSlot(tag: tag)
                        didQueue = true
                    } else {
                        do {
                            rec = try await launchClaimedNonSlotRun(
                                prompt: submitPrompt, strategy: track.strategy, mode: effMode, model: track.model,
                                level: effLevel, folder: effFolder, aspectRatio: effRatio, inputFiles: imgs,
                                connectedApp: effApp, batchOutputDir: track.batchOutputDir,
                                onSubmitted: { sub, appliedMode, trackCards in
                                    var row = makeNonSlot(title: runTitle, mode: appliedMode, status: .running)
                                    Self.activateNonSlotRun(
                                        &row, sub: sub, appliedMode: appliedMode, isImage: isImage,
                                        fallbackFolder: effFolder, connectedApp: effApp, trackCards: trackCards,
                                        startedAt: orderedAt, note: Self.joinNotes(track.note, sub.note, packWarn))
                                    return try self.upsertAndReturn(row)
                                })
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch DriverError.windowBlockedByModal {
                            rec = try enqueueNonSlot(tag: "queued_waiting_for_window_unblock")
                            didQueue = true
                        } catch {
                            if tracks.count == 1 { throw error }
                            let errMsg = Security.scrubSecrets(error.localizedDescription)
                            warnings.append("Track \(idx + 1) launch failed: \(errMsg)")
                            rec = try upsertAndReturn(
                                makeNonSlot(title: track.roleLabel ?? fbLabel, mode: effMode, status: .failed) {
                                    $0.errorReason = errMsg
                                    $0.imageGenerated = isImage ? false : nil
                                    $0.beforeImageCardCount = tracksCards ? 0 : nil
                                    $0.note = Self.joinNotes(track.note, packWarn)
                                })
                        }
                    }
                }

                if didQueue { queuedCount += 1 }
                if var row = rec {
                    if !didQueue, tracks.count > 1, idx + 1 < tracks.count, row.conversationId.hasPrefix("pending-") {
                        row = await convergePendingConversationBeforeNextTrack(row)
                    }
                    launched.append(row)
                }
            }
        } catch {
            await rollbackFailedBatchLaunch(launched)
            throw error
        }

        if queuedCount > 0 {
            warnings.append(
                "Queued \(queuedCount) task(s) in SQLite WAL FIFO queue; "
                    + "they will start automatically as capacity becomes available.")
        }
        if let sessionId, let last = launched.last {
            let prev = ledger.getStickySession(sessionId)
            try? ledger.upsertStickySession(
                SessionStickyRecord(
                    conversationId: sessionId, stickyActive: true, lastRunId: last.runId,
                    lastSlotId: last.slotId ?? prev?.lastSlotId, lastDigest: prev?.lastDigest,
                    lastGlobalDigest: prev?.lastGlobalDigest, lastStopDigest: prev?.lastStopDigest,
                    phase: prev?.phase ?? "build", midTurnKey: prev?.midTurnKey,
                    updatedAt: Date().timeIntervalSince1970))
        }
        if queuedCount > 0 {
            notifyQueueEnqueued()
            let hasNonSlot = tracks.contains { !$0.strategy.usesSlot }
            if !purelyDeferred, shouldAutoDrainProvider(), await checkUIQueueBlockTag() == nil,
                workspace.idleSlotCount(authorizedFolders: authFolders) > 0 || hasNonSlot
            {
                _ = await drainQueueCore(authorizedFolders: authFolders)
                launched = launched.map { ledger.getRun($0.runId) ?? $0 }
            }
        }
        return (launched, warnings)
    }

    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard shouldAutoDrainProvider(), ledger.queuedRunCount() > 0,
            (await driver.sessionExecutionCapability()).allowsUIAutomation
        else { return [] }
        let now = nowProvider()
        refreshGraceProtectedLeases(now: now)
        reconcileStaleClaimingRuns(now: now)
        let queued = ledger.listQueuedRuns(limit: 32)
        guard !queued.isEmpty else { return [] }
        let hasSlot = queued.contains { $0.strategy.usesSlot }
        let authFolders = hasSlot ? await currentAuthorizedFolders() : []
        if hasSlot {
            let eligible = workspace.slotStatus(authorizedFolders: authFolders)
            if !eligible.contains(where: { workspace.isSlotClaimable($0, at: now) }) {
                for slot in eligible where slot.status == "leased" {
                    guard let rid = slot.runId, let rec = ledger.getRun(rid), rec.status == .running,
                        let folder = rec.folder,
                        let beacon = workspace.readValidBeacon(slotPath: folder, expectedNonce: rec.runNonce),
                        WorkspaceEngine.isTerminalOrAttentionBeacon(beacon)
                    else { continue }
                    _ = try? await pollSingleRunOnce(rec, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                }
            }
        }
        let canSlot = hasSlot && workspace.slotStatus(authorizedFolders: authFolders).contains {
            workspace.isSlotClaimable($0, at: now)
        }
        let canImg = queued.contains { $0.strategy == .askImage }
            && ledger.activeAndClaimingCount(strategy: .askImage) < Self.maxConcurrentDesktopImageRuns
        let canAsk = queued.contains { $0.strategy == .ask }
            && ledger.activeAndClaimingCount(strategy: .ask) < Self.maxConcurrentDesktopAskRuns
        guard shouldAutoDrainProvider(), await checkUIQueueBlockTag() == nil,
            !(await driver.isUserActivelyUsingGeminiForeground()), ledger.queuedRunCount() > 0,
            canSlot || canImg || canAsk
        else { return [] }
        await parkStageUnlessApprovalPending()
        return (try? await driver.withBatchFocusScope { await drainQueueCore(authorizedFolders: authFolders) }) ?? []
    }

    internal func drainQueueCore(authorizedFolders: [AuthorizedFolderEntry]) async -> [RunRecord] {
        guard uiActor.tryBeginDrain() else { return [] }
        defer { uiActor.endDrain() }
        guard await checkUIQueueBlockTag() == nil else { return [] }
        reconcileStaleClaimingRuns(now: nowProvider())
        let candidates = ledger.listQueuedRuns(limit: 32)
        guard !candidates.isEmpty else { return [] }
        var started: [RunRecord] = []
        var blockedPools = Set<RunStrategyKind>()

        for candidate in candidates {
            if Task.isCancelled { break }
            if await checkUIQueueBlockTag() != nil { break }
            markClaimingInFlight(candidate.runId)
            defer { unmarkClaimingInFlight(candidate.runId) }
            let poolKey: RunStrategyKind = candidate.strategy.usesSlot ? .slotPack : candidate.strategy
            if blockedPools.contains(poolKey) { continue }

            let spec: QueuedTaskSpec?
            if candidate.strategy.usesSlot {
                guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else {
                    blockedPools.insert(poolKey)
                    continue
                }
                var slotSpec: QueuedTaskSpec?
                _ = try? ledger.mutateRun(candidate.runId) { rec in
                    guard rec.status == .queued, rec.slotId == nil,
                        let data = rec.queuedSpecJSON?.data(using: .utf8),
                        let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data)
                    else { return }
                    rec.slotId = "claiming"
                    slotSpec = decoded
                }
                spec = slotSpec
            } else {
                let cap = candidate.strategy == .askImage
                    ? Self.maxConcurrentDesktopImageRuns : Self.maxConcurrentDesktopAskRuns
                spec = ledger.tryClaimQueuedNonSlotRun(
                    runId: candidate.runId, strategy: candidate.strategy, maxConcurrent: cap)
                if spec == nil && ledger.activeAndClaimingCount(strategy: candidate.strategy) >= cap {
                    blockedPools.insert(poolKey)
                }
            }
            guard let claimed = spec else { continue }

            let prefSlot: String? = claimed.strategy.usesSlot
                ? await resolvePreferredSlotId(sessionId: candidate.sessionId, authorizedFolders: authorizedFolders)
                : nil
            let outcome = try? await uiActor.runNonCancellableAtomicWrite {
                await self.dequeueClaimedCandidate(
                    candidate: candidate, spec: claimed, preferredSlot: prefSlot, authorizedFolders: authorizedFolders)
            }
            if case .started(var updated?) = outcome {
                if !claimed.strategy.usesSlot, updated.conversationId.hasPrefix("pending-") {
                    updated = await convergePendingConversationBeforeNextTrack(updated)
                }
                started.append(updated)
            } else if case .retryLater = outcome {
                blockedPools.insert(poolKey)
            }
        }
        return started
    }

    private func dequeueClaimedCandidate(
        candidate: RunRecord, spec: QueuedTaskSpec, preferredSlot: String?, authorizedFolders: [AuthorizedFolderEntry]
    ) async -> QueueDrainOutcome {
        if spec.strategy.usesSlot {
            let nonce = UUID().uuidString.lowercased()
            var acquiredSlot: AcquiredWorkspace?
            do {
                let acq: AcquiredWorkspace
                let ignition: String
                if let snap = spec.restoreSnapshotPath, !snap.isEmpty {
                    acq = try await workspace.acquireSlotFromPartialSnapshot(
                        snapshotPath: snap, mode: spec.slotMode, runId: candidate.runId, oldNonce: candidate.runNonce,
                        newNonce: nonce, fallbackBrief: spec.prompt,
                        sourceRepo: spec.sourceRepo ?? candidate.sourceRepo,
                        baseCommit: candidate.baseCommit, branch: candidate.branch, preferredSlot: preferredSlot,
                        authorizedFolders: authorizedFolders)
                    ignition = Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt)
                } else {
                    acq = try await workspace.acquireSlot(
                        mode: spec.slotMode, runId: candidate.runId, runNonce: nonce, brief: spec.prompt,
                        sourceRepo: spec.sourceRepo ?? spec.repoDir, inputFiles: spec.files, diff: spec.diff,
                        preferredSlot: preferredSlot, authorizedFolders: authorizedFolders)
                    ignition = Self.buildSlotIgnitionPrompt(nonce: nonce)
                }
                acquiredSlot = acq
                let slotTitle = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                let launched = try await activateAndLaunchSlotRun(
                    runId: candidate.runId, acq: acq, ignitionPrompt: ignition, model: spec.model, slotTitle: slotTitle,
                    nonce: nonce, baseNote: spec.note, extraNote: "dequeued_to_\(acq.slotId)")
                if !launched.activated { rollbackCancelledSlotClaim(acq: acq) }
                return .started(launched.activated ? launched.record : nil)
            } catch {
                if let acq = acquiredSlot { rollbackCancelledSlotClaim(acq: acq) }
                return await settleDequeueLaunchError(
                    error, candidate: candidate, slotId: acquiredSlot?.slotId ?? candidate.slotId,
                    markImageFalse: false)
            }
        }
        let isImage = spec.strategy == .askImage
        do {
            let updated = try await launchClaimedNonSlotRun(
                prompt: spec.prompt, strategy: spec.strategy, mode: spec.mode, model: spec.model, level: spec.level,
                folder: spec.folder, aspectRatio: spec.aspectRatio, inputFiles: spec.inputFiles ?? [],
                connectedApp: spec.connectedApp, batchOutputDir: spec.batchOutputDir,
                requireQueuedRunId: candidate.runId,
                onSubmitted: { sub, appliedMode, trackCards in
                    let startedAt = Date().timeIntervalSince1970
                    var cancelled = false
                    let mutated = try? self.ledger.mutateRun(candidate.runId) { rec in
                        guard rec.status == .queued else {
                            cancelled = true
                            return
                        }
                        Self.activateNonSlotRun(
                            &rec, sub: sub, appliedMode: appliedMode, isImage: isImage, fallbackFolder: spec.folder,
                            connectedApp: spec.connectedApp, trackCards: trackCards, startedAt: startedAt,
                            note: Self.joinNotes(spec.note, sub.note))
                    }
                    return cancelled ? nil : mutated
                })
            return .started(updated)
        } catch {
            return await settleDequeueLaunchError(error, candidate: candidate, slotId: nil, markImageFalse: isImage)
        }
    }

    private func settleDequeueLaunchError(
        _ error: Error, candidate: RunRecord, slotId: String?, markImageFalse: Bool
    ) async -> QueueDrainOutcome {
        let drvErr = error as? DriverError
        let uiPaused = !(await driver.sessionExecutionCapability()).allowsUIAutomation
        let shouldRetry = error is CancellationError || WorkspaceEngine.isAllSlotsBusyError(error)
            || drvErr?.isRecoverableTransient == true || drvErr?.isRecoverableSessionPause == true || uiPaused
        if shouldRetry {
            _ = try? ledger.mutateRun(candidate.runId) {
                if $0.status == .queued && $0.slotId == "claiming" { Self.clearSlotBindingFields(&$0) }
            }
            return .retryLater
        }
        let safeReason = FailureReasonSanitizer.sanitize(
            error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId, slotId: slotId)
        _ = try? ledger.mutateRun(candidate.runId) {
            if $0.status == .queued {
                $0.status = .failed
                Self.clearSlotBindingFields(&$0, clearSpec: true)
                $0.errorReason = safeReason
                if markImageFalse { $0.imageGenerated = false }
            }
        }
        return .started(nil)
    }
}
