import Darwin
import Foundation
import os

extension ExecutionPipeline {
    internal static func deferredVerifyReworkNote(for runNonce: String) -> String {
        "verify_rework_deferred:\(StatusBeacon.normalizeNonce(runNonce))"
    }

    internal static func isDeferredVerifyReworkPending(_ run: RunRecord) -> Bool {
        let norm = StatusBeacon.normalizeNonce(run.runNonce)
        return !norm.isEmpty && run.note == deferredVerifyReworkNote(for: norm)
    }

    internal func renewInactiveSlotLease(
        slotId: String, expectedLeaseId: String?, restoreLeased: Bool = false, now: Double? = nil
    ) {
        workspace.renewSlotLease(
            slotId: slotId, restoreLeased: restoreLeased, accrueActiveTime: false,
            expectedLeaseId: expectedLeaseId, now: now ?? nowProvider())
    }

    internal func resolvePendingSlotConversationLocked(_ run: RunRecord, slotId: String?) async -> String {
        let slotConv = ledger.loadAllSlots()
            .first(where: { $0.status != "idle" && Self.slotOwnsRun($0, run) })?.convId
        let initialId = !run.conversationId.isEmpty ? run.conversationId : (slotConv ?? "")
        guard initialId.hasPrefix("pending-") else { return initialId }
        let knownIds = ledger.allKnownManagedConversationIds(excludingRunId: run.runId).union(
            workspace.slotStatus().filter { $0.runId != run.runId }.compactMap(\.convId)
                .filter { !$0.isEmpty && !$0.hasPrefix("pending-") })
        guard let resolved = try? await driver.resolvePendingConversation(
            run.conversationRef, knownExistingConversationIds: knownIds),
            !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-")
        else { return initialId }
        if let sid = slotId ?? run.slotId { workspace.bindConversation(slotId: sid, convId: resolved.id) }
        _ = try? ledger.mutateRun(run.runId) { $0.conversationId = resolved.id }
        return resolved.id
    }

    private func releaseOwnedSlotLease(for current: RunRecord, slotId: String?) {
        if let lease = current.leaseId {
            _ = try? workspace.releaseSlot(lease, force: true)
        } else if let sid = slotId ?? current.slotId,
            let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
            Self.slotOwnsRun(slot, current)
        {
            _ = try? workspace.releaseSlot(slot.leaseId ?? sid, force: true)
        }
    }

    internal static func isSameActiveSlotGeneration(_ latest: RunRecord, as expected: RunRecord) -> Bool {
        !latest.status.isTerminal
            && StatusBeacon.matchesNormalizedNonce(expected.runNonce, candidate: latest.runNonce)
            && latest.createdAt == expected.createdAt
    }

    internal func failAndReleaseSlot(
        _ current: RunRecord, reason: String, snapshotTag: String, fallbackSnapshot: String? = nil, note: String?,
        wallElapsed: Double, autoDrain: Bool, extraMutation: ((inout RunRecord) -> Void)? = nil
    ) async throws -> RunRecord {
        if let latest = ledger.getRun(current.runId), !Self.isSameActiveSlotGeneration(latest, as: current) {
            return latest
        }
        var snap = fallbackSnapshot ?? current.partialSnapshotPath
        let foreignSlotOwner: Bool =
            if let sid = current.slotId, let slot = ledger.loadAllSlots().first(where: { $0.slotId == sid }),
                slot.status != "idle"
            {
                !Self.slotOwnsRun(slot, current)
            } else { false }
        if !foreignSlotOwner, let slotPath = current.folder {
            snap =
                (try? await workspace.snapshotPartial(slotPath: slotPath, runId: current.runId, tag: snapshotTag))
                ?? snap
        }
        let safeReason = FailureReasonSanitizer.sanitize(
            reason, stage: current.stage, runId: current.runId, slotId: current.slotId,
            conversationId: current.conversationId)
        var didFail = false
        let failedRec =
            try ledger.mutateRun(current.runId) { rec in
                guard Self.isSameActiveSlotGeneration(rec, as: current) else { return }
                didFail = true
                rec.status = .failed
                rec.errorReason = safeReason
                rec.elapsedSeconds = wallElapsed
                rec.partialSnapshotPath = snap ?? rec.partialSnapshotPath
                rec.approvalPrompt = nil
                rec.approvalButtons = []
                if let note { rec.note = note }
                extraMutation?(&rec)
            } ?? current
        guard didFail else { return failedRec }
        releaseOwnedSlotLease(for: current, slotId: current.slotId)
        await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
        await autoDrainIfAllowed(autoDrain)
        return failedRec
    }

    internal func failSlotOnQuotaCooldown(
        _ current: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        try await withClaimedHarvest(current) {
            ledger.setTierCooldown(tier: current.model, durationSeconds: 900, reason: reason)
            return try await failAndReleaseSlot(
                current, reason: reason, snapshotTag: "quota",
                note: "quota_or_rate_limit_cooldown (partial snapshot saved)", wallElapsed: wallElapsed,
                autoDrain: autoDrain)
        }
    }

    internal static func isRetryableRelaySubmitError(_ error: Error) -> Bool {
        if error is CancellationError || error is SecurityError || error is PresetError { return false }
        if let drvErr = error as? DriverError, case .unauthorizedFolder = drvErr { return false }
        return !isQuotaOrRateLimitError(error.localizedDescription)
    }

    internal func handleSlotInterruptionFailure(
        _ current: RunRecord, reason: String, forceNewConversation: Bool, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        try Task.checkCancellation()
        let normalizedReason = FailureReasonSanitizer.sanitize(
            reason, stage: current.stage, runId: current.runId, slotId: current.slotId,
            conversationId: current.conversationId)
        guard let slotPath = current.folder, let slotId = current.slotId else {
            return try await failNonSlotRun(
                current, reason: normalizedReason, wallElapsed: wallElapsed, autoDrain: autoDrain)
        }
        if !(await driver.sessionExecutionCapability()).allowsUIAutomation {
            renewInactiveSlotLease(slotId: slotId, expectedLeaseId: current.leaseId)
            return current
        }
        return try await withClaimedHarvest(current) {
            try Task.checkCancellation()
            if let latest = ledger.getRun(current.runId), !Self.isSameActiveSlotGeneration(latest, as: current) {
                return latest
            }
            let maxAllowed = max(0, current.maxAutoResume)
            let exhaustedNote =
                "auto_resume_exhausted (\(current.autoResumeCount)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover."
            guard current.autoResumeCount < maxAllowed else {
                return try await failAndReleaseSlot(
                    current, reason: normalizedReason, snapshotTag: "final", note: exhaustedNote,
                    wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            let attempt = current.autoResumeCount + 1
            let snap = try? await workspace.snapshotPartial(
                slotPath: slotPath, runId: current.runId, tag: "attempt-\(attempt)")
            try Task.checkCancellation()
            workspace.renewSlotLease(
                slotId: slotId, restoreLeased: true, expectedLeaseId: current.leaseId, now: nowProvider())
            let beaconURL = URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent("STATUS.json")
            let backedUpBeacon = GDDPaths.readPrivateRegularFile(atPath: beaconURL.path)
            workspace.removeStaleBeacon(slotPath: slotPath)
            let newNonce = UUID().uuidString.lowercased()
            let cleanReason = Security.scrubSecrets(normalizedReason)
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
            var nonceSettled = false
            var resumedSub: SubmitResult?
            var didRetryRelay = false
            defer {
                if !nonceSettled {
                    workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                    if let backedUpBeacon, !Security.isSymlink(beaconURL.path) {
                        try? GDDPaths.atomicWritePrivate(backedUpBeacon, to: beaconURL)
                    }
                }
            }
            if !forceNewConversation && !current.conversationId.isEmpty {
                let samePrompt =
                    "上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let sameReq = SubmitRequest(
                    prompt: samePrompt, mode: .task, model: current.model, level: nil, folder: nil,
                    conversation: current.conversationRef)
                do {
                    resumedSub = try await uiActor.withSerialUI { try await driver.submit(sameReq) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    resumedSub = nil
                }
            }
            if resumedSub == nil {
                let relayPrompt =
                    "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(newNonce)`）。\n上次运行中途停止（原因：\(cleanReason)），槽位内已有进度与文件已保留，请先检查 `outputs/` 与 `workspace/` 中已有文件直接从断点继续，切勿重头重做，完成后务必更新含新 `run_nonce`（`\(newNonce)`）的 `STATUS.json`。"
                let relayReq = SubmitRequest(
                    prompt: relayPrompt, mode: .task, model: current.model, level: nil, folder: slotPath,
                    conversation: nil)
                var lastRelayError: Error?
                do {
                    resumedSub = try await submitBoundOrThrow(relayReq, slotId: slotId)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastRelayError = error
                    if Self.isRetryableRelaySubmitError(error) {
                        if relayRetryDelayNanoseconds > 0 {
                            try await Task.sleep(nanoseconds: relayRetryDelayNanoseconds)
                        }
                        try Task.checkCancellation()
                        didRetryRelay = true
                        do {
                            resumedSub = try await submitBoundOrThrow(relayReq, slotId: slotId)
                            lastRelayError = nil
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            lastRelayError = error
                        }
                    }
                }
                if resumedSub == nil, let relayError = lastRelayError {
                    workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                    nonceSettled = true
                    let doc = await driver.doctor(includeModels: false, includeFolders: false)
                    let docNotes =
                        doc.notes.isEmpty ? "none" : Security.scrubSecrets(doc.notes.joined(separator: " | "))
                    let safeSubmitErr = Security.scrubSecrets(
                        FailureReasonSanitizer.sanitize(
                            relayError.localizedDescription, stage: "auto_resume_relay_submit", runId: current.runId,
                            slotId: slotId, conversationId: current.conversationId))
                    let diag =
                        "slot=\(slotId), attempt=\(attempt)/\(maxAllowed), prev_conv=\(current.conversationId.isEmpty ? "none" : current.conversationId), force_new=\(forceNewConversation), retried=\(didRetryRelay), app_running=\(doc.appRunning), ax_trusted=\(doc.axTrusted), doctor_notes=\(docNotes)"
                    return try await failAndReleaseSlot(
                        current,
                        reason: "auto_resume_submit_failed: \(safeSubmitErr) (cause: \(cleanReason); diag: \(diag))",
                        snapshotTag: "final", fallbackSnapshot: snap,
                        note:
                            "auto_resume_relay_failed (\(attempt)/\(maxAllowed)); call continue(action: \"resume\", job_id: \"\(current.runId)\") to recover.",
                        wallElapsed: wallElapsed, autoDrain: autoDrain)
                }
            }
            guard let sub = resumedSub else {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                nonceSettled = true
                return try await failAndReleaseSlot(
                    current, reason: normalizedReason, snapshotTag: "final", note: exhaustedNote,
                    wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            let now = Date().timeIntervalSince1970
            if !sub.conversation.id.isEmpty && sub.conversation.id != current.conversationId {
                workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
            }
            let updated =
                try ledger.mutateRun(current.runId) {
                    $0.status = .running
                    $0.deliveryState = .running
                    $0.conversationId = sub.conversation.id
                    $0.runNonce = newNonce
                    $0.autoResumeCount = attempt
                    $0.ignoredDomDoneCount = 0
                    $0.consecutiveTransientCount = 0
                    $0.lastProgressAt = now
                    $0.errorReason = nil
                    $0.elapsedSeconds = wallElapsed
                    $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                    $0.note =
                        didRetryRelay
                        ? "auto_resume \(attempt)/\(maxAllowed) (relay_retried)"
                        : "auto_resume \(attempt)/\(maxAllowed)"
                } ?? current
            nonceSettled = true
            return updated
        }
    }

    internal func submitBoundOrThrow(_ req: SubmitRequest, slotId: String) async throws -> SubmitResult {
        let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
        workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
        return sub
    }

    internal static func slotOutputsContainAnyFile(slotPath: String) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(
            atPath: URL(fileURLWithPath: slotPath, isDirectory: true).appendingPathComponent(
                "outputs", isDirectory: true
            ).path)) ?? []).contains { !$0.hasPrefix(".") }
    }

    internal static func slotGitHasAnyChanges(slotPath: String, baseCommit: String?) async -> Bool {
        let slotURL = URL(fileURLWithPath: slotPath, isDirectory: true)
        let ws = slotURL.appendingPathComponent("workspace", isDirectory: true)
        guard WorkspaceEngine.isValidIsolatedGitWorktreeRoot(ws, expectedParent: slotURL) else { return false }
        if let base = baseCommit?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
            let headRes = try? await WorkspaceEngine.runGitAsync(cwd: ws, args: ["rev-parse", "HEAD"], timeout: 10),
            headRes.exitCode == 0
        {
            let head = headRes.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty && head != base { return true }
        }
        let statusRes = try? await WorkspaceEngine.runGitAsync(
            cwd: ws, args: ["status", "--porcelain=v1", "-unormal"], timeout: 10)
        return statusRes?.exitCode == 0
            && !(statusRes?.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    public static func containsMismatchedRunNonce(in text: String, expectedNonce: String) -> Bool {
        let cleanExpected = expectedNonce.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerText = text.lowercased()
        guard !cleanExpected.isEmpty, !lowerText.contains(cleanExpected) else { return false }
        let uuidPat = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
        let nsRange = NSRange(lowerText.startIndex..<lowerText.endIndex, in: lowerText)
        var extracted: Set<String> = []
        for pattern in ["run_nonce[`\"'\\s:=]+[`\"']?(\(uuidPat))", "\\\"run_nonce\\\"\\s*:\\s*\\\"(\(uuidPat))\\\""] {
            for match in (try? NSRegularExpression(pattern: pattern))?.matches(in: lowerText, range: nsRange) ?? []
            where match.numberOfRanges >= 2 {
                if let r = Range(match.range(at: 1), in: lowerText) { extracted.insert(String(lowerText[r])) }
            }
        }
        return !extracted.isEmpty && !extracted.contains(cleanExpected)
    }

    /// Atomically harvests a completed slot, snapshots the stage, runs closed-set verification, and commits `.done`.
    ///
    /// Security invariant (fail-closed): for `.slotGit` runs requiring host build/test verification
    /// (`.auto`, `.build`, `.test`), the isolated `snapshotDir/workspace` MUST pass real-directory integrity checks
    /// and `git reset --hard && git clean -fdx` before `VerifyGate.run` executes; snapshot or sanitization failure
    /// fails closed (`nonReworkable: true`) and never falls back to `VerifyProfile.auto`'s permissive HTML check.
    internal func finalizeSlotRun(
        _ current: RunRecord, beaconMarkdown: String?, verifyProfile: VerifyProfile, wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        if let latest = ledger.getRun(current.runId), !Self.isSameActiveSlotGeneration(latest, as: current) {
            return latest
        }
        guard current.folder != nil, current.slotId != nil else {
            return try await uiActor.runNonCancellableAtomicWrite {
                try ledger.mutateRun(current.runId) {
                    guard Self.isSameActiveSlotGeneration($0, as: current) else { return }
                    $0.status = .done
                    $0.deliveryState = .pendingDelivery
                    $0.markdown = beaconMarkdown
                    $0.elapsedSeconds = wallElapsed
                } ?? current
            }
        }
        return try await withClaimedHarvest(current) {
            try await uiActor.runNonCancellableAtomicWrite {
                try await finalizeSlotRunClaimed(
                    current, beaconMarkdown: beaconMarkdown, verifyProfile: verifyProfile,
                    wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
        }
    }

    internal func finalizeSlotRunClaimed(
        _ current: RunRecord, beaconMarkdown: String?, verifyProfile: VerifyProfile, wallElapsed: Double,
        autoDrain: Bool = true
    ) async throws -> RunRecord {
        if let latest = ledger.getRun(current.runId), !Self.isSameActiveSlotGeneration(latest, as: current) {
            return latest
        }
        guard let slotPath = current.folder, let slotId = current.slotId else { return current }
        let previousStage = current.stage
        let storedVerify =
            current.requestedVerifyProfile.flatMap(VerifyProfile.init(rawValue:))
            ?? current.verifyJSON?.data(using: .utf8).flatMap {
                (try? JSONDecoder().decode(JSONValue.self, from: $0))?["requested"]?.stringValue
            }.flatMap(VerifyProfile.init(rawValue:))
        let effVerify: VerifyProfile =
            verifyProfile != .none
            ? verifyProfile
            : (storedVerify ?? ((current.reviewGate && current.strategy == .slotGit) ? .auto : .none))
        var cachedHarvest: HarvestReport? = nil
        let primaryMd: String
        let snapshotDir: String?
        let verifyOut: VerifyOutcome
        let harvestStr: String
        let verifyStr: String
        if Self.isDeferredVerifyReworkPending(current),
            let deferredVerify = VerifyOutcome.fromJSONString(current.verifyJSON),
            !deferredVerify.passed && !deferredVerify.nonReworkable && current.reworkCount < current.maxRework
        {
            if !(await driver.sessionExecutionCapability()).allowsUIAutomation {
                renewInactiveSlotLease(slotId: slotId, expectedLeaseId: current.leaseId, restoreLeased: true)
                return Self.withElapsed(current, wallElapsed)
            }
            primaryMd = current.markdown ?? beaconMarkdown ?? "Completed in \(slotId)."
            snapshotDir = nil
            verifyOut = deferredVerify
            harvestStr = current.harvestJSON ?? "{}"
            verifyStr = current.verifyJSON ?? deferredVerify.toJSON().prettyPrintedJSONString()
        } else {
            let slotBaseCommit =
                workspace.slotStatus()
                .first(where: { $0.slotId == slotId && $0.leaseId == current.leaseId })?.baseCommit
                ?? current.baseCommit
            let harvested: HarvestReport
            do {
                harvested = try await workspace.harvest(
                    slotPath: slotPath, slotId: slotId, mode: Self.slotMode(for: current.strategy),
                    sourceRepo: current.sourceRepo, baseCommit: slotBaseCommit, branch: current.branch,
                    runId: current.runId, expectedNonce: current.runNonce, expectedLeaseId: current.leaseId)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return try await failAndReleaseSlot(
                    current, reason: "harvest_failed: \(Security.scrubSecrets(error.localizedDescription))",
                    snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain)
            }
            if let latest = ledger.getRun(current.runId), !Self.isSameActiveSlotGeneration(latest, as: current) {
                return latest
            }
            cachedHarvest = harvested
            primaryMd =
                harvested.primaryMarkdown ?? beaconMarkdown ?? harvested.beacon?.summary
                ?? "Completed in \(slotId)."
            snapshotDir = try? await workspace.snapshotStage(
                slotPath: slotPath, runId: current.runId, stage: previousStage)
            let verifyDir =
                snapshotDir.map { current.strategy == .slotGit ? "\($0)/workspace" : $0 } ?? current.workDir
            if current.strategy == .slotGit && effVerify != .none && effVerify != .htmlCheck {
                let sanitized: Bool =
                    if let snap = snapshotDir, let vd = verifyDir {
                        await workspace.sanitizeIsolatedGitWorktree(at: vd, expectedParent: snap)
                    } else { false }
                if sanitized {
                    verifyOut = await VerifyGate.run(
                        profile: effVerify, workDir: verifyDir, outputFile: current.outputFile,
                        inlineMarkdown: primaryMd, changedFiles: harvested.changedFiles,
                        allowHostBuildExecution: true)
                } else {
                    verifyOut = VerifyOutcome(
                        profile: effVerify.rawValue, passed: false,
                        summary:
                            "Security redline: failed to snapshot or sanitize "
                            + "isolated git worktree before host verification.",
                        command: nil, exitCode: nil, outputTail: nil,
                        issues: ["Failed to snapshot or sanitize isolated git worktree."], nonReworkable: true,
                        durationSec: 0)
                }
            } else {
                verifyOut = await VerifyGate.run(
                    profile: effVerify, workDir: verifyDir, outputFile: current.outputFile,
                    inlineMarkdown: primaryMd, changedFiles: harvested.changedFiles,
                    allowHostBuildExecution: false)
            }
            if let latest = ledger.getRun(current.runId), !Self.isSameActiveSlotGeneration(latest, as: current) {
                return latest
            }
            harvestStr = harvested.toJSON().prettyPrintedJSONString()
            verifyStr = verifyOut.toJSON().prettyPrintedJSONString()
        }
        if !verifyOut.passed && !verifyOut.nonReworkable && current.reworkCount < current.maxRework {
            if !(await driver.sessionExecutionCapability()).allowsUIAutomation {
                renewInactiveSlotLease(slotId: slotId, expectedLeaseId: current.leaseId, restoreLeased: true)
                return try ledger.mutateRun(current.runId) {
                    guard Self.isSameActiveSlotGeneration($0, as: current) else { return }
                    $0.stage = previousStage
                    $0.markdown = primaryMd
                    $0.harvestJSON = harvestStr
                    $0.verifyJSON = verifyStr
                    $0.requestedVerifyProfile = effVerify.rawValue
                    $0.elapsedSeconds = wallElapsed
                    $0.note = Self.deferredVerifyReworkNote(for: current.runNonce)
                } ?? current
            }
            let nextRound = current.reworkCount + 1
            let newNonce = UUID().uuidString.lowercased()
            let beaconURL = URL(fileURLWithPath: slotPath, isDirectory: true)
                .appendingPathComponent("STATUS.json")
            let backedUpBeacon: Data? =
                !Security.isSymlink(beaconURL.path)
                ? GDDPaths.readPrivateRegularFile(atPath: beaconURL.path) : nil
            workspace.removeStaleBeacon(slotPath: slotPath)
            workspace.updateBriefNonce(slotPath: slotPath, oldNonce: current.runNonce, newNonce: newNonce)
            let issuesJoined = verifyOut.issues.joined(separator: "; ")
            let reworkMsg =
                "宿主机本地质检未通过（第 \(nextRound) 轮定向修复，仅修以下报错，不要扩大范围）：\n"
                + "- 校验项：\(verifyOut.profile)\n- 摘要：\(verifyOut.summary)\n"
                + "- 问题列表：\(issuesJoined)\n"
                + "- 输出尾部：\n\(verifyOut.outputTail ?? "(none)")\n\n"
                + "修完后请重新落盘产物，并写入包含新令牌 `run_nonce`: `\(newNonce)` 的 `STATUS.json`。"
            let req = SubmitRequest(
                prompt: reworkMsg, mode: .task, model: current.model, level: nil, folder: slotPath,
                conversation: current.conversationRef)
            do {
                let sub = try await uiActor.withSerialUI { try await driver.submit(req) }
                if !sub.conversation.id.isEmpty && sub.conversation.id != current.conversationId {
                    workspace.bindConversation(slotId: slotId, convId: sub.conversation.id)
                }
                let reworkNow = nowProvider()
                workspace.renewSlotLease(
                    slotId: slotId, restoreLeased: true, expectedLeaseId: current.leaseId, now: reworkNow)
                return try ledger.mutateRun(current.runId) {
                    guard Self.isSameActiveSlotGeneration($0, as: current) else { return }
                    $0.stage = previousStage
                    $0.status = .running
                    $0.deliveryState = .running
                    $0.reworkCount = nextRound
                    $0.runNonce = newNonce
                    $0.conversationId = sub.conversation.id
                    $0.savedTo = nil
                    $0.ignoredDomDoneCount = 0
                    $0.consecutiveTransientCount = 0
                    $0.requestedVerifyProfile = effVerify.rawValue
                    $0.verifyJSON = verifyStr
                    $0.note = "auto_rework_verify round \(nextRound)/\(current.maxRework)"
                    $0.elapsedSeconds = wallElapsed
                    $0.lastProgressAt = reworkNow
                } ?? current
            } catch is CancellationError {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                if let backedUpBeacon, !Security.isSymlink(beaconURL.path) {
                    try? GDDPaths.atomicWritePrivate(backedUpBeacon, to: beaconURL)
                }
                throw CancellationError()
            } catch {
                workspace.updateBriefNonce(slotPath: slotPath, oldNonce: newNonce, newNonce: current.runNonce)
                return try await failAndReleaseSlot(
                    current,
                    reason:
                        "verify_rework_submit_failed: \(error.localizedDescription) (verify: \(verifyOut.summary))",
                    snapshotTag: "rework-failed", fallbackSnapshot: snapshotDir, note: nil,
                    wallElapsed: wallElapsed, autoDrain: autoDrain
                ) {
                    $0.markdown = primaryMd
                    $0.harvestJSON = harvestStr
                    $0.verifyJSON = verifyStr
                }
            }
        }
        guard let harvest = cachedHarvest else { return current }
        if effVerify != .none && !verifyOut.passed {
            return try await failAndReleaseSlot(
                current, reason: "VerifyGate (\(verifyOut.profile)) failed: \(verifyOut.summary)",
                snapshotTag: "final", note: nil, wallElapsed: wallElapsed, autoDrain: autoDrain
            ) {
                $0.markdown = primaryMd
                $0.harvestJSON = harvestStr
                $0.verifyJSON = verifyStr
                $0.approvalPrompt = nil
                $0.approvalButtons = []
            }
        }
        let matchedBinaryPath: String? = current.outputFile.flatMap { outPath in
            guard let matched = Self.resolveExplicitSlotOutputPath(targetPath: outPath, harvest: harvest),
                WorkspaceEngine.isBinaryFile(atPath: matched)
            else { return nil }
            return matched
        }
        let (savedTo, writeErr): (String?, String?)
        if let outPath = current.outputFile, let binSrc = matchedBinaryPath {
            (savedTo, writeErr) = Self.copyExplicitBinaryOutputSafely(
                from: binSrc, to: outPath, existingSavedTo: current.savedTo)
        } else if let outPath = current.outputFile, WorkspaceEngine.isKnownBinaryExtension(outPath) {
            (savedTo, writeErr) = (
                current.savedTo,
                "output_file_binary_missing: expected binary artifact for '\(outPath)' "
                    + "was not produced in slot outputs."
            )
        } else {
            let explicitBody =
                current.outputFile.map {
                    Self.resolveExplicitSlotOutputContent(
                        targetPath: $0, harvest: harvest, fallbackMarkdown: primaryMd)
                } ?? primaryMd
            (savedTo, writeErr) = Self.writeExplicitOutputSafely(
                to: current.outputFile, existingSavedTo: current.savedTo, content: explicitBody)
        }
        var didCommitDone = false
        var committed =
            try ledger.mutateRun(current.runId) {
                guard Self.isSameActiveSlotGeneration($0, as: current) else { return }
                didCommitDone = true
                $0.stage = previousStage
                $0.status = .done
                $0.deliveryState = .pendingDelivery
                $0.markdown = primaryMd
                $0.savedTo = savedTo
                $0.harvestJSON = harvestStr
                $0.verifyJSON = verifyStr
                $0.elapsedSeconds = wallElapsed
                $0.consecutiveTransientCount = 0
                $0.lastProgressAt = Date().timeIntervalSince1970
                $0.approvalPrompt = nil
                $0.approvalButtons = []
                if let writeErr {
                    $0.errorReason = writeErr
                    $0.note = Self.joinNotes($0.note, writeErr)
                }
            } ?? current
        guard didCommitDone else { return committed }
        releaseOwnedSlotLease(for: current, slotId: slotId)
        await releaseApprovalHoldIfCleared(wasNeedsApproval: current.status == .needsApproval)
        await autoDrainIfAllowed(autoDrain)
        if current.reviewGate && previousStage == "build" && verifyOut.passed {
            let reviewModel = ledger.isTierCoolingDown("neon") ? "carbon" : "neon"
            let patchText =
                harvest.patchPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }.map {
                    Self.formatUTF8SafeReviewPatch(
                        $0, changedFiles: harvest.changedFiles, maxBytes: 40_000)
                } ?? ""
            let diffBody =
                patchText.isEmpty ? Security.scrubSecrets(String(primaryMd.prefix(24_000))) : patchText
            let reviewPrompt =
                "【独立无偏见盲审】请仅依据以下真实代码差异与宿主机测试日志，排查阻断级缺陷（崩溃、并发竞态、安全越界、核心需求遗漏）。\n"
                + "请严格在结尾输出 JSON 块：`{\"verdict\":\"pass|blocker\",\"blocking_issues\":[...]}`"
                + "（仅命名或风格建议勿列入 blocking_issues）。\n\n"
                + "### 宿主机验证结果\n\(verifyOut.summary)\n\n"
                + "### 代码变更补丁\n```diff\n\(diffBody)\n```"
            let reviewTitle = "Independent Blind Review (\(current.runId))"
            func reviewSummary(_ revId: String, _ st: String) -> String {
                JSONValue.object([
                    "review_run_id": .string(revId), "review_model": .string(reviewModel),
                    "status": .string(st),
                    "next_action": .string(
                        "Call continue(wait, job_id: \"\(revId)\") or "
                            + "gdd wait --job-id \(revId) to collect blind review verdict."),
                ]).prettyPrintedJSONString()
            }
            let reviewSummaryJSON: String
            do {
                if !(await driver.sessionExecutionCapability()).allowsUIAutomation {
                    let specJSON = try Self.encodeSpec(
                        QueuedTaskSpec(
                            prompt: Security.scrubSecrets(reviewPrompt), slotMode: "none",
                            roleLabel: reviewTitle, model: reviewModel, mode: .ask, strategy: .ask,
                            note: "queued_blind_review_waiting_for_session_active", level: "high"))
                    let revRec = try upsertAndReturn(
                        RunRecord(
                            conversationId: "", sessionId: current.sessionId, title: reviewTitle,
                            mode: .ask, strategy: .ask, model: reviewModel, level: "high",
                            status: .queued, deliveryState: .running, stage: "blind_review",
                            detach: true, note: "queued_blind_review_waiting_for_session_active",
                            queuedSpecJSON: specJSON, ownerClientKind: current.ownerClientKind,
                            ownerClientPID: current.ownerClientPID))
                    notifyQueueEnqueued()
                    reviewSummaryJSON = reviewSummary(revRec.runId, "queued")
                } else {
                    let sub = try await uiActor.withSerialUI {
                        try await driver.submit(
                            SubmitRequest(prompt: reviewPrompt, mode: .ask, model: reviewModel, level: "high"))
                    }
                    let revRec = try upsertAndReturn(
                        RunRecord(
                            conversationId: sub.conversation.id, sessionId: current.sessionId,
                            title: reviewTitle, mode: .ask, strategy: .ask,
                            model: sub.appliedModel, level: sub.appliedLevel,
                            status: .running, deliveryState: .running, stage: "blind_review",
                            detach: true, ownerClientKind: current.ownerClientKind,
                            ownerClientPID: current.ownerClientPID))
                    reviewSummaryJSON = reviewSummary(revRec.runId, "dispatched")
                }
            } catch {
                reviewSummaryJSON = JSONValue.object([
                    "review_model": .string(reviewModel), "status": .string("dispatch_failed"),
                    "error": .string(Security.scrubSecrets(error.localizedDescription)),
                ]).prettyPrintedJSONString()
            }
            if let updated = try? ledger.mutateRun(current.runId, { $0.reviewJSON = reviewSummaryJSON }) {
                committed = updated
            }
        }
        return committed
    }

    public func resumeRun(
        runId: String, prompt: String? = nil, outputFile: String? = nil, waitSeconds: Int = 100, noWait: Bool = false
    ) async throws -> RunRecord {
        let validatedOut = try Self.validateOptionalOutputFile(outputFile)
        let valid = try Security.validateJobId(runId)
        guard await uiActor.tryClaimHarvest(valid) else {
            throw SecurityError.invalidPath("Job '\(valid)' is currently busy in harvest or resume; retry shortly.")
        }
        let targetRun: RunRecord
        do {
            defer { uiActor.releaseHarvestSync(valid) }
            guard let existing = ledger.getRun(valid) else {
                throw SecurityError.invalidPath("Job '\(valid)' not found.")
            }
            guard existing.strategy.usesSlot else {
                throw SecurityError.invalidPath(
                    "Action 'resume' applies to isolated slot runs; use action='reply' for Ask conversations.")
            }
            guard existing.status == .failed || existing.status == .cancelled else {
                throw SecurityError.invalidPath(
                    "Job '\(valid)' currently has status '\(existing.status.rawValue)'; "
                        + "only failed or cancelled slot runs can be resumed.")
            }
            guard let snapPath = existing.partialSnapshotPath, FileManager.default.fileExists(atPath: snapPath) else {
                throw SecurityError.invalidPath(
                    "Job '\(valid)' has no saved partial_snapshot_path on disk to resume from.")
            }
            let slotMode = Self.slotMode(for: existing.strategy)
            let extraInstruction = prompt.map {
                Security.scrubSecrets($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let canAutomateUI = (await driver.sessionExecutionCapability()).allowsUIAutomation
            let authFolders = canAutomateUI ? await currentAuthorizedFolders() : []
            refreshGraceProtectedLeases(now: nowProvider())
            let newNonce = UUID().uuidString.lowercased()
            let acquired: AcquiredWorkspace? =
                canAutomateUI
                ? try await tryAcquireIfIdle(
                    sessionId: existing.sessionId, authorizedFolders: authFolders,
                    { pref in
                        try await workspace.acquireSlotFromPartialSnapshot(
                            snapshotPath: snapPath, mode: slotMode, runId: existing.runId,
                            oldNonce: existing.runNonce, newNonce: newNonce,
                            fallbackBrief: extraInstruction ?? "Continue interrupted task from restored files.",
                            sourceRepo: existing.sourceRepo, baseCommit: existing.baseCommit,
                            branch: existing.branch, preferredSlot: pref, authorizedFolders: authFolders)
                    })
                : nil
            if let acq = acquired {
                let req = SubmitRequest(
                    prompt: Self.buildPartialRestoreIgnitionPrompt(nonce: newNonce, extraPrompt: extraInstruction),
                    mode: .task, model: existing.model, level: nil, folder: acq.slotPath)
                await parkStageUnlessApprovalPending()
                targetRun = try await driver.withBatchFocusScope {
                    try await submitBoundSlotRequest(req, workspace: acq) { sub in
                        let now = Date().timeIntervalSince1970
                        return try ledger.mutateRun(existing.runId) { rec in
                            Self.activateSlotRun(
                                &rec, acq: acq, sub: sub, nonce: newNonce, startedAt: now,
                                note: "manual_resume restored into \(acq.slotId)")
                            rec.autoResumeCount = 0
                            rec.reworkCount = 0
                            rec.savedTo = nil
                            if let validatedOut { rec.outputFile = validatedOut }
                        } ?? existing
                    }
                }
            } else {
                let spec = QueuedTaskSpec(
                    prompt: extraInstruction ?? "", files: [], repoDir: existing.sourceRepo,
                    sourceRepo: existing.sourceRepo, diff: nil, slotMode: slotMode,
                    verifyProfile: existing.requestedVerifyProfile ?? "none",
                    reviewGate: existing.reviewGate, roleLabel: existing.roleLabel, attachDiff: false,
                    model: existing.model, mode: .task, strategy: existing.strategy,
                    outputFile: validatedOut ?? existing.outputFile,
                    note: "manual_resume_from_snapshot", restoreSnapshotPath: snapPath)
                let specJSON = try Self.encodeSpec(spec)
                let now = Date().timeIntervalSince1970
                targetRun =
                    try ledger.mutateRun(existing.runId) { rec in
                        rec.status = .queued
                        rec.deliveryState = .running
                        rec.slotId = nil
                        rec.leaseId = nil
                        rec.folder = nil
                        rec.workDir = nil
                        rec.autoResumeCount = 0
                        rec.reworkCount = 0
                        rec.ignoredDomDoneCount = 0
                        rec.consecutiveTransientCount = 0
                        rec.errorReason = nil
                        rec.queuedSpecJSON = specJSON
                        rec.createdAt = now
                        rec.lastProgressAt = now
                        rec.elapsedSeconds = 0
                        rec.note =
                            canAutomateUI
                            ? "manual_resume_queued (waiting for idle slot)"
                            : "manual_resume_queued (waiting for active UI session)"
                        rec.savedTo = nil
                        rec.sidebarCleanedAt = nil
                        rec.sidebarCleanupState = nil
                        if let validatedOut { rec.outputFile = validatedOut }
                    } ?? existing
                notifyQueueEnqueued()
            }
        }
        return try await finishOrAwait(targetRun, noWait: noWait, waitSeconds: waitSeconds)
    }

    public func cancelRun(_ runId: String) throws -> RunRecord {
        try cancelRunCore(runId, quarantineOnUnstoppedSlot: false, now: nowProvider())
    }

    private func cancelRunCore(
        _ runId: String, quarantineOnUnstoppedSlot: Bool, now: Double
    ) throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        guard let initial = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if initial.status.isTerminal { return initial }
        guard uiActor.tryClaimHarvestSync(valid) else { return ledger.getRun(valid) ?? initial }
        defer { uiActor.releaseHarvestSync(valid) }
        guard let existing = ledger.getRun(valid) else { throw SecurityError.invalidPath("Run '\(valid)' not found.") }
        if existing.status.isTerminal { return existing }
        var snap = existing.partialSnapshotPath
        var releaseKeys: [String] = []
        var quarantineTargets: [(slotId: String, leaseId: String?, convId: String?)] = []
        if existing.strategy.usesSlot {
            let ownedSlots = ledger.loadAllSlots().filter {
                $0.status != "idle" && Self.slotOwnsRun($0, existing)
            }
            for slot in ownedSlots {
                if existing.slotId != "claiming" {
                    let slotPath = existing.folder ?? slot.path
                    let wsPath = URL(fileURLWithPath: slotPath, isDirectory: true)
                        .appendingPathComponent("workspace", isDirectory: true).path
                    if FileManager.default.fileExists(atPath: wsPath)
                        || Self.slotOutputsContainAnyFile(slotPath: slotPath)
                    {
                        snap =
                            (try? workspace.snapshotPartialSync(
                                slotPath: slotPath, runId: existing.runId, tag: "cancelled")) ?? snap
                    }
                }
                releaseKeys.append(slot.leaseId ?? existing.leaseId ?? slot.slotId)
                let resolvedConv = !existing.conversationId.isEmpty ? existing.conversationId : slot.convId
                quarantineTargets.append((slot.slotId, slot.leaseId, resolvedConv))
            }
            if releaseKeys.isEmpty, let lid = existing.leaseId {
                releaseKeys.append(lid)
                if let sid = existing.slotId, sid != "claiming" {
                    let resolvedConv = existing.conversationId.isEmpty ? nil : existing.conversationId
                    quarantineTargets.append((sid, lid, resolvedConv))
                }
            }
        }
        let shouldQuarantine =
            quarantineOnUnstoppedSlot
            && existing.strategy.usesSlot
            && (existing.status == .running || existing.status == .needsApproval)
            && existing.slotId != "claiming"
        let cancelled =
            try ledger.mutateRun(valid) {
                guard !$0.status.isTerminal else { return }
                $0.status = .cancelled
                $0.slotId = nil
                $0.leaseId = nil
                $0.partialSnapshotPath = snap ?? $0.partialSnapshotPath
                $0.errorReason = "Cancelled by user."
                $0.queuedSpecJSON = nil
                $0.approvalPrompt = nil
                $0.approvalButtons = []
            } ?? existing
        if cancelled.status == .cancelled {
            if shouldQuarantine && !quarantineTargets.isEmpty {
                for target in quarantineTargets {
                    _ = workspace.quarantineSlot(
                        target.slotId,
                        expectedLeaseId: target.leaseId,
                        runId: existing.runId,
                        convId: target.convId,
                        now: now,
                        ttlSec: WorkspaceEngine.quarantineRetrySeconds
                    )
                }
            } else {
                for key in releaseKeys { _ = try? workspace.releaseSlot(key, force: true) }
            }
        }
        return cancelled
    }

    public func cancelRunAndDrain(_ runId: String) async throws -> RunRecord {
        let valid = try Security.validateJobId(runId)
        for _ in 0..<40 where await uiActor.isHarvestInFlight(valid) { await sleepNs(10_000_000) }
        guard let pre = ledger.getRun(valid) else {
            throw SecurityError.invalidPath("Run '\(valid)' not found.")
        }
        if pre.status.isTerminal { return pre }
        var stopped = true
        if pre.strategy.usesSlot && (pre.status == .running || pre.status == .needsApproval)
            && pre.slotId != "claiming"
        {
            stopped =
                (try? await uiActor.withSerialUI {
                    guard let live = self.ledger.getRun(valid), !live.status.isTerminal,
                        live.strategy.usesSlot,
                        live.status == .running || live.status == .needsApproval
                    else { return true }
                    let convId = await self.resolvePendingSlotConversationLocked(live, slotId: live.slotId)
                    return await self.driver.stopTurn(convId)
                }) ?? false
        }
        let wasNeedsApproval = (ledger.getRun(valid)?.status == .needsApproval)
        let cancelled = try cancelRunCore(valid, quarantineOnUnstoppedSlot: !stopped, now: nowProvider())
        if cancelled.status == .cancelled {
            await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
            await autoDrainIfAllowed()
        }
        return cancelled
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
                let seqLen: Int =
                    if lead < 0x80 {
                        1
                    } else if (lead & 0xE0) == 0xC0 {
                        2
                    } else if (lead & 0xF0) == 0xE0 {
                        3
                    } else if (lead & 0xF8) == 0xF0 {
                        4
                    } else {
                        1
                    }
                if probe + seqLen > cut {
                    cut = probe
                }
            }
            guard cut > 0 else { return Data() }
            return Data(bytes: base, count: cut)
        }
    }

    public static func formatUTF8SafeReviewPatch(
        _ patchData: Data,
        changedFiles: [String],
        maxBytes: Int = 40_000
    ) -> String {
        guard !patchData.isEmpty, maxBytes > 0 else { return "" }
        let originalBytes = patchData.count
        guard originalBytes > maxBytes else {
            return Security.scrubSecrets(String(decoding: patchData, as: UTF8.self))
        }
        let safeSlice = utf8BoundarySafePrefix(of: patchData, maxBytes: maxBytes)
        let shownBytes = safeSlice.count
        let filesList = changedFiles.isEmpty ? "(none)" : changedFiles.joined(separator: ", ")
        let banner =
            "[TRUNCATED: original \(originalBytes) bytes, showing first \(shownBytes) UTF-8-safe bytes]\n"
            + "Changed files (\(changedFiles.count)): \(filesList)\n"
        let decodedBody = String(decoding: safeSlice, as: UTF8.self)
        return Security.scrubSecrets(banner + decodedBody)
    }

    internal static func buildSlotIgnitionPrompt(nonce: String) -> String {
        "请读取当前关联文件夹根目录的 `BRIEF.md`，严格按其中要求在隔离目录内完成任务（运行校验令牌 `run_nonce`: `\(nonce)`）。\n长任务请按阶段及时将已完成进展写入 `outputs/` 或 `workspace/`（20 分钟内完成阶段落盘）；所有交付产物请写入 `outputs/`（代码改动直接提交/写入 `workspace/`），最后一步务必原子写入包含相同 `run_nonce` 的 `STATUS.json`。"
    }

    internal static func buildPartialRestoreIgnitionPrompt(nonce: String, extraPrompt: String?) -> String {
        let extra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return
            "请读取当前关联文件夹根目录的 `BRIEF.md`（最新运行校验令牌 `run_nonce`: `\(nonce)`）。\n注意：当前槽位已从上次中断保存的半成品快照完整恢复，请先检查 `outputs/` 与 `workspace/` 中已有进度直接从断点接力完成，切勿重头重做！\(extra.isEmpty ? "" : "\n补充续跑要求：\(extra)")\n完成后最后一步务必在槽位根目录原子写入包含最新 `run_nonce`（`\(nonce)`）的 `STATUS.json`。"
    }
}
