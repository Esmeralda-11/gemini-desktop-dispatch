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
        noWait: Bool = false, inputFiles: [String] = [], aspectRatio: String? = nil
    ) async throws -> RunRecord {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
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
                "Job '\(ex.runId)' is currently queued waiting for a slot; wait for it to start or cancel it before sending a follow-up."
            )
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
                ? "Call continue(action: \"resume\", job_id: \"\(ex.runId)\") to restore from partial snapshot, or start a new conversation."
                : "Start a new conversation instead of sending a task follow-up to a released physical slot."
            throw SecurityError.invalidPath(
                "Slot for job '\(ex.runId)' (status=\(ex.status.rawValue)) has already been released. \(hint)")
        }
        let convRef = existing?.conversationRef ?? ConversationRef(id: conversationId!)
        if (!inputFiles.isEmpty || aspectRatio != nil),
            (existing?.strategy.usesSlot == true || existing?.mode == .task)
        {
            throw SecurityError.invalidPath(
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
                "Job '\(ex.runId)' currently has status '\(ex.status.rawValue)'; approval applies only to 'needs_approval' runs."
            )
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
                    let fallbackName = URL(fileURLWithPath: validSrc).lastPathComponent
                    let rawAlias = spec.asName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let safeName = try WorkspaceEngine.validateSafeInputAlias(
                        (rawAlias?.isEmpty == false) ? rawAlias! : fallbackName)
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
        var finalPrompt =
            (prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? (try await WorkspaceEngine.packSmallContext(
                basePrompt: prompt!, files: slotTextFiles, repoDir: repoDir, diff: diff
            ).prompt) : ""
        if !injectedBinaryNames.isEmpty {
            let listing = injectedBinaryNames.map { "- `\($0)`" }.joined(separator: "\n")
            finalPrompt += "\n\n新增附件已写入槽位输入目录：\n\(listing)"
        }
        if isFileBusApproval, let btn = cleanApproveBtn {
            let decisionLine = "人工审批决定：\(Security.scrubSecrets(btn))。请按此确认结果继续在槽位内完成任务。"
            finalPrompt = finalPrompt.isEmpty ? decisionLine : "\(decisionLine)\n\n\(finalPrompt)"
        }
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
                    "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` 并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）"
            }
        }
        if let ex = existing, ex.strategy.usesSlot, let sid = ex.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: ex.leaseId)
        }
        if !inputFiles.isEmpty {
            _ = try Security.validateReferenceImageFiles(inputFiles)
        }
        let isStrictImageOut = validatedOut.map {
            Security.isSupportedDesktopImageOutputExtension($0)
        } ?? false
        let isExplicitImageOut = validatedOut.map {
            let ext = URL(fileURLWithPath: $0).pathExtension.lowercased()
            return ext.isEmpty || Security.isSupportedDesktopImageOutputExtension($0)
        } ?? false
        let hasExplicitNonImageOut = validatedOut != nil && !isExplicitImageOut
        let shouldConfigureImageGen = (aspectRatio != nil)
            || (existing?.strategy == .askImage && !hasExplicitNonImageOut)
            || (existing == nil && isStrictImageOut)
        let isImageFollowup = (existing?.strategy == .askImage) || shouldConfigureImageGen
        let clearImageGenTool = (existing?.strategy == .askImage && hasExplicitNonImageOut)
        let imgOpts: ImageGenerationOptions? = shouldConfigureImageGen
            ? ImageGenerationOptions(
                aspectRatio: aspectRatio ?? existing?.aspectRatio,
                inputFiles: inputFiles)
            : nil
        let plainRefImages: [String] = shouldConfigureImageGen ? [] : inputFiles
        let req = SubmitRequest(
            prompt: finalPrompt, mode: mode, model: model, level: level, folder: nil, conversation: convRef,
            approvalButton: isFileBusApproval ? nil : cleanApproveBtn, imageGen: imgOpts,
            referenceImages: plainRefImages, clearImageGenTool: clearImageGenTool)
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
                let now = Date().timeIntervalSince1970
                if let ex = existing {
                    let resolvedConvId = !sub.conversation.id.isEmpty ? sub.conversation.id : ex.conversationId
                    if ex.strategy.usesSlot, let sid = ex.slotId {
                        if !resolvedConvId.isEmpty && resolvedConvId != ex.conversationId {
                            workspace.bindConversation(slotId: sid, convId: resolvedConvId)
                        }
                        workspace.renewSlotLease(slotId: sid, restoreLeased: true, expectedLeaseId: ex.leaseId)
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
                        $0.status = .running
                        $0.deliveryState = .running
                        $0.model = sub.appliedModel
                        $0.level = mode == .task ? nil : sub.appliedLevel
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                        $0.errorReason = nil
                        $0.ignoredDomDoneCount = 0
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
                        if let validatedOut {
                            $0.outputFile = validatedOut
                            $0.savedTo = nil
                        } else if cleanApproveBtn == nil && ex.strategy == .askImage {
                            $0.outputFile = Self.deriveFollowupImageOutputPath(
                                previousOutputFile: $0.outputFile, batchOutputDir: $0.batchOutputDir)
                            $0.savedTo = nil
                        }
                        if isImageFollowup {
                            $0.strategy = .askImage
                            $0.beforeImageCardCount = sub.beforeImageCardCount
                                ?? (($0.beforeImageCardCount ?? 0) + ($0.imageGenerated == true ? 1 : 0))
                            if let aspectRatio { $0.aspectRatio = aspectRatio }
                            $0.imageGenerated = nil
                            $0.imageWidth = nil
                            $0.imageHeight = nil
                            $0.imageByteCount = nil
                            $0.imageSha256Prefix = nil
                        }
                    } ?? ex
                } else {
                    if sub.appliedMode == .task && (!inputFiles.isEmpty || aspectRatio != nil) {
                        throw SecurityError.invalidPath(
                            "Image generation parameters ('input_files'/'aspect_ratio') are not supported on task runs."
                        )
                    }
                    let unrecordedImageStrategy: RunStrategyKind =
                        (sub.appliedMode == .ask && isImageFollowup) ? .askImage : .ask
                    return try upsertAndReturn(
                        RunRecord(
                            conversationId: sub.conversation.id, mode: sub.appliedMode,
                            strategy: unrecordedImageStrategy,
                            model: sub.appliedModel, level: sub.appliedLevel, status: .running,
                            deliveryState: .running,
                            outputFile: validatedOut, lastProgressAt: now,
                            aspectRatio: unrecordedImageStrategy == .askImage ? aspectRatio : nil,
                            beforeImageCardCount: unrecordedImageStrategy == .askImage
                                ? (sub.beforeImageCardCount ?? 0) : nil))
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
        if holdsClaim, let cid = claimedRunId {
            uiActor.releaseHarvestSync(cid)
            holdsClaim = false
        }
        return try await finishOrAwait(target, noWait: noWait, waitSeconds: waitSeconds)
    }
}
