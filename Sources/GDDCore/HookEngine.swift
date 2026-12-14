import Foundation

/// Zero-AppKit lifecycle hook engine for Antigravity and Codex via single-source SQLite WAL.
///
/// Read-only probes strictly open the ledger with `SQLITE_OPEN_READONLY`; intent and sticky-session
/// mutations use a bounded 50ms WAL busy timeout and fail open on lock contention so hosts never block.
public enum HookEngine {
    private static let emptyJSON = Data("{}\n".utf8)
    private static let quickExemptCues = ["什么时间", "谁操作", "查一下", "看一下状态", "翻译这句", "什么意思", "怎么读", "状态", "看板"]
    private static let finalizeExactTokens: Set<String> = [
        "1", "2", "3", "好", "好的", "可以", "行", "确认", "同意", "继续", "开始", "执行", "落地", "ok", "okay", "yes", "go", "proceed",
        "confirm", "approved",
    ]
    public static func handleEvent(eventName: String, stdinData: Data, stateDir: URL? = nil, slotsRoot: URL? = nil)
        -> Data
    {
        let inputObj =
            (!stdinData.isEmpty ? (try? JSONDecoder().decode(JSONValue.self, from: stdinData))?.objectValue : nil)
            ?? [:]
        let rawArg = eventName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isCodex =
            rawArg.hasPrefix("codex") || inputObj["hook_event_name"] != nil || inputObj["stop_hook_active"] != nil
            || (inputObj["session_id"] != nil && inputObj["conversationId"] == nil)
        let ev =
            rawArg.hasPrefix("codex")
            ? rawArg
            : (inputObj["hookEventName"]?.stringValue ?? inputObj["hook_event_name"]?.stringValue ?? eventName)
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch ev {
        case "pretooluse", "pre_tool_use": return decisionJSON("ask")
        case "codex-prompt", "codex_prompt", "userpromptsubmit", "user_prompt_submit":
            return handleCodexPrompt(inputObj, stateDir: stateDir)
        case "preinvocation", "pre_invocation":
            let (invNum, userInput) = (
                inputObj["invocationNum"]?.intValue ?? 0,
                (inputObj["lastUserInput"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            guard invNum == 0 || invNum == 4, !userInput.isEmpty else { return emptyJSON }
            let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50)
            return (invNum == 4 && ro == nil)
                ? emptyJSON
                : handlePreInvocation(inputObj, invNum: invNum, userInput: userInput, ledger: ro, stateDir: stateDir)
        case "codex-stop", "codex_stop": return dispatchCodexStop(inputObj, stateDir: stateDir, slotsRoot: slotsRoot)
        case "stop":
            if isCodex { return dispatchCodexStop(inputObj, stateDir: stateDir, slotsRoot: slotsRoot) }
            let reason = (inputObj["terminationReason"]?.stringValue ?? "").uppercased()
            guard inputObj["continuationActive"]?.boolValue != true,
                !["USER_CANCELED", "ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS"].contains(reason),
                let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50)
            else { return decisionJSON("stop") }
            return handleStop(inputObj, ledger: ro, stateDir: stateDir, slotsRoot: slotsRoot)
        default: return emptyJSON
        }
    }

    internal static func classifyUserPrompt(_ userInput: String) -> (
        hasAtG: Bool, hasSwarm: Bool, hasGrillMe: Bool, isFinalize: Bool, isQuickExempt: Bool, isHeavy: Bool
    ) {
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let hasAtG = RouteCompiler.containsStandaloneAtG(trimmed)
        let (directHit, compositeHit) = (
            RouteCompiler.directHeavyCues.contains { lower.contains($0) }, RouteCompiler.hasCompositeHeavyMatch(trimmed)
        )
        let (actionHit, delivHit) = (
            RouteCompiler.compositeActionCues.contains { lower.contains($0) },
            RouteCompiler.compositeDeliverableCues.contains { lower.contains($0) }
        )
        let stripped = lower.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let isShortConfirm =
            trimmed.count <= 28
            && (finalizeExactTokens.contains(stripped)
                || ["按推荐", "按方案", "直接改", "直接执行"].contains { lower.contains($0) })
        let isFinalize =
            !hasAtG
            && (trimmed.hasPrefix("# Re:") || trimmed.contains("## 决定")
                || (isShortConfirm && !directHit && !compositeHit))
        let isQuickExempt =
            !hasAtG && !directHit && !delivHit && trimmed.count < 80
            && (quickExemptCues.contains { lower.contains($0) } || trimmed.count < 24)
        let isHeavy =
            !trimmed.isEmpty && !isQuickExempt && !isFinalize
            && (directHit || compositeHit || (trimmed.count > 220 && (actionHit || delivHit || directHit)))
        return (hasAtG, lower.contains("/swarm"), lower.contains("/grill-me"), isFinalize, isQuickExempt, isHeavy)
    }

    private static func loadSticky(convId: String, ledger: LedgerStore?, now: Double) -> SessionStickyRecord {
        ledger?.getStickySession(convId)
            ?? SessionStickyRecord(conversationId: convId, stickyActive: false, phase: "explore", updatedAt: now)
    }

    private static func saveTurnAndSticky(
        convId: String, prompt: String, ttl: Double, sticky: SessionStickyRecord?,
        writer: LedgerStore?, now: Double
    ) {
        guard let writer else { return }
        let br = CommandParser.extractHumanBracketOverride(from: prompt)
        try? writer.upsertTurnIntent(
            TurnIntentRecord(
                conversationId: convId, allowDowngrade: br.allowDowngrade, explicitModel: br.model,
                explicitLevel: br.level, updatedAt: now, expiresAt: now + ttl))
        if let sticky { try? writer.upsertStickySession(sticky) }
    }

    private static func handleCodexPrompt(_ inputObj: [String: JSONValue], stateDir: URL?) -> Data {
        let now = Date().timeIntervalSince1970
        let sid = (inputObj["session_id"]?.stringValue ?? inputObj["conversationId"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = (inputObj["prompt"]?.stringValue ?? inputObj["lastUserInput"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let uc = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck
        let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50)
        let reminder = UpdateChecker.evaluateHookReminder(
            ledger: ro, config: uc, currentVersion: Tools.version, now: now)
        guard !sid.isEmpty || reminder != nil else { return emptyJSON }
        guard let writer = LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50) else {
            return emptyJSON
        }
        if !sid.isEmpty {
            saveTurnAndSticky(convId: sid, prompt: prompt, ttl: 1800, sticky: nil, writer: writer, now: now)
        }
        if let reminder,
            UpdateChecker.recordHookNotification(
                writer: writer, stateDir: stateDir, latestVersion: reminder.latestVersion,
                currentVersion: Tools.version, repo: uc.repo, remindIntervalHours: uc.remindIntervalHours, now: now)
        {
            return encodeJSON(
                .object([
                    "hookSpecificOutput": .object([
                        "additionalContext": .string(reminder.notice),
                        "hookEventName": .string("UserPromptSubmit"),
                    ]),
                    "systemMessage": .string(reminder.notice),
                ]))
        }
        return emptyJSON
    }

    private static func approvalNotice(_ label: String, _ r: RunRecord) -> String {
        "[gdd] \(label) \(r.runId) 等待人工审批（按钮：\(r.approvalButtons.joined(separator: "/"))），请先转交用户拍板再调用 continue(approve)。"
    }

    private static func stopApprovalReason(_ r: RunRecord) -> String {
        "桌面端任务 \(r.runId) 触发了人工审批（按钮：\(r.approvalButtons.joined(separator: "/"))），请先将审批内容与选项转交用户确认后再结束。"
    }

    private static func handlePreInvocation(
        _ input: [String: JSONValue], invNum: Int, userInput: String, ledger: LedgerStore?, stateDir: URL?
    ) -> Data {
        let rawConv = (input["conversationId"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date().timeIntervalSince1970
        let convId = rawConv.isEmpty ? "default" : rawConv
        let config = GDDConfigStore.load(stateDir: stateDir)
        let profile = config.profile
        let proactive = config.effectiveProactiveHook
        let (cls, slots, queuedCount) = (
            classifyUserPrompt(userInput), ledger?.loadAllSlots() ?? [], ledger?.queuedRunCount() ?? 0
        )
        let totalSlots = slots.isEmpty ? WorkspaceEngine.defaultSlotCount : max(1, slots.count)
        let idleSlots =
            slots.isEmpty ? WorkspaceEngine.defaultSlotCount : slots.filter { $0.isClaimable(at: now) }.count
        let queueNote = queuedCount > 0 ? "，排队 \(queuedCount)" : ""
        var sticky = loadSticky(convId: convId, ledger: ledger, now: now)
        if sticky.stickyActive && (now - sticky.updatedAt) > 1800 && !cls.hasAtG {
            sticky.stickyActive = false
            sticky.phase = "explore"
        }
        if invNum == 4 {
            let turnKey = "mid:\(fnv1a64Hex(userInput))"
            guard let ro = ledger, proactive, !cls.isFinalize, !cls.isQuickExempt, idleSlots > 0,
                !ro.hasRecentRun(sessionId: convId, sinceEpoch: now - 600), sticky.midTurnKey != turnKey
            else { return emptyJSON }
            sticky.midTurnKey = turnKey
            sticky.updatedAt = now
            if let writer = LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50) {
                try? writer.upsertStickySession(sticky)
            }
            return injectSystemMessage(
                "[gdd] 本轮已连续执行 5 步且桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)（\(profile.rawValue) 档）。若后续仍需写长报告/原型/多文件改造或深度盲审，请立即免建子代理直调 dispatch 整包转交桌面端。"
            )
        }
        let attention =
            ledger?.quickAttentionSummary(sessionId: convId, now: now)
            ?? QuickAttentionSummary(approvalRuns: [], pendingDeliveryRuns: 0)
        var (globalHint, globalDigest, hint, digestKey, stickyDirty) = (String?.none, "", String?.none, "", cls.hasAtG)
        if !attention.approvalRuns.isEmpty || attention.pendingDeliveryRuns > 0 {
            var (gParts, dParts) = ([String](), [String]())
            if let appr = attention.approvalRuns.first {
                dParts.append("approval:\(appr.runId):\(Int(appr.updatedAt))")
                gParts.append(approvalNotice("桌面端任务", appr))
            } else if let ro = ledger,
                let gAppr = ro.pendingAttentionRuns(sessionId: nil, sinceEpoch: now - 86_400, limit: 5).approvalRuns
                    .first
            {
                dParts.append("global-approval:\(gAppr.runId):\(Int(gAppr.updatedAt))")
                gParts.append(approvalNotice("后台任务", gAppr))
            }
            if attention.pendingDeliveryRuns > 0 {
                let idsTag = attention.pendingDeliveryRunIds.joined(separator: ",")
                dParts.append("pending:\(attention.pendingDeliveryRuns):\(idsTag)")
                gParts.append(
                    "[gdd] 桌面端有 \(attention.pendingDeliveryRuns) 个已完成产物待交付验收，请调用 inspect/continue 读取结果。")
            }
            globalDigest = dParts.joined(separator: "+")
            globalHint = gParts.joined(separator: " ")
        } else if let ro = ledger {
            let global = ro.pendingAttentionRuns(sessionId: nil, sinceEpoch: now - 86_400, limit: 5)
            var (gParts, dParts) = ([String](), [String]())
            if let appr = global.approvalRuns.first {
                dParts.append("global-approval:\(global.approvalRuns.map(\.runId).joined(separator: ","))")
                gParts.append(approvalNotice("后台任务", appr))
            }
            if !global.pendingDeliveryRuns.isEmpty {
                let ids = global.pendingDeliveryRuns.map(\.runId)
                dParts.append("global-done:\(ids.joined(separator: ","))")
                gParts.append(
                    "[gdd] 离线期间后台已完成 \(ids.count) 个任务（\(ids.joined(separator: ", "))）待验收，请调用 inspect/continue 查看结果。")
            }
            if !gParts.isEmpty {
                globalDigest = dParts.joined(separator: "+")
                globalHint = gParts.joined(separator: " ")
            }
        }
        let slotTag = "\(fnv1a64Hex(userInput)):\(idleSlots):\(totalSlots):\(queuedCount)"
        if cls.hasAtG {
            sticky.stickyActive = true
            sticky.phase = cls.hasGrillMe ? "explore" : "build"
            sticky.updatedAt = now
            if cls.hasSwarm {
                digestKey = "atg-swarm:\(slotTag)"
                hint =
                    "[gdd] 检测到 @g + /swarm（桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)，\(profile.rawValue) 档）。请将独立重活分片优先直调 dispatch 映射到桌面端本地槽位（满槽自动排队），勿全开云端蜂群空烧；严禁私传 Hydrogen/low。"
            } else if cls.hasGrillMe {
                digestKey = "atg-grill:\(slotTag)"
                hint =
                    "[gdd] 检测到 @g + /grill-me（桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)，\(profile.rawValue) 档）。先收敛关键拍板问题，定稿后直调 dispatch 整包入槽交付，严禁私传 Hydrogen/low。"
            } else {
                digestKey = "atg:\(slotTag)"
                hint =
                    "[gdd] 桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)（\(profile.rawValue) 档，免建子代理直调 dispatch）。限 2 步定界后整包入槽/并发派单（满槽自动入队），严禁私传 Hydrogen/low 降档。"
            }
        } else if sticky.stickyActive {
            if cls.isFinalize && !cls.isHeavy {
                sticky.phase = "finalize"
                sticky.updatedAt = now
                stickyDirty = true
            } else if cls.isHeavy {
                sticky.phase = "build"
                sticky.updatedAt = now
                stickyDirty = true
                digestKey = "sticky-heavy:\(slotTag)"
                hint =
                    "[gdd] 本会话已启用桌面端协同且命中重活（空闲槽位 \(idleSlots)/\(totalSlots)\(queueNote)，\(profile.rawValue) 档）。请限 2 步定界后直调 dispatch 整包派发桌面端，勿私自降档。"
            } else if sticky.phase != "finalize" && !cls.isQuickExempt {
                digestKey = "sticky:\(sticky.lastRunId ?? "none"):\(idleSlots):\(totalSlots):\(queuedCount)"
                hint =
                    "[gdd] 本会话已启用桌面端粘性协同（空闲槽位 \(idleSlots)/\(totalSlots)\(queueNote)），重活与多轮迭代请继续直调 dispatch 优先派发桌面端，勿私自降档。"
            }
        } else if proactive && cls.isHeavy && idleSlots > 0 {
            digestKey = "heavy:\(slotTag)"
            hint =
                "[gdd] 命中重活且桌面端有 \(idleSlots)/\(totalSlots) 空闲槽位\(queueNote)（\(profile.rawValue) 档）。免建子代理，限 2 步定界后优先直调 dispatch 整包派发；若确不适合外包，须先用一句话说明原因。"
        }
        var emitted: [String] = []
        if let gHint = globalHint, !globalDigest.isEmpty {
            if sticky.lastGlobalDigest != globalDigest {
                emitted.append(gHint)
                sticky.lastGlobalDigest = globalDigest
                stickyDirty = true
                if hint == nil { sticky.lastDigest = globalDigest }
            }
        } else if sticky.lastGlobalDigest != nil {
            sticky.lastGlobalDigest = nil
            stickyDirty = true
        }
        if let lHint = hint, !digestKey.isEmpty, sticky.lastDigest != digestKey {
            emitted.append(lHint)
            sticky.lastDigest = digestKey
            stickyDirty = true
        }
        var cachedWriter: LedgerStore?
        var didOpenWriter = false
        func sharedWriter() -> LedgerStore? {
            if !didOpenWriter {
                didOpenWriter = true
                cachedWriter = LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50)
            }
            return cachedWriter
        }
        let uc = config.effectiveUpdateCheck
        if let reminder = UpdateChecker.evaluateHookReminder(
            ledger: ledger, config: uc, currentVersion: Tools.version, now: now),
            let writer = sharedWriter(),
            UpdateChecker.recordHookNotification(
                writer: writer, stateDir: stateDir, latestVersion: reminder.latestVersion,
                currentVersion: Tools.version, repo: uc.repo, remindIntervalHours: uc.remindIntervalHours, now: now)
        {
            emitted.append(reminder.notice)
        }
        let br = CommandParser.extractHumanBracketOverride(from: userInput)
        let stateReady =
            ledger != nil || FileManager.default.fileExists(atPath: (stateDir ?? GDDPaths.stateDirectoryURL).path)
        if (stateReady && !convId.isEmpty && convId != "default") || cls.hasAtG || br.allowDowngrade || br.model != nil
            || br.level != nil || stickyDirty
        {
            if stickyDirty { sticky.updatedAt = now }
            saveTurnAndSticky(
                convId: convId, prompt: userInput, ttl: 600, sticky: stickyDirty ? sticky : nil,
                writer: sharedWriter(), now: now)
        }
        return emitted.isEmpty ? emptyJSON : injectSystemMessage(emitted.joined(separator: " "))
    }

    private static func peekSlotBeaconRecord(for r: RunRecord, ws: WorkspaceEngine) -> (
        record: RunRecord, isDone: Bool
    )? {
        guard r.status == .running, r.strategy.usesSlot, let folder = r.folder,
            let beacon = ws.readValidBeacon(slotPath: folder, expectedNonce: r.runNonce),
            let st = beacon.status?.lowercased(), ["done", "needs_approval", "blocked"].contains(st)
        else { return nil }
        var v = r
        if st == "done" {
            v.status = .done
            v.deliveryState = .pendingDelivery
            return (v, true)
        }
        v.status = .needsApproval
        v.approvalButtons = (beacon.blockingIssues ?? []).map(Security.scrubSecrets)
        return (v, false)
    }

    private static func aggregateStopDigest(prefix: String = "", candidates: [RunRecord]) -> String {
        let joined = candidates.map { "\($0.runId):\($0.status.rawValue):\($0.deliveryState.rawValue)" }
            .sorted().joined(separator: ",")
        return prefix.isEmpty ? joined : "\(prefix):\(joined)"
    }

    private static func claimStopDigest(
        _ convId: String, digest: String, ledger: LedgerStore, writer: LedgerStore?, stateDir: URL?, now: Double
    ) -> Bool {
        var sticky = loadSticky(convId: convId, ledger: ledger, now: now)
        guard sticky.lastStopDigest != digest else { return false }
        sticky.stickyActive = true
        sticky.lastStopDigest = digest
        sticky.updatedAt = now
        guard let target = writer ?? LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50) else {
            return false
        }
        do {
            try target.upsertStickySession(sticky)
            return true
        } catch {
            return false
        }
    }

    private static func consumeCodexUpdateNotice(
        ro: LedgerStore, writer: inout LedgerStore?, didOpenWriter: inout Bool, stateDir: URL?, now: Double
    ) -> String? {
        let uc = GDDConfigStore.load(stateDir: stateDir).effectiveUpdateCheck
        guard let reminder = UpdateChecker.evaluateHookReminder(
            ledger: ro, config: uc, currentVersion: Tools.version, now: now)
        else { return nil }
        if !didOpenWriter {
            didOpenWriter = true
            writer = LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50)
        }
        guard let activeWriter = writer,
            UpdateChecker.recordHookNotification(
                writer: activeWriter, stateDir: stateDir, latestVersion: reminder.latestVersion,
                currentVersion: Tools.version, repo: uc.repo, remindIntervalHours: uc.remindIntervalHours, now: now)
        else { return nil }
        return reminder.notice
    }

    private static func dispatchCodexStop(_ input: [String: JSONValue], stateDir: URL?, slotsRoot: URL?) -> Data {
        guard input["stop_hook_active"]?.boolValue != true else { return emptyJSON }
        let sid = (input["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
            return emptyJSON
        }
        let (now, ws) = (
            Date().timeIntervalSince1970,
            WorkspaceEngine(ledger: ro, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)
        )
        var cachedWriter: LedgerStore?
        var didOpenWriter = false
        func sharedWriter() -> LedgerStore? {
            if !didOpenWriter {
                didOpenWriter = true
                cachedWriter = LedgerStore.openForHookWrite(stateDir: stateDir, busyTimeoutMs: 50)
            }
            return cachedWriter
        }
        let recent = ro.recentSessionRuns(sessionId: sid, sinceEpoch: now - 2700, limit: 24)
        if recent.isEmpty {
            if let notice = consumeCodexUpdateNotice(
                ro: ro, writer: &cachedWriter, didOpenWriter: &didOpenWriter, stateDir: stateDir, now: now)
            {
                return encodeJSON(.object(["systemMessage": .string(notice)]))
            }
            return emptyJSON
        }
        var virtualDone = Set<String>()
        var attentionCandidates: [RunRecord] = []
        for r in recent {
            if r.status == .needsApproval || (r.status == .done && r.deliveryState == .pendingDelivery) {
                attentionCandidates.append(r)
            } else if let hit = peekSlotBeaconRecord(for: r, ws: ws) {
                if hit.isDone { virtualDone.insert(hit.record.runId) }
                attentionCandidates.append(hit.record)
            }
        }
        if let first = attentionCandidates.first,
            claimStopDigest(
                sid, digest: aggregateStopDigest(prefix: "codex", candidates: attentionCandidates), ledger: ro,
                writer: sharedWriter(), stateDir: stateDir, now: now)
        {
            let baseReason =
                first.status == .needsApproval
                ? stopApprovalReason(first)
                : "桌面端任务 \(first.runId) 已完成待交付，请调用 continue(action: \"harvest\", job_id: \"\(first.runId)\") 读取结果并核对后再回复用户。"
            let notice = consumeCodexUpdateNotice(
                ro: ro, writer: &cachedWriter, didOpenWriter: &didOpenWriter, stateDir: stateDir, now: now)
            return decisionJSON("block", reason: notice.map { "\(baseReason) \($0)" } ?? baseReason)
        }
        let isActive: (RunRecord) -> Bool = {
            ($0.status == .running || $0.status == .queued) && !virtualDone.contains($0.runId)
        }
        var (pendingIds, completedCount) = ([String](), 0)
        for (_, group) in Dictionary(grouping: recent.filter { $0.batchId != nil }, by: { $0.batchId! }) {
            let (active, finished) = (
                group.filter(isActive),
                group.filter { $0.status == .done || $0.status == .failed || virtualDone.contains($0.runId) }
            )
            if !active.isEmpty && !finished.isEmpty {
                completedCount += finished.count
                for a in active where !pendingIds.contains(a.runId) { pendingIds.append(a.runId) }
            }
        }
        if pendingIds.isEmpty {
            let win = recent.filter { $0.createdAt >= (now - 1800) || $0.updatedAt >= (now - 1800) }
            let done = win.filter { $0.status == .done || virtualDone.contains($0.runId) }
            let paired = win.filter(isActive).filter { act in
                done.contains { abs(act.createdAt - $0.createdAt) <= 60.0 }
            }
            if !paired.isEmpty {
                completedCount = done.filter { d in paired.contains { abs($0.createdAt - d.createdAt) <= 60.0 } }.count
                pendingIds = paired.map(\.runId)
            }
        }
        let sorted = pendingIds.sorted()
        guard !sorted.isEmpty,
            claimStopDigest(
                sid, digest: "codex-partial:\(completedCount):\(sorted.joined(separator: ","))", ledger: ro,
                writer: sharedWriter(), stateDir: stateDir, now: now)
        else {
            if let notice = consumeCodexUpdateNotice(
                ro: ro, writer: &cachedWriter, didOpenWriter: &didOpenWriter, stateDir: stateDir, now: now)
            {
                return encodeJSON(.object(["systemMessage": .string(notice)]))
            }
            return emptyJSON
        }
        let quoted = sorted.map { "\"\($0)\"" }.joined(separator: ", ")
        let partialReason =
            "本会话多路并发任务尚未全部完成：已有 \(completedCount) 路结束，"
            + "但仍有 \(sorted.count) 路正在运行/排队（\(sorted.joined(separator: ", "))）。"
            + "请先调用单条 MCP 工具 "
            + "`continue(action: \"wait\", job_ids: [\(quoted)], wait_mode: \"all\", wait_seconds: 1500)` "
            + "零轮询一口气等齐全部并发路（直到 `all_terminal: true`），"
            + "汇总比对全部结果后再回复用户，勿提前结束会话。"
        let notice = consumeCodexUpdateNotice(
            ro: ro, writer: &cachedWriter, didOpenWriter: &didOpenWriter, stateDir: stateDir, now: now)
        return decisionJSON("block", reason: notice.map { "\(partialReason) \($0)" } ?? partialReason)
    }

    private static func handleStop(_ input: [String: JSONValue], ledger: LedgerStore, stateDir: URL?, slotsRoot: URL?)
        -> Data
    {
        let now = Date().timeIntervalSince1970
        let convId = (input["conversationId"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !convId.isEmpty, convId != "default" else { return decisionJSON("stop") }
        let attn = ledger.pendingAttentionRuns(
            sessionId: convId, includeUnscopedNullSession: true, sinceEpoch: now - 3600, limit: 10)
        var candidates = attn.approvalRuns + attn.pendingDeliveryRuns
        if candidates.isEmpty {
            let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)
            candidates.append(
                contentsOf: ledger.runningSlotRuns(sessionId: convId).compactMap {
                    peekSlotBeaconRecord(for: $0, ws: ws)?.record
                })
        }
        guard let first = candidates.first,
            claimStopDigest(
                convId, digest: aggregateStopDigest(candidates: candidates), ledger: ledger, writer: nil,
                stateDir: stateDir, now: now)
        else { return decisionJSON("stop") }
        return decisionJSON(
            "continue",
            reason: first.status == .needsApproval
                ? stopApprovalReason(first) : "桌面端任务 \(first.runId) 已完成待交付，请调用 inspect/continue 核查结果后回复用户。")
    }

    private static func decisionJSON(_ decision: String, reason: String? = nil) -> Data {
        encodeJSON(
            .object(
                reason == nil
                    ? ["decision": .string(decision)] : ["decision": .string(decision), "reason": .string(reason!)]))
    }

    private static func injectSystemMessage(_ text: String) -> Data {
        encodeJSON(
            .object(["injectSteps": .array([.object(["systemMessage": .object(["systemMessage": .string(text)])])])]))
    }

    private static func fnv1a64Hex(_ text: String) -> String {
        String(
            format: "%016llx",
            text.utf8.reduce(14_695_981_039_346_656_037 as UInt64) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 })
    }

    private static func encodeJSON(_ value: JSONValue) -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(value)).map { $0 + Data([0x0A]) } ?? emptyJSON
    }
}
