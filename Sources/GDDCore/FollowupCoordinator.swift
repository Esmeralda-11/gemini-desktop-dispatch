import Darwin
import Foundation
import os

extension ExecutionPipeline {
    /// Sends a follow-up prompt or human approval decision to an existing conversation or active slot.
    ///
    /// Concurrency invariant: for slot runs, acquires `harvestLock` before reading/mutating the ledger and
    /// requires the slot to be strictly `"leased"` (rejecting `"harvested"`/`"releasing"`/`"idle"`), then releases
    /// `harvestLock` cleanly BEFORE entering `finishOrAwait` to avoid self-deadlock on completion.
    public func followup(
        runId: String?, conversationId: String?, prompt: String?, approveButton: String?,
        files: [ContextFileSpec] = [], repoDir: String? = nil, diff: String? = nil,
        outputFile: String? = nil, waitSeconds: Int = 100, noWait: Bool = false,
        inputFiles: [String] = [], aspectRatio: String? = nil, connectedApp: String? = nil
    ) async throws -> RunRecord {
        try Task.checkCancellation()
        let normRatio = aspectRatio?.nonEmptyTrimmed
        let validOut = try Self.validateOptionalOutputFile(outputFile)
        let validApp = try connectedApp.map(Security.validateConnectedAppName)
        try RouteCompiler.validateConnectedAppCompatibility(
            hasConnectedApp: validApp != nil, hasAspectRatio: normRatio != nil)

        let initialExisting: RunRecord?
        if let runId, !runId.isEmpty {
            guard let found = ledger.getRun(try Security.validateJobId(runId)) else {
                throw SecurityError.invalidPath("Job '\(runId)' not found.")
            }
            initialExisting = found
        } else if let conversationId, !conversationId.isEmpty {
            initialExisting = ledger.findRun(byConversationId: conversationId)
        } else {
            throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.")
        }

        let claimedRunId: String? =
            (initialExisting?.strategy.usesSlot == true) ? initialExisting?.runId : nil
        var holdsClaim = false
        if let cid = claimedRunId {
            guard await uiActor.tryClaimHarvest(cid) else {
                throw SecurityError.invalidPath(
                    "Job '\(cid)' is currently finalizing or verifying; "
                        + "wait for completion before sending a follow-up.")
            }
            holdsClaim = true
        }
        defer { if holdsClaim, let cid = claimedRunId { uiActor.releaseHarvestSync(cid) } }

        let existing = claimedRunId.flatMap { ledger.getRun($0) } ?? initialExisting
        if let ex = existing {
            if ex.status == .queued {
                throw SecurityError.invalidPath(
                    "Job '\(ex.runId)' is currently queued waiting for a slot; "
                        + "wait for it to start or cancel it before sending a follow-up.")
            }
            if ex.strategy.usesSlot {
                let disowned =
                    ex.slotId.flatMap { sid in
                        ledger.loadAllSlots().first { $0.slotId == sid }
                    }.map { $0.status != "leased" || !Self.slotOwnsRun($0, ex) } ?? true
                if ex.deliveryState != .running || ex.status.isTerminal || disowned {
                    let resumable =
                        ex.partialSnapshotPath != nil
                        && (ex.status == .failed || ex.status == .cancelled)
                    let hint =
                        resumable
                        ? "Call continue(action: \"resume\", job_id: \"\(ex.runId)\") "
                            + "to restore from partial snapshot, or start a new conversation."
                        : "Start a new conversation instead of sending a task follow-up "
                            + "to a released physical slot."
                    throw SecurityError.invalidPath(
                        "Slot for job '\(ex.runId)' (status=\(ex.status.rawValue)) "
                            + "has already been released. \(hint)")
                }
            }
        }
        let convRef: ConversationRef
        if let existing {
            convRef = existing.conversationRef
        } else if let conversationId, !conversationId.isEmpty {
            convRef = ConversationRef(id: conversationId)
        } else {
            throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.")
        }

        try RouteCompiler.validateConnectedAppCompatibility(
            hasConnectedApp: validApp != nil, mode: existing?.mode,
            usesTaskOrSlot: existing?.strategy.usesSlot == true)
        if existing?.strategy == .askImage, validApp != nil {
            throw CommandParseError.invalidInput(
                "Cannot switch an image-generation conversation to connected_app; "
                    + "start a new Ask run instead.")
        }
        if existing?.connectedApp != nil, normRatio != nil {
            throw CommandParseError.invalidInput(
                "Cannot switch a connected_app conversation to image generation ('aspect_ratio'); "
                    + "start a new image run instead.")
        }
        if (!inputFiles.isEmpty || normRatio != nil)
            && (existing?.strategy.usesSlot == true || existing?.mode == .task)
        {
            throw CommandParseError.invalidInput(
                "Image generation parameters ('input_files'/'aspect_ratio') are not supported on "
                    + "task/slot runs; pass attachments via 'files' instead.")
        }

        let isFileBusApproval: Bool =
            if let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder,
                let rawSt = workspace.readValidBeacon(
                    slotPath: slotPath, expectedNonce: ex.runNonce)?.status?.lowercased()
            {
                rawSt == "needs_approval" || rawSt == "blocked"
            } else {
                false
            }
        let cleanApproveBtn = approveButton?.nonEmptyTrimmed
        if let ex = existing, cleanApproveBtn != nil, !isFileBusApproval,
            ex.status != .needsApproval
        {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' currently has status '\(ex.status.rawValue)'; "
                    + "approval applies only to 'needs_approval' runs.")
        }
        if !inputFiles.isEmpty { _ = try Security.validateReferenceImageFiles(inputFiles) }

        // Verify UI capability AFTER validation and BEFORE mutating slot files, BRIEF.md, or STATUS.json.
        let cap = await driver.sessionExecutionCapability()
        if !cap.allowsUIAutomation {
            if let ex = existing, ex.strategy.usesSlot, let sid = ex.slotId {
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: ex.leaseId, now: nowProvider())
            }
            if cap.readiness.isSystemSleepingOrDarkWake || cap.interactiveState == .screenLocked {
                throw DriverError.sessionScreenLocked(
                    "UI follow-up paused while macOS session is locked or in system sleep/DarkWake; "
                        + "slot lease renewed safely.")
            }
            throw DriverError.sessionDisplayAsleepUnparked(
                "UI follow-up paused while displays are asleep without an online virtual stage; "
                    + "slot lease renewed safely.")
        }

        let rotatedNonce: String? =
            (existing?.strategy.usesSlot == true && (cleanApproveBtn == nil || isFileBusApproval))
            ? UUID().uuidString.lowercased() : nil
        let (slotTextFiles, binaryNames) = try stageFollowupSlotFiles(
            existing: existing, files: files)

        var finalPrompt = ""
        if let rawPrompt = prompt, !rawPrompt.trimmed.isEmpty {
            finalPrompt = try await WorkspaceEngine.packSmallContext(
                basePrompt: rawPrompt, files: slotTextFiles, repoDir: repoDir, diff: diff
            ).prompt
        }
        if !binaryNames.isEmpty {
            let listing = binaryNames.map { "- `\($0)`" }.joined(separator: "\n")
            finalPrompt += "\n\n新增附件已写入槽位输入目录：\n\(listing)"
        }
        if isFileBusApproval, let btn = cleanApproveBtn {
            let line = "人工审批决定：\(Security.scrubSecrets(btn))。请按此确认结果继续在槽位内完成任务。"
            finalPrompt = finalPrompt.isEmpty ? line : "\(line)\n\n\(finalPrompt)"
        }
        if existing?.strategy.usesSlot == true, let newNonce = rotatedNonce, !finalPrompt.isEmpty {
            finalPrompt +=
                "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` "
                + "并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）"
        }
        try Task.checkCancellation()

        var backedUpBeacon: (url: URL, data: Data)?
        if let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder {
            if let newNonce = rotatedNonce {
                let bURL = URL(fileURLWithPath: slotPath, isDirectory: true)
                    .appendingPathComponent("STATUS.json")
                if !Security.isSymlink(bURL.path), let data = try? Data(contentsOf: bURL) {
                    backedUpBeacon = (bURL, data)
                }
                workspace.removeStaleBeacon(slotPath: slotPath)
                workspace.updateBriefNonce(
                    slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce)
            }
            if let sid = ex.slotId {
                workspace.renewSlotLease(
                    slotId: sid, expectedLeaseId: ex.leaseId, now: nowProvider())
            }
        }

        let mode = existing?.mode ?? .ask
        let model = existing?.model ?? "carbon"
        let isStrictImgOut = validOut.map(Security.isSupportedDesktopImageOutputExtension) ?? false
        let isExplicitImgOut =
            validOut.map {
                URL(fileURLWithPath: $0).pathExtension.isEmpty
                    || Security.isSupportedDesktopImageOutputExtension($0)
            } ?? false
        let hasExplicitNonImgOut = validOut != nil && !isExplicitImgOut
        let isImageFollowup =
            validApp == nil
            && (normRatio != nil
                || (existing?.strategy == .askImage && !hasExplicitNonImgOut)
                || (existing == nil && isStrictImgOut))
        let req = SubmitRequest(
            prompt: finalPrompt, mode: mode, model: model,
            level: mode == .task ? nil : existing?.level, folder: nil, conversation: convRef,
            approvalButton: isFileBusApproval ? nil : cleanApproveBtn,
            imageGen: isImageFollowup
                ? ImageGenerationOptions(
                    aspectRatio: normRatio ?? existing?.aspectRatio, inputFiles: inputFiles)
                : nil,
            referenceImages: isImageFollowup ? [] : inputFiles,
            clearImageGenTool: existing?.strategy == .askImage && hasExplicitNonImgOut,
            connectedApp: validApp)

        let wasNeedsApproval = (existing?.status == .needsApproval) || (cleanApproveBtn != nil)
        let wasTerminal = existing?.status.isTerminal ?? false
        let wasCancelled = existing?.status == .cancelled
        let didSubmitBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let target: RunRecord
        do {
            if !inputFiles.isEmpty { try await driver.prepareForClipboardOperation() }
            target = try await uiActor.withSerialUI {
                if let ex = existing {
                    if !wasCancelled, self.ledger.getRun(ex.runId)?.status == .cancelled {
                        throw CancellationError()
                    }
                    if cleanApproveBtn != nil, !isFileBusApproval,
                        let latest = self.ledger.getRun(ex.runId), latest.status != .needsApproval
                    {
                        throw SecurityError.invalidPath(
                            "Job '\(ex.runId)' changed to status '\(latest.status.rawValue)' "
                                + "before approval was submitted.")
                    }
                }
                let sub = try await self.driver.submit(req)
                didSubmitBox.withLock { $0 = true }
                let now = self.nowProvider()
                guard let ex = existing else {
                    try RouteCompiler.validateConnectedAppCompatibility(
                        hasConnectedApp: validApp != nil, mode: sub.appliedMode)
                    if sub.appliedMode == .task && (!inputFiles.isEmpty || normRatio != nil) {
                        throw CommandParseError.invalidInput(
                            "Image generation parameters ('input_files'/'aspect_ratio') "
                                + "are not supported on task runs.")
                    }
                    let unindexedStrategy: RunStrategyKind =
                        (sub.appliedMode == .ask && isImageFollowup) ? .askImage : .ask
                    let tracksCards = unindexedStrategy == .askImage || validApp != nil
                    return try self.upsertAndReturn(
                        RunRecord(
                            conversationId: sub.conversation.id, mode: sub.appliedMode,
                            strategy: unindexedStrategy, model: sub.appliedModel,
                            level: sub.appliedLevel, status: .running, deliveryState: .running,
                            outputFile: validOut, lastProgressAt: now,
                            aspectRatio: unindexedStrategy == .askImage ? normRatio : nil,
                            beforeImageCardCount: tracksCards ? (sub.beforeImageCardCount ?? 0) : nil,
                            connectedApp: validApp))
                }
                let resolvedConv = !sub.conversation.id.isEmpty ? sub.conversation.id : ex.conversationId
                if ex.strategy.usesSlot, let sid = ex.slotId {
                    if !resolvedConv.isEmpty && resolvedConv != ex.conversationId {
                        self.workspace.bindConversation(slotId: sid, convId: resolvedConv)
                    }
                    self.workspace.renewSlotLease(
                        slotId: sid, restoreLeased: true, expectedLeaseId: ex.leaseId, now: now)
                }
                return try self.ledger.mutateRun(ex.runId) { rec in
                    // Preserve concurrent cancellation (and terminal transitions on UI approvals); for normal
                    // replies, Turn 2 has already been sent so natural Turn-1 completion must still reopen.
                    if cleanApproveBtn != nil && !isFileBusApproval {
                        if !wasTerminal && rec.status.isTerminal { return }
                    } else if !wasCancelled && rec.status == .cancelled {
                        return
                    }
                    if !resolvedConv.isEmpty { rec.conversationId = resolvedConv }
                    if let t = sub.conversation.title, rec.title?.isEmpty != false { rec.title = t }
                    if !isFileBusApproval,
                        let btn = cleanApproveBtn, Security.isExternalBrowserHandoffButton(btn)
                    {
                        rec.status = .done
                        rec.deliveryState = .pendingDelivery
                        rec.approvalPrompt = nil
                        rec.approvalButtons = []
                        rec.errorReason = nil
                        rec.ignoredDomDoneCount = 0
                        rec.consecutiveTransientCount = 0
                        rec.lastProgressAt = now
                        rec.note = Self.joinNotes(rec.note, "handed_off_to_browser: \(btn)")
                        return
                    }
                    rec.status = .running
                    rec.deliveryState = .running
                    rec.model = sub.appliedModel
                    rec.level = mode == .task ? nil : sub.appliedLevel
                    rec.approvalPrompt = nil
                    rec.approvalButtons = []
                    rec.errorReason = nil
                    rec.ignoredDomDoneCount = 0
                    rec.consecutiveTransientCount = 0
                    rec.sidebarCleanedAt = nil
                    rec.sidebarCleanupState = nil
                    rec.lastProgressAt = now
                    if cleanApproveBtn == nil {
                        rec.elapsedSeconds = 0
                        rec.createdAt = now
                        rec.savedTo = nil
                        if !ex.strategy.usesSlot {
                            rec.markdown = nil
                            rec.steps = []
                        }
                    } else if ex.strategy.usesSlot {
                        rec.savedTo = nil
                    }
                    if let newNonce = rotatedNonce {
                        rec.runNonce = newNonce
                    } else if cleanApproveBtn != nil && !ex.strategy.usesSlot {
                        rec.runNonce = UUID().uuidString.lowercased()
                    }
                    if cleanApproveBtn != nil {
                        self.uiActor.recordUIApprovalSync(runId: ex.runId, at: now)
                    }
                    rec.applyFollowupModeTransition(
                        previousStrategy: ex.strategy, isApproval: cleanApproveBtn != nil,
                        isImageFollowup: isImageFollowup, aspectRatio: normRatio,
                        connectedApp: validApp, validatedOutputFile: validOut,
                        submittedBeforeCardCount: sub.beforeImageCardCount)
                } ?? ex
            }
        } catch {
            if !didSubmitBox.withLock({ $0 }),
                let newNonce = rotatedNonce, let ex = existing, let slotPath = ex.folder
            {
                workspace.updateBriefNonce(
                    slotPath: slotPath, oldNonce: newNonce, newNonce: ex.runNonce)
                if let backup = backedUpBeacon, !Security.isSymlink(backup.url.path) {
                    try? GDDPaths.atomicWritePrivate(backup.data, to: backup.url)
                }
            }
            throw error
        }

        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        if target.status.isTerminal { await autoDrainIfAllowed(true) }
        if holdsClaim, let cid = claimedRunId {
            uiActor.releaseHarvestSync(cid)
            holdsClaim = false
        }
        return try await finishOrAwait(target, noWait: noWait, waitSeconds: waitSeconds)
    }

    private func stageFollowupSlotFiles(
        existing: RunRecord?, files: [ContextFileSpec]
    ) throws -> ([ContextFileSpec], [String]) {
        guard let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, !files.isEmpty else {
            return (files, [])
        }
        if Security.isSymlink(slotPath) { throw SecurityError.symlinkRejected(slotPath) }
        let inputsDir = URL(fileURLWithPath: slotPath, isDirectory: true)
            .appendingPathComponent("inputs")
        if Security.isSymlink(inputsDir.path) { throw SecurityError.symlinkRejected(inputsDir.path) }
        try GDDPaths.ensurePrivateDirectory(inputsDir)
        let canonInputsDir = Security.canonicalizePath(inputsDir.path)

        var textFiles: [ContextFileSpec] = []
        var binaryNames: [String] = []
        var usedNames = Set<String>()
        for spec in files {
            let validSrc = try Security.validateInputFile(spec.path)
            guard WorkspaceEngine.isBinaryFile(atPath: validSrc) else {
                textFiles.append(spec)
                continue
            }
            let safeName = try WorkspaceEngine.resolveInputFileName(
                spec, validatedPath: validSrc, validateFallback: true)
            var targetName = safeName
            var suffix = 2
            while usedNames.contains(targetName) {
                let url = URL(fileURLWithPath: safeName)
                let stem = url.deletingPathExtension().lastPathComponent
                let ext = url.pathExtension
                targetName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
                suffix += 1
            }
            usedNames.insert(targetName)
            let dstURL = inputsDir.appendingPathComponent(targetName)
            if Security.isSymlink(inputsDir.path) || Security.isSymlink(dstURL.path) {
                throw SecurityError.invalidPath(
                    "Refusing to overwrite symlink in slot inputs: \(targetName)")
            }
            let canonParent = Security.canonicalizePath(dstURL.deletingLastPathComponent().path)
            guard Security.isSubpath(canonParent, of: canonInputsDir) else {
                throw SecurityError.invalidPath("Escaped slot inputs boundary: \(targetName)")
            }
            try? FileManager.default.removeItem(atPath: dstURL.path)
            try WorkspaceEngine.copyCoWSync(from: validSrc, to: dstURL.path)
            binaryNames.append("inputs/\(targetName)")
        }
        return (textFiles, binaryNames)
    }
}

extension RunRecord {
    fileprivate mutating func clearImageArtifactFields() {
        imageGenerated = nil
        imageWidth = nil
        imageHeight = nil
        imageByteCount = nil
        imageSha256Prefix = nil
    }

    fileprivate mutating func applyFollowupModeTransition(
        previousStrategy: RunStrategyKind, isApproval: Bool, isImageFollowup: Bool,
        aspectRatio: String?, connectedApp: String?, validatedOutputFile: String?,
        submittedBeforeCardCount: Int?
    ) {
        guard !previousStrategy.usesSlot else {
            if let validatedOutputFile {
                outputFile = validatedOutputFile
                savedTo = nil
            }
            return
        }
        let minCards = (beforeImageCardCount ?? 0) + (imageGenerated == true ? 1 : 0)
        if isImageFollowup {
            if let validatedOutputFile {
                outputFile = validatedOutputFile
                if let existingDir = batchOutputDir {
                    let canonOut = Security.canonicalizePath(validatedOutputFile)
                    let canonDir = Security.canonicalizePath(existingDir)
                    if !Security.isSubpath(canonOut, of: canonDir)
                        || canonOut.lowercased() == canonDir.lowercased()
                    {
                        batchOutputDir = nil
                    }
                }
            } else if !isApproval && previousStrategy == .askImage {
                outputFile = ExecutionPipeline.deriveFollowupImageOutputPath(
                    previousOutputFile: outputFile, batchOutputDir: batchOutputDir)
            }
            savedTo = nil
            strategy = .askImage
            if let aspectRatio { self.aspectRatio = aspectRatio }
            beforeImageCardCount = max(submittedBeforeCardCount ?? 0, minCards)
            clearImageArtifactFields()
            return
        }
        guard !isApproval else {
            if let validatedOutputFile {
                outputFile = validatedOutputFile
                savedTo = nil
            }
            return
        }
        strategy = .ask
        self.connectedApp = connectedApp
        self.aspectRatio = nil
        self.batchOutputDir = nil
        if let validatedOutputFile {
            outputFile = validatedOutputFile
        } else if let staleOut = outputFile,
            WorkspaceEngine.isKnownBinaryExtension(staleOut)
                || Security.isSupportedDesktopImageOutputExtension(staleOut)
        {
            outputFile = nil
        }
        savedTo = nil
        if connectedApp != nil || submittedBeforeCardCount != nil || minCards > 0 {
            beforeImageCardCount = max(submittedBeforeCardCount ?? 0, minCards)
        }
        clearImageArtifactFields()
    }
}
