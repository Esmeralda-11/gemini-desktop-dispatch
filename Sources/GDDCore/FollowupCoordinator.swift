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
        runId: String?, conversationId: String?, prompt: String?, approveButton: String?, files: [ContextFileSpec] = [],
        repoDir: String? = nil, diff: String? = nil, outputFile: String? = nil, waitSeconds: Int = 100,
        noWait: Bool = false, inputFiles: [String] = [], aspectRatio: String? = nil, connectedApp: String? = nil
    ) async throws -> RunRecord {
        try Task.checkCancellation()
        let normalizedAspectRatio =
            (aspectRatio?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        let validatedConnectedApp = try connectedApp.map(Security.validateConnectedAppName)
        try RouteCompiler.validateConnectedAppCompatibility(
            hasConnectedApp: validatedConnectedApp != nil, hasAspectRatio: normalizedAspectRatio != nil)
        let initialExisting: RunRecord? =
            if let runId, !runId.isEmpty {
                if let found = ledger.getRun(try Security.validateJobId(runId)) {
                    found
                } else {
                    throw SecurityError.invalidPath("Job '\(runId)' not found.")
                }
            } else if let conversationId, !conversationId.isEmpty {
                ledger.findRun(byConversationId: conversationId)
            } else { throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.") }
        let claimedRunId: String? = (initialExisting?.strategy.usesSlot == true) ? initialExisting?.runId : nil
        var holdsClaim = false
        if let cid = claimedRunId {
            guard await uiActor.tryClaimHarvest(cid) else {
                throw SecurityError.invalidPath(
                    "Job '\(cid)' is currently finalizing or verifying; wait for completion before sending a follow-up."
                )
            }
            holdsClaim = true
        }
        defer { if holdsClaim, let cid = claimedRunId { uiActor.releaseHarvestSync(cid) } }
        let existing = claimedRunId.flatMap { ledger.getRun($0) } ?? initialExisting
        if let ex = existing, ex.status == .queued {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' is currently queued waiting for a slot; "
                    + "wait for it to start or cancel it before sending a follow-up.")
        }
        let slotDisowned: Bool =
            if let ex = existing, ex.strategy.usesSlot {
                ex.slotId.flatMap { sid in ledger.loadAllSlots().first(where: { $0.slotId == sid }) }.map {
                    $0.status != "leased" || !Self.slotOwnsRun($0, ex)
                } ?? true
            } else { false }
        let detachReleasedSlot =
            existing.map {
                $0.strategy.usesSlot && ($0.deliveryState != .running || $0.status.isTerminal || slotDisowned)
            } ?? false
        if detachReleasedSlot, let ex = existing {
            let hint =
                (ex.partialSnapshotPath != nil && (ex.status == .failed || ex.status == .cancelled))
                ? "Call continue(action: \"resume\", job_id: \"\(ex.runId)\") "
                    + "to restore from partial snapshot, or start a new conversation."
                : "Start a new conversation instead of sending a task follow-up to a released physical slot."
            throw SecurityError.invalidPath(
                "Slot for job '\(ex.runId)' (status=\(ex.status.rawValue)) has already been released. \(hint)")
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
            hasConnectedApp: validatedConnectedApp != nil, mode: existing?.mode,
            usesTaskOrSlot: existing?.strategy.usesSlot == true)
        if existing?.strategy == .askImage, validatedConnectedApp != nil {
            throw CommandParseError.invalidInput(
                "Cannot switch an image-generation conversation to connected_app; start a new Ask run instead."
            )
        }
        if existing?.connectedApp != nil, normalizedAspectRatio != nil {
            throw CommandParseError.invalidInput(
                "Cannot switch a connected_app conversation to image generation ('aspect_ratio'); "
                    + "start a new image run instead."
            )
        }
        if !inputFiles.isEmpty || normalizedAspectRatio != nil,
            existing?.strategy.usesSlot == true || existing?.mode == .task
        {
            throw CommandParseError.invalidInput(
                "Image generation parameters ('input_files'/'aspect_ratio') are not supported on task/slot runs; "
                    + "pass attachments via 'files' instead."
            )
        }
        let mode = existing?.mode ?? .ask
        let model = existing?.model ?? "carbon"
        let level = (mode == .task) ? nil : existing?.level
        let diskBeacon = existing.flatMap { ex in
            ex.strategy.usesSlot
                ? ex.folder.flatMap { workspace.readValidBeacon(slotPath: $0, expectedNonce: ex.runNonce) } : nil
        }
        let isFileBusApproval =
            diskBeacon?.status.map { ["needs_approval", "blocked"].contains($0.lowercased()) } ?? false
        let trimmedApprove = approveButton?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApproveBtn = (trimmedApprove?.isEmpty == false) ? trimmedApprove : nil
        if let ex = existing, cleanApproveBtn != nil, !isFileBusApproval, ex.status != .needsApproval {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' currently has status '\(ex.status.rawValue)'; "
                    + "approval applies only to 'needs_approval' runs.")
        }
        let rotatedNonce: String? =
            ((existing?.strategy.usesSlot ?? false) && (cleanApproveBtn == nil || isFileBusApproval))
            ? UUID().uuidString.lowercased() : nil
        var slotTextFiles: [ContextFileSpec] = files
        var injectedBinaryNames: [String] = []
        if let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, !files.isEmpty {
            if Security.isSymlink(slotPath) {
                throw SecurityError.symlinkRejected(slotPath)
            }
            let inputsDir = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("inputs")
            if Security.isSymlink(inputsDir.path) {
                throw SecurityError.symlinkRejected(inputsDir.path)
            }
            try GDDPaths.ensurePrivateDirectory(inputsDir)
            let canonInputsDir = Security.canonicalizePath(inputsDir.path)
            var remainingText: [ContextFileSpec] = []
            var usedNames = Set<String>()
            for spec in files {
                let validSrc = try Security.validateInputFile(spec.path)
                if WorkspaceEngine.isBinaryFile(atPath: validSrc) {
                    let safeName = try WorkspaceEngine.resolveInputFileName(
                        spec, validatedPath: validSrc, validateFallback: true)
                    var targetName = safeName
                    var suffix = 2
                    while usedNames.contains(targetName) {
                        let stem = URL(fileURLWithPath: safeName).deletingPathExtension().lastPathComponent
                        let ext = URL(fileURLWithPath: safeName).pathExtension
                        targetName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
                        suffix += 1
                    }
                    usedNames.insert(targetName)
                    let dstURL = inputsDir.appendingPathComponent(targetName)
                    let dstPath = dstURL.path
                    if Security.isSymlink(inputsDir.path) || Security.isSymlink(dstPath) {
                        throw SecurityError.invalidPath("Refusing to overwrite symlink in slot inputs: \(targetName)")
                    }
                    let canonParent = Security.canonicalizePath(dstURL.deletingLastPathComponent().path)
                    guard Security.isSubpath(canonParent, of: canonInputsDir) else {
                        throw SecurityError.invalidPath("Escaped slot inputs boundary: \(targetName)")
                    }
                    try? FileManager.default.removeItem(atPath: dstPath)
                    try WorkspaceEngine.copyCoWSync(from: validSrc, to: dstPath)
                    injectedBinaryNames.append("inputs/\(targetName)")
                } else {
                    remainingText.append(spec)
                }
            }
            slotTextFiles = remainingText
        }
        var finalPrompt: String
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPrompt = try await WorkspaceEngine.packSmallContext(
                basePrompt: prompt, files: slotTextFiles, repoDir: repoDir, diff: diff
            ).prompt
        } else {
            finalPrompt = ""
        }
        if !injectedBinaryNames.isEmpty {
            let listing = injectedBinaryNames.map { "- `\($0)`" }.joined(separator: "\n")
            finalPrompt += "\n\n新增附件已写入槽位输入目录：\n\(listing)"
        }
        if isFileBusApproval, let btn = cleanApproveBtn {
            let decisionLine = "人工审批决定：\(Security.scrubSecrets(btn))。请按此确认结果继续在槽位内完成任务。"
            finalPrompt = finalPrompt.isEmpty ? decisionLine : "\(decisionLine)\n\n\(finalPrompt)"
        }
        try Task.checkCancellation()
        var backedUpBeacon: (url: URL, data: Data)? = nil
        if let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, let newNonce = rotatedNonce {
            let beaconURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
            if !Security.isSymlink(beaconURL.path), let data = try? Data(contentsOf: beaconURL) {
                backedUpBeacon = (beaconURL, data)
            }
            workspace.removeStaleBeacon(slotPath: slotPath)
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce)
            if !finalPrompt.isEmpty {
                finalPrompt +=
                    "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` "
                    + "并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）"
            }
        }
        if let ex = existing, ex.strategy.usesSlot, let sid = ex.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: ex.leaseId, now: nowProvider())
        }
        if !inputFiles.isEmpty {
            _ = try Security.validateReferenceImageFiles(inputFiles)
        }
        let isStrictImageOut =
            validatedOut.map {
                Security.isSupportedDesktopImageOutputExtension($0)
            } ?? false
        let isExplicitImageOut =
            validatedOut.map {
                let ext = URL(fileURLWithPath: $0).pathExtension.lowercased()
                return ext.isEmpty || Security.isSupportedDesktopImageOutputExtension($0)
            } ?? false
        let hasExplicitNonImageOut = validatedOut != nil && !isExplicitImageOut
        let shouldConfigureImageGen =
            (validatedConnectedApp == nil)
            && ((normalizedAspectRatio != nil)
                || (existing?.strategy == .askImage && !hasExplicitNonImageOut)
                || (existing == nil && isStrictImageOut))
        let isImageFollowup = shouldConfigureImageGen
        let clearImageGenTool = existing?.strategy == .askImage && hasExplicitNonImageOut
        let imgOpts: ImageGenerationOptions? =
            shouldConfigureImageGen
            ? ImageGenerationOptions(
                aspectRatio: normalizedAspectRatio ?? existing?.aspectRatio,
                inputFiles: inputFiles)
            : nil
        let plainRefImages: [String] = shouldConfigureImageGen ? [] : inputFiles
        let req = SubmitRequest(
            prompt: finalPrompt, mode: mode, model: model, level: level, folder: nil, conversation: convRef,
            approvalButton: isFileBusApproval ? nil : cleanApproveBtn, imageGen: imgOpts,
            referenceImages: plainRefImages, clearImageGenTool: clearImageGenTool,
            connectedApp: validatedConnectedApp)
        let wasNeedsApproval = (existing?.status == .needsApproval) || (cleanApproveBtn != nil)
        let wasTerminalBeforeSubmit = existing?.status.isTerminal ?? false
        let wasCancelledBeforeSubmit = (existing?.status == .cancelled)
        let didSubmitBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let target: RunRecord
        do {
            if !inputFiles.isEmpty {
                try await driver.prepareForClipboardOperation()
            }
            target = try await uiActor.withSerialUI {
                if let ex = existing, !wasCancelledBeforeSubmit, ledger.getRun(ex.runId)?.status == .cancelled {
                    throw CancellationError()
                }
                if let ex = existing, cleanApproveBtn != nil, !isFileBusApproval,
                    let latest = ledger.getRun(ex.runId), latest.status != .needsApproval
                {
                    throw SecurityError.invalidPath(
                        "Job '\(ex.runId)' changed to status '\(latest.status.rawValue)' before approval was submitted."
                    )
                }
                let sub = try await driver.submit(req)
                didSubmitBox.withLock { $0 = true }
                let now = nowProvider()
                if let ex = existing {
                    let resolvedConvId = !sub.conversation.id.isEmpty ? sub.conversation.id : ex.conversationId
                    if ex.strategy.usesSlot, let sid = ex.slotId {
                        if !resolvedConvId.isEmpty && resolvedConvId != ex.conversationId {
                            workspace.bindConversation(slotId: sid, convId: resolvedConvId)
                        }
                        workspace.renewSlotLease(
                            slotId: sid, restoreLeased: true, expectedLeaseId: ex.leaseId, now: now)
                    }
                    return try ledger.mutateRun(ex.runId) {
                        // Preserve concurrent cancellation (and terminal transitions on UI approvals); for normal
                        // replies, Turn 2 has already been sent so natural Turn-1 completion must still reopen.
                        if cleanApproveBtn != nil && !isFileBusApproval {
                            if !wasTerminalBeforeSubmit && $0.status.isTerminal { return }
                        } else if !wasCancelledBeforeSubmit && $0.status == .cancelled {
                            return
                        }
                        if !resolvedConvId.isEmpty { $0.conversationId = resolvedConvId }
                        if let t = sub.conversation.title, $0.title == nil || $0.title?.isEmpty == true {
                            $0.title = t
                        }
                        let isBrowserHandoff =
                            !isFileBusApproval
                            && (cleanApproveBtn.map(Security.isExternalBrowserHandoffButton) ?? false)
                        if isBrowserHandoff, let btnLabel = cleanApproveBtn {
                            $0.status = .done
                            $0.deliveryState = .pendingDelivery
                            $0.approvalPrompt = nil
                            $0.approvalButtons = []
                            $0.errorReason = nil
                            $0.ignoredDomDoneCount = 0
                            $0.consecutiveTransientCount = 0
                            $0.lastProgressAt = now
                            $0.note = Self.joinNotes($0.note, "handed_off_to_browser: \(btnLabel)")
                            return
                        }
                        $0.status = .running
                        $0.deliveryState = .running
                        $0.model = sub.appliedModel
                        $0.level = mode == .task ? nil : sub.appliedLevel
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                        $0.errorReason = nil
                        $0.ignoredDomDoneCount = 0
                        $0.consecutiveTransientCount = 0
                        $0.sidebarCleanedAt = nil
                        $0.sidebarCleanupState = nil
                        $0.lastProgressAt = now
                        if cleanApproveBtn == nil {
                            $0.elapsedSeconds = 0
                            $0.createdAt = now
                            $0.savedTo = nil
                            if !ex.strategy.usesSlot {
                                $0.markdown = nil
                                $0.steps = []
                            }
                        } else if ex.strategy.usesSlot {
                            $0.savedTo = nil
                        }
                        if let newNonce = rotatedNonce {
                            $0.runNonce = newNonce
                        } else if cleanApproveBtn != nil && !ex.strategy.usesSlot {
                            $0.runNonce = UUID().uuidString.lowercased()
                        }
                        if cleanApproveBtn != nil {
                            uiActor.recordUIApprovalSync(runId: ex.runId, at: now)
                        }
                        $0.applyFollowupModeTransition(
                            previousStrategy: ex.strategy,
                            isApproval: cleanApproveBtn != nil,
                            isImageFollowup: isImageFollowup,
                            aspectRatio: normalizedAspectRatio,
                            connectedApp: validatedConnectedApp,
                            validatedOutputFile: validatedOut,
                            submittedBeforeCardCount: sub.beforeImageCardCount)
                    } ?? ex
                } else {
                    try RouteCompiler.validateConnectedAppCompatibility(
                        hasConnectedApp: validatedConnectedApp != nil, mode: sub.appliedMode)
                    if sub.appliedMode == .task && (!inputFiles.isEmpty || normalizedAspectRatio != nil) {
                        throw CommandParseError.invalidInput(
                            "Image generation parameters ('input_files'/'aspect_ratio') "
                                + "are not supported on task runs."
                        )
                    }
                    let unrecordedImageStrategy: RunStrategyKind =
                        (sub.appliedMode == .ask && isImageFollowup) ? .askImage : .ask
                    let tracksCards = unrecordedImageStrategy == .askImage || validatedConnectedApp != nil
                    return try upsertAndReturn(
                        RunRecord(
                            conversationId: sub.conversation.id, mode: sub.appliedMode,
                            strategy: unrecordedImageStrategy,
                            model: sub.appliedModel, level: sub.appliedLevel, status: .running,
                            deliveryState: .running,
                            outputFile: validatedOut, lastProgressAt: now,
                            aspectRatio: unrecordedImageStrategy == .askImage ? normalizedAspectRatio : nil,
                            beforeImageCardCount: tracksCards ? (sub.beforeImageCardCount ?? 0) : nil,
                            connectedApp: validatedConnectedApp))
                }
            }
        } catch {
            if !didSubmitBox.withLock({ $0 }),
                let newNonce = rotatedNonce, let ex = existing, let slotPath = ex.folder
            {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: ex.runNonce)
                if let backup = backedUpBeacon, !Security.isSymlink(backup.url.path) {
                    try? GDDPaths.atomicWritePrivate(backup.data, to: backup.url)
                }
            }
            throw error
        }
        await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
        if target.status.isTerminal {
            await autoDrainIfAllowed(true)
        }
        if holdsClaim, let cid = claimedRunId {
            uiActor.releaseHarvestSync(cid)
            holdsClaim = false
        }
        return try await finishOrAwait(target, noWait: noWait, waitSeconds: waitSeconds)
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
        previousStrategy: RunStrategyKind,
        isApproval: Bool,
        isImageFollowup: Bool,
        aspectRatio: String?,
        connectedApp: String?,
        validatedOutputFile: String?,
        submittedBeforeCardCount: Int?
    ) {
        guard !previousStrategy.usesSlot else {
            if let validatedOutputFile {
                outputFile = validatedOutputFile
                savedTo = nil
            }
            return
        }
        let minAccumulatedCards = (beforeImageCardCount ?? 0) + (imageGenerated == true ? 1 : 0)
        if isImageFollowup {
            if let validatedOutputFile {
                outputFile = validatedOutputFile
                if let existingDir = batchOutputDir {
                    let canonOut = Security.canonicalizePath(validatedOutputFile)
                    let canonDir = Security.canonicalizePath(existingDir)
                    if !Security.isSubpath(canonOut, of: canonDir) || canonOut.lowercased() == canonDir.lowercased() {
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
            beforeImageCardCount = max(submittedBeforeCardCount ?? 0, minAccumulatedCards)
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
        if connectedApp != nil || submittedBeforeCardCount != nil || minAccumulatedCards > 0 {
            beforeImageCardCount = max(submittedBeforeCardCount ?? 0, minAccumulatedCards)
        }
        clearImageArtifactFields()
    }
}
