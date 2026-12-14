import Darwin
import Foundation
import os

extension ExecutionPipeline {
    /// Event-driven batch waiter backed by `kqueue` (`waitForAnyBeaconEvent`) with anti-busy-spin backoff.
    ///
    /// Invariant: snapshots `hadTerminalBefore` BEFORE entering `waitForAnyBeaconEvent`; skips backoff ONLY
    /// when a terminal/approval beacon freshly appeared during this watch (`!hadTerminalBefore && hasTerminalBeacon()`),
    /// preventing 100% CPU spin when a pre-existing beacon is gated by `harvestLock`, pending approvals, or draining.
    public func awaitRuns(
        runIds: [String], waitMode: String = "all", waitSeconds: Int = 100, verifyProfile: VerifyProfile = .none
    ) async throws -> BatchWaitResult {
        let clampedBudget = deadlineOverrideSeconds ?? TimeInterval(min(1800, max(15, waitSeconds)))
        let waitStartedAt = Date()
        let deadline = waitStartedAt.addingTimeInterval(clampedBudget)
        let stopOnAny = waitMode.lowercased() == "any"
        var lastHeartbeatAt = waitStartedAt
        var states: [String: RunRecord] = [:]
        var lastImagePollAt: [String: Date] = [:]
        var polls = 0
        for id in runIds {
            guard let rec = ledger.getRun(id) else {
                throw SecurityError.invalidPath("Run/Job '\(id)' not found in ledger.")
            }
            states[id] = rec
        }
        let baseSec = max(0.01, Double(pollIntervalNanoseconds) / 1_000_000_000.0)
        let sidebarFallbackInterval: TimeInterval = pollIntervalNanoseconds < 100_000_000 ? 0.05 : 8.0
        while true {
            try Task.checkCancellation()
            await autoDrainIfAllowed()
            try Task.checkCancellation()
            let hasMultiSidebarAskRunning = runIds.count > 1 && runIds.contains {
                guard let r = states[$0] else { return false }
                return (r.strategy == .ask || r.strategy == .askImage) && !r.status.isTerminal && r.status != .queued
            }
            let sidebarSnap: SidebarReadySnapshot = hasMultiSidebarAskRunning
                ? ((try? await uiActor.withSerialUI {
                    await driver.readSidebarReadySnapshot()
                }) ?? SidebarReadySnapshot())
                : SidebarReadySnapshot()
            try Task.checkCancellation()
            var anyTerminalOrApproval = false
            var allSettled = true
            var didProgress = false
            var liveSelectedId = sidebarSnap.selectedId
            for (idx, id) in runIds.enumerated() {
                let prevStatus = states[id]?.status
                let prevNonce = states[id]?.runNonce
                if let latest = ledger.getRun(id) { states[id] = latest }
                guard let current = states[id] else { continue }
                if current.status.isTerminal {
                    anyTerminalOrApproval = true
                } else if current.status == .queued {
                    allSettled = false
                } else {
                    let shouldPollNow: Bool
                    let shouldCheckAX: Bool
                    if current.strategy.usesSlot {
                        // Slot runs ALWAYS check lock-free STATUS.json on every wakeup; AX fallback runs every 6th poll.
                        shouldPollNow = true
                        shouldCheckAX = polls > 0 && (polls + idx) % 6 == 0
                    } else if hasMultiSidebarAskRunning
                        && (current.strategy == .ask || current.strategy == .askImage)
                        && !current.conversationId.isEmpty && !current.conversationId.hasPrefix("pending-")
                    {
                        let isReady = sidebarSnap.readyIds.contains(current.conversationId)
                            || liveSelectedId == current.conversationId
                        let sinceLast = Date().timeIntervalSince(lastImagePollAt[id] ?? waitStartedAt)
                        shouldCheckAX = isReady || sinceLast >= sidebarFallbackInterval
                        shouldPollNow = shouldCheckAX
                        if shouldCheckAX { lastImagePollAt[id] = Date() }
                    } else {
                        shouldPollNow = true
                        shouldCheckAX = true
                    }
                    if shouldPollNow {
                        let updated = try await pollSingleRunOnce(
                            current, verifyProfile: verifyProfile, checkAXNow: shouldCheckAX)
                        states[id] = updated
                        if !current.strategy.usesSlot, !updated.conversationId.isEmpty,
                            !updated.conversationId.hasPrefix("pending-")
                        {
                            liveSelectedId = updated.conversationId
                        }
                        if updated.status.isTerminal || updated.status == .needsApproval {
                            anyTerminalOrApproval = true
                        } else {
                            allSettled = false
                        }
                    } else {
                        allSettled = false
                    }
                }
                if states[id]?.status != prevStatus || states[id]?.runNonce != prevNonce { didProgress = true }
            }
            if allSettled || (stopOnAny && anyTerminalOrApproval) || Date() >= deadline { break }
            if let hbInterval = progressHeartbeatSeconds, hbInterval > 0,
                Date().timeIntervalSince(lastHeartbeatAt) >= hbInterval
            {
                lastHeartbeatAt = Date()
                let snapRuns = runIds.compactMap { states[$0] }
                let activeParts = snapRuns.filter { !$0.status.isTerminal }.map {
                    "\($0.runId)(\($0.status.rawValue)\($0.slotId.map { ":\($0)" } ?? ""))"
                }.joined(separator: ", ")
                StderrLog.write(
                    "[gdd wait] \(Int(lastHeartbeatAt.timeIntervalSince(waitStartedAt)))s elapsed: \(snapRuns.filter(\.status.isTerminal).count)/\(runIds.count) terminal; pending: \(activeParts)"
                )
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)
            var slotTargets: [(slotPath: String, expectedNonce: String)] = runIds.compactMap { states[$0] }.compactMap {
                ($0.status == .running && $0.strategy.usesSlot && $0.folder != nil) ? ($0.folder!, $0.runNonce) : nil
            }
            if slotTargets.isEmpty && runIds.contains(where: { states[$0]?.status == .queued }) {
                slotTargets = ledger.listRuns(limit: 12, activeOnly: true).compactMap {
                    ($0.status == .running && $0.strategy.usesSlot && $0.folder != nil)
                        ? ($0.folder!, $0.runNonce) : nil
                }
            }
            if !slotTargets.isEmpty {
                let hasTerminalBeacon: () -> Bool = {
                    slotTargets.contains(where: {
                        workspace.readValidBeacon(slotPath: $0.slotPath, expectedNonce: $0.expectedNonce)?.status.map {
                            ["done", "failed", "needs_approval", "blocked"].contains($0.lowercased())
                        } == true
                    })
                }
                let hadTerminalBefore = hasTerminalBeacon()
                let watchStarted = Date()
                await workspace.waitForAnyBeaconEvent(
                    slots: slotTargets, maxWait: min(remaining, min(5.0, baseSec * Double(min(12, polls)))))
                if !didProgress && !(!hadTerminalBefore && hasTerminalBeacon())
                    && Date().timeIntervalSince(watchStarted) < 0.01 && !Task.isCancelled
                {
                    let backoff = min(max(0.0, deadline.timeIntervalSinceNow), baseSec)
                    if backoff > 0 { try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000)) }
                }
            } else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: {
                $0.status == .running && !$0.conversationId.isEmpty
            }) {
                await driver.waitForTurnSignal(
                    runningAsk.conversationRef, maxWait: min(remaining, min(2.0, baseSec * Double(min(3, polls)))))
            } else {
                try? await Task.sleep(
                    nanoseconds: UInt64(min(remaining, min(1.0, baseSec * Double(min(3, polls)))) * 1_000_000_000))
            }
        }
        try Task.checkCancellation()
        let ordered: [RunRecord] = runIds.compactMap { id in
            guard var rec = ledger.getRun(id) ?? states[id] else { return nil }
            if rec.status == .done && rec.deliveryState != .delivered {
                if let saved = try? ledger.mutateRun(
                    rec.runId, { if $0.status == .done { $0.deliveryState = .delivered } })
                {
                    rec = saved
                } else {
                    rec.deliveryState = .delivered
                }
            }
            return rec
        }
        return BatchWaitResult(
            runs: ordered, completedIds: ordered.filter { $0.status == .done }.map(\.runId),
            stillRunningIds: ordered.filter { $0.status == .running || $0.status == .queued }.map(\.runId),
            approvalRuns: ordered.filter { $0.status == .needsApproval })
    }

    internal func transitionToNeedsApproval(
        _ current: RunRecord, prompt: String, buttons: [String], wallElapsed: Double, now: Double
    ) async throws -> RunRecord {
        let scrubbed = Security.scrubSecrets(prompt)
        let scrubbedButtons = buttons.map(Security.scrubSecrets)
        if current.status == .needsApproval && current.approvalPrompt == scrubbed
            && current.approvalButtons == scrubbedButtons && (now - (current.lastProgressAt ?? 0)) < 60
        {
            return current
        }
        if current.strategy.usesSlot, let sid = current.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: current.leaseId)
        }
        var didEnterApproval = false
        let updated =
            try ledger.mutateRun(current.runId) {
                guard !$0.status.isTerminal, $0.createdAt == current.createdAt, $0.runNonce == current.runNonce else {
                    return
                }
                if current.status == .needsApproval && $0.status == .running { return }
                if let approvedAt = uiActor.lastUIApprovalSync(for: current.runId),
                    approvedAt >= now && $0.status == .running && $0.approvalPrompt == nil
                {
                    return
                }
                didEnterApproval = ($0.status != .needsApproval)
                $0.status = .needsApproval
                $0.deliveryState = .running
                $0.elapsedSeconds = wallElapsed
                $0.lastProgressAt = now
                $0.ignoredDomDoneCount = 0
                $0.approvalPrompt = scrubbed
                $0.approvalButtons = scrubbedButtons
            } ?? current
        if didEnterApproval {
            await driver.recallWindowToMainDisplay(reason: "needs_approval")
            if !hasPendingApprovalRuns() { await releaseApprovalHoldIfCleared(wasNeedsApproval: true) }
        }
        return updated
    }

    internal func failNonSlotRun(
        _ run: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        let failed = try ledger.mutateRun(run.runId) {
            guard !$0.status.isTerminal, $0.createdAt == run.createdAt, $0.runNonce == run.runNonce else { return }
            $0.status = .failed
            $0.errorReason = reason
            $0.elapsedSeconds = wallElapsed
        } ?? run
        if failed.status == .failed && failed.createdAt == run.createdAt {
            await schedulePostCompletionSidebarCleanup(for: failed)
            if failed.strategy == .askImage || failed.strategy == .ask {
                await autoDrainIfAllowed(autoDrain)
            }
        }
        return failed
    }

    internal func ignorePrematureSlotDone(
        _ active: RunRecord, note: String, timeoutReason: (Int) -> String, wallElapsed: Double, autoDrain: Bool
    ) async throws -> RunRecord {
        let nextIgnored = active.ignoredDomDoneCount + 1
        return nextIgnored > maxIgnoredDomDoneChecks
            ? try await handleSlotInterruptionFailure(
                active, reason: timeoutReason(nextIgnored), forceNewConversation: false, wallElapsed: wallElapsed,
                autoDrain: autoDrain)
            : (try ledger.mutateRun(active.runId) {
                guard !$0.status.isTerminal, $0.createdAt == active.createdAt, $0.runNonce == active.runNonce else {
                    return
                }
                $0.status = .running
                $0.elapsedSeconds = wallElapsed
                $0.note = note
                $0.ignoredDomDoneCount = nextIgnored
            } ?? active)
    }

    internal static func isRetryableImageExtractError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        let described = String(describing: error)
        if described == "emptyClipboardAfterCopy" || described.hasPrefix("thumbnailTooSmall") { return true }
        let lower = error.localizedDescription.lowercased()
        return lower.contains("clipboard did not receive image data after copy action")
            || lower.contains("copy image menu item not found")
            || lower.contains("smaller than minimum short edge")
    }

    internal func settleSlotRunFromValidBeaconIfPresent(
        _ current: RunRecord, verifyProfile: VerifyProfile, wallElapsed: Double, now: Double, autoDrain: Bool
    ) async throws -> RunRecord? {
        guard current.strategy.usesSlot, let slotPath = current.folder,
            let beacon = workspace.readValidBeacon(slotPath: slotPath, expectedNonce: current.runNonce),
            let st = beacon.status?.lowercased()
        else { return nil }
        if st == "done" {
            return try await finalizeSlotRun(
                current, beaconMarkdown: beacon.summary, verifyProfile: verifyProfile,
                wallElapsed: wallElapsed, autoDrain: autoDrain)
        }
        if st == "failed" {
            return try await withClaimedHarvest(current) {
                let nonVagueIssues =
                    beacon.blockingIssues?.filter { !FailureReasonSanitizer.isVagueOrIconOnly($0) } ?? []
                let rawReason =
                    (beacon.summary.flatMap { FailureReasonSanitizer.isVagueOrIconOnly($0) ? nil : $0 })
                    ?? (nonVagueIssues.isEmpty ? beacon.summary : nonVagueIssues.joined(separator: "; "))
                let err = FailureReasonSanitizer.sanitize(
                    rawReason ?? "Slot task reported failed in STATUS.json.", stage: "file_bus_beacon",
                    runId: current.runId, slotId: current.slotId, conversationId: current.conversationId)
                return try await failAndReleaseSlot(
                    current, reason: err, snapshotTag: "final", note: nil, wallElapsed: wallElapsed,
                    autoDrain: autoDrain)
            }
        }
        if st == "needs_approval" || st == "blocked" {
            return try await transitionToNeedsApproval(
                current, prompt: beacon.summary ?? "Slot task reported '\(st)' in STATUS.json.",
                buttons: beacon.blockingIssues ?? [], wallElapsed: wallElapsed, now: now)
        }
        return nil
    }

    internal func pollSingleRunOnce(
        _ current: RunRecord, verifyProfile: VerifyProfile, checkAXNow: Bool, autoDrain: Bool = true
    ) async throws -> RunRecord {
        try Task.checkCancellation()
        let wasNeedsApproval = (current.status == .needsApproval)
        return try await Self.$currentPollApprovalReleaseFlag.withValue(OSAllocatedUnfairLock(initialState: false)) {
            let updated: RunRecord = try await {
                let now = Date().timeIntervalSince1970
                let wallElapsed = max(0, now - current.createdAt)
                if let settled = try await settleSlotRunFromValidBeaconIfPresent(
                    current, verifyProfile: verifyProfile, wallElapsed: wallElapsed, now: now, autoDrain: autoDrain)
                {
                    return settled
                }
                var active = current
                if active.conversationId.hasPrefix("pending-") {
                    let knownIds: Set<String> = ledger.allKnownManagedConversationIds(excludingRunId: active.runId)
                        .union(
                            workspace.slotStatus().filter { $0.runId != active.runId }.compactMap(\.convId).filter {
                                !$0.isEmpty && !$0.hasPrefix("pending-")
                            })
                    let pendingRef = active.conversationRef
                    let resolved: ConversationRef?
                    do {
                        resolved = try await uiActor.withSerialUI {
                            try await driver.resolvePendingConversation(
                                pendingRef, knownExistingConversationIds: knownIds)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        resolved = nil
                    }
                    if let resolved, !resolved.id.isEmpty, !resolved.id.hasPrefix("pending-") {
                        if let sid = active.slotId { workspace.bindConversation(slotId: sid, convId: resolved.id) }
                        if let saved = try? ledger.mutateRun(
                            active.runId,
                            {
                                $0.conversationId = resolved.id
                                if let t = resolved.title, $0.title == nil || $0.title?.isEmpty == true {
                                    $0.title = t
                                }
                            })
                        {
                            active = saved
                        } else {
                            active.conversationId = resolved.id
                        }
                    }
                    if active.conversationId.hasPrefix("pending-") {
                        try Task.checkCancellation()
                        guard wallElapsed < pendingConversationTimeoutSeconds else {
                            try Task.checkCancellation()
                            let timeoutReason =
                                "pending_conversation_bind_timeout: sidebar conversation ID ('\(active.conversationId)') could not be resolved within \(Int(pendingConversationTimeoutSeconds.rounded()))s."
                            return active.strategy.usesSlot
                                ? try await handleSlotInterruptionFailure(
                                    active, reason: timeoutReason, forceNewConversation: true, wallElapsed: wallElapsed,
                                    autoDrain: autoDrain)
                                : try await failNonSlotRun(
                                    active, reason: timeoutReason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        return Self.withElapsed(active, wallElapsed)
                    }
                }
                if active.strategy.usesSlot && (!checkAXNow || active.conversationId.isEmpty) {
                    return Self.withElapsed(active, wallElapsed)
                }
                let turn: TurnState
                let activeConvRef = active.conversationRef
                do {
                    turn = try await uiActor.withSerialUI { try await driver.read(activeConvRef) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let err as DriverError where err.isRecoverableTransient {
                    let nextNote = "transient_retry: \(err.localizedDescription)"
                    if active.note == nextNote && (now - active.updatedAt) < 60 {
                        return Self.withElapsed(active, wallElapsed)
                    }
                    if active.strategy.usesSlot, let sid = active.slotId, (now - active.updatedAt) >= 60 {
                        workspace.renewSlotLease(slotId: sid, expectedLeaseId: active.leaseId)
                    }
                    return try ledger.mutateRun(active.runId) {
                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt, $0.runNonce == active.runNonce
                        else { return }
                        $0.elapsedSeconds = wallElapsed
                        $0.lastProgressAt = now
                        $0.note = nextNote
                    } ?? active
                } catch {
                    let drvErr = error as? DriverError
                    if active.strategy.usesSlot,
                        let settled = try await settleSlotRunFromValidBeaconIfPresent(
                            active, verifyProfile: verifyProfile, wallElapsed: wallElapsed, now: now,
                            autoDrain: autoDrain)
                    {
                        return settled
                    }
                    let reason = FailureReasonSanitizer.sanitize(
                        error.localizedDescription, stage: "driver_read", runId: active.runId, slotId: active.slotId,
                        conversationId: active.conversationId, extraContext: drvErr.map { "code=\($0.errorCode)" })
                    guard active.strategy.usesSlot else {
                        return try await failNonSlotRun(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    if Self.isQuotaOrRateLimitError(reason) {
                        return try await failSlotOnQuotaCooldown(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    let forceNew = if case .conversationNotFound? = drvErr { true } else { false }
                    return try await handleSlotInterruptionFailure(
                        active, reason: reason, forceNewConversation: forceNew, wallElapsed: wallElapsed,
                        autoDrain: autoDrain)
                }
                switch turn {
                case .running(let elapsed):
                    let renewSlot = active.strategy.usesSlot && active.slotId != nil && (now - active.updatedAt) >= 60
                    if renewSlot, let sid = active.slotId {
                        workspace.renewSlotLease(slotId: sid, expectedLeaseId: active.leaseId)
                    }
                    guard
                        renewSlot || active.status != .running || active.approvalPrompt != nil
                            || active.ignoredDomDoneCount > 0
                    else { return Self.withElapsed(active, max(elapsed, wallElapsed)) }
                    return try ledger.mutateRun(active.runId) {
                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt, $0.runNonce == active.runNonce
                        else { return }
                        $0.status = .running
                        $0.elapsedSeconds = max(elapsed, wallElapsed)
                        $0.lastProgressAt = now
                        $0.ignoredDomDoneCount = 0
                        $0.approvalPrompt = nil
                        $0.approvalButtons = []
                    } ?? active
                case .needsApproval(let prompt, let buttons):
                    return try await transitionToNeedsApproval(
                        active, prompt: prompt, buttons: buttons, wallElapsed: wallElapsed, now: now)
                case .failed(let rawReason):
                    let reason = FailureReasonSanitizer.sanitize(
                        rawReason, stage: "ax_turn_failed", runId: active.runId, slotId: active.slotId,
                        conversationId: active.conversationId)
                    if Self.isQuotaOrRateLimitError(reason) {
                        if active.strategy.usesSlot {
                            return try await failSlotOnQuotaCooldown(
                                active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                        }
                        let cooldownTier = (active.strategy == .askImage) ? "ask_image" : active.model
                        ledger.setTierCooldown(tier: cooldownTier, durationSeconds: 900, reason: reason)
                        return try await failNonSlotRun(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    return active.strategy.usesSlot
                        ? try await handleSlotInterruptionFailure(
                            active, reason: reason, forceNewConversation: false, wallElapsed: wallElapsed,
                            autoDrain: autoDrain)
                        : try await failNonSlotRun(
                            active, reason: reason, wallElapsed: wallElapsed, autoDrain: autoDrain)
                case .done(let markdown, let steps, let imageCardCount):
                    let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if active.strategy.usesSlot {
                        if let settled = try await settleSlotRunFromValidBeaconIfPresent(
                            active, verifyProfile: verifyProfile, wallElapsed: wallElapsed, now: now,
                            autoDrain: autoDrain)
                        {
                            return settled
                        }
                        let validBeacon = active.folder.flatMap {
                            workspace.readValidBeacon(slotPath: $0, expectedNonce: active.runNonce)
                        }
                        if validBeacon == nil {
                            let hasDiskMismatch =
                                active.folder.map {
                                    Self.hasMismatchedBeaconOnDisk(slotPath: $0, expectedNonce: active.runNonce)
                                } ?? false
                            if active.strategy == .slotReadOnly && !hasDiskMismatch {
                                return (cleaned.isEmpty && steps.isEmpty)
                                    ? try await handleSlotInterruptionFailure(
                                        active,
                                        reason:
                                            "empty_response_after_completion: readonly slot turn ended without readable output.",
                                        forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                                    : try await finalizeSlotRun(
                                        active, beaconMarkdown: markdown, verifyProfile: verifyProfile,
                                        wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                            let hasOutputs = active.folder.map { Self.slotOutputsContainAnyFile(slotPath: $0) } ?? false
                            let hasGit =
                                (active.strategy == .slotGit && active.folder != nil)
                                ? await Self.slotGitHasAnyChanges(
                                    slotPath: active.folder!, baseCommit: active.baseCommit) : false
                            if hasDiskMismatch
                                || (!hasGit
                                    && Self.containsMismatchedRunNonce(in: markdown, expectedNonce: active.runNonce))
                            {
                                return try await ignorePrematureSlotDone(
                                    active, note: "ignored_cross_conversation_mismatched_run_nonce",
                                    timeoutReason: {
                                        "mismatched_run_nonce_after_\($0)_verified_polls: target conversation finished without matching STATUS.json."
                                    }, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                            if !(hasOutputs || hasGit) {
                                return (cleaned.isEmpty && steps.isEmpty)
                                    ? try await handleSlotInterruptionFailure(
                                        active,
                                        reason:
                                            "empty_response_after_completion: slot turn ended without STATUS.json or readable output.",
                                        forceNewConversation: false, wallElapsed: wallElapsed, autoDrain: autoDrain)
                                    : try await ignorePrematureSlotDone(
                                        active, note: "ignored_dom_done_without_status_beacon",
                                        timeoutReason: {
                                            "missing_status_beacon_after_dom_done: target slot conversation finished (\($0) verified checks) without STATUS.json or disk deliverables."
                                        }, wallElapsed: wallElapsed, autoDrain: autoDrain)
                            }
                        }
                        return try await finalizeSlotRun(
                            active, beaconMarkdown: validBeacon?.summary ?? markdown, verifyProfile: verifyProfile,
                            wallElapsed: wallElapsed, autoDrain: autoDrain)
                    }
                    func staleOrTerminalLive() -> RunRecord? {
                        guard let live = ledger.getRun(active.runId),
                            live.status.isTerminal || live.createdAt != active.createdAt
                                || live.runNonce != active.runNonce
                        else { return nil }
                        return live
                    }
                    func completeNonSlotRun(_ applySpecific: (inout RunRecord) -> Void) async throws -> RunRecord {
                        let done = try ledger.mutateRun(active.runId) {
                            guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                $0.runNonce == active.runNonce
                            else { return }
                            $0.status = .done
                            $0.deliveryState = .pendingDelivery
                            $0.markdown = cleaned
                            $0.steps = steps
                            $0.elapsedSeconds = wallElapsed
                            $0.lastProgressAt = now
                            $0.ignoredDomDoneCount = 0
                            $0.approvalPrompt = nil
                            $0.approvalButtons = []
                            applySpecific(&$0)
                        } ?? active
                        if done.status == .done && done.createdAt == active.createdAt {
                            await schedulePostCompletionSidebarCleanup(for: done)
                            await autoDrainIfAllowed(autoDrain)
                        }
                        return done
                    }
                    if active.strategy == .askImage {
                        return try await withClaimedHarvest(active) {
                            if let live = staleOrTerminalLive() { return live }
                            if imageCardCount > 0 {
                                let explicitImageOut: String?
                                let explicitTextOut: String?
                                if let explicitOut = active.outputFile {
                                    let ext = URL(fileURLWithPath: explicitOut).pathExtension.lowercased()
                                    if ext.isEmpty || Security.isSupportedDesktopImageOutputExtension(explicitOut) {
                                        explicitImageOut = explicitOut
                                        explicitTextOut = nil
                                    } else {
                                        explicitImageOut = nil
                                        explicitTextOut =
                                            WorkspaceEngine.isKnownBinaryExtension(explicitOut) ? nil : explicitOut
                                    }
                                } else {
                                    (explicitImageOut, explicitTextOut) = (nil, nil)
                                }
                                let targetPath: String
                                if let explicitImageOut {
                                    targetPath = explicitImageOut
                                } else {
                                    let defaultDir = workspace.runsRoot
                                        .appendingPathComponent(active.runId, isDirectory: true)
                                        .appendingPathComponent("outputs", isDirectory: true)
                                    try GDDPaths.ensurePrivateDirectory(defaultDir)
                                    let baseFile = (active.beforeImageCardCount ?? 0) > 0
                                        ? "\(active.runId)_turn_\(Int(now)).png"
                                        : "\(active.runId).png"
                                    targetPath = defaultDir.appendingPathComponent(baseFile).path
                                }
                                do {
                                    let imgConvRef = active.conversationRef
                                    let beforeCardCount = active.beforeImageCardCount ?? 0
                                    try await driver.prepareForClipboardOperation()
                                    let extracted = try await uiActor.withSerialUI {
                                        try await driver.extractLatestImage(
                                            imgConvRef,
                                            beforeCardCount: beforeCardCount,
                                            outputPath: targetPath,
                                            minShortEdge: 1024)
                                    }
                                    if let live = staleOrTerminalLive() { return live }
                                    let textSideNote: String? = explicitTextOut.map { outPath in
                                        guard !cleaned.isEmpty else {
                                            return "explicit_text_output_skipped_image_returned"
                                        }
                                        let (textSaved, textErr) = Self.writeExplicitOutputSafely(
                                            to: outPath, existingSavedTo: nil, content: cleaned)
                                        return textErr ?? textSaved.map { "text_output_saved_to:\($0)" }
                                            ?? "explicit_text_output_skipped_image_returned"
                                    }
                                    return try await completeNonSlotRun {
                                        $0.savedTo = extracted.savedTo
                                        $0.imageGenerated = true
                                        $0.imageWidth = extracted.width
                                        $0.imageHeight = extracted.height
                                        $0.imageByteCount = extracted.byteCount
                                        $0.imageSha256Prefix = extracted.sha256Prefix
                                        if let textSideNote { $0.note = Self.joinNotes($0.note, textSideNote) }
                                    }
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch let err as DriverError where err.isRecoverableTransient {
                                    let nextNote = "transient_retry: \(err.localizedDescription)"
                                    return try ledger.mutateRun(active.runId) {
                                        guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                            $0.runNonce == active.runNonce
                                        else { return }
                                        $0.elapsedSeconds = wallElapsed
                                        $0.lastProgressAt = now
                                        $0.note = nextNote
                                    } ?? active
                                } catch {
                                    let cleanErr = Security.scrubSecrets(error.localizedDescription)
                                    if Self.isRetryableImageExtractError(error) {
                                        let nextAttempt = active.ignoredDomDoneCount + 1
                                        if nextAttempt <= maxIgnoredDomDoneChecks {
                                            let retryNote =
                                                "image_extract_retry (\(nextAttempt)/\(maxIgnoredDomDoneChecks)): "
                                                + cleanErr
                                            return try ledger.mutateRun(active.runId) {
                                                guard !$0.status.isTerminal, $0.createdAt == active.createdAt,
                                                    $0.runNonce == active.runNonce
                                                else { return }
                                                $0.status = .running
                                                $0.elapsedSeconds = wallElapsed
                                                $0.lastProgressAt = now
                                                $0.ignoredDomDoneCount = nextAttempt
                                                $0.note = retryNote
                                            } ?? active
                                        }
                                    }
                                    return try await failNonSlotRun(
                                        active,
                                        reason: "image_extract_failed: \(cleanErr)",
                                        wallElapsed: wallElapsed,
                                        autoDrain: autoDrain)
                                }
                            }
                            if cleaned.isEmpty && steps.isEmpty {
                                return try await failNonSlotRun(
                                    active,
                                    reason:
                                        "empty_response_after_completion: Gemini.app finished with no image or text output.",
                                    wallElapsed: wallElapsed,
                                    autoDrain: autoDrain)
                            }
                            let (textSavedTo, textWriteErr): (String?, String?) =
                                if let explicitOut = active.outputFile,
                                    !WorkspaceEngine.isKnownBinaryExtension(explicitOut)
                                {
                                    Self.writeExplicitOutputSafely(
                                        to: explicitOut, existingSavedTo: active.savedTo, content: cleaned)
                                } else { (nil, nil) }
                            return try await completeNonSlotRun {
                                $0.savedTo = textSavedTo
                                $0.imageGenerated = false
                                $0.note = Self.joinNotes($0.note, "text_only_no_image_card", textWriteErr)
                            }
                        }
                    }
                    if cleaned.isEmpty && steps.isEmpty {
                        return try await failNonSlotRun(
                            active,
                            reason:
                                "empty_response_after_completion: Gemini.app finished with no readable output (retry safe).",
                            wallElapsed: wallElapsed)
                    }
                    if let live = staleOrTerminalLive() { return live }
                    let (savedTo, writeErr) = Self.writeExplicitOutputSafely(
                        to: active.outputFile, existingSavedTo: active.savedTo, content: cleaned)
                    return try await completeNonSlotRun {
                        $0.savedTo = savedTo
                        if let writeErr {
                            $0.errorReason = writeErr
                            $0.note = Self.joinNotes($0.note, writeErr)
                        }
                    }
                }
            }()
            if wasNeedsApproval && updated.status != .needsApproval {
                await releaseApprovalHoldIfCleared(wasNeedsApproval: true)
            }
            return updated
        }
    }
}
