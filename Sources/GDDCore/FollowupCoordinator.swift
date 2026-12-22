import Darwin
import Foundation
import os

extension ExecutionPipeline {
    private struct FollowupRequestSpec {
        let request: SubmitRequest
        let mode: GeminiMode
        let isImageFollowup: Bool
        let isFileBusApproval: Bool
        let cleanApproveBtn: String?
        let normalizedAspectRatio: String?
        let validatedOut: String?
        let validatedConnectedApp: String?
        let rotatedNonce: String?
    }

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

        let initialExisting = try lookupInitialFollowupTarget(runId: runId, conversationId: conversationId)
        let claimedRunId: String? = (initialExisting?.strategy.usesSlot == true) ? initialExisting?.runId : nil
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
        try validateFollowupSlotOwnership(existing)
        let convRef = try resolveFollowupConversation(existing: existing, conversationId: conversationId)
        try validateFollowupCompatibility(
            existing: existing,
            validatedConnectedApp: validatedConnectedApp,
            normalizedAspectRatio: normalizedAspectRatio,
            inputFiles: inputFiles)

        let isFileBusApproval = isPendingFileBusApproval(existing)
        let trimmedApprove = approveButton?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanApproveBtn = (trimmedApprove?.isEmpty == false) ? trimmedApprove : nil
        if let ex = existing, cleanApproveBtn != nil, !isFileBusApproval, ex.status != .needsApproval {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' currently has status '\(ex.status.rawValue)'; "
                    + "approval applies only to 'needs_approval' runs.")
        }
        if !inputFiles.isEmpty {
            _ = try Security.validateReferenceImageFiles(inputFiles)
        }

        // Verify UI capability AFTER validation and BEFORE mutating slot files, BRIEF.md, or STATUS.json.
        try await enforceFollowupSessionCapability(for: existing)

        let rotatedNonce: String? =
            ((existing?.strategy.usesSlot ?? false) && (cleanApproveBtn == nil || isFileBusApproval))
            ? UUID().uuidString.lowercased() : nil
        let stagedFiles = try stageFollowupSlotFiles(existing: existing, files: files)
        let finalPrompt = try await buildFollowupPrompt(
            prompt: prompt,
            slotTextFiles: stagedFiles.textFiles,
            repoDir: repoDir,
            diff: diff,
            injectedBinaryNames: stagedFiles.injectedBinaryNames,
            isFileBusApproval: isFileBusApproval,
            cleanApproveBtn: cleanApproveBtn,
            hasSlotTarget: existing?.strategy.usesSlot == true,
            rotatedNonce: rotatedNonce)
        try Task.checkCancellation()

        let backedUpBeacon = rotateSlotBeaconBeforeSubmit(existing: existing, rotatedNonce: rotatedNonce)
        if let ex = existing, ex.strategy.usesSlot, let sid = ex.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: ex.leaseId, now: nowProvider())
        }
        let spec = buildFollowupRequestSpec(
            existing: existing,
            convRef: convRef,
            finalPrompt: finalPrompt,
            isFileBusApproval: isFileBusApproval,
            cleanApproveBtn: cleanApproveBtn,
            inputFiles: inputFiles,
            normalizedAspectRatio: normalizedAspectRatio,
            validatedOut: validatedOut,
            validatedConnectedApp: validatedConnectedApp,
            rotatedNonce: rotatedNonce)

        let wasNeedsApproval = (existing?.status == .needsApproval) || (cleanApproveBtn != nil)
        let target = try await executeFollowupSubmit(
            existing: existing,
            spec: spec,
            inputFiles: inputFiles,
            backedUpBeacon: backedUpBeacon)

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

    private func lookupInitialFollowupTarget(runId: String?, conversationId: String?) throws -> RunRecord? {
        if let runId, !runId.isEmpty {
            guard let found = ledger.getRun(try Security.validateJobId(runId)) else {
                throw SecurityError.invalidPath("Job '\(runId)' not found.")
            }
            return found
        }
        if let conversationId, !conversationId.isEmpty {
            return ledger.findRun(byConversationId: conversationId)
        }
        throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.")
    }

    private func validateFollowupSlotOwnership(_ existing: RunRecord?) throws {
        guard let ex = existing else { return }
        if ex.status == .queued {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' is currently queued waiting for a slot; "
                    + "wait for it to start or cancel it before sending a follow-up.")
        }
        guard ex.strategy.usesSlot else { return }
        let slotDisowned =
            ex.slotId.flatMap { sid in ledger.loadAllSlots().first(where: { $0.slotId == sid }) }.map {
                $0.status != "leased" || !Self.slotOwnsRun($0, ex)
            } ?? true
        guard ex.deliveryState != .running || ex.status.isTerminal || slotDisowned else { return }
        let hint =
            (ex.partialSnapshotPath != nil && (ex.status == .failed || ex.status == .cancelled))
            ? "Call continue(action: \"resume\", job_id: \"\(ex.runId)\") "
                + "to restore from partial snapshot, or start a new conversation."
            : "Start a new conversation instead of sending a task follow-up to a released physical slot."
        throw SecurityError.invalidPath(
            "Slot for job '\(ex.runId)' (status=\(ex.status.rawValue)) has already been released. \(hint)")
    }

    private func resolveFollowupConversation(
        existing: RunRecord?, conversationId: String?
    ) throws -> ConversationRef {
        if let existing { return existing.conversationRef }
        if let conversationId, !conversationId.isEmpty { return ConversationRef(id: conversationId) }
        throw SecurityError.invalidPath("Requires 'job_id' or 'conversation_id'.")
    }

    private func validateFollowupCompatibility(
        existing: RunRecord?,
        validatedConnectedApp: String?,
        normalizedAspectRatio: String?,
        inputFiles: [String]
    ) throws {
        try RouteCompiler.validateConnectedAppCompatibility(
            hasConnectedApp: validatedConnectedApp != nil,
            mode: existing?.mode,
            usesTaskOrSlot: existing?.strategy.usesSlot == true)
        if existing?.strategy == .askImage, validatedConnectedApp != nil {
            throw CommandParseError.invalidInput(
                "Cannot switch an image-generation conversation to connected_app; start a new Ask run instead.")
        }
        if existing?.connectedApp != nil, normalizedAspectRatio != nil {
            throw CommandParseError.invalidInput(
                "Cannot switch a connected_app conversation to image generation ('aspect_ratio'); "
                    + "start a new image run instead.")
        }
        if !inputFiles.isEmpty || normalizedAspectRatio != nil,
            existing?.strategy.usesSlot == true || existing?.mode == .task
        {
            throw CommandParseError.invalidInput(
                "Image generation parameters ('input_files'/'aspect_ratio') are not supported on task/slot runs; "
                    + "pass attachments via 'files' instead.")
        }
    }

    private func isPendingFileBusApproval(_ existing: RunRecord?) -> Bool {
        guard let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder,
            let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: ex.runNonce),
            let rawStatus = beacon.status?.lowercased()
        else { return false }
        return rawStatus == "needs_approval" || rawStatus == "blocked"
    }

    private func enforceFollowupSessionCapability(for existing: RunRecord?) async throws {
        let cap = await driver.sessionExecutionCapability()
        guard !cap.allowsUIAutomation else { return }
        if let ex = existing, ex.strategy.usesSlot, let sid = ex.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: ex.leaseId, now: nowProvider())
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

    private struct StagedFollowupFiles {
        let textFiles: [ContextFileSpec]
        let injectedBinaryNames: [String]
    }

    private func stageFollowupSlotFiles(
        existing: RunRecord?, files: [ContextFileSpec]
    ) throws -> StagedFollowupFiles {
        guard let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, !files.isEmpty else {
            return StagedFollowupFiles(textFiles: files, injectedBinaryNames: [])
        }
        if Security.isSymlink(slotPath) { throw SecurityError.symlinkRejected(slotPath) }
        let inputsDir = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("inputs")
        if Security.isSymlink(inputsDir.path) { throw SecurityError.symlinkRejected(inputsDir.path) }
        try GDDPaths.ensurePrivateDirectory(inputsDir)
        let canonInputsDir = Security.canonicalizePath(inputsDir.path)

        var remainingText: [ContextFileSpec] = []
        var injectedBinaryNames: [String] = []
        var usedNames = Set<String>()
        for spec in files {
            let validSrc = try Security.validateInputFile(spec.path)
            guard WorkspaceEngine.isBinaryFile(atPath: validSrc) else {
                remainingText.append(spec)
                continue
            }
            let targetName = try uniqueSlotInputFileName(spec: spec, validatedPath: validSrc, usedNames: &usedNames)
            let dstURL = inputsDir.appendingPathComponent(targetName)
            if Security.isSymlink(inputsDir.path) || Security.isSymlink(dstURL.path) {
                throw SecurityError.invalidPath("Refusing to overwrite symlink in slot inputs: \(targetName)")
            }
            let canonParent = Security.canonicalizePath(dstURL.deletingLastPathComponent().path)
            guard Security.isSubpath(canonParent, of: canonInputsDir) else {
                throw SecurityError.invalidPath("Escaped slot inputs boundary: \(targetName)")
            }
            try? FileManager.default.removeItem(atPath: dstURL.path)
            try WorkspaceEngine.copyCoWSync(from: validSrc, to: dstURL.path)
            injectedBinaryNames.append("inputs/\(targetName)")
        }
        return StagedFollowupFiles(textFiles: remainingText, injectedBinaryNames: injectedBinaryNames)
    }

    private func uniqueSlotInputFileName(
        spec: ContextFileSpec, validatedPath: String, usedNames: inout Set<String>
    ) throws -> String {
        let safeName = try WorkspaceEngine.resolveInputFileName(
            spec, validatedPath: validatedPath, validateFallback: true)
        var candidate = safeName
        var suffix = 2
        while usedNames.contains(candidate) {
            let stem = URL(fileURLWithPath: safeName).deletingPathExtension().lastPathComponent
            let ext = URL(fileURLWithPath: safeName).pathExtension
            candidate = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
            suffix += 1
        }
        usedNames.insert(candidate)
        return candidate
    }

    private func buildFollowupPrompt(
        prompt: String?,
        slotTextFiles: [ContextFileSpec],
        repoDir: String?,
        diff: String?,
        injectedBinaryNames: [String],
        isFileBusApproval: Bool,
        cleanApproveBtn: String?,
        hasSlotTarget: Bool,
        rotatedNonce: String?
    ) async throws -> String {
        var finalPrompt = ""
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalPrompt = try await WorkspaceEngine.packSmallContext(
                basePrompt: prompt, files: slotTextFiles, repoDir: repoDir, diff: diff
            ).prompt
        }
        if !injectedBinaryNames.isEmpty {
            let listing = injectedBinaryNames.map { "- `\($0)`" }.joined(separator: "\n")
            finalPrompt += "\n\n新增附件已写入槽位输入目录：\n\(listing)"
        }
        if isFileBusApproval, let btn = cleanApproveBtn {
            let decisionLine = "人工审批决定：\(Security.scrubSecrets(btn))。请按此确认结果继续在槽位内完成任务。"
            finalPrompt = finalPrompt.isEmpty ? decisionLine : "\(decisionLine)\n\n\(finalPrompt)"
        }
        if hasSlotTarget, let newNonce = rotatedNonce, !finalPrompt.isEmpty {
            finalPrompt +=
                "\n\n（追问完成契约：更新产物后，请务必在槽位根目录重写 `STATUS.json` "
                + "并使用最新运行校验令牌 `run_nonce`: `\(newNonce)`，将 `status` 设为 `\"done\"`。）"
        }
        return finalPrompt
    }

    private struct BackedUpBeacon {
        let url: URL
        let data: Data
    }

    private func rotateSlotBeaconBeforeSubmit(
        existing: RunRecord?, rotatedNonce: String?
    ) -> BackedUpBeacon? {
        guard let ex = existing, ex.strategy.usesSlot, let slotPath = ex.folder, let newNonce = rotatedNonce else {
            return nil
        }
        let beaconURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
        var backup: BackedUpBeacon?
        if !Security.isSymlink(beaconURL.path), let data = try? Data(contentsOf: beaconURL) {
            backup = BackedUpBeacon(url: beaconURL, data: data)
        }
        workspace.removeStaleBeacon(slotPath: slotPath)
        workspace.updateBriefNonce(slotPath: slotPath, oldNonce: ex.runNonce, newNonce: newNonce)
        return backup
    }

    private func buildFollowupRequestSpec(
        existing: RunRecord?,
        convRef: ConversationRef,
        finalPrompt: String,
        isFileBusApproval: Bool,
        cleanApproveBtn: String?,
        inputFiles: [String],
        normalizedAspectRatio: String?,
        validatedOut: String?,
        validatedConnectedApp: String?,
        rotatedNonce: String?
    ) -> FollowupRequestSpec {
        let mode = existing?.mode ?? .ask
        let model = existing?.model ?? "carbon"
        let level = (mode == .task) ? nil : existing?.level
        let isStrictImageOut = validatedOut.map(Security.isSupportedDesktopImageOutputExtension) ?? false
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
        let clearImageGenTool = existing?.strategy == .askImage && hasExplicitNonImageOut
        let imgOpts: ImageGenerationOptions? =
            shouldConfigureImageGen
            ? ImageGenerationOptions(
                aspectRatio: normalizedAspectRatio ?? existing?.aspectRatio,
                inputFiles: inputFiles)
            : nil
        let req = SubmitRequest(
            prompt: finalPrompt,
            mode: mode,
            model: model,
            level: level,
            folder: nil,
            conversation: convRef,
            approvalButton: isFileBusApproval ? nil : cleanApproveBtn,
            imageGen: imgOpts,
            referenceImages: shouldConfigureImageGen ? [] : inputFiles,
            clearImageGenTool: clearImageGenTool,
            connectedApp: validatedConnectedApp)
        return FollowupRequestSpec(
            request: req,
            mode: mode,
            isImageFollowup: shouldConfigureImageGen,
            isFileBusApproval: isFileBusApproval,
            cleanApproveBtn: cleanApproveBtn,
            normalizedAspectRatio: normalizedAspectRatio,
            validatedOut: validatedOut,
            validatedConnectedApp: validatedConnectedApp,
            rotatedNonce: rotatedNonce)
    }

    private func executeFollowupSubmit(
        existing: RunRecord?,
        spec: FollowupRequestSpec,
        inputFiles: [String],
        backedUpBeacon: BackedUpBeacon?
    ) async throws -> RunRecord {
        let wasTerminalBeforeSubmit = existing?.status.isTerminal ?? false
        let wasCancelledBeforeSubmit = (existing?.status == .cancelled)
        let didSubmitBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        do {
            if !inputFiles.isEmpty {
                try await driver.prepareForClipboardOperation()
            }
            return try await uiActor.withSerialUI {
                try verifyFollowupPreSubmitState(
                    existing: existing,
                    wasCancelledBeforeSubmit: wasCancelledBeforeSubmit,
                    cleanApproveBtn: spec.cleanApproveBtn,
                    isFileBusApproval: spec.isFileBusApproval)
                let sub = try await driver.submit(spec.request)
                didSubmitBox.withLock { $0 = true }
                return try recordSubmittedFollowup(
                    existing: existing,
                    sub: sub,
                    spec: spec,
                    inputFiles: inputFiles,
                    wasTerminalBeforeSubmit: wasTerminalBeforeSubmit,
                    wasCancelledBeforeSubmit: wasCancelledBeforeSubmit)
            }
        } catch {
            if !didSubmitBox.withLock({ $0 }),
                let newNonce = spec.rotatedNonce, let ex = existing, let slotPath = ex.folder
            {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: ex.runNonce)
                if let backup = backedUpBeacon, !Security.isSymlink(backup.url.path) {
                    try? GDDPaths.atomicWritePrivate(backup.data, to: backup.url)
                }
            }
            throw error
        }
    }

    private func verifyFollowupPreSubmitState(
        existing: RunRecord?,
        wasCancelledBeforeSubmit: Bool,
        cleanApproveBtn: String?,
        isFileBusApproval: Bool
    ) throws {
        guard let ex = existing else { return }
        if !wasCancelledBeforeSubmit, ledger.getRun(ex.runId)?.status == .cancelled {
            throw CancellationError()
        }
        if cleanApproveBtn != nil, !isFileBusApproval,
            let latest = ledger.getRun(ex.runId), latest.status != .needsApproval
        {
            throw SecurityError.invalidPath(
                "Job '\(ex.runId)' changed to status '\(latest.status.rawValue)' before approval was submitted.")
        }
    }

    private func recordSubmittedFollowup(
        existing: RunRecord?,
        sub: SubmitResult,
        spec: FollowupRequestSpec,
        inputFiles: [String],
        wasTerminalBeforeSubmit: Bool,
        wasCancelledBeforeSubmit: Bool
    ) throws -> RunRecord {
        let now = nowProvider()
        guard let ex = existing else {
            return try recordUnindexedFollowupRun(sub: sub, spec: spec, inputFiles: inputFiles, now: now)
        }
        let resolvedConvId = !sub.conversation.id.isEmpty ? sub.conversation.id : ex.conversationId
        if ex.strategy.usesSlot, let sid = ex.slotId {
            if !resolvedConvId.isEmpty && resolvedConvId != ex.conversationId {
                workspace.bindConversation(slotId: sid, convId: resolvedConvId)
            }
            workspace.renewSlotLease(slotId: sid, restoreLeased: true, expectedLeaseId: ex.leaseId, now: now)
        }
        return try ledger.mutateRun(ex.runId) {
            // Preserve concurrent cancellation (and terminal transitions on UI approvals); for normal
            // replies, Turn 2 has already been sent so natural Turn-1 completion must still reopen.
            if spec.cleanApproveBtn != nil && !spec.isFileBusApproval {
                if !wasTerminalBeforeSubmit && $0.status.isTerminal { return }
            } else if !wasCancelledBeforeSubmit && $0.status == .cancelled {
                return
            }
            applyFollowupSubmitMutation(
                record: &$0,
                existing: ex,
                sub: sub,
                resolvedConvId: resolvedConvId,
                spec: spec,
                now: now)
        } ?? ex
    }

    private func applyFollowupSubmitMutation(
        record: inout RunRecord,
        existing ex: RunRecord,
        sub: SubmitResult,
        resolvedConvId: String,
        spec: FollowupRequestSpec,
        now: Double
    ) {
        if !resolvedConvId.isEmpty { record.conversationId = resolvedConvId }
        if let title = sub.conversation.title, record.title == nil || record.title?.isEmpty == true {
            record.title = title
        }
        let isBrowserHandoff =
            !spec.isFileBusApproval
            && (spec.cleanApproveBtn.map(Security.isExternalBrowserHandoffButton) ?? false)
        if isBrowserHandoff, let btnLabel = spec.cleanApproveBtn {
            record.status = .done
            record.deliveryState = .pendingDelivery
            record.approvalPrompt = nil
            record.approvalButtons = []
            record.errorReason = nil
            record.ignoredDomDoneCount = 0
            record.consecutiveTransientCount = 0
            record.lastProgressAt = now
            record.note = Self.joinNotes(record.note, "handed_off_to_browser: \(btnLabel)")
            return
        }
        record.status = .running
        record.deliveryState = .running
        record.model = sub.appliedModel
        record.level = spec.mode == .task ? nil : sub.appliedLevel
        record.approvalPrompt = nil
        record.approvalButtons = []
        record.errorReason = nil
        record.ignoredDomDoneCount = 0
        record.consecutiveTransientCount = 0
        record.sidebarCleanedAt = nil
        record.sidebarCleanupState = nil
        record.lastProgressAt = now
        if spec.cleanApproveBtn == nil {
            record.elapsedSeconds = 0
            record.createdAt = now
            record.savedTo = nil
            if !ex.strategy.usesSlot {
                record.markdown = nil
                record.steps = []
            }
        } else if ex.strategy.usesSlot {
            record.savedTo = nil
        }
        if let newNonce = spec.rotatedNonce {
            record.runNonce = newNonce
        } else if spec.cleanApproveBtn != nil && !ex.strategy.usesSlot {
            record.runNonce = UUID().uuidString.lowercased()
        }
        if spec.cleanApproveBtn != nil {
            uiActor.recordUIApprovalSync(runId: ex.runId, at: now)
        }
        record.applyFollowupModeTransition(
            previousStrategy: ex.strategy,
            isApproval: spec.cleanApproveBtn != nil,
            isImageFollowup: spec.isImageFollowup,
            aspectRatio: spec.normalizedAspectRatio,
            connectedApp: spec.validatedConnectedApp,
            validatedOutputFile: spec.validatedOut,
            submittedBeforeCardCount: sub.beforeImageCardCount)
    }

    private func recordUnindexedFollowupRun(
        sub: SubmitResult,
        spec: FollowupRequestSpec,
        inputFiles: [String],
        now: Double
    ) throws -> RunRecord {
        try RouteCompiler.validateConnectedAppCompatibility(
            hasConnectedApp: spec.validatedConnectedApp != nil, mode: sub.appliedMode)
        if sub.appliedMode == .task && (!inputFiles.isEmpty || spec.normalizedAspectRatio != nil) {
            throw CommandParseError.invalidInput(
                "Image generation parameters ('input_files'/'aspect_ratio') are not supported on task runs.")
        }
        let unrecordedImageStrategy: RunStrategyKind =
            (sub.appliedMode == .ask && spec.isImageFollowup) ? .askImage : .ask
        let tracksCards = unrecordedImageStrategy == .askImage || spec.validatedConnectedApp != nil
        return try upsertAndReturn(
            RunRecord(
                conversationId: sub.conversation.id,
                mode: sub.appliedMode,
                strategy: unrecordedImageStrategy,
                model: sub.appliedModel,
                level: sub.appliedLevel,
                status: .running,
                deliveryState: .running,
                outputFile: spec.validatedOut,
                lastProgressAt: now,
                aspectRatio: unrecordedImageStrategy == .askImage ? spec.normalizedAspectRatio : nil,
                beforeImageCardCount: tracksCards ? (sub.beforeImageCardCount ?? 0) : nil,
                connectedApp: spec.validatedConnectedApp))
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
