import Darwin
import Foundation
import os

private struct SlotBeaconProbe: Sendable {
    var validBeacon: StatusBeacon?
    var hasMismatchedNonce: Bool
    static let empty = SlotBeaconProbe(validBeacon: nil, hasMismatchedNonce: false)
}

private struct RunPollContext: Sendable {
    let verifyProfile: VerifyProfile
    let wallElapsed: Double
    let now: Double
    let autoDrain: Bool
}

extension ExecutionPipeline {
    /// Event-driven batch waiter backed by `kqueue` (`waitForAnyBeaconEvent`) with anti-busy-spin backoff.
    ///
    /// Invariant: snapshots `hadTerminalBefore` BEFORE entering `waitForAnyBeaconEvent`; skips backoff ONLY when
    /// a terminal/approval beacon freshly appeared during this watch (`!hadTerminalBefore && hasTerminalBeacon()`),
    /// preventing 100% CPU spin when a pre-existing beacon is gated by `harvestLock`, pending approvals, or draining.
    public func awaitRuns(
        runIds: [String], waitMode: String = "all", waitSeconds: Int = 100,
        verifyProfile: VerifyProfile = .none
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
        let fallbackInterval: TimeInterval = pollIntervalNanoseconds < 100_000_000 ? 0.05 : 8.0
        while true {
            try Task.checkCancellation()
            await autoDrainIfAllowed()
            try Task.checkCancellation()
            let canAutomateUI = (await driver.sessionExecutionCapability()).allowsUIAutomation
            let multiAsk =
                canAutomateUI && runIds.count > 1
                && runIds.contains {
                    guard let r = states[$0] else { return false }
                    return !r.strategy.usesSlot && !r.status.isTerminal && r.status != .queued
                }
            let sidebarSnap =
                multiAsk
                ? ((try? await uiActor.withSerialUI { await driver.readSidebarReadySnapshot() })
                    ?? SidebarReadySnapshot())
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
                } else if let checkAX = nextPollAXMode(
                    for: current, idx: idx, polls: polls, multiAsk: multiAsk,
                    sidebarSnap: sidebarSnap, liveSelectedId: liveSelectedId,
                    lastPollAt: &lastImagePollAt, waitStartedAt: waitStartedAt,
                    fallbackInterval: fallbackInterval)
                {
                    let updated = try await pollSingleRunOnce(
                        current, verifyProfile: verifyProfile, checkAXNow: checkAX)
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
                if states[id]?.status != prevStatus || states[id]?.runNonce != prevNonce {
                    didProgress = true
                }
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
                let termCount = snapRuns.filter(\.status.isTerminal).count
                let elapsedSec = Int(lastHeartbeatAt.timeIntervalSince(waitStartedAt))
                StderrLog.write(
                    "[gdd wait] \(elapsedSec)s elapsed: \(termCount)/\(runIds.count) terminal; "
                        + "pending: \(activeParts)")
            }
            polls += 1
            let remaining = max(0.01, deadline.timeIntervalSinceNow)
            let toSlotTarget: (RunRecord) -> (slotPath: String, expectedNonce: String)? = { run in
                (run.status == .running && run.strategy.usesSlot)
                    ? run.folder.map { ($0, run.runNonce) } : nil
            }
            var slotTargets = runIds.compactMap { states[$0] }.compactMap(toSlotTarget)
            if slotTargets.isEmpty && runIds.contains(where: { states[$0]?.status == .queued }) {
                slotTargets = ledger.listRuns(limit: 12, activeOnly: true).compactMap(toSlotTarget)
            }
            if !slotTargets.isEmpty {
                let hasTerminalBeacon: () -> Bool = {
                    slotTargets.contains { target in
                        workspace.readValidBeacon(
                            slotPath: target.slotPath, expectedNonce: target.expectedNonce
                        ).map(WorkspaceEngine.isTerminalOrAttentionBeacon) == true
                    }
                }
                let hadTerminalBefore = hasTerminalBeacon()
                let watchStarted = Date()
                await workspace.waitForAnyBeaconEvent(
                    slots: slotTargets,
                    maxWait: min(remaining, min(5.0, baseSec * Double(min(12, polls)))))
                if !didProgress && !(!hadTerminalBefore && hasTerminalBeacon())
                    && Date().timeIntervalSince(watchStarted) < 0.01 && !Task.isCancelled
                {
                    let backoff = min(max(0.0, deadline.timeIntervalSinceNow), baseSec)
                    if backoff > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
                    }
                }
            } else if let runningAsk = runIds.compactMap({ states[$0] }).first(where: {
                $0.status == .running && !$0.conversationId.isEmpty
            }) {
                await driver.waitForTurnSignal(
                    runningAsk.conversationRef,
                    maxWait: min(remaining, min(2.0, baseSec * Double(min(3, polls)))))
            } else {
                let ns = UInt64(
                    min(remaining, min(1.0, baseSec * Double(min(3, polls)))) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
            }
        }
        try Task.checkCancellation()
        let ordered: [RunRecord] = runIds.compactMap { id in
            guard var rec = ledger.getRun(id) ?? states[id] else { return nil }
            if rec.status == .done && rec.deliveryState != .delivered {
                rec =
                    (try? ledger.mutateRun(rec.runId) {
                        if $0.status == .done { $0.deliveryState = .delivered }
                    })
                    ?? {
                        var copy = rec
                        copy.deliveryState = .delivered
                        return copy
                    }()
            }
            return rec
        }
        return BatchWaitResult(
            runs: ordered, completedIds: ordered.filter { $0.status == .done }.map(\.runId),
            stillRunningIds: ordered.filter { $0.status == .running || $0.status == .queued }
                .map(\.runId),
            approvalRuns: ordered.filter { $0.status == .needsApproval })
    }

    private func nextPollAXMode(
        for current: RunRecord, idx: Int, polls: Int, multiAsk: Bool,
        sidebarSnap: SidebarReadySnapshot, liveSelectedId: String?,
        lastPollAt: inout [String: Date], waitStartedAt: Date, fallbackInterval: TimeInterval
    ) -> Bool? {
        if current.strategy.usesSlot {
            // Slot runs check lock-free STATUS.json on every wakeup; AX fallback runs every 6th poll.
            return polls > 0 && (polls + idx) % 6 == 0
        }
        if multiAsk && !current.conversationId.isEmpty
            && !current.conversationId.hasPrefix("pending-")
        {
            let isReady =
                sidebarSnap.readyIds.contains(current.conversationId)
                || liveSelectedId == current.conversationId
            let sinceLast = Date().timeIntervalSince(lastPollAt[current.runId] ?? waitStartedAt)
            guard isReady || sinceLast >= fallbackInterval else { return nil }
            lastPollAt[current.runId] = Date()
        }
        return true
    }

    private static let browserOrOAuthRecallPromptCues: [String] = [
        "open in browser", "open in your browser", "open in default browser",
        "open this chat in your browser", "continue in browser",
        "sign in in your browser", "sign in with browser", "log in in your browser",
        "login in browser", "authorize in browser", "oauth",
        "在浏览器中打开", "在默认浏览器中打开", "前往网页版",
        "在浏览器中登录", "浏览器登录", "浏览器中完成登录", "浏览器中授权",
    ]

    internal static func approvalRequiresMainDisplayRecall(
        prompt: String, buttons: [String]
    ) -> Bool {
        buttons.contains(where: Security.isExternalBrowserHandoffButton)
            || browserOrOAuthRecallPromptCues.contains(where: prompt.lowercased().contains)
    }

    internal func transitionToNeedsApproval(
        _ current: RunRecord, prompt: String, buttons: [String], wallElapsed: Double, now: Double,
        requiresMainDisplayRecall: Bool = false, allowAutoRecall: Bool = true
    ) async throws -> RunRecord {
        let scrubbed = Security.scrubSecrets(prompt)
        let scrubbedBtns = buttons.map(Security.scrubSecrets)
        let shouldRecall =
            requiresMainDisplayRecall
            || (allowAutoRecall
                && Self.approvalRequiresMainDisplayRecall(prompt: scrubbed, buttons: scrubbedBtns))
        let wasRecalled =
            current.status == .needsApproval
            && Self.approvalRequiresMainDisplayRecall(
                prompt: current.approvalPrompt ?? "", buttons: current.approvalButtons)
        if current.status == .needsApproval && current.approvalPrompt == scrubbed
            && current.approvalButtons == scrubbedBtns
            && (now - (current.lastProgressAt ?? 0)) < 60
        {
            return current
        }
        if current.strategy.usesSlot, let sid = current.slotId {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: current.leaseId, now: now)
        }
        var didEnter = false
        let updated = try mutateActiveGeneration(current) {
            if current.status == .needsApproval && $0.status == .running { return }
            if let approvedAt = uiActor.lastUIApprovalSync(for: current.runId),
                approvedAt >= now && $0.status == .running && $0.approvalPrompt == nil
            {
                return
            }
            didEnter = ($0.status != .needsApproval)
            $0.status = .needsApproval
            $0.deliveryState = .running
            $0.elapsedSeconds = wallElapsed
            $0.lastProgressAt = now
            $0.ignoredDomDoneCount = 0
            $0.consecutiveTransientCount = 0
            $0.approvalPrompt = scrubbed
            $0.approvalButtons = scrubbedBtns
        }
        if (didEnter || !wasRecalled) && shouldRecall {
            await driver.recallWindowToMainDisplay(reason: "needs_approval")
            if !hasPendingApprovalRuns() {
                await releaseApprovalHoldIfCleared(wasNeedsApproval: true)
            }
        }
        return updated
    }

    internal func failNonSlotRun(
        _ run: RunRecord, reason: String, wallElapsed: Double, autoDrain: Bool = true
    ) async throws -> RunRecord {
        let wasNeedsApproval = run.status == .needsApproval
        let failed = try mutateActiveGeneration(run) {
            $0.status = .failed
            $0.errorReason = reason
            $0.elapsedSeconds = wallElapsed
        }
        if failed.status == .failed && failed.createdAt == run.createdAt {
            await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
            if !failed.strategy.usesSlot { await autoDrainIfAllowed(autoDrain) }
        }
        return failed
    }

    private func failActiveRun(
        _ active: RunRecord, reason: String, forceNewConversation: Bool = false,
        applyAskQuotaCooldown: Bool = false, ctx: RunPollContext
    ) async throws -> RunRecord {
        if Self.isQuotaOrRateLimitError(reason) {
            if active.strategy.usesSlot {
                return try await failSlotOnQuotaCooldown(
                    active, reason: reason, wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
            }
            if applyAskQuotaCooldown {
                ledger.setTierCooldown(
                    tier: active.strategy == .askImage ? "ask_image" : active.model,
                    durationSeconds: 900, reason: reason)
            }
        }
        return active.strategy.usesSlot
            ? try await handleSlotInterruptionFailure(
                active, reason: reason, forceNewConversation: forceNewConversation,
                wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
            : try await failNonSlotRun(
                active, reason: reason, wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
    }

    internal func ignorePrematureSlotDone(
        _ active: RunRecord, note: String, timeoutReason: (Int) -> String, wallElapsed: Double,
        autoDrain: Bool
    ) async throws -> RunRecord {
        let nextIgnored = active.ignoredDomDoneCount + 1
        guard nextIgnored <= maxIgnoredDomDoneChecks else {
            return try await handleSlotInterruptionFailure(
                active, reason: timeoutReason(nextIgnored), forceNewConversation: false,
                wallElapsed: wallElapsed, autoDrain: autoDrain)
        }
        return try mutateActiveGeneration(active) {
            $0.status = .running
            $0.elapsedSeconds = wallElapsed
            $0.note = note
            $0.ignoredDomDoneCount = nextIgnored
            $0.consecutiveTransientCount = 0
        }
    }

    internal static func isRetryableImageExtractError(_ error: Error) -> Bool {
        !(error is CancellationError)
            && ((error as? RetryableImageExtractError)?.isRetryableImageExtract == true)
    }

    /// Reads and decodes `STATUS.json` from disk at most once per probe, classifying both matching `validBeacon`
    /// and cross-conversation `hasMismatchedNonce` without redundant disk reads.
    private func probeSlotBeacon(for run: RunRecord) -> SlotBeaconProbe {
        guard run.strategy.usesSlot, let slotPath = run.folder else { return .empty }
        let url = URL(fileURLWithPath: slotPath, isDirectory: true)
            .appendingPathComponent("STATUS.json")
        guard !Security.isSymlink(url.path), let data = try? Data(contentsOf: url), !data.isEmpty,
            let beacon = try? JSONDecoder().decode(StatusBeacon.self, from: data)
        else { return .empty }
        if StatusBeacon.matchesNormalizedNonce(run.runNonce, candidate: beacon.runNonce) {
            return SlotBeaconProbe(validBeacon: beacon, hasMismatchedNonce: false)
        }
        let diskNonce = StatusBeacon.normalizeNonce(beacon.runNonce)
        return SlotBeaconProbe(
            validBeacon: nil,
            hasMismatchedNonce: !diskNonce.isEmpty
                && diskNonce != StatusBeacon.normalizeNonce(run.runNonce))
    }

    private func settleSlotRunFromBeacon(
        _ current: RunRecord, beacon: StatusBeacon?, ctx: RunPollContext
    ) async throws -> RunRecord? {
        guard let beacon, WorkspaceEngine.isTerminalOrAttentionBeacon(beacon) else { return nil }
        if beacon.status?.lowercased() == "done", Self.isDeferredVerifyReworkPending(current),
            !(await driver.sessionExecutionCapability()).allowsUIAutomation
        {
            if let sid = current.slotId {
                renewInactiveSlotLease(
                    slotId: sid, expectedLeaseId: current.leaseId, restoreLeased: true,
                    now: ctx.now)
            }
            return Self.withElapsed(current, ctx.wallElapsed)
        }
        return try await withClaimedHarvest(current) {
            if let stale = staleOrSupersededRun(for: current) { return stale }
            let active = ledger.getRun(current.runId) ?? current
            guard let fresh = probeSlotBeacon(for: active).validBeacon,
                StatusBeacon.matchesNormalizedNonce(active.runNonce, candidate: fresh.runNonce),
                let st = fresh.status?.lowercased()
            else { return active }
            if st == "done" {
                if Self.isDeferredVerifyReworkPending(active),
                    !(await driver.sessionExecutionCapability()).allowsUIAutomation
                {
                    if let sid = active.slotId {
                        renewInactiveSlotLease(
                            slotId: sid, expectedLeaseId: active.leaseId, restoreLeased: true,
                            now: ctx.now)
                    }
                    return Self.withElapsed(active, ctx.wallElapsed)
                }
                return try await uiActor.runNonCancellableAtomicWrite {
                    try await finalizeSlotRunClaimed(
                        active, beaconMarkdown: fresh.summary, verifyProfile: ctx.verifyProfile,
                        wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
                }
            }
            if st == "failed" {
                let issues =
                    fresh.blockingIssues?.filter { !FailureReasonSanitizer.isVagueOrIconOnly($0) }
                    ?? []
                let rawReason =
                    fresh.summary.flatMap { FailureReasonSanitizer.isVagueOrIconOnly($0) ? nil : $0 }
                    ?? (issues.isEmpty ? fresh.summary : issues.joined(separator: "; "))
                let err = FailureReasonSanitizer.sanitize(
                    rawReason ?? "Slot task reported failed in STATUS.json.",
                    stage: "file_bus_beacon", runId: active.runId, slotId: active.slotId,
                    conversationId: active.conversationId)
                return try await failAndReleaseSlot(
                    active, reason: err, snapshotTag: "final", note: nil,
                    wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
            }
            if st == "needs_approval" || st == "blocked" {
                return try await transitionToNeedsApproval(
                    active,
                    prompt: fresh.summary ?? "Slot task reported '\(st)' in STATUS.json.",
                    buttons: fresh.blockingIssues ?? [], wallElapsed: ctx.wallElapsed, now: ctx.now,
                    requiresMainDisplayRecall: false, allowAutoRecall: false)
            }
            return active
        }
    }

    private func recordTransientRetry(
        _ active: RunRecord, error: DriverError, renewSlotIfDue: Bool, ctx: RunPollContext
    ) async throws -> RunRecord {
        let nextCount = active.consecutiveTransientCount + 1
        if nextCount > maxConsecutiveTransientFailures {
            if active.strategy.usesSlot,
                (await driver.sessionExecutionCapability()).allowsFileBusHarvest,
                let settled = try await settleSlotRunFromBeacon(
                    active, beacon: probeSlotBeacon(for: active).validBeacon, ctx: ctx)
            {
                return settled
            }
            let reason = FailureReasonSanitizer.sanitize(
                "transient_recovery_exhausted (\(nextCount) consecutive failures): "
                    + error.localizedDescription,
                stage: "driver_read_transient_exhausted", runId: active.runId,
                slotId: active.slotId, conversationId: active.conversationId,
                extraContext: "code=\(error.errorCode)")
            return try await failActiveRun(
                active, reason: reason, forceNewConversation: false, ctx: ctx)
        }
        let anchor = active.lastProgressAt ?? active.createdAt
        if renewSlotIfDue, active.strategy.usesSlot, let sid = active.slotId,
            (ctx.now - active.updatedAt) >= 60,
            (ctx.now - anchor) < WorkspaceEngine.defaultTTLSeconds
        {
            workspace.renewSlotLease(slotId: sid, expectedLeaseId: active.leaseId, now: ctx.now)
        }
        let cap = maxConsecutiveTransientFailures
        return try mutateActiveGeneration(active) {
            $0.elapsedSeconds = ctx.wallElapsed
            $0.consecutiveTransientCount = nextCount
            $0.note = "transient_retry (\(nextCount)/\(cap)): \(error.localizedDescription)"
        }
    }

    private func resolvePendingRunIfNeeded(
        _ current: RunRecord, ctx: RunPollContext
    ) async throws -> (active: RunRecord, settledOrDeferred: RunRecord?) {
        guard current.conversationId.hasPrefix("pending-") else { return (current, nil) }
        var active = current
        let knownIds = knownConversationIds(excludingRunId: active.runId)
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
        if applyResolvedPendingConversation(resolved, to: &active) {
            clearPendingBindTracking(runId: active.runId)
            return (active, nil)
        }
        try Task.checkCancellation()
        let activeElapsed = observePendingBindElapsed(
            runId: active.runId, createdAt: active.createdAt, now: ctx.now, isActive: true)
        guard activeElapsed < pendingConversationTimeoutSeconds else {
            try Task.checkCancellation()
            clearPendingBindTracking(runId: active.runId)
            let sec = Int(pendingConversationTimeoutSeconds.rounded())
            let reason =
                "pending_conversation_bind_timeout: sidebar conversation ID "
                + "('\(active.conversationId)') could not be resolved within \(sec)s."
            return (active, try await failActiveRun(active, reason: reason, forceNewConversation: true, ctx: ctx))
        }
        return (active, Self.withElapsed(active, ctx.wallElapsed))
    }

    private func handleDriverReadFailure(
        _ error: Error, active: RunRecord, refreshedProbe: SlotBeaconProbe, ctx: RunPollContext
    ) async throws -> RunRecord {
        let cap = await driver.sessionExecutionCapability()
        if active.strategy.usesSlot, cap.allowsFileBusHarvest,
            let settled = try await settleSlotRunFromBeacon(
                active, beacon: refreshedProbe.validBeacon, ctx: ctx)
        {
            return settled
        }
        if !cap.allowsUIAutomation || (error as? DriverError)?.isRecoverableSessionPause == true {
            if active.strategy.usesSlot, let sid = active.slotId {
                renewInactiveSlotLease(
                    slotId: sid, expectedLeaseId: active.leaseId,
                    restoreLeased: Self.isDeferredVerifyReworkPending(active), now: ctx.now)
            }
            return Self.withElapsed(active, ctx.wallElapsed)
        }
        if let err = error as? DriverError, err.isRecoverableTransient {
            return try await recordTransientRetry(active, error: err, renewSlotIfDue: true, ctx: ctx)
        }
        let drvErr = error as? DriverError
        let reason = FailureReasonSanitizer.sanitize(
            error.localizedDescription, stage: "driver_read", runId: active.runId,
            slotId: active.slotId, conversationId: active.conversationId,
            extraContext: drvErr.map { "code=\($0.errorCode)" })
        let forceNew = if case .conversationNotFound? = drvErr { true } else { false }
        return try await failActiveRun(active, reason: reason, forceNewConversation: forceNew, ctx: ctx)
    }

    private func handleSlotTurnDone(
        _ active: RunRecord, probe: SlotBeaconProbe, markdown: String, cleaned: String,
        steps: [String], ctx: RunPollContext
    ) async throws -> RunRecord {
        if let settled = try await settleSlotRunFromBeacon(active, beacon: probe.validBeacon, ctx: ctx) {
            return settled
        }
        if probe.validBeacon == nil {
            if active.strategy == .slotReadOnly && !probe.hasMismatchedNonce {
                return (cleaned.isEmpty && steps.isEmpty)
                    ? try await failActiveRun(
                        active,
                        reason: "empty_response_after_completion: readonly slot turn ended without readable output.",
                        ctx: ctx)
                    : try await finalizeSlotRun(
                        active, beaconMarkdown: markdown, verifyProfile: ctx.verifyProfile,
                        wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
            }
            let hasOutputs = active.folder.map(Self.slotOutputsContainAnyFile(slotPath:)) ?? false
            let hasGit =
                (active.strategy == .slotGit && active.folder != nil)
                ? await Self.slotGitHasAnyChanges(
                    slotPath: active.folder ?? "", baseCommit: active.baseCommit) : false
            if probe.hasMismatchedNonce
                || (!hasGit
                    && Self.containsMismatchedRunNonce(in: markdown, expectedNonce: active.runNonce))
            {
                return try await ignorePrematureSlotDone(
                    active, note: "ignored_cross_conversation_mismatched_run_nonce",
                    timeoutReason: {
                        "mismatched_run_nonce_after_\($0)_verified_polls: "
                            + "target conversation finished without matching STATUS.json."
                    }, wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
            }
            if !(hasOutputs || hasGit) {
                return (cleaned.isEmpty && steps.isEmpty)
                    ? try await failActiveRun(
                        active,
                        reason:
                            "empty_response_after_completion: slot turn ended without STATUS.json or readable output.",
                        ctx: ctx)
                    : try await ignorePrematureSlotDone(
                        active, note: "ignored_dom_done_without_status_beacon",
                        timeoutReason: {
                            "missing_status_beacon_after_dom_done: target slot conversation finished "
                                + "(\($0) verified checks) without STATUS.json or disk deliverables."
                        }, wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
            }
        }
        return try await finalizeSlotRun(
            active, beaconMarkdown: probe.validBeacon?.summary ?? markdown,
            verifyProfile: ctx.verifyProfile, wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
    }

    private func completeNonSlotRun(
        _ active: RunRecord, cleaned: String, steps: [String], ctx: RunPollContext,
        applySpecific: (inout RunRecord) -> Void
    ) async throws -> RunRecord {
        let wasNeedsApproval = active.status == .needsApproval
        let done = try mutateActiveGeneration(active) {
            $0.status = .done
            $0.deliveryState = .pendingDelivery
            $0.markdown = cleaned
            $0.steps = steps
            $0.elapsedSeconds = ctx.wallElapsed
            $0.lastProgressAt = ctx.now
            $0.ignoredDomDoneCount = 0
            $0.consecutiveTransientCount = 0
            $0.approvalPrompt = nil
            $0.approvalButtons = []
            applySpecific(&$0)
        }
        if done.status == .done && done.createdAt == active.createdAt {
            await releaseApprovalHoldIfCleared(wasNeedsApproval: wasNeedsApproval)
            await autoDrainIfAllowed(ctx.autoDrain)
        }
        return done
    }

    private func completeTextFallbackWithoutImage(
        _ active: RunRecord, textOutputPath: String?, reasonNote: String, cleaned: String,
        steps: [String], ctx: RunPollContext
    ) async throws -> RunRecord {
        let (textSaved, textErr) = Self.writeExplicitOutputSafely(
            to: textOutputPath, existingSavedTo: active.savedTo, content: cleaned)
        return try await completeNonSlotRun(active, cleaned: cleaned, steps: steps, ctx: ctx) {
            $0.savedTo = textSaved
            $0.imageGenerated = false
            $0.note = Self.joinNotes($0.note, reasonNote, textErr)
        }
    }

    private func classifyNonSlotOutputs(for active: RunRecord) -> (imageOut: String?, textOut: String?) {
        guard let explicitOut = active.outputFile else { return (nil, nil) }
        let ext = URL(fileURLWithPath: explicitOut).pathExtension.lowercased()
        let isImg =
            Security.isSupportedDesktopImageOutputExtension(explicitOut)
            || (active.strategy == .askImage && ext.isEmpty)
        let textOut = (isImg || WorkspaceEngine.isKnownBinaryExtension(explicitOut)) ? nil : explicitOut
        return (isImg ? explicitOut : nil, textOut)
    }

    private func harvestGeneratedImageCard(
        for active: RunRecord, cleaned: String, steps: [String], ctx: RunPollContext
    ) async throws -> RunRecord {
        let (explicitImageOut, explicitTextOut) = classifyNonSlotOutputs(for: active)
        let targetPath: String
        if let explicitImageOut {
            targetPath = explicitImageOut
        } else {
            let defaultDir = workspace.runsRoot
                .appendingPathComponent(active.runId, isDirectory: true)
                .appendingPathComponent("outputs", isDirectory: true)
            try GDDPaths.ensurePrivateDirectory(defaultDir)
            let baseFile =
                (active.beforeImageCardCount ?? 0) > 0
                ? "\(active.runId)_turn_\(Int(ctx.now)).png" : "\(active.runId).png"
            targetPath = defaultDir.appendingPathComponent(baseFile).path
        }
        do {
            let convRef = active.conversationRef
            let beforeCards = active.beforeImageCardCount ?? 0
            let minEdge = active.strategy == .askImage ? 1024 : 256
            try await driver.prepareForClipboardOperation()
            let extracted = try await uiActor.withSerialUI {
                try await driver.extractLatestImage(
                    convRef, beforeCardCount: beforeCards, outputPath: targetPath,
                    minShortEdge: minEdge)
            }
            if let stale = staleOrSupersededRun(for: active) { return stale }
            let textNote: String? = explicitTextOut.map { outPath in
                guard !cleaned.isEmpty else { return "explicit_text_output_skipped_image_returned" }
                let (saved, err) = Self.writeExplicitOutputSafely(
                    to: outPath, existingSavedTo: nil, content: cleaned)
                return err ?? saved.map { "text_output_saved_to:\($0)" }
                    ?? "explicit_text_output_skipped_image_returned"
            }
            return try await completeNonSlotRun(active, cleaned: cleaned, steps: steps, ctx: ctx) {
                $0.savedTo = extracted.savedTo
                $0.imageGenerated = true
                $0.imageWidth = extracted.width
                $0.imageHeight = extracted.height
                $0.imageByteCount = extracted.byteCount
                $0.imageSha256Prefix = extracted.sha256Prefix
                if let textNote { $0.note = Self.joinNotes($0.note, textNote) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as DriverError where err.isRecoverableTransient {
            return try await recordTransientRetry(active, error: err, renewSlotIfDue: false, ctx: ctx)
        } catch {
            let cleanErr = Security.scrubSecrets(error.localizedDescription)
            if Self.isRetryableImageExtractError(error),
                active.ignoredDomDoneCount + 1 <= maxIgnoredDomDoneChecks
            {
                let nextAttempt = active.ignoredDomDoneCount + 1
                let cap = maxIgnoredDomDoneChecks
                return try mutateActiveGeneration(active) {
                    $0.status = .running
                    $0.elapsedSeconds = ctx.wallElapsed
                    $0.lastProgressAt = ctx.now
                    $0.ignoredDomDoneCount = nextAttempt
                    $0.consecutiveTransientCount = 0
                    $0.note = "image_extract_retry (\(nextAttempt)/\(cap)): \(cleanErr)"
                }
            }
            if active.strategy != .askImage && !cleaned.isEmpty {
                return try await completeTextFallbackWithoutImage(
                    active, textOutputPath: explicitTextOut,
                    reasonNote: "image_card_extract_skipped: \(cleanErr)", cleaned: cleaned,
                    steps: steps, ctx: ctx)
            }
            return try await failNonSlotRun(
                active, reason: "image_extract_failed: \(cleanErr)", wallElapsed: ctx.wallElapsed,
                autoDrain: ctx.autoDrain)
        }
    }

    private func handleNonSlotTurnDone(
        _ active: RunRecord, cleaned: String, steps: [String], imageCardCount: Int,
        ctx: RunPollContext
    ) async throws -> RunRecord {
        if active.strategy == .askImage || imageCardCount > 0 {
            return try await withClaimedHarvest(active) {
                if let stale = staleOrSupersededRun(for: active) { return stale }
                if imageCardCount > 0 {
                    return try await harvestGeneratedImageCard(
                        for: active, cleaned: cleaned, steps: steps, ctx: ctx)
                }
                if cleaned.isEmpty && steps.isEmpty {
                    return try await failNonSlotRun(
                        active,
                        reason: "empty_response_after_completion: Gemini.app finished with no image or text output.",
                        wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
                }
                let textOut = classifyNonSlotOutputs(for: active).textOut.flatMap {
                    URL(fileURLWithPath: $0).pathExtension.isEmpty ? nil : $0
                }
                return try await completeTextFallbackWithoutImage(
                    active, textOutputPath: textOut, reasonNote: "text_only_no_image_card",
                    cleaned: cleaned, steps: steps, ctx: ctx)
            }
        }
        if cleaned.isEmpty && steps.isEmpty {
            return try await failNonSlotRun(
                active,
                reason: "empty_response_after_completion: Gemini.app finished with no readable output (retry safe).",
                wallElapsed: ctx.wallElapsed, autoDrain: ctx.autoDrain)
        }
        if let stale = staleOrSupersededRun(for: active) { return stale }
        if active.connectedApp != nil, classifyNonSlotOutputs(for: active).imageOut != nil {
            return try await completeTextFallbackWithoutImage(
                active, textOutputPath: nil, reasonNote: "text_only_no_image_card", cleaned: cleaned,
                steps: steps, ctx: ctx)
        }
        let (savedTo, writeErr) = Self.writeExplicitOutputSafely(
            to: active.outputFile, existingSavedTo: active.savedTo, content: cleaned)
        return try await completeNonSlotRun(active, cleaned: cleaned, steps: steps, ctx: ctx) {
            $0.savedTo = savedTo
            if let writeErr {
                $0.errorReason = writeErr
                $0.note = Self.joinNotes($0.note, writeErr)
            }
        }
    }

    private func pollSingleRunBody(
        _ current: RunRecord, verifyProfile: VerifyProfile, checkAXNow: Bool, autoDrain: Bool
    ) async throws -> RunRecord {
        let now = nowProvider()
        let ctx = RunPollContext(
            verifyProfile: verifyProfile, wallElapsed: max(0, now - current.createdAt), now: now,
            autoDrain: autoDrain)
        let cap = await driver.sessionExecutionCapability()
        if cap.allowsFileBusHarvest,
            let settled = try await settleSlotRunFromBeacon(
                current, beacon: probeSlotBeacon(for: current).validBeacon, ctx: ctx)
        {
            clearPendingBindTracking(runId: current.runId)
            return settled
        }
        guard cap.allowsUIAutomation else {
            if current.conversationId.hasPrefix("pending-") {
                _ = observePendingBindElapsed(
                    runId: current.runId, createdAt: current.createdAt, now: now, isActive: false)
            }
            if current.strategy.usesSlot, let sid = current.slotId {
                renewInactiveSlotLease(
                    slotId: sid, expectedLeaseId: current.leaseId,
                    restoreLeased: Self.isDeferredVerifyReworkPending(current), now: now)
            }
            return Self.withElapsed(current, ctx.wallElapsed)
        }
        let (active, pendingOutcome) = try await resolvePendingRunIfNeeded(current, ctx: ctx)
        if let pendingOutcome { return pendingOutcome }
        if active.strategy.usesSlot && (!checkAXNow || active.conversationId.isEmpty) {
            return Self.withElapsed(active, ctx.wallElapsed)
        }
        let turn: TurnState
        let activeRef = active.conversationRef
        do {
            turn = try await uiActor.withSerialUI { try await driver.read(activeRef) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let refreshed: SlotBeaconProbe
            if active.strategy.usesSlot,
                (await driver.sessionExecutionCapability()).allowsFileBusHarvest
            {
                refreshed = probeSlotBeacon(for: active)
            } else {
                refreshed = .empty
            }
            return try await handleDriverReadFailure(
                error, active: active, refreshedProbe: refreshed, ctx: ctx)
        }
        switch turn {
        case .running(let elapsed):
            let renewSlot =
                active.strategy.usesSlot && active.slotId != nil && (now - active.updatedAt) >= 60
            if renewSlot, let sid = active.slotId {
                workspace.renewSlotLease(slotId: sid, expectedLeaseId: active.leaseId, now: now)
            }
            let effElapsed = max(elapsed, ctx.wallElapsed)
            guard
                renewSlot || active.status != .running || active.approvalPrompt != nil
                    || active.ignoredDomDoneCount > 0 || active.consecutiveTransientCount > 0
            else {
                return Self.withElapsed(active, effElapsed)
            }
            return try mutateActiveGeneration(active) {
                $0.status = .running
                $0.elapsedSeconds = effElapsed
                $0.lastProgressAt = now
                $0.ignoredDomDoneCount = 0
                $0.consecutiveTransientCount = 0
                $0.approvalPrompt = nil
                $0.approvalButtons = []
                if $0.note?.hasPrefix("transient_retry") == true { $0.note = nil }
            }
        case .needsApproval(let prompt, let buttons):
            return try await transitionToNeedsApproval(
                active, prompt: prompt, buttons: buttons, wallElapsed: ctx.wallElapsed, now: now,
                requiresMainDisplayRecall: Self.approvalRequiresMainDisplayRecall(
                    prompt: prompt, buttons: buttons))
        case .failed(let rawReason):
            let reason = FailureReasonSanitizer.sanitize(
                rawReason, stage: "ax_turn_failed", runId: active.runId, slotId: active.slotId,
                conversationId: active.conversationId)
            return try await failActiveRun(
                active, reason: reason, applyAskQuotaCooldown: true, ctx: ctx)
        case .done(let markdown, let steps, let imageCardCount):
            let cleaned = markdown.trimmed
            if active.strategy.usesSlot {
                let refreshed =
                    (await driver.sessionExecutionCapability()).allowsFileBusHarvest
                    ? probeSlotBeacon(for: active) : .empty
                return try await handleSlotTurnDone(
                    active, probe: refreshed, markdown: markdown, cleaned: cleaned, steps: steps,
                    ctx: ctx)
            }
            return try await handleNonSlotTurnDone(
                active, cleaned: cleaned, steps: steps, imageCardCount: imageCardCount, ctx: ctx)
        }
    }

    internal func pollSingleRunOnce(
        _ current: RunRecord, verifyProfile: VerifyProfile, checkAXNow: Bool, autoDrain: Bool = true
    ) async throws -> RunRecord {
        try Task.checkCancellation()
        let wasNeedsApproval = current.status == .needsApproval
        return try await Self.$currentPollApprovalReleaseFlag.withValue(
            OSAllocatedUnfairLock(initialState: false)
        ) {
            let updated = try await pollSingleRunBody(
                current, verifyProfile: verifyProfile, checkAXNow: checkAXNow, autoDrain: autoDrain)
            if wasNeedsApproval && updated.status != .needsApproval {
                await releaseApprovalHoldIfCleared(wasNeedsApproval: true)
            }
            return updated
        }
    }
}
