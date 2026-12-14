import Darwin
import Foundation
import os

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
    internal func reconcileStaleClaimingRuns(now: Double) {
        let claiming = ledger.listQueuedRuns(limit: 32).filter { $0.status == .queued && $0.slotId == "claiming" }
        guard !claiming.isEmpty else { return }
        let allSlots = workspace.slotStatus()
        let activeLeaseRunIds = Set(allSlots.compactMap { !$0.isClaimable(at: now) ? $0.runId : nil })
        for c in claiming where !isClaimingInFlight(c.runId) {
            let boundSlots = allSlots.filter { $0.runId == c.runId && $0.status != "idle" }
            guard (now - c.updatedAt) > 180 || boundSlots.contains(where: { $0.isClaimable(at: now) })
                || !activeLeaseRunIds.contains(c.runId)
            else { continue }
            for slot in boundSlots { _ = try? workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true) }
            _ = try? ledger.mutateRun(c.runId) {
                if $0.status == .queued && $0.slotId == "claiming" { ($0.slotId, $0.leaseId) = (nil, nil) }
            }
        }
    }

    public func launchPlan(
        tracks: [CompiledTrack], files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil,
        verifyProfile: VerifyProfile = .none, reviewGate: Bool = false, outputFile: String? = nil,
        sessionId: String? = nil, detach: Bool = false, authorizedFolders: [AuthorizedFolderEntry]? = nil
    ) async throws -> (runs: [RunRecord], warnings: [String]) {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        for i in 0..<tracks.count where tracks[i].folder != nil {
            for j in (i + 1)..<tracks.count
            where tracks[j].folder != nil && Security.pathsOverlap(tracks[i].folder!, tracks[j].folder!) {
                throw SecurityError.forbiddenMountPath(
                    "Concurrent tasks mount overlapping folders ('\(tracks[i].folder!)' vs '\(tracks[j].folder!)').")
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
            if let imgs = track.inputFiles, !imgs.isEmpty {
                _ = try Security.validateReferenceImageFiles(imgs)
            }
        }
        let purelyDeferredDetached =
            detach && tracks.count > 1 && tracks.allSatisfy { !$0.strategy.usesSlot }
        let executeBody: @Sendable () async throws -> (runs: [RunRecord], warnings: [String]) = {
            let authFolders: [AuthorizedFolderEntry]
            if purelyDeferredDetached {
                authFolders = []
            } else {
                authFolders =
                    if let provided = authorizedFolders { provided } else { await self.currentAuthorizedFolders() }
                self.refreshGraceProtectedLeases()
                if self.shouldAutoDrainProvider() && !self.hasPendingApprovalRuns() {
                    _ = await self.drainQueueCore(authorizedFolders: authFolders)
                }
            }
            var launched: [RunRecord] = []
            var warnings: [String] = []
            var queuedCountInBatch = 0
            let batchId: String? = tracks.count > 1 ? "batch-\(UUID().uuidString.prefix(10).lowercased())" : nil
            let batchOut: String? = tracks.count > 1 ? validatedOut : nil
            let baseNow = Date().timeIntervalSince1970
            let verifyReqJSON =
                verifyProfile != .none
                ? JSONValue.object(["requested": .string(verifyProfile.rawValue)]).prettyPrintedJSONString() : nil
            let reqVerifyRaw = verifyProfile != .none ? verifyProfile.rawValue : nil
            do {
                for (idx, track) in tracks.enumerated() {
                    let singleOut = try track.outputFile.map(Security.validateOutputPath)
                        ?? ((tracks.count == 1) ? validatedOut : nil)
                    let effectiveDiff =
                        diff ?? (track.attachDiff && (track.sourceRepo ?? repoDir) != nil ? "working" : nil)
                    let orderedAt = baseNow + Double(idx) * 0.0001
                    let runId = "job-\(UUID().uuidString.prefix(12).lowercased())"
                    let nonce = UUID().uuidString.lowercased()
                    func appendLaunched(_ initial: RunRecord) async {
                        var rec = initial
                        if tracks.count > 1, idx + 1 < tracks.count, rec.conversationId.hasPrefix("pending-") {
                            rec = await self.convergePendingConversationBeforeNextTrack(rec)
                        }
                        launched.append(rec)
                    }
                    func enqueueRecord(
                        title: String?, mode: GeminiMode, level: String?, stage: String = "primary",
                        reviewGate rg: Bool = false, folder: String? = nil, sourceRepo: String? = nil,
                        note: String?, verifyReq: Bool = false, batchOutputDir: String? = nil, trackIndex: Int? = nil,
                        aspectRatio: String? = nil, beforeImageCardCount: Int? = nil, spec: QueuedTaskSpec
                    ) throws {
                        launched.append(
                            try self.upsertAndReturn(
                                RunRecord(
                                    runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId,
                                    batchOutputFile: batchOut, batchOutputDir: batchOutputDir, trackIndex: trackIndex,
                                    title: title, roleLabel: track.roleLabel, mode: mode, strategy: track.strategy,
                                    model: track.model, level: level, status: .queued, deliveryState: .running,
                                    stage: stage, reviewGate: rg, detach: detach, folder: folder,
                                    sourceRepo: sourceRepo, outputFile: singleOut, runNonce: nonce, note: note,
                                    requestedVerifyProfile: verifyReq ? reqVerifyRaw : nil,
                                    verifyJSON: verifyReq ? verifyReqJSON : nil, createdAt: orderedAt,
                                    updatedAt: orderedAt, queuedSpecJSON: try Self.encodeSpec(spec),
                                    lastProgressAt: orderedAt, aspectRatio: aspectRatio,
                                    beforeImageCardCount: beforeImageCardCount)))
                        queuedCountInBatch += 1
                    }
                    if track.strategy.usesSlot {
                        let slotMode = Self.slotMode(for: track.strategy)
                        let spec = QueuedTaskSpec(
                            prompt: Security.scrubSecrets(track.prompt), files: files, repoDir: repoDir,
                            sourceRepo: track.sourceRepo ?? repoDir, diff: effectiveDiff, slotMode: slotMode,
                            verifyProfile: verifyProfile.rawValue, reviewGate: reviewGate,
                            roleLabel: track.roleLabel, attachDiff: track.attachDiff, model: track.model,
                            mode: .task, strategy: track.strategy, outputFile: singleOut,
                            note: track.note.map(Security.scrubSecrets))
                        let queuedTitle = track.roleLabel ?? "Queued Slot (\(slotMode))"
                        let slotStage = reviewGate ? "build" : "primary"
                        let hasPriorQueuedSlot = self.ledger.listQueuedRuns(limit: 32).contains {
                            $0.strategy.usesSlot && $0.slotId == nil
                        }
                        if !hasPriorQueuedSlot && self.workspace.idleSlotCount(authorizedFolders: authFolders) > 0 {
                            self.markClaimingInFlight(runId)
                            defer { self.unmarkClaimingInFlight(runId) }
                            var acquiredLeaseId: String? = nil
                            let specJSON = try Self.encodeSpec(spec)
                            _ = try self.upsertAndReturn(
                                RunRecord(
                                    runId: runId, conversationId: "", sessionId: sessionId, batchId: batchId,
                                    batchOutputFile: batchOut, title: queuedTitle, roleLabel: track.roleLabel,
                                    mode: .task, strategy: track.strategy, model: track.model, level: nil,
                                    status: .queued, deliveryState: .running, stage: slotStage,
                                    reviewGate: reviewGate, detach: detach, slotId: "claiming",
                                    sourceRepo: track.sourceRepo ?? repoDir, outputFile: singleOut,
                                    runNonce: nonce, note: Self.joinNotes(track.note, "claiming_slot"),
                                    requestedVerifyProfile: reqVerifyRaw, verifyJSON: verifyReqJSON,
                                    createdAt: orderedAt, updatedAt: orderedAt, queuedSpecJSON: specJSON,
                                    lastProgressAt: orderedAt))
                            do {
                                if let acq = try await self.tryAcquireIfIdle(
                                    sessionId: sessionId, authorizedFolders: authFolders,
                                    { pref in
                                        try await self.workspace.acquireSlot(
                                            mode: slotMode, runId: runId, runNonce: nonce, brief: track.prompt,
                                            sourceRepo: track.sourceRepo ?? repoDir, inputFiles: files,
                                            diff: effectiveDiff, preferredSlot: pref,
                                            authorizedFolders: authFolders)
                                    })
                                {
                                    acquiredLeaseId = acq.leaseId
                                    warnings.append(contentsOf: acq.warnings)
                                    var stillQueued = false
                                    let preRec = try self.ledger.mutateRun(runId) { rec in
                                        guard rec.status == .queued else { return }
                                        stillQueued = true
                                        rec.leaseId = acq.leaseId
                                        rec.folder = acq.slotPath
                                        rec.workDir = acq.workDir
                                        rec.branch = acq.branch
                                        rec.baseCommit = acq.baseCommit
                                        rec.sourceRepo = acq.sourceRepo ?? rec.sourceRepo
                                    }
                                    if !stillQueued {
                                        _ = try? self.workspace.releaseSlot(acq.leaseId, force: true)
                                        acquiredLeaseId = nil
                                        if let live = preRec ?? self.ledger.getRun(runId) { launched.append(live) }
                                    } else {
                                        let req = SubmitRequest(
                                            prompt: Self.buildSlotIgnitionPrompt(nonce: nonce), mode: .task,
                                            model: track.model, level: nil, folder: acq.slotPath)
                                        let rec = try await self.submitBoundSlotRequest(req, workspace: acq) { sub in
                                            var activated = false
                                            let merged = Self.joinNotes(track.note, sub.note)
                                            let mutated = try self.ledger.mutateRun(runId) { r in
                                                guard r.status == .queued else { return }
                                                activated = true
                                                r.title = track.roleLabel ?? "Slot \(acq.slotId) (\(slotMode))"
                                                Self.activateSlotRun(
                                                    &r, acq: acq, sub: sub, nonce: nonce,
                                                    startedAt: orderedAt, note: merged)
                                            }
                                            if !activated {
                                                _ = try? self.workspace.releaseSlot(acq.leaseId, force: true)
                                                self.clearIdleSlotConvIfNeeded(slotId: acq.slotId)
                                                return mutated ?? self.ledger.getRun(runId)
                                                    ?? RunRecord(
                                                        runId: runId, mode: .task, strategy: track.strategy,
                                                        model: track.model, status: .cancelled, runNonce: nonce,
                                                        errorReason: "Cancelled during slot launch.")
                                            }
                                            return mutated!
                                        }
                                        acquiredLeaseId = nil
                                        await appendLaunched(rec)
                                    }
                                } else {
                                    var didQueue = false
                                    let queuedRec = try self.ledger.mutateRun(runId) { rec in
                                        guard rec.status == .queued else { return }
                                        didQueue = true
                                        rec.slotId = nil
                                        rec.leaseId = nil
                                        rec.note = Self.joinNotes(track.note, "queued_waiting_for_slot")
                                    }
                                    if let queuedRec {
                                        launched.append(queuedRec)
                                        if didQueue { queuedCountInBatch += 1 }
                                    }
                                }
                            } catch {
                                if let lid = acquiredLeaseId { _ = try? self.workspace.releaseSlot(lid, force: true) }
                                for slot in self.ledger.loadAllSlots()
                                where slot.status != "idle" && slot.runId == runId {
                                    _ = try? self.workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true)
                                }
                                _ = try? self.ledger.mutateRun(runId) { rec in
                                    if !rec.status.isTerminal {
                                        rec.status = .cancelled
                                        let scrubbed = Security.scrubSecrets(error.localizedDescription)
                                        rec.errorReason = error is CancellationError
                                            ? "Cancelled during slot launch." : "Slot launch failed: \(scrubbed)"
                                    }
                                    (rec.slotId, rec.leaseId, rec.folder, rec.workDir, rec.queuedSpecJSON) =
                                        (nil, nil, nil, nil, nil)
                                }
                                throw error
                            }
                        } else {
                            try enqueueRecord(
                                title: queuedTitle, mode: .task, level: nil, stage: slotStage,
                                reviewGate: reviewGate, sourceRepo: track.sourceRepo ?? repoDir,
                                note: Self.joinNotes(track.note, "queued_waiting_for_slot"), verifyReq: true,
                                spec: spec)
                        }
                    } else if track.strategy == .askImage {
                        let trackImgs = track.inputFiles ?? []
                        let resolvedTrackIdx = track.trackIndex ?? (idx + 1)
                        let imgTitle = track.roleLabel ?? (tracks.count > 1 ? "Image \(idx + 1)" : nil)
                        if (detach && tracks.count > 1)
                            || self.ledger.activeAndClaimingCount(strategy: .askImage)
                                >= Self.maxConcurrentDesktopImageRuns
                        {
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(track.prompt), slotMode: "none",
                                roleLabel: track.roleLabel, model: track.model, mode: .ask, strategy: .askImage,
                                outputFile: singleOut, note: track.note.map(Security.scrubSecrets),
                                level: track.level, aspectRatio: track.aspectRatio,
                                inputFiles: trackImgs.isEmpty ? nil : trackImgs,
                                batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                batchId: batchId, batchOutputFile: batchOut)
                            try enqueueRecord(
                                title: imgTitle, mode: .ask, level: track.level,
                                note: Self.joinNotes(track.note, "queued_waiting_for_image_slot"),
                                batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                aspectRatio: track.aspectRatio, beforeImageCardCount: 0, spec: spec)
                            continue
                        }
                        let imgOpts = ImageGenerationOptions(aspectRatio: track.aspectRatio, inputFiles: trackImgs)
                        do {
                            if !trackImgs.isEmpty { try await self.driver.prepareForClipboardOperation() }
                            let rec = try await self.uiActor.withSerialUI {
                                let sub = try await self.driver.submit(
                                    SubmitRequest(
                                        prompt: track.prompt, mode: .ask, model: track.model,
                                        level: track.level, folder: nil, imageGen: imgOpts))
                                return try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: sub.conversation.id, sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                        title: imgTitle, roleLabel: track.roleLabel, mode: .ask, strategy: .askImage,
                                        model: sub.appliedModel, level: sub.appliedLevel, status: .running,
                                        deliveryState: .running, detach: detach, outputFile: singleOut,
                                        runNonce: nonce, note: Self.joinNotes(track.note, sub.note),
                                        createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt,
                                        aspectRatio: track.aspectRatio,
                                        beforeImageCardCount: sub.beforeImageCardCount ?? 0))
                            }
                            await appendLaunched(rec)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            if tracks.count == 1 { throw error }
                            let errMsg = Security.scrubSecrets(error.localizedDescription)
                            warnings.append("Track \(idx + 1) launch failed: \(errMsg)")
                            launched.append(
                                try self.upsertAndReturn(
                                    RunRecord(
                                        runId: runId, conversationId: "", sessionId: sessionId,
                                        batchId: batchId, batchOutputFile: batchOut,
                                        batchOutputDir: track.batchOutputDir, trackIndex: resolvedTrackIdx,
                                        title: track.roleLabel ?? "Image \(idx + 1)", roleLabel: track.roleLabel,
                                        mode: .ask, strategy: .askImage, model: track.model, level: track.level,
                                        status: .failed, deliveryState: .running, detach: detach,
                                        outputFile: singleOut, runNonce: nonce, errorReason: errMsg, note: track.note,
                                        createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt,
                                        imageGenerated: false, aspectRatio: track.aspectRatio,
                                        beforeImageCardCount: 0)))
                        }
                    } else {
                        let trackImgs = track.inputFiles ?? []
                        if !trackImgs.isEmpty && track.mode == .task {
                            throw SecurityError.invalidPath(
                                "Reference images ('input_files') are not supported on Task runs; use 'files'.")
                        }
                        let packed = try await WorkspaceEngine.packSmallContext(
                            basePrompt: track.prompt, files: files, repoDir: repoDir, diff: effectiveDiff)
                        if let w = packed.warning { warnings.append(w) }
                        let askTitle = track.roleLabel ?? (tracks.count > 1 ? "Track \(idx + 1)" : nil)
                        let askLevel = track.mode == .task ? nil : track.level
                        if detach && tracks.count > 1 {
                            let mergedNote = Self.joinNotes(track.note, packed.warning)
                            let spec = QueuedTaskSpec(
                                prompt: Security.scrubSecrets(packed.prompt), slotMode: "none",
                                roleLabel: track.roleLabel, model: track.model, mode: track.mode, strategy: .ask,
                                outputFile: singleOut, note: mergedNote.map(Security.scrubSecrets),
                                level: askLevel, folder: track.folder,
                                inputFiles: trackImgs.isEmpty ? nil : trackImgs,
                                batchId: batchId, batchOutputFile: batchOut)
                            try enqueueRecord(
                                title: askTitle, mode: track.mode, level: askLevel, folder: track.folder,
                                note: Self.joinNotes(mergedNote, "queued_for_background_dispatch"), spec: spec)
                            continue
                        }
                        if !trackImgs.isEmpty { try await self.driver.prepareForClipboardOperation() }
                        let rec = try await self.uiActor.withSerialUI {
                            let sub = try await self.driver.submit(
                                SubmitRequest(
                                    prompt: packed.prompt, mode: track.mode, model: track.model,
                                    level: askLevel, folder: track.folder, referenceImages: trackImgs))
                            return try self.upsertAndReturn(
                                RunRecord(
                                    runId: runId, conversationId: sub.conversation.id, sessionId: sessionId,
                                    batchId: batchId, batchOutputFile: batchOut, title: askTitle,
                                    roleLabel: track.roleLabel, mode: track.mode, strategy: .ask,
                                    model: sub.appliedModel, level: track.mode == .task ? nil : sub.appliedLevel,
                                    status: .running, deliveryState: .running, detach: detach,
                                    folder: sub.appliedFolder ?? track.folder, outputFile: singleOut, runNonce: nonce,
                                    note: Self.joinNotes(track.note, sub.note, packed.warning),
                                    createdAt: orderedAt, updatedAt: orderedAt, lastProgressAt: orderedAt))
                        }
                        await appendLaunched(rec)
                    }
                }
            } catch {
                let allSlots = self.ledger.loadAllSlots()
                for prev in launched {
                    let live = self.ledger.getRun(prev.runId) ?? prev
                    if let lease = live.leaseId ?? prev.leaseId {
                        _ = try? self.workspace.releaseSlot(lease, force: true)
                    }
                    for slot in allSlots
                    where slot.status != "idle"
                        && (slot.runId == prev.runId || (live.leaseId != nil && slot.leaseId == live.leaseId))
                    {
                        _ = try? self.workspace.releaseSlot(slot.leaseId ?? slot.slotId, force: true)
                    }
                    _ = try? self.ledger.mutateRun(prev.runId) {
                        if !$0.status.isTerminal {
                            $0.status = .cancelled
                            $0.errorReason = "Rolled back after sibling track launch failed."
                        }
                        ($0.slotId, $0.leaseId, $0.queuedSpecJSON) = (nil, nil, nil)
                    }
                }
                throw error
            }
            if queuedCountInBatch > 0 {
                warnings.append(
                    "Queued \(queuedCountInBatch) task(s) in SQLite WAL FIFO queue; they will start automatically as capacity becomes available."
                )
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
                if !purelyDeferredDetached && self.shouldAutoDrainProvider() && !self.hasPendingApprovalRuns()
                    && self.workspace.idleSlotCount(authorizedFolders: authFolders) > 0
                {
                    _ = await self.drainQueueCore(authorizedFolders: authFolders)
                    launched = launched.map { self.ledger.getRun($0.runId) ?? $0 }
                }
            }
            return (launched, warnings)
        }
        if purelyDeferredDetached {
            return try await executeBody()
        }
        await parkStageUnlessApprovalPending()
        return try await driver.withBatchFocusScope(executeBody)
    }
    @discardableResult
    public func drainQueueIfPossible() async -> [RunRecord] {
        guard shouldAutoDrainProvider(), ledger.queuedRunCount() > 0, !hasPendingApprovalRuns() else { return [] }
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
            if !eligibleSlots.contains(where: { $0.isClaimable(at: now) }) {
                let ready = eligibleSlots.compactMap { slot -> RunRecord? in
                    guard slot.status == "leased", let rid = slot.runId, let rec = ledger.getRun(rid),
                        rec.status == .running, let folder = rec.folder,
                        let st = workspace.readValidBeacon(slotPath: folder, expectedNonce: rec.runNonce)?.status?
                            .lowercased(), ["done", "failed", "needs_approval", "blocked"].contains(st)
                    else { return nil }
                    return rec
                }
                for rec in ready {
                    _ = try? await pollSingleRunOnce(rec, verifyProfile: .none, checkAXNow: false, autoDrain: false)
                }
            }
        }
        let canDrainSlot = hasQueuedSlot && workspace.idleSlotCount(authorizedFolders: authFolders) > 0
        let canDrainImage =
            hasQueuedImage && ledger.activeAndClaimingCount(strategy: .askImage) < Self.maxConcurrentDesktopImageRuns
        let canDrainAsk =
            hasQueuedAsk && ledger.activeAndClaimingCount(strategy: .ask) < Self.maxConcurrentDesktopAskRuns
        guard shouldAutoDrainProvider(), !hasPendingApprovalRuns(),
            !(await driver.isUserActivelyUsingGeminiForeground()),
            ledger.queuedRunCount() > 0, (canDrainSlot || canDrainImage || canDrainAsk)
        else { return [] }
        await parkStageUnlessApprovalPending()
        return (try? await driver.withBatchFocusScope { await drainQueueCore(authorizedFolders: authFolders) }) ?? []
    }

    internal static func activateSlotRun(
        _ rec: inout RunRecord, acq: AcquiredWorkspace, sub: SubmitResult, nonce: String, startedAt: Double,
        note: String?
    ) {
        (rec.status, rec.deliveryState, rec.conversationId, rec.model) =
            (.running, .running, sub.conversation.id, sub.appliedModel)
        (rec.slotId, rec.leaseId, rec.folder, rec.workDir) = (acq.slotId, acq.leaseId, acq.slotPath, acq.workDir)
        (rec.branch, rec.baseCommit, rec.sourceRepo) = (
            acq.branch ?? rec.branch, acq.baseCommit ?? rec.baseCommit, acq.sourceRepo ?? rec.sourceRepo
        )
        (rec.runNonce, rec.queuedSpecJSON, rec.errorReason, rec.note) = (nonce, nil, nil, note)
        (rec.createdAt, rec.lastProgressAt, rec.elapsedSeconds, rec.ignoredDomDoneCount) =
            (startedAt, startedAt, 0, 0)
    }

    internal func drainQueueCore(authorizedFolders: [AuthorizedFolderEntry]) async -> [RunRecord] {
        guard uiActor.tryBeginDrain() else { return [] }
        defer { uiActor.endDrain() }
        reconcileStaleClaimingRuns(now: nowProvider())
        let candidates = ledger.listQueuedRuns(limit: 32)
        guard !candidates.isEmpty else { return [] }
        var started: [RunRecord] = []
        var slotPoolBlocked = false
        var imagePoolBlocked = false
        var askPoolBlocked = false
        for candidate in candidates {
            if Task.isCancelled { break }
            markClaimingInFlight(candidate.runId)
            defer { unmarkClaimingInFlight(candidate.runId) }
            let claimedSpec: QueuedTaskSpec?
            if candidate.strategy.usesSlot {
                if slotPoolBlocked || workspace.idleSlotCount(authorizedFolders: authorizedFolders) == 0 {
                    slotPoolBlocked = true
                    continue
                }
                var slotSpec: QueuedTaskSpec?
                _ = try? ledger.mutateRun(candidate.runId) { rec in
                    guard rec.status == .queued, rec.slotId == nil, let data = rec.queuedSpecJSON?.data(using: .utf8),
                        let decoded = try? JSONDecoder().decode(QueuedTaskSpec.self, from: data)
                    else { return }
                    rec.slotId = "claiming"
                    slotSpec = decoded
                }
                claimedSpec = slotSpec
            } else if candidate.strategy == .askImage {
                if imagePoolBlocked { continue }
                claimedSpec = ledger.tryClaimQueuedNonSlotRun(
                    runId: candidate.runId, strategy: .askImage, maxConcurrent: Self.maxConcurrentDesktopImageRuns)
                if claimedSpec == nil && ledger.activeAndClaimingCount(strategy: .askImage) >= Self.maxConcurrentDesktopImageRuns {
                    imagePoolBlocked = true
                }
            } else {
                if askPoolBlocked { continue }
                claimedSpec = ledger.tryClaimQueuedNonSlotRun(
                    runId: candidate.runId, strategy: .ask, maxConcurrent: Self.maxConcurrentDesktopAskRuns)
                if claimedSpec == nil && ledger.activeAndClaimingCount(strategy: .ask) >= Self.maxConcurrentDesktopAskRuns {
                    askPoolBlocked = true
                }
            }
            guard let spec = claimedSpec else { continue }

            enum DrainOutcome: Sendable {
                case started(RunRecord?)
                case retryLater
            }
            @Sendable func releaseClaim() -> DrainOutcome {
                _ = try? self.ledger.mutateRun(candidate.runId) {
                    if $0.status == .queued && $0.slotId == "claiming" {
                        $0.slotId = nil
                        $0.leaseId = nil
                    }
                }
                return .retryLater
            }
            @Sendable func failClaimed(_ error: Error, slotId: String?, markImageFalse: Bool = false) -> DrainOutcome {
                let safeReason = FailureReasonSanitizer.sanitize(
                    error.localizedDescription, stage: "queue_drain_launch", runId: candidate.runId, slotId: slotId)
                _ = try? self.ledger.mutateRun(candidate.runId) {
                    if $0.status == .queued {
                        $0.status = .failed
                        $0.slotId = nil
                        $0.leaseId = nil
                        $0.queuedSpecJSON = nil
                        $0.errorReason = safeReason
                        if markImageFalse { $0.imageGenerated = false }
                    }
                }
                return .started(nil)
            }

            if spec.strategy.usesSlot {
                let nonce = UUID().uuidString.lowercased()
                let preferredSlot = await resolvePreferredSlotId(
                    sessionId: candidate.sessionId, authorizedFolders: authorizedFolders)
                let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> DrainOutcome in
                    do {
                        let (acq, ignitionPrompt): (AcquiredWorkspace, String) =
                            if let snapPath = spec.restoreSnapshotPath, !snapPath.isEmpty {
                                (
                                    try await workspace.acquireSlotFromPartialSnapshot(
                                        snapshotPath: snapPath, mode: spec.slotMode, runId: candidate.runId,
                                        oldNonce: candidate.runNonce, newNonce: nonce, fallbackBrief: spec.prompt,
                                        sourceRepo: spec.sourceRepo ?? candidate.sourceRepo,
                                        baseCommit: candidate.baseCommit, branch: candidate.branch,
                                        preferredSlot: preferredSlot, authorizedFolders: authorizedFolders),
                                    Self.buildPartialRestoreIgnitionPrompt(nonce: nonce, extraPrompt: spec.prompt)
                                )
                            } else {
                                (
                                    try await workspace.acquireSlot(
                                        mode: spec.slotMode, runId: candidate.runId, runNonce: nonce,
                                        brief: spec.prompt, sourceRepo: spec.sourceRepo ?? spec.repoDir,
                                        inputFiles: spec.files, diff: spec.diff, preferredSlot: preferredSlot,
                                        authorizedFolders: authorizedFolders),
                                    Self.buildSlotIgnitionPrompt(nonce: nonce)
                                )
                            }
                        if ledger.getRun(candidate.runId)?.status != .queued {
                            _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                            return .started(nil)
                        }
                        let req = SubmitRequest(
                            prompt: ignitionPrompt, mode: .task, model: spec.model, level: nil, folder: acq.slotPath)
                        let updated = try await submitBoundSlotRequest(req, workspace: acq) {
                            (sub: SubmitResult) -> RunRecord? in
                            let startedAt = Date().timeIntervalSince1970
                            let mergedNote = Self.joinNotes(spec.note, sub.note, "dequeued_to_\(acq.slotId)")
                            var cancelledMidDequeue = false
                            let mutated = try? ledger.mutateRun(candidate.runId) { rec in
                                guard rec.status == .queued else {
                                    cancelledMidDequeue = true
                                    return
                                }
                                rec.title = spec.roleLabel ?? "Slot \(acq.slotId) (\(spec.slotMode))"
                                Self.activateSlotRun(
                                    &rec, acq: acq, sub: sub, nonce: nonce, startedAt: startedAt, note: mergedNote)
                            }
                            if cancelledMidDequeue {
                                _ = try? workspace.releaseSlot(acq.leaseId, force: true)
                                clearIdleSlotConvIfNeeded(slotId: acq.slotId)
                            }
                            return cancelledMidDequeue ? nil : mutated
                        }
                        return .started(updated)
                    } catch where error is CancellationError || WorkspaceEngine.isAllSlotsBusyError(error) {
                        return releaseClaim()
                    } catch {
                        return failClaimed(error, slotId: candidate.slotId)
                    }
                }
                if case .started(let updated?) = outcome {
                    started.append(updated)
                } else if case .retryLater = outcome {
                    slotPoolBlocked = true
                }
            } else {
                let refImgs = spec.inputFiles ?? []
                let isImage = (spec.strategy == .askImage)
                let outcome = try? await uiActor.runNonCancellableAtomicWrite { () -> DrainOutcome in
                    do {
                        if ledger.getRun(candidate.runId)?.status != .queued { return .started(nil) }
                        if !refImgs.isEmpty { try await self.driver.prepareForClipboardOperation() }
                        if ledger.getRun(candidate.runId)?.status != .queued { return .started(nil) }
                        let req = SubmitRequest(
                            prompt: spec.prompt,
                            mode: isImage ? .ask : spec.mode,
                            model: spec.model,
                            level: (!isImage && spec.mode == .task) ? nil : spec.level,
                            folder: isImage ? nil : spec.folder,
                            imageGen: isImage
                                ? ImageGenerationOptions(aspectRatio: spec.aspectRatio, inputFiles: refImgs) : nil,
                            referenceImages: isImage ? [] : refImgs)
                        let updated: RunRecord? = try await self.uiActor.withSerialUI {
                            let sub = try await self.driver.submit(req)
                            let startedAt = Date().timeIntervalSince1970
                            var cancelledMidDequeue = false
                            let mutated = try? self.ledger.mutateRun(candidate.runId) { rec in
                                guard rec.status == .queued else {
                                    cancelledMidDequeue = true
                                    return
                                }
                                rec.status = .running
                                rec.deliveryState = .running
                                rec.conversationId = sub.conversation.id
                                rec.model = sub.appliedModel
                                rec.level = (!isImage && spec.mode == .task) ? nil : sub.appliedLevel
                                rec.slotId = nil
                                rec.queuedSpecJSON = nil
                                rec.errorReason = nil
                                rec.folder = isImage ? nil : (sub.appliedFolder ?? spec.folder)
                                rec.note = Self.joinNotes(spec.note, sub.note)
                                rec.createdAt = startedAt
                                rec.lastProgressAt = startedAt
                                rec.elapsedSeconds = 0
                                rec.ignoredDomDoneCount = 0
                                if isImage { rec.beforeImageCardCount = sub.beforeImageCardCount ?? 0 }
                            }
                            return cancelledMidDequeue ? nil : mutated
                        }
                        return .started(updated)
                    } catch where error is CancellationError || (error as? DriverError)?.isRecoverableTransient == true {
                        return releaseClaim()
                    } catch {
                        return failClaimed(error, slotId: nil, markImageFalse: isImage)
                    }
                }
                if case .started(var updated?) = outcome {
                    if updated.conversationId.hasPrefix("pending-") {
                        updated = await convergePendingConversationBeforeNextTrack(updated)
                    }
                    started.append(updated)
                } else if case .retryLater = outcome {
                    if isImage { imagePoolBlocked = true } else { askPoolBlocked = true }
                }
            }
        }
        return started
    }
}
