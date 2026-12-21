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

    internal func releaseSlotsOwnedByRun(
        runId: String, knownLeaseId: String?, allSlots: [SlotLeaseRecord]? = nil
    ) {
        if let knownLeaseId { _ = try? workspace.releaseSlot(knownLeaseId, force: true) }
        for slot in (allSlots ?? ledger.loadAllSlots())
        where slot.status != "idle"
            && (slot.runId == runId || (knownLeaseId != nil && slot.leaseId == knownLeaseId))
        {
            _ = try? workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true)
        }
    }

    internal func reconcileStaleClaimingRuns(now: Double) {
        let claiming = ledger.listQueuedRuns(limit: 32).filter {
            $0.status == .queued && $0.slotId == "claiming"
        }
        guard !claiming.isEmpty else { return }
        let allSlots = workspace.slotStatus()
        let activeLeaseRunIds = Set(
            allSlots.compactMap { !workspace.isSlotClaimable($0, at: now) ? $0.runId : nil })
        for c in claiming where !isClaimingInFlight(c.runId) {
            let boundSlots = allSlots.filter { $0.runId == c.runId && $0.status != "idle" }
            guard
                (now - c.updatedAt) > 180
                    || boundSlots.contains(where: { workspace.isSlotClaimable($0, at: now) })
                    || !activeLeaseRunIds.contains(c.runId)
            else { continue }
            for slot in boundSlots {
                _ = try? workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true)
            }
            _ = try? ledger.mutateRun(c.runId) {
                if $0.status == .queued && $0.slotId == "claiming" { ($0.slotId, $0.leaseId) = (nil, nil) }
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
                        "Concurrent tasks mount overlapping folders ('\(folderI)' vs '\(folderJ)')."
                    )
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
                    && !FileManager.default.fileExists(
                        atPath: (validSR as NSString).appendingPathComponent(".git"))
                {
                    throw SecurityError.invalidPath("Not a git repo: \(validSR)")
                }
            }
            if let ef = track.folder, !ef.isEmpty { _ = try Security.validateMountFolderPath(ef) }
            if let out = track.outputFile, !out.isEmpty { _ = try Security.validateOutputPath(out) }
            if let imgs = track.inputFiles, !imgs.isEmpty {
                _ = try Security.validateReferenceImageFiles(imgs)
            }
        }
    }

    internal static func activateSlotRun(
        _ rec: inout RunRecord, acq: AcquiredWorkspace, sub: SubmitResult, nonce: String,
        startedAt: Double,
        note: String?
    ) {
        (rec.status, rec.deliveryState, rec.conversationId, rec.model) =
            (.running, .running, sub.conversation.id, sub.appliedModel)
        (rec.slotId, rec.leaseId, rec.folder, rec.workDir) = (
            acq.slotId, acq.leaseId, acq.slotPath, acq.workDir
        )
        (rec.branch, rec.baseCommit, rec.sourceRepo) = (
            acq.branch ?? rec.branch, acq.baseCommit ?? rec.baseCommit, acq.sourceRepo ?? rec.sourceRepo
        )
        (rec.runNonce, rec.queuedSpecJSON, rec.errorReason, rec.note) = (nonce, nil, nil, note)
        (rec.createdAt, rec.lastProgressAt, rec.elapsedSeconds) = (startedAt, startedAt, 0)
        (rec.ignoredDomDoneCount, rec.consecutiveTransientCount) = (0, 0)
        rec.sidebarCleanedAt = nil
        rec.sidebarCleanupState = nil
    }

    private static func activateNonSlotRun(
        _ rec: inout RunRecord, sub: SubmitResult, appliedMode: GeminiMode, isImage: Bool,
        fallbackFolder: String?,
        connectedApp: String?, trackCards: Bool, startedAt: Double, note: String?
    ) {
        (rec.status, rec.deliveryState, rec.conversationId, rec.model) =
            (.running, .running, sub.conversation.id, sub.appliedModel)
        rec.level = (appliedMode == .task) ? nil : sub.appliedLevel
        (rec.slotId, rec.queuedSpecJSON, rec.errorReason) = (nil, nil, nil)
        rec.folder = isImage ? nil : (sub.appliedFolder ?? fallbackFolder)
        rec.note = note
        (rec.createdAt, rec.lastProgressAt, rec.elapsedSeconds) = (startedAt, startedAt, 0)
        (rec.ignoredDomDoneCount, rec.consecutiveTransientCount) = (0, 0)
        if !isImage, let connectedApp { rec.connectedApp = connectedApp }
        if trackCards { rec.beforeImageCardCount = sub.beforeImageCardCount ?? 0 }
    }

    /// Binds an acquired physical slot lease onto a `.queued` run, submits the Task ignition request inside
    /// `submitBoundSlotRequest`, and rolls back lease + slot conversation binding cleanly if cancelled mid-flight.
    internal func activateAndLaunchSlotRun(
        runId: String, acq: AcquiredWorkspace, ignitionPrompt: String, model: String, slotTitle: String,
        nonce: String, startedAt: Double? = nil, baseNote: String?, extraNote: String? = nil
    ) async throws -> (activated: Bool, record: RunRecord?) {
        var stillQueued = false
        let preRec: RunRecord?
        do {
            preRec = try ledger.mutateRun(runId) { rec in
                guard rec.status == .queued else { return }
                stillQueued = true
                (rec.leaseId, rec.folder, rec.workDir) = (acq.leaseId, acq.slotPath, acq.workDir)
            }
        } catch {
            rollbackCancelledSlotClaim(acq: acq)
            throw error
        }
        guard stillQueued else {
            rollbackCancelledSlotClaim(acq: acq)
            return (false, preRec ?? ledger.getRun(runId))
        }
        let req = SubmitRequest(
            prompt: ignitionPrompt, mode: .task, model: model, level: nil, folder: acq.slotPath)
        do {
            return try await submitBoundSlotRequest(req, workspace: acq) { sub in
                var activated = false
                let ts = startedAt ?? Date().timeIntervalSince1970
                let mergedNote = Self.joinNotes(baseNote, sub.note, extraNote)
                let mutated = try self.ledger.mutateRun(runId) { rec in
                    guard rec.status == .queued else { return }
                    activated = true
                    rec.title = slotTitle
                    Self.activateSlotRun(
                        &rec, acq: acq, sub: sub, nonce: nonce, startedAt: ts, note: mergedNote)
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
                    (rec.leaseId, rec.folder, rec.workDir) = (nil, nil, nil)
                }
            }
            throw error
        }
    }

    /// Prepares clipboard state outside `UIActor` and submits a non-slot `.ask` or `.askImage` request serially.
    internal func launchClaimedNonSlotRun(
        prompt: String, strategy: RunStrategyKind, mode: GeminiMode, model: String, level: String?,
        folder: String?, aspectRatio: String?, inputFiles: [String], connectedApp: String?,
        batchOutputDir: String?, requireQueuedRunId: String? = nil,
        onSubmitted: @Sendable (SubmitResult, GeminiMode, Bool) throws -> RunRecord?
    ) async throws -> RunRecord? {
        let isImage = (strategy == .askImage)
        let effectiveMode: GeminiMode = isImage ? .ask : mode
        let effectiveLevel: String? = (effectiveMode == .task) ? nil : level
        let tracksCards = isImage || connectedApp != nil || !inputFiles.isEmpty || batchOutputDir != nil
        if let qid = requireQueuedRunId, ledger.getRun(qid)?.status != .queued { return nil }
        if !inputFiles.isEmpty { try await driver.prepareForClipboardOperation() }
        if let qid = requireQueuedRunId, ledger.getRun(qid)?.status != .queued { return nil }
        let req = SubmitRequest(
            prompt: prompt, mode: effectiveMode, model: model, level: effectiveLevel,
            folder: isImage ? nil : folder,
            imageGen: isImage
                ? ImageGenerationOptions(aspectRatio: aspectRatio, inputFiles: inputFiles) : nil,
            referenceImages: isImage ? [] : inputFiles, connectedApp: isImage ? nil : connectedApp)
        return try await uiActor.withSerialUI {
            if let qid = requireQueuedRunId, self.ledger.getRun(qid)?.status != .queued { return nil }
            let sub = try await self.driver.submit(req)
            return try onSubmitted(sub, effectiveMode, tracksCards)
        }
    }

    private func rollbackFailedBatchLaunch(_ launched: [RunRecord]) async {
        let allSlots = ledger.loadAllSlots()
        let now = nowProvider()
        for prev in launched {
            let live = ledger.getRun(prev.runId) ?? prev
            var needsQuarantine = false
            if !live.conversationId.isEmpty && live.strategy.usesSlot {
                let stopped =
                    (try? await uiActor.withSerialUI {
                        await self.driver.stopTurn(live.conversationId)
                    }) ?? false
                needsQuarantine = !stopped
            }
            if needsQuarantine {
                var quarantinedAny = false
                for slot in allSlots where slot.status != "idle" && Self.slotOwnsRun(slot, live) {
                    if workspace.quarantineSlot(
                        slot.slotId,
                        expectedLeaseId: slot.leaseId,
                        runId: live.runId,
                        convId: live.conversationId,
                        now: now,
                        ttlSec: WorkspaceEngine.quarantineRetrySeconds
                    ) != nil {
                        quarantinedAny = true
                    }
                }
                if !quarantinedAny {
                    releaseSlotsOwnedByRun(
                        runId: prev.runId, knownLeaseId: live.leaseId ?? prev.leaseId, allSlots: allSlots)
                }
            } else {
                releaseSlotsOwnedByRun(
                    runId: prev.runId, knownLeaseId: live.leaseId ?? prev.leaseId, allSlots: allSlots)
            }
            _ = try? ledger.mutateRun(prev.runId) {
                if !$0.status.isTerminal {
                    $0.status = .cancelled
                    $0.errorReason = "Rolled back after sibling track launch failed."
                }
                $0.slotId = nil
                $0.leaseId = nil
                $0.queuedSpecJSON = nil
            }
        }
    }

    public func launchPlan(
        tracks: [CompiledTrack], files: [ContextFileSpec] = [], repoDir: String? = nil,
        diff: String? = nil,
        verifyProfile: VerifyProfile = .none, reviewGate: Bool = false, outputFile: String? = nil,
        sessionId: String? = nil, detach: Bool = false,
        authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> (runs: [RunRecord], warnings: [String]) {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        try validateLaunchPlanInputs(tracks: tracks, files: files, repoDir: repoDir, diff: diff)
        let purelyDeferredDetached =
            detach && tracks.count > 1 && tracks.allSatisfy { !$0.strategy.usesSlot }
        let executeBody: @Sendable () async throws -> (runs: [RunRecord], warnings: [String]) = {
            let authFolders: [AuthorizedFolderEntry]
            if purelyDeferredDetached {
                authFolders = []
            } else {
                authFolders =
                    if let provided = authorizedFolders { provided } else {
                        await self.currentAuthorizedFolders()
                    }
                self.refreshGraceProtectedLeases(now: self.nowProvider())
                if self.shouldAutoDrainProvider(), await self.driver.sessionInteractiveState() == .active {
                    _ = await self.drainQueueCore(authorizedFolders: authFolders)
                }
            }
            var (launched, warnings, queuedCountInBatch): ([RunRecord], [String], Int) = ([], [], 0)
            let batchId: String? =
                tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
            let batchOut: String? = tracks.count > 1 ? validatedOut : nil
            let baseNow = Date().timeIntervalSince1970
            let reqVerifyRaw = verifyProfile != .none ? verifyProfile.rawValue : nil
            let verifyReqJSON = reqVerifyRaw.flatMap {
                JSONValue.object(["requested": .string($0)]).prettyPrintedJSONString()
            }

            do {
                for (idx, track) in tracks.enumerated() {
                    let singleOut =
                        try track.outputFile.map(Security.validateOutputPath)
                        ?? ((tracks.count == 1) ? validatedOut : nil)
                    let effectiveDiff =
                        diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)
                    let orderedAt = baseNow + Double(idx) * 0.0001
                    let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                    let nonce = UUID().uuidString.lowercased()

                    @Sendable func makeSeedRecord(
                        title: String?, mode: GeminiMode, level: String?, status: RunStatus,
                        verifyReq: Bool = false, mutate: (inout RunRecord) -> Void = { _ in }
                    ) -> RunRecord {
                        var rec = RunRecord(
                            runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId,
                            batchOutputFile: batchOut, title: title, roleLabel: track.roleLabel, mode: mode,
                            strategy: track.strategy, model: track.model, level: level, status: status,
                            deliveryState: .running, detach: detach, outputFile: singleOut, runNonce: nonce,
                            requestedVerifyProfile: verifyReq ? reqVerifyRaw : nil,
                            verifyJSON: verifyReq ? verifyReqJSON : nil, createdAt: orderedAt,
                            updatedAt: orderedAt, lastProgressAt: orderedAt)
                        mutate(&rec)
                        return rec
                    }

                    func appendLaunched(_ initial: RunRecord) async {
                        var rec = initial
                        if tracks.count > 1, idx + 1 < tracks.count, rec.conversationId.hasPrefix("pending-") {
                            rec = await self.convergePendingConversationBeforeNextTrack(rec)
                        }
                        launched.append(rec)
                    }

                    if track.strategy.usesSlot {
                        let slotMode = Self.slotMode(for: track.strategy)
                        let resolvedRepo = track.sourceRepo ?? repoDir
                        let specJSON = try Self.encodeSpec(
                            QueuedTaskSpec(
                                prompt: Security.scrubSecrets(track.prompt), files: files, repoDir: repoDir,
                                sourceRepo: resolvedRepo, diff: effectiveDiff, slotMode: slotMode,
                                verifyProfile: verifyProfile.rawValue, reviewGate: reviewGate,
                                roleLabel: track.roleLabel, attachDiff: track.attachDiff, model: track.model,
                                mode: .task, strategy: track.strategy, outputFile: singleOut,
                                note: track.note.map(Security.scrubSecrets)))
                        let queuedTitle = track.roleLabel ?? "Queued Slot (\(slotMode))"
                        let slotStage = reviewGate ? "build" : "primary"
                        let hasPriorQueuedSlot = self.ledger.listQueuedRuns(limit: 32).contains {
                            $0.strategy.usesSlot && $0.slotId == nil
                        }
                        let sessionActive = (await self.driver.sessionInteractiveState() == .active)
                        let windowBlocked =
                            sessionActive
                            ? await self.driver.hasBlockingWindowModalOrRecallHold() : false
                        guard
                            sessionActive
                                && !windowBlocked
                                && !hasPriorQueuedSlot
                                && self.workspace.idleSlotCount(authorizedFolders: authFolders) > 0
                        else {
                            let queueTag =
                                !sessionActive
                                ? "queued_waiting_for_session_active"
                                : (windowBlocked ? "queued_waiting_for_window_unblock" : "queued_waiting_for_slot")
                            let queued = makeSeedRecord(
                                title: queuedTitle, mode: .task, level: nil, status: .queued, verifyReq: true
                            ) {
                                ($0.stage, $0.reviewGate, $0.sourceRepo) = (slotStage, reviewGate, resolvedRepo)
                                $0.note = Self.joinNotes(track.note, queueTag)
                                $0.queuedSpecJSON = specJSON
                            }
                            launched.append(try self.upsertAndReturn(queued))
                            queuedCountInBatch += 1
                            continue
                        }
                        self.markClaimingInFlight(runId)
                        defer { self.unmarkClaimingInFlight(runId) }
                        var acquiredLeaseId: String? = nil
                        _ = try self.upsertAndReturn(
                            makeSeedRecord(
                                title: queuedTitle, mode: .task, level: nil, status: .queued, verifyReq: true
                            ) {
                                ($0.stage, $0.reviewGate, $0.slotId) = (slotStage, reviewGate, "claiming")
                                ($0.sourceRepo, $0.queuedSpecJSON) = (resolvedRepo, specJSON)
                                $0.note = Self.joinNotes(track.note, "claiming_slot")
                            })
                        do {
                            if let acq = try await self.tryAcquireIfIdle(
                                sessionId: sessionId, authorizedFolders: authFolders,
                                { pref in
                                    try await self.workspace.acquireSlot(
                                        mode: slotMode, runId: runId, runNonce: nonce, brief: track.prompt,
                                        sourceRepo: resolvedRepo, inputFiles: files, diff: effectiveDiff,
                                        preferredSlot: pref, authorizedFolders: authFolders)
                                })
                            {
                                acquiredLeaseId = acq.leaseId
                                warnings.append(contentsOf: acq.warnings)
                                let postSessionActive = (await self.driver.sessionInteractiveState() == .active)
                                let postBlocked =
                                    postSessionActive
                                    ? await self.driver.hasBlockingWindowModalOrRecallHold() : true
                                if !postSessionActive || postBlocked {
                                    self.rollbackCancelledSlotClaim(acq: acq)
                                    acquiredLeaseId = nil
                                    let deferTag =
                                        postSessionActive
                                        ? "queued_waiting_for_window_unblock" : "queued_waiting_for_session_active"
                                    var didQueue = false
                                    let queuedRec = try self.ledger.mutateRun(runId) { rec in
                                        guard rec.status == .queued else { return }
                                        didQueue = true
                                        (rec.slotId, rec.leaseId, rec.folder, rec.workDir) = (nil, nil, nil, nil)
                                        rec.note = Self.joinNotes(track.note, deferTag)
                                    }
                                    if let queuedRec {
                                        launched.append(queuedRec)
                                        if didQueue { queuedCountInBatch += 1 }
                                    }
                                    continue
                                }
                                let slotTitle = track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))"
                                let outcome = try await self.activateAndLaunchSlotRun(
                                    runId: runId, acq: acq,
                                    ignitionPrompt: Self.buildSlotIgnitionPrompt(nonce: nonce),
                                    model: track.model, slotTitle: slotTitle, nonce: nonce,
                                    startedAt: orderedAt, baseNote: track.note)
                                acquiredLeaseId = nil
                                if outcome.activated, let rec = outcome.record {
                                    await appendLaunched(rec)
                                } else {
                                    launched.append(
                                        outcome.record
                                            ?? makeSeedRecord(
                                                title: slotTitle, mode: .task, level: nil, status: .cancelled
                                            ) { $0.errorReason = "Cancelled during slot launch." })
                                }
                            } else {
                                var didQueue = false
                                let queuedRec = try self.ledger.mutateRun(runId) { rec in
                                    guard rec.status == .queued else { return }
                                    didQueue = true
                                    (rec.slotId, rec.leaseId) = (nil, nil)
                                    rec.note = Self.joinNotes(track.note, "queued_waiting_for_slot")
                                }
                                if let queuedRec {
                                    launched.append(queuedRec)
                                    if didQueue { queuedCountInBatch += 1 }
                                }
                            }
                        } catch DriverError.windowBlockedByModal {
                            self.releaseSlotsOwnedByRun(runId: runId, knownLeaseId: acquiredLeaseId)
                            var didQueue = false
                            let queuedRec = try self.ledger.mutateRun(runId) { rec in
                                guard rec.status == .queued else { return }
                                didQueue = true
                                (rec.slotId, rec.leaseId, rec.folder, rec.workDir) = (nil, nil, nil, nil)
                                rec.note = Self.joinNotes(track.note, "queued_waiting_for_window_unblock")
                            }
                            if let queuedRec {
                                launched.append(queuedRec)
                                if didQueue { queuedCountInBatch += 1 }
                            }
                        } catch {
                            self.releaseSlotsOwnedByRun(runId: runId, knownLeaseId: acquiredLeaseId)
                            _ = try? self.ledger.mutateRun(runId) { rec in
                                if !rec.status.isTerminal {
                                    rec.status = .cancelled
                                    let scrubbed = Security.scrubSecrets(error.localizedDescription)
                                    rec.errorReason =
                                        error is CancellationError
                                        ? "Cancelled during slot launch." : "Slot launch failed: \(scrubbed)"
                                }
                                (rec.slotId, rec.leaseId, rec.folder, rec.workDir, rec.queuedSpecJSON) =
                                    (nil, nil, nil, nil, nil)
                            }
                            throw error
                        }
                    } else {
                        let isImage = (track.strategy == .askImage)
                        let trackImgs = track.inputFiles ?? []
                        if !isImage && !trackImgs.isEmpty && track.mode == .task {
                            throw SecurityError.invalidPath(
                                "Reference images ('input_files') are not supported on Task runs; use 'files'.")
                        }
                        let (submitPrompt, packWarning): (String, String?)
                        if isImage {
                            (submitPrompt, packWarning) = (track.prompt, nil)
                        } else {
                            let packed = try await WorkspaceEngine.packSmallContext(
                                basePrompt: track.prompt, files: files, repoDir: repoDir, diff: effectiveDiff)
                            if let w = packed.warning { warnings.append(w) }
                            (submitPrompt, packWarning) = (packed.prompt, packed.warning)
                        }
                        let resolvedTrackIdx = track.trackIndex ?? (idx + 1)
                        let fallbackLabel = isImage ? "Image \(idx + 1)" : "Track \(idx + 1)"
                        let runTitle = track.roleLabel ?? (tracks.count > 1 ? fallbackLabel : nil)
                        let effectiveMode: GeminiMode = isImage ? .ask : track.mode
                        let effectiveLevel: String? = (effectiveMode == .task) ? nil : track.level
                        let (effFolder, effRatio, effApp) = (
                            isImage ? nil : track.folder, isImage ? track.aspectRatio : nil,
                            isImage ? nil : track.connectedApp
                        )
                        let tracksCards =
                            isImage || effApp != nil || !trackImgs.isEmpty || track.batchOutputDir != nil

                        @Sendable func makeNonSlotSeed(
                            title: String?, mode: GeminiMode, status: RunStatus,
                            mutate: (inout RunRecord) -> Void = { _ in }
                        ) -> RunRecord {
                            makeSeedRecord(title: title, mode: mode, level: effectiveLevel, status: status) {
                                ($0.folder, $0.batchOutputDir, $0.trackIndex) =
                                    (effFolder, track.batchOutputDir, resolvedTrackIdx)
                                ($0.aspectRatio, $0.connectedApp) = (effRatio, effApp)
                                mutate(&$0)
                            }
                        }

                        @Sendable func enqueueNonSlotTrack(tag: String) throws -> RunRecord {
                            let mergedNote = Self.joinNotes(track.note, packWarning)
                            let specJSON = try Self.encodeSpec(
                                QueuedTaskSpec(
                                    prompt: Security.scrubSecrets(submitPrompt), slotMode: "none",
                                    roleLabel: track.roleLabel, model: track.model, mode: effectiveMode,
                                    strategy: track.strategy, outputFile: singleOut,
                                    note: mergedNote.map(Security.scrubSecrets), level: effectiveLevel,
                                    folder: effFolder, aspectRatio: effRatio,
                                    inputFiles: trackImgs.isEmpty ? nil : trackImgs,
                                    batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                    batchId: batchId, batchOutputFile: batchOut, connectedApp: effApp))
                            let queued = makeNonSlotSeed(title: runTitle, mode: effectiveMode, status: .queued) {
                                ($0.queuedSpecJSON, $0.beforeImageCardCount) = (specJSON, tracksCards ? 0 : nil)
                                $0.note = Self.joinNotes(mergedNote, tag)
                            }
                            return try self.upsertAndReturn(queued)
                        }

                        let poolCap =
                            isImage ? Self.maxConcurrentDesktopImageRuns : Self.maxConcurrentDesktopAskRuns
                        let needsPoolGate = isImage || tracks.count > 1 || effApp != nil
                        let saturated = self.ledger.activeAndClaimingCount(strategy: track.strategy) >= poolCap
                        let sessionActive = (await self.driver.sessionInteractiveState() == .active)
                        let windowBlocked =
                            sessionActive
                            ? await self.driver.hasBlockingWindowModalOrRecallHold() : false
                        let multiDetach = detach && tracks.count > 1
                        if !sessionActive || windowBlocked || multiDetach || (needsPoolGate && saturated) {
                            let queueTag =
                                !sessionActive
                                ? "queued_waiting_for_session_active"
                                : (windowBlocked
                                    ? "queued_waiting_for_window_unblock"
                                    : (isImage ? "queued_waiting_for_image_slot" : "queued_for_background_dispatch"))
                            launched.append(try enqueueNonSlotTrack(tag: queueTag))
                            queuedCountInBatch += 1
                            continue
                        }
                        do {
                            if let rec = try await self.launchClaimedNonSlotRun(
                                prompt: submitPrompt, strategy: track.strategy, mode: effectiveMode,
                                model: track.model, level: effectiveLevel, folder: effFolder,
                                aspectRatio: effRatio, inputFiles: trackImgs, connectedApp: effApp,
                                batchOutputDir: track.batchOutputDir,
                                onSubmitted: { sub, appliedMode, trackCards in
                                    var row = makeNonSlotSeed(title: runTitle, mode: appliedMode, status: .running)
                                    Self.activateNonSlotRun(
                                        &row, sub: sub, appliedMode: appliedMode, isImage: isImage,
                                        fallbackFolder: effFolder, connectedApp: effApp, trackCards: trackCards,
                                        startedAt: orderedAt,
                                        note: Self.joinNotes(track.note, sub.note, packWarning))
                                    return try self.upsertAndReturn(row)
                                })
                            {
                                await appendLaunched(rec)
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch DriverError.windowBlockedByModal {
                            launched.append(try enqueueNonSlotTrack(tag: "queued_waiting_for_window_unblock"))
                            queuedCountInBatch += 1
                        } catch {
                            if tracks.count == 1 { throw error }
                            let errMsg = Security.scrubSecrets(error.localizedDescription)
                            warnings.append("Track \(idx + 1) launch failed: \(errMsg)")
                            let failed = makeNonSlotSeed(
                                title: track.roleLabel ?? fallbackLabel, mode: effectiveMode, status: .failed
                            ) {
                                ($0.errorReason, $0.imageGenerated) = (errMsg, isImage ? false : nil)
                                ($0.beforeImageCardCount, $0.note) =
                                    (tracksCards ? 0 : nil, Self.joinNotes(track.note, packWarning))
                            }
                            launched.append(try self.upsertAndReturn(failed))
                        }
                    }
                }
            } catch {
                await self.rollbackFailedBatchLaunch(launched)
                throw error
            }
            if queuedCountInBatch > 0 {
                warnings.append(
                    "Queued \(queuedCountInBatch) task(s) in SQLite WAL FIFO queue; "
                        + "they will start automatically as capacity becomes available.")
            }
            if let sessionId, let last = launched.last {
                let prev = self.ledger.getStickySession(sessionId)
                try? self.ledger.upsertStickySession(
                    SessionStickyRecord(
                        conversationId: sessionId, stickyActive: true, lastRunId: last.runId,
                        lastSlotId: last.slotId ?? prev?.lastSlotId, lastDigest: prev?.lastDigest,
                        lastGlobalDigest: prev?.lastGlobalDigest, lastStopDigest: prev?.lastStopDigest,
                        phase: prev?.phase ?? "build", midTurnKey: prev?.midTurnKey,
                        updatedAt: Date().timeIntervalSince1970))
            }
            if queuedCountInBatch > 0 {
                self.notifyQueueEnqueued()
                let hasNonSlotCapacity = tracks.contains { !$0.strategy.usesSlot }
                if !purelyDeferredDetached,
                    self.shouldAutoDrainProvider(),
                    await self.driver.sessionInteractiveState() == .active,
                    !(await self.driver.hasBlockingWindowModalOrRecallHold()),
                    self.workspace.idleSlotCount(authorizedFolders: authFolders) > 0 || hasNonSlotCapacity
                {
                    _ = await self.drainQueueCore(authorizedFolders: authFolders)
                    launched = launched.map { self.ledger.getRun($0.runId) ?? $0 }
                }
            }
            return (launched, warnings)
        }
        if purelyDeferredDetached { return try await executeBody() }
        if await driver.sessionInteractiveState() != .active {
            return try await executeBody()
        }
        if !(await driver.hasBlockingWindowModalOrRecallHold()) {
            await parkStageUnlessApprovalPending()
        }
        return try await driver.withBatchFocusScope(executeBody)
    }

    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard shouldAutoDrainProvider(), ledger.queuedRunCount() > 0,
            await driver.sessionInteractiveState() == .active
        else { return [] }
        let now = nowProvider()
        refreshGraceProtectedLeases(now: now)
        reconcileStaleClaimingRuns(now: now)
        let queuedSnapshot = ledger.listQueuedRuns(limit: 32)
        guard !queuedSnapshot.isEmpty else { return [] }
        let hasQueuedSlot = queuedSnapshot.contains { $0.strategy.usesSlot }
        let hasQueuedImage = queuedSnapshot.contains { $0.strategy == .askImage }
        let hasQueuedAsk = queuedSnapshot.contains { $0.strategy == .ask }
        let authFolders = hasQueuedSlot ? await currentAuthorizedFolders() : []
        if hasQueuedSlot {
            let eligibleSlots = workspace.slotStatus(authorizedFolders: authFolders)
            if !eligibleSlots.contains(where: { workspace.isSlotClaimable($0, at: now) }) {
                let ready = eligibleSlots.compactMap { slot -> RunRecord? in
                    guard slot.status == "leased", let rid = slot.runId, let rec = ledger.getRun(rid),
                        rec.status == .running, let folder = rec.folder,
                        let st = workspace.readValidBeacon(slotPath: folder, expectedNonce: rec.runNonce)?
                            .status?
                            .lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st)
                    else { return nil }
                    return rec
                }
                for rec in ready {
                    _ = try? await pollSingleRunOnce(
                        rec, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                }
            }
        }
        let canDrainSlot =
            hasQueuedSlot
            && workspace.slotStatus(authorizedFolders: authFolders).contains {
                workspace.isSlotClaimable($0, at: now)
            }
        let canDrainImage =
            hasQueuedImage
            && ledger.activeAndClaimingCount(strategy: .askImage) < Self.maxConcurrentDesktopImageRuns
        let canDrainAsk =
            hasQueuedAsk
            && ledger.activeAndClaimingCount(strategy: .ask) < Self.maxConcurrentDesktopAskRuns
        guard shouldAutoDrainProvider(),
            await driver.sessionInteractiveState() == .active,
            !(await driver.isUserActivelyUsingGeminiForeground()),
            !(await driver.hasBlockingWindowModalOrRecallHold()),
            ledger.queuedRunCount() > 0, canDrainSlot || canDrainImage || canDrainAsk
        else { return [] }
        await parkStageUnlessApprovalPending()
        return
            (try? await driver.withBatchFocusScope {
                await drainQueueCore(authorizedFolders: authFolders)
            }) ?? []
    }

    private func claimQueuedCandidate(
        _ candidate: RunRecord, authorizedFolders: [AuthorizedFolderEntry]
    ) -> (spec: QueuedTaskSpec?, blockPool: Bool) {
        if candidate.strategy.usesSlot {
            guard workspace.idleSlotCount(authorizedFolders: authorizedFolders) > 0 else {
                return (nil, true)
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
            return (slotSpec, false)
        }
        let cap =
            candidate.strategy == .askImage
            ? Self.maxConcurrentDesktopImageRuns : Self.maxConcurrentDesktopAskRuns
        let spec = ledger.tryClaimQueuedNonSlotRun(
            runId: candidate.runId, strategy: candidate.strategy, maxConcurrent: cap)
        let saturated =
            (spec == nil && ledger.activeAndClaimingCount(strategy: candidate.strategy) >= cap)
        return (spec, saturated)
    }

    private func acquireDequeuedSlot(
        spec: QueuedTaskSpec, candidate: RunRecord, nonce: String, preferredSlot: String?,
        authorizedFolders: [AuthorizedFolderEntry]
    ) async throws -> (AcquiredWorkspace, String) {
        if let snapPath = spec.restoreSnapshotPath, !snapPath.isEmpty {
            let acq = try await workspace.acquireSlotFromPartialSnapshot(
                snapshotPath: snapPath, mode: spec.slotMode, runId: candidate.runId,
                oldNonce: candidate.runNonce, newNonce: nonce, fallbackBrief: spec.prompt,
                sourceRepo: spec.sourceRepo ?? candidate.sourceRepo, baseCommit: candidate.baseCommit,
                branch: candidate.branch, preferredSlot: preferredSlot, authorizedFolders: authorizedFolders
            )
            return (acq, Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt))
        }
        let acq = try await workspace.acquireSlot(
            mode: spec.slotMode, runId: candidate.runId, runNonce: nonce, brief: spec.prompt,
            sourceRepo: spec.sourceRepo ?? spec.repoDir, inputFiles: spec.files, diff: spec.diff,
            preferredSlot: preferredSlot, authorizedFolders: authorizedFolders)
        return (acq, Self.buildSlotIgnitionPrompt(nonce: nonce))
    }

    internal func drainQueueCore(authorizedFolders: [AuthorizedFolderEntry]) async -> [RunRecord] {
        guard uiActor.tryBeginDrain() else { return [] }
        defer { uiActor.endDrain() }
        guard await driver.sessionInteractiveState() == .active,
            !(await driver.hasBlockingWindowModalOrRecallHold())
        else { return [] }
        reconcileStaleClaimingRuns(now: nowProvider())
        let candidates = ledger.listQueuedRuns(limit: 32)
        guard !candidates.isEmpty else { return [] }
        var started: [RunRecord] = []
        var blockedStrategies = Set<RunStrategyKind>()

        for candidate in candidates {
            if Task.isCancelled { break }
            if await driver.sessionInteractiveState() != .active { break }
            if await driver.hasBlockingWindowModalOrRecallHold() { break }
            markClaimingInFlight(candidate.runId)
            defer { unmarkClaimingInFlight(candidate.runId) }
            let poolKey: RunStrategyKind = candidate.strategy.usesSlot ? .slotPack : candidate.strategy
            if blockedStrategies.contains(poolKey) { continue }
            let (claimedSpec, blockPool) = claimQueuedCandidate(
                candidate, authorizedFolders: authorizedFolders)
            if blockPool { blockedStrategies.insert(poolKey) }
            guard let spec = claimedSpec else { continue }

            @Sendable func releaseClaim() -> QueueDrainOutcome {
                _ = try? self.ledger.mutateRun(candidate.runId) {
                    if $0.status == .queued && $0.slotId == "claiming" {
                        ($0.slotId, $0.leaseId, $0.folder, $0.workDir) = (nil, nil, nil, nil)
                    }
                }
                return .retryLater
            }

            @Sendable func failClaimed(
                _ error: Error, slotId: String?, markImageFalse: Bool = false
            ) -> QueueDrainOutcome {
                let safeReason = FailureReasonSanitizer.sanitize(
                    error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId,
                    slotId: slotId)
                _ = try? self.ledger.mutateRun(candidate.runId) {
                    if $0.status == .queued {
                        $0.status = .failed
                        ($0.slotId, $0.leaseId, $0.folder, $0.workDir, $0.queuedSpecJSON) = (
                            nil, nil, nil, nil, nil
                        )
                        $0.errorReason = safeReason
                        if markImageFalse { $0.imageGenerated = false }
                    }
                }
                return .started(nil)
            }

            let preferredSlot: String? =
                spec.strategy.usesSlot
                ? await resolvePreferredSlotId(
                    sessionId: candidate.sessionId, authorizedFolders: authorizedFolders)
                : nil
            let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> QueueDrainOutcome in
                if spec.strategy.usesSlot {
                    let nonce = UUID().uuidString.lowercased()
                    var acquiredSlot: AcquiredWorkspace?
                    do {
                        let (acq, ignitionPrompt) = try await self.acquireDequeuedSlot(
                            spec: spec, candidate: candidate, nonce: nonce, preferredSlot: preferredSlot,
                            authorizedFolders: authorizedFolders)
                        acquiredSlot = acq
                        let slotTitle = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                        let launched = try await self.activateAndLaunchSlotRun(
                            runId: candidate.runId, acq: acq, ignitionPrompt: ignitionPrompt,
                            model: spec.model, slotTitle: slotTitle, nonce: nonce,
                            baseNote: spec.note, extraNote: "dequeued_to_\(acq.slotId)")
                        if !launched.activated, let acq = acquiredSlot {
                            self.rollbackCancelledSlotClaim(acq: acq)
                        }
                        return .started(launched.activated ? launched.record : nil)
                    } catch
                        where error is CancellationError
                        || WorkspaceEngine.isAllSlotsBusyError(error)
                        || (error as? DriverError)?.isRecoverableTransient == true
                    {
                        if let acq = acquiredSlot {
                            self.rollbackCancelledSlotClaim(acq: acq)
                        }
                        return releaseClaim()
                    } catch {
                        if let acq = acquiredSlot {
                            self.rollbackCancelledSlotClaim(acq: acq)
                        }
                        if await self.driver.sessionInteractiveState() != .active {
                            return releaseClaim()
                        }
                        return failClaimed(error, slotId: acquiredSlot?.slotId ?? candidate.slotId)
                    }
                }
                let isImage = (spec.strategy == .askImage)
                do {
                    let updated = try await self.launchClaimedNonSlotRun(
                        prompt: spec.prompt, strategy: spec.strategy, mode: spec.mode, model: spec.model,
                        level: spec.level, folder: spec.folder, aspectRatio: spec.aspectRatio,
                        inputFiles: spec.inputFiles ?? [], connectedApp: spec.connectedApp,
                        batchOutputDir: spec.batchOutputDir, requireQueuedRunId: candidate.runId,
                        onSubmitted: { sub, appliedMode, trackCards in
                            let startedAt = Date().timeIntervalSince1970
                            var cancelledMidDequeue = false
                            let mutated = try? self.ledger.mutateRun(candidate.runId) { rec in
                                guard rec.status == .queued else {
                                    cancelledMidDequeue = true
                                    return
                                }
                                Self.activateNonSlotRun(
                                    &rec, sub: sub, appliedMode: appliedMode, isImage: isImage,
                                    fallbackFolder: spec.folder, connectedApp: spec.connectedApp,
                                    trackCards: trackCards, startedAt: startedAt,
                                    note: Self.joinNotes(spec.note, sub.note))
                            }
                            return cancelledMidDequeue ? nil : mutated
                        })
                    return .started(updated)
                } catch
                    where error is CancellationError
                    || (error as? DriverError)?.isRecoverableTransient == true
                {
                    return releaseClaim()
                } catch {
                    if await self.driver.sessionInteractiveState() != .active {
                        return releaseClaim()
                    }
                    return failClaimed(error, slotId: nil, markImageFalse: isImage)
                }
            }
            if case .started(var updated?) = outcome {
                if !spec.strategy.usesSlot, updated.conversationId.hasPrefix("pending-") {
                    updated = await convergePendingConversationBeforeNextTrack(updated)
                }
                started.append(updated)
            } else if case .retryLater = outcome {
                blockedStrategies.insert(poolKey)
            }
        }
        return started
    }
}
