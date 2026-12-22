import Foundation

extension ToolExecutor {
    internal func handleInspect(
        args: [String: JSONValue], boundIdentity: DaemonClientIdentity?
    ) async -> ToolCallOutcome {
        let scope =
            trim(args["scope"])?.lowercased()
            ?? ((args["set_profile"] != nil && args["set_profile"] != .null)
                ? "profile" : ((args["slot_action"] != nil && args["slot_action"] != .null) ? "slots" : "summary"))
        let scopedSid = resolveScopedSessionId(for: boundIdentity)
        switch scope {
        case "summary":
            if (await pipeline.driver.sessionExecutionCapability()).allowsStaleReap {
                _ = pipeline.reapStaleRuns(now: pipeline.nowProvider())
            }
            let stateDir = profileStateDir ?? pipeline.configStateDir
            let cfg = GDDConfigStore.load(stateDir: profileStateDir)
            let profile = cfg.profile
            let now = pipeline.nowProvider()
            let activeSlots = pipeline.ledger.loadAllSlots().filter { $0.status != "idle" }
            let reclaimableSidebarChats = SidebarGCPlanner.selectCandidates(
                runs: pipeline.ledger.listAllManagedSidebarRuns(),
                now: now,
                config: cfg.sidebarGC,
                request: SidebarGCRequest(dryRun: true),
                inFlightHarvestRunIds: pipeline.uiActor.inFlightHarvestRunIds(),
                activeSlotRunIds: Set(activeSlots.compactMap(\.runId)),
                activeSlotConversationIds: Set(activeSlots.compactMap(\.convId))
            ).totalEligibleBeforeLimit
            let updateSnap = UpdateChecker.cachedSnapshot(stateDir: stateDir, currentVersion: Tools.version)
            let sum = pipeline.ledger.summary(limit: 20, sessionId: scopedSid)
            var obj: [String: JSONValue] = [
                "ok": .bool(true), "version": .string(Tools.version), "scope": .string(scope),
                "execution_mode": .string("daemon"),
                "update": updateSnap.toInspectJSON(),
                "profile": .object([
                    "active": .string(profile.rawValue), "default_concurrency": .int(profile.defaultConcurrency),
                    "default_desktop_model": .string(profile.defaultDesktopModel),
                ]),
                "needs_approval_tasks": .array(sum.approvalRuns.map { runToJSON($0, summaryOnly: false) }),
                "queued_tasks": .array(
                    pipeline.ledger.listQueuedRuns(limit: 20, sessionId: scopedSid).map {
                        runToJSON($0, summaryOnly: true)
                    }),
                "counts": .object([
                    "total": .int(sum.totalRuns), "queued": .int(sum.queuedRuns), "running": .int(sum.runningRuns),
                    "needs_approval": .int(sum.needsApprovalRuns), "pending_delivery": .int(sum.pendingDeliveryRuns),
                ]),
                "reclaimable_sidebar_chats": .int(reclaimableSidebarChats),
                "slots": .object(slotSummaryDict(scopedSessionId: scopedSid)),
                "tier_cooldowns": .object(pipeline.ledger.activeCooldowns().mapValues(JSONValue.string)),
                "recent_runs": .array(sum.recentRuns.prefix(10).map { runToJSON($0, summaryOnly: true) }),
            ]
            if let boundIdentity {
                obj["client_session"] = .object([
                    "client_kind": .string(boundIdentity.clientKind.rawValue),
                    "session_id": .string(boundIdentity.sessionId),
                ])
            }
            return ToolCallOutcome(payload: .object(obj))
        case "doctor":
            if args["live_smoke"]?.boolValue == true {
                let smoke = await pipeline.runDoctorLiveSmoke()
                return ToolCallOutcome(
                    payload: smoke.toJSON(version: Tools.version, executionMode: "daemon"),
                    isError: !smoke.ok && !smoke.skipped)
            }
            if (await pipeline.driver.sessionExecutionCapability()).allowsStaleReap {
                _ = pipeline.reapStaleRuns(now: pipeline.nowProvider())
            }
            let incM = args["include_models"]?.boolValue ?? false
            let listF = args["list_folders"]?.boolValue ?? false
            let doc: DoctorReport
            if incM,
                let serialized = try? await pipeline.uiActor.withSerialUI({
                    await pipeline.driver.doctor(includeModels: true, includeFolders: listF)
                })
            {
                doc = serialized
            } else {
                doc = await pipeline.driver.doctor(includeModels: false, includeFolders: listF)
            }
            let slotFolders = doc.authorizedFolders.filter { Security.isIsolatedSlotPath($0.path) }
            let sum = pipeline.ledger.summary(limit: 10, sessionId: scopedSid)
            let stateDir = profileStateDir ?? pipeline.configStateDir
            let cfgSnap = GDDConfigStore.loadSnapshot(stateDir: profileStateDir)
            let updateSnap = UpdateChecker.cachedSnapshot(stateDir: stateDir, currentVersion: Tools.version)
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(doc.ok), "version": .string(Tools.version), "scope": .string("doctor"),
                    "execution_mode": .string("daemon"),
                    "update": updateSnap.toInspectJSON(),
                    "profile": .string(cfgSnap.config.profile.rawValue),
                    "config": cfgSnap.toJSON(),
                    "app_installed": .bool(doc.appInstalled), "app_running": .bool(doc.appRunning),
                    "ax_trusted": .bool(doc.axTrusted), "focus_preserved": .bool(doc.focusPreserved),
                    "available_models": .array(doc.availableModels.map(JSONValue.string)),
                    "available_levels_by_model": .object(
                        doc.availableLevelsByModel.mapValues { .array($0.map(JSONValue.string)) }),
                    "authorized_folders": .array(
                        slotFolders.map { .object(["name": .string($0.name), "path": .string($0.path)]) }),
                    "other_authorized_folder_count": .int(doc.authorizedFolders.count - slotFolders.count),
                    "notes": .array(doc.notes.map { .string(Security.scrubSecrets($0)) }),
                    "queued_runs": .int(sum.queuedRuns), "running_runs": .int(sum.runningRuns),
                    "needs_approval_runs": .int(sum.needsApprovalRuns),
                    "pending_delivery_runs": .int(sum.pendingDeliveryRuns),
                ]), isError: !doc.ok)
        case "slots":
            let act = (trim(args["slot_action"]) ?? "status").lowercased()
            guard ["init", "release", "status"].contains(act) else {
                return .error("Unsupported slot_action '\(act)'. Expected: init, status, or release.")
            }
            do {
                if act == "init" {
                    return ToolCallOutcome(
                        payload: .object([
                            "ok": .bool(true), "version": .string(Tools.version), "action": .string("init"),
                            "slots": .array(
                                try pipeline.workspace.initSlots(
                                    count: args["count"]?.intValue ?? WorkspaceEngine.defaultSlotCount
                                ).map { slotToJSON($0, scopedSessionId: scopedSid) }),
                        ]))
                }
                if act == "release" {
                    guard let s = trim(args["slot"]) else { return .error("slot_action='release' requires 'slot'.") }
                    if let scopedSid,
                        let m = pipeline.workspace.slotStatus().first(where: { $0.slotId == s || $0.leaseId == s }),
                        let rid = m.runId, let owner = pipeline.ledger.getRun(rid),
                        !canAccessRun(
                            owner, scopedSessionId: scopedSid, callerIdentity: boundIdentity, allowTakeover: true)
                    {
                        return .error(
                            "Session namespace isolation: slot '\(m.slotId)' is leased by another client session.",
                            errorCode: GDDEngine.sessionMismatchErrorCode)
                    }
                    let released = try pipeline.workspace.releaseSlot(s, force: args["force"]?.boolValue ?? true)
                    _ = await pipeline.drainQueueIfPossible()
                    return ToolCallOutcome(
                        payload: .object([
                            "ok": .bool(true), "version": .string(Tools.version), "action": .string("release"),
                            "slot": slotToJSON(released, scopedSessionId: scopedSid),
                        ]))
                }
                var out = slotSummaryDict(scopedSessionId: scopedSid)
                out["ok"] = .bool(true)
                out["version"] = .string(Tools.version)
                out["action"] = .string("status")
                return ToolCallOutcome(payload: .object(out))
            } catch { return .fromError(error) }
        case "profile":
            var updated = false
            var cur = GDDConfigStore.load(stateDir: profileStateDir).profile
            if let rawNew = trim(args["set_profile"]) {
                guard let p = RoutingProfile.parse(rawNew) else {
                    return .error("Invalid profile '\(rawNew)'. Expected: balanced, power, or fast.")
                }
                do { _ = try GDDConfigStore.update(stateDir: profileStateDir) { $0.profile = p } } catch {
                    return .fromError(error)
                }
                cur = p
                updated = true
            }
            return ToolCallOutcome(
                payload: .object([
                    "ok": .bool(true), "version": .string(Tools.version), "scope": .string("profile"),
                    "updated": .bool(updated), "profile": .string(cur.rawValue),
                    "default_concurrency": .int(cur.defaultConcurrency),
                    "default_desktop_model": .string(cur.defaultDesktopModel),
                ]))
        default: return .error("Unsupported inspect scope '\(scope)'.")
        }
    }

    internal func slotSummaryDict(scopedSessionId: String?) -> [String: JSONValue] {
        let slots = pipeline.workspace.slotStatus()
        let now = pipeline.nowProvider()
        let idle = slots.filter { $0.effectiveState(at: now) == "idle" }.count
        let exp = slots.filter { $0.effectiveState(at: now) == "expired" }.count
        let quarantined = slots.filter { $0.effectiveState(at: now) == "quarantined" }.count
        let busy = slots.filter { $0.effectiveState(at: now) == "busy" }.count
        return [
            "total": .int(slots.count), "idle": .int(idle), "expired": .int(exp), "available": .int(idle + exp),
            "busy": .int(busy), "quarantined": .int(quarantined),
            "slots": .array(slots.map { slotToJSON($0, scopedSessionId: scopedSessionId) }),
        ]
    }

    internal func consumeDeliveredRuns(_ runs: [RunRecord], outputFile: String?) -> ToolCallOutcome {
        guard !Task.isCancelled else {
            return .error("Operation cancelled.", errorCode: "cancelled", recoverable: true)
        }
        var updated = runs
        for i in updated.indices where updated[i].status == .done && updated[i].deliveryState != .delivered {
            updated[i].deliveryState = .delivered
            _ = try? pipeline.ledger.mutateRun(updated[i].runId) {
                if $0.status == .done { $0.deliveryState = .delivered }
            }
        }
        return formatRunsOutcome(updated, routing: nil, outputFile: outputFile)
    }

    internal func formatRunsOutcome(
        _ runs: [RunRecord], routing: JSONValue?, outputFile: String?,
        outputDir: String? = nil, sessionId: String? = nil
    ) -> ToolCallOutcome {
        let isImageBatch = !runs.isEmpty && runs.allSatisfy { $0.strategy == .askImage }
        let effectiveOutputDir = isImageBatch ? (outputDir ?? runs.compactMap(\.batchOutputDir).first) : nil
        if runs.count == 1, var r = runs.first {
            if !isImageBatch || r.imageGenerated == false,
                let outPath = outputFile ?? r.outputFile, !outPath.isEmpty,
                !WorkspaceEngine.isKnownBinaryExtension(outPath),
                r.status == .done, r.savedTo == nil, let md = r.markdown, !md.isEmpty,
                let saved = try? Security.writeExplicitOutput(to: outPath, content: md)
            {
                r.savedTo = saved
                _ = try? pipeline.ledger.mutateRun(r.runId) { $0.savedTo = saved }
            }
            var obj = runToDict(r, summaryOnly: false)
            if let sid = sessionId ?? r.sessionId { obj["session_id"] = .string(sid) }
            if isImageBatch || r.imageGenerated == true {
                obj["artifacts"] = .array([ExecutionPipeline.buildImageArtifactJSON(r, index: 0)])
                if isImageBatch,
                    let manifestPath = pipeline.writeImageBatchManifestIfReady(
                        runs: [r], outputDir: effectiveOutputDir)
                {
                    obj["manifest_path"] = .string(manifestPath)
                }
            }
            if let routing { obj["routing"] = routing }
            return ToolCallOutcome(payload: .object(obj), isError: r.status == .failed)
        }
        var combinedPath: String?
        if !isImageBatch,
            let batchOut = outputFile ?? runs.compactMap(\.batchOutputFile).first, !batchOut.isEmpty,
            !WorkspaceEngine.isKnownBinaryExtension(batchOut),
            runs.allSatisfy({ $0.status == .done })
        {
            let body =
                runs.enumerated().map { idx, run in
                    let footer = Presets.formatFooter(
                        model: run.model, level: run.level, elapsedSeconds: run.elapsedSeconds, mode: run.mode)
                    return "## \(run.title ?? "Track \(idx + 1)")\n\n\(run.markdown ?? "")\n\n\(footer)"
                }.joined(separator: "\n\n---\n\n") + "\n"
            combinedPath = try? Security.writeExplicitOutput(to: batchOut, content: body)
            if let combinedPath {
                for r in runs where r.savedTo == nil {
                    _ = try? pipeline.ledger.mutateRun(r.runId) { $0.savedTo = combinedPath }
                }
            }
        }
        let pendingIds = runs.filter { $0.status == .running || $0.status == .queued }.map(\.runId)
        let approvals = runs.filter { $0.status == .needsApproval }.map { runToJSON($0, summaryOnly: false) }
        let anyFailed = runs.contains { $0.status == .failed }
        let allTerminal = runs.allSatisfy(\.status.isTerminal)
        let succeededCount = runs.filter { $0.status == .done }.count
        let generatedCount = runs.filter { $0.status == .done && $0.imageGenerated == true }.count
        let refusedCount = runs.filter { $0.status == .done && $0.imageGenerated == false }.count
        let batchOK: Bool
        let batchIsError: Bool
        if isImageBatch {
            let allFailed = allTerminal && (succeededCount == 0 || generatedCount == 0)
            batchOK = !allFailed
            batchIsError = allFailed
        } else {
            batchOK = !anyFailed
            batchIsError = anyFailed && allTerminal
        }
        var obj: [String: JSONValue] = [
            "ok": .bool(batchOK), "version": .string(Tools.version), "parallel": .bool(true),
            "all_terminal": .bool(allTerminal), "job_ids": .array(runs.map { .string($0.runId) }),
            "results": .array(runs.map { runToJSON($0, summaryOnly: false) }),
        ]
        if let sid = sessionId ?? runs.compactMap(\.sessionId).first { obj["session_id"] = .string(sid) }
        if isImageBatch {
            let artifacts = runs.enumerated().map { ExecutionPipeline.buildImageArtifactJSON($1, index: $0) }
            obj["artifacts"] = .array(artifacts)
            obj["succeeded_count"] = .int(succeededCount)
            obj["generated_count"] = .int(generatedCount)
            obj["refused_count"] = .int(refusedCount)
            if anyFailed && succeededCount > 0 { obj["partial_failure"] = .bool(true) }
            if let manifestPath = pipeline.writeImageBatchManifestIfReady(
                runs: runs, outputDir: effectiveOutputDir)
            {
                obj["manifest_path"] = .string(manifestPath)
            }
        }
        if !pendingIds.isEmpty { obj["pending_job_ids"] = .array(pendingIds.map(JSONValue.string)) }
        if let routing { obj["routing"] = routing }
        if !approvals.isEmpty { obj["approval_required"] = .array(approvals) }
        if let combinedPath {
            obj["output_file"] = .string(combinedPath)
            obj["saved_to"] = .string(combinedPath)
        }
        return ToolCallOutcome(payload: .object(obj), isError: batchIsError)
    }

    internal func routingJSON(plan: CompiledPlan, warnings: [String]) -> JSONValue {
        var obj: [String: JSONValue] = [
            "intent": .string(plan.resolvedIntent.rawValue), "profile": .string(plan.profile.rawValue),
            "mode": .string(plan.tracks.first?.mode.rawValue ?? "ask"),
            "strategy": .string(plan.tracks.first?.strategy.rawValue ?? "ask"), "track_count": .int(plan.tracks.count),
            "roles": .array(plan.tracks.compactMap { $0.roleLabel.map(JSONValue.string) }),
            "escalated_to_slot": .bool(plan.escalatedToSlot),
            "downgrade_blocked": .bool(plan.tracks.contains(where: \.downgradeBlocked)),
        ]
        if let er = plan.escalationReason { obj["escalation_reason"] = .string(er) }
        if !warnings.isEmpty { obj["warnings"] = .array(warnings.map(JSONValue.string)) }
        return .object(obj)
    }

    internal func runToJSON(_ r: RunRecord, summaryOnly: Bool) -> JSONValue {
        .object(runToDict(r, summaryOnly: summaryOnly))
    }

    internal func runToDict(_ r: RunRecord, summaryOnly: Bool) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "ok": .bool(r.status != .failed), "version": .string(Tools.version), "job_id": .string(r.runId),
            "conversation_id": .string(r.conversationId),
            "status": .string(r.status.rawValue), "delivery_state": .string(r.deliveryState.rawValue),
            "strategy": .string(r.strategy.rawValue), "stage": .string(r.stage), "mode": .string(r.mode.rawValue),
            "model": .string(r.model), "elapsed_seconds": .double((r.elapsedSeconds * 10).rounded() / 10),
            "footer": .string(
                Presets.formatFooter(
                    model: r.model, level: r.level, elapsedSeconds: r.elapsedSeconds, mode: r.mode)),
        ]
        if summaryOnly {
            obj["has_markdown"] = .bool(!(r.markdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
        } else {
            if let md = r.markdown { obj["markdown"] = .string(md) }
            if let ap = r.approvalPrompt { obj["approval_prompt"] = .string(ap) }
            if !r.approvalButtons.isEmpty { obj["approval_buttons"] = .array(r.approvalButtons.map(JSONValue.string)) }
            for (k, raw) in [("verify", r.verifyJSON), ("harvest", r.harvestJSON), ("blind_review", r.reviewJSON)] {
                if let d = raw?.data(using: .utf8), let j = try? JSONDecoder().decode(JSONValue.self, from: d) {
                    obj[k] = j
                }
            }
        }
        for (k, val) in [
            ("level", r.level), ("title", r.title), ("role", r.roleLabel), ("branch", r.branch), ("folder", r.folder),
            ("error", r.errorReason), ("note", r.note),
        ] { if let v = val { obj[k] = .string(v) } }
        if let s = r.slotId, s != "claiming" { obj["slot_id"] = .string(s) }
        if let sid = r.sessionId, !sid.isEmpty { obj["session_id"] = .string(sid) }
        if let st = r.savedTo {
            obj["saved_to"] = .string(st)
            obj["output_file"] = .string(st)
        }
        if let ig = r.imageGenerated { obj["image_generated"] = .bool(ig) }
        if let w = r.imageWidth { obj["width"] = .int(w) }
        if let h = r.imageHeight { obj["height"] = .int(h) }
        if let ar = r.aspectRatio { obj["aspect_ratio"] = .string(ar) }
        if let ca = r.connectedApp { obj["connected_app"] = .string(ca) }
        if r.autoResumeCount > 0 { obj["auto_resume_count"] = .int(r.autoResumeCount) }
        if let psp = r.partialSnapshotPath {
            obj["partial_snapshot_path"] = .string(psp)
            if r.status == .failed {
                obj["resume_hint"] = .string(
                    "Call continue(action: \"resume\", job_id: \"\(r.runId)\") "
                        + "to restore partial snapshot into an idle slot and continue.")
            }
        }
        return obj
    }

    internal func slotToJSON(_ s: SlotLeaseRecord, scopedSessionId: String? = nil) -> JSONValue {
        let foreign =
            scopedSessionId != nil
            && s.runId.flatMap(pipeline.ledger.getRun).map { $0.sessionId != scopedSessionId } == true
        return .object([
            "slot_id": .string(s.slotId), "path": .string(s.path), "state": .string(s.effectiveState()),
            "status": .string(s.status), "inode": s.inode.map { .int(Int(clamping: $0)) } ?? .null,
            "mode": s.mode.map(JSONValue.string) ?? .null,
            "lease_id": foreign ? .null : (s.leaseId.map(JSONValue.string) ?? .null),
            "branch": foreign ? .null : (s.branch.map(JSONValue.string) ?? .null),
            "run_id": foreign ? .null : (s.runId.map(JSONValue.string) ?? .null),
        ])
    }
}
