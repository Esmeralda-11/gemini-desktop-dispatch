import Foundation

/// Low-overhead (~7ms fast-exit, ~10-14ms active), zero-AppKit, zero-AX Antigravity lifecycle hook engine (`./bin/gdd hook <event>`).
/// Implements two-stage precision governance without opening SQLite on fast-exits or busting prefix KV cache:
/// 1. `PreInvocation`:
///    - Zero-DB fast-exit BEFORE opening SQLite for non-`{0, 4}` steps and empty subagent turns (protects parent `turn_intents`).
///    - Reuses `RouteCompiler`'s Single Source of Truth cue tables + word-boundary `@g` regex (no email false positives!).
///    - Stage 1 (`invocationNum == 0`): records bracket intent, arbitrates `@g + /swarm` & `@g + /grill-me`, detects composite
///      heavy work while exempting short lookups, and cleanly exits sticky mode on `finalize` replies.
///    - Stage 2 (`invocationNum == 4`, Step 5 tail append -> 0 prefix cache bust): fires ONCE per unique user prompt hash
///      if no desktop dispatch has occurred yet in this conversation.
/// 2. `Stop` (session-isolated, edge-triggered, max 1 intercept, zero-DB fast-exit on continuation/cancel/error).
public enum HookEngine {
    /// Short lookup/micro-question patterns exempt from non-`@g` automatic escalation.
    private static let quickExemptCues: [String] = [
        "什么时间", "谁操作", "查一下", "看一下状态", "翻译这句", "什么意思", "怎么读", "状态", "看板",
    ]

    /// Exact confirmation tokens indicating the user is approving/finalizing local execution.
    private static let finalizeExactTokens: Set<String> = [
        "1", "2", "3", "好", "好的", "可以", "行", "确认", "同意", "继续", "开始", "执行", "落地",
        "ok", "okay", "yes", "go", "proceed", "confirm", "approved",
    ]

    public static func handleEvent(
        eventName: String,
        stdinData: Data,
        stateDir: URL? = nil,
        slotsRoot: URL? = nil
    ) -> Data {
        let inputObj: [String: JSONValue]
        if !stdinData.isEmpty, let decoded = try? JSONDecoder().decode(JSONValue.self, from: stdinData), let obj = decoded.objectValue {
            inputObj = obj
        } else {
            inputObj = [:]
        }

        let rawArgEvent = eventName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isCodexSchema = rawArgEvent.hasPrefix("codex")
            || inputObj["hook_event_name"] != nil
            || inputObj["stop_hook_active"] != nil
            || (inputObj["session_id"] != nil && inputObj["conversationId"] == nil)

        let resolvedEvent: String
        if rawArgEvent.hasPrefix("codex") {
            resolvedEvent = rawArgEvent
        } else {
            resolvedEvent = (inputObj["hookEventName"]?.stringValue ?? inputObj["hook_event_name"]?.stringValue ?? eventName)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }

        // Execute zero-DB fast-exit checks before opening SQLite.
        switch resolvedEvent {
        case "pretooluse", "pre_tool_use":
            return encodeJSON(.object(["decision": .string("ask")]))

        case "codex-prompt", "codex_prompt", "userpromptsubmit", "user_prompt_submit":
            let sessionId = (inputObj["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sessionId.isEmpty else { return encodeJSON(.object([:])) }
            let promptText = (inputObj["prompt"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let ledger = try? LedgerStore.persistent(stateDir: stateDir, busyTimeoutMs: 50) else {
                return encodeJSON(.object([:]))
            }
            return handleCodexUserPrompt(sessionId: sessionId, prompt: promptText, ledger: ledger)

        case "preinvocation", "pre_invocation":
            let invNum = inputObj["invocationNum"]?.intValue ?? 0
            guard invNum == 0 || invNum == 4 else { return encodeJSON(.object([:])) }
            let userInput = (inputObj["lastUserInput"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !userInput.isEmpty else { return encodeJSON(.object([:])) }
            if invNum == 4 {
                guard let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
                    return encodeJSON(.object([:]))
                }
                return handlePreInvocation(inputObj, invNum: 4, userInput: userInput, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)
            }
            let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50)
            return handlePreInvocation(inputObj, invNum: 0, userInput: userInput, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)

        case "codex-stop", "codex_stop":
            if inputObj["stop_hook_active"]?.boolValue == true {
                return encodeJSON(.object([:]))
            }
            let sessionId = (inputObj["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sessionId.isEmpty else { return encodeJSON(.object([:])) }
            guard let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
                return encodeJSON(.object([:]))
            }
            return handleCodexStop(sessionId: sessionId, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)

        case "stop":
            if isCodexSchema {
                if inputObj["stop_hook_active"]?.boolValue == true {
                    return encodeJSON(.object([:]))
                }
                let sessionId = (inputObj["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sessionId.isEmpty else { return encodeJSON(.object([:])) }
                guard let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
                    return encodeJSON(.object([:]))
                }
                return handleCodexStop(sessionId: sessionId, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)
            }
            if inputObj["continuationActive"]?.boolValue == true {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            let reason = (inputObj["terminationReason"]?.stringValue ?? "").uppercased()
            if reason == "USER_CANCELED" || reason == "ERROR" || reason == "MAX_INVOCATIONS" || reason == "MAX_FORCED_INVOCATIONS" {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            guard let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            return handleStop(inputObj, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)

        default:
            return encodeJSON(.object([:]))
        }
    }

    /// Exposed internally for unit testing classification boundaries cleanly.
    internal static func classifyUserPrompt(_ userInput: String) -> (
        hasAtG: Bool, hasSwarm: Bool, hasGrillMe: Bool,
        isFinalize: Bool, isQuickExempt: Bool, isHeavy: Bool
    ) {
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        // Strict word-boundary `@g` match avoids false positives on emails like `@gmail.com`.
        let hasAtG = RouteCompiler.containsStandaloneAtG(trimmed)
        let hasSwarm = lower.contains("/swarm")
        let hasGrillMe = lower.contains("/grill-me")

        // Reuse the single source of truth cue tables from `RouteCompiler`.
        let directHit = RouteCompiler.directHeavyCues.contains { lower.contains($0) }
        let actionHit = RouteCompiler.compositeActionCues.contains { lower.contains($0) }
        let delivHit = RouteCompiler.compositeDeliverableCues.contains { lower.contains($0) }
        let compositeHit = RouteCompiler.hasCompositeHeavyMatch(trimmed)

        let strippedPunct = lower.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let isDecisionReply = trimmed.hasPrefix("# Re:") || trimmed.contains("## 决定")
        let isShortConfirm = trimmed.count <= 28 && (
            finalizeExactTokens.contains(strippedPunct)
            || lower.contains("按推荐") || lower.contains("按方案") || lower.contains("直接改") || lower.contains("直接执行")
        )
        // Structured `# Re: ... ## 决定` sign-off always finalizes; short confirms exit ONLY when no heavy/composite cue!
        let isFinalize = !hasAtG && (isDecisionReply || (isShortConfirm && !directHit && !compositeHit))

        let isQuickExempt = !hasAtG && !directHit && !delivHit && trimmed.count < 80
            && (quickExemptCues.contains { lower.contains($0) } || trimmed.count < 24)

        let isLongNonConfirm = trimmed.count > 220 && !isFinalize && (actionHit || delivHit || directHit)
        let isHeavy = !trimmed.isEmpty && !isQuickExempt && !isFinalize && (directHit || compositeHit || isLongNonConfirm)
        return (hasAtG, hasSwarm, hasGrillMe, isFinalize, isQuickExempt, isHeavy)
    }

    private static func handlePreInvocation(
        _ input: [String: JSONValue],
        invNum: Int,
        userInput: String,
        ledger: LedgerStore?,
        stateDir: URL?,
        slotsRoot: URL?
    ) -> Data {
        let now = Date().timeIntervalSince1970
        let convId = input["conversationId"]?.stringValue ?? "default"
        let profile = ProfileStore.load(stateDir: stateDir)
        let envProactive = ProcessInfo.processInfo.environment["GDD_PROACTIVE_HOOK"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proactiveEnabled = (envProactive == "1" || envProactive?.lowercased() == "true")
            || (envProactive != "0" && envProactive?.lowercased() != "false" && profile == .power)
        let cls = classifyUserPrompt(userInput)

        // Pure read-only slot availability calculation (never initializes slot_leases or mutates disk on read-only path).
        let loadedSlots = ledger?.loadAllSlots() ?? []
        let totalSlots = loadedSlots.isEmpty ? WorkspaceEngine.defaultSlotCount : max(1, loadedSlots.count)
        let idleSlots = loadedSlots.isEmpty
            ? WorkspaceEngine.defaultSlotCount
            : loadedSlots.filter { $0.status == "idle" || $0.isExpired(at: now) }.count
        let queuedCount = ledger?.queuedRunCount() ?? 0
        let queueNote = queuedCount > 0 ? "，排队 \(queuedCount)" : ""

        var sticky = ledger?.getStickySession(convId) ?? SessionStickyRecord(
            conversationId: convId, stickyActive: false, lastRunId: nil, lastSlotId: nil,
            lastDigest: nil, lastStopDigest: nil, phase: "explore", midTurnKey: nil, updatedAt: now
        )
        // Decay stale sticky state after 30 minutes of inactivity.
        if sticky.stickyActive && (now - sticky.updatedAt) > 1800 && !cls.hasAtG {
            sticky.stickyActive = false
            sticky.phase = "explore"
        }

        // MARK: Stage 2 — Mid-Turn Step-5 Escalation (tail append -> 0 prefix KV cache bust!)
        if invNum == 4 {
            guard let roLedger = ledger else {
                return encodeJSON(.object([:]))
            }
            guard proactiveEnabled && !cls.isFinalize && !cls.isQuickExempt && idleSlots > 0 else {
                return encodeJSON(.object([:]))
            }
            if roLedger.hasRecentRun(sessionId: convId, sinceEpoch: now - 600) {
                return encodeJSON(.object([:]))
            }
            // Deterministic FNV-1a prompt hash guarantees one mid-turn reminder per unique user prompt.
            let turnKey = "mid:\(fnv1a64Hex(userInput))"
            guard sticky.midTurnKey != turnKey else { return encodeJSON(.object([:])) }
            sticky.midTurnKey = turnKey
            sticky.updatedAt = now
            if let rw = writableLedger(for: roLedger, stateDir: stateDir) {
                try? rw.upsertStickySession(sticky)
            }
            let midHint = "[gdd] 本轮已连续执行 5 步且桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)（\(profile.rawValue) 档）。若后续仍需写长报告/原型/多文件改造或深度盲审，请立即免建子代理直调 dispatch 整包转交桌面端。"
            return injectSystemMessage(midHint)
        }

        // MARK: Stage 1 — First Model Step (`invocationNum == 0`, Read-Only First + Lazy RW Upgrade)
        let bracket = CommandParser.extractHumanBracketOverride(from: userInput)
        let hasExplicitTurnIntent = cls.hasAtG || bracket.allowDowngrade || bracket.model != nil || bracket.level != nil

        // Session-scoped SQL aggregate check (avoids deserializing historical run rows).
        let attention = ledger?.quickAttentionSummary(sessionId: convId) ?? QuickAttentionSummary(approvalRuns: [], unharvestedDoneRuns: 0)
        var globalHint: String? = nil
        var globalDigest = ""
        if let roLedger = ledger, attention.approvalRuns.isEmpty && attention.unharvestedDoneRuns == 0 {
            let global = roLedger.globalPendingAttentionSummary(sinceEpoch: now - 86_400, limit: 5)
            var globalParts: [String] = []
            var digestParts: [String] = []
            if let appr = global.approvalRuns.first {
                digestParts.append("global-approval:\(global.approvalRuns.map(\.runId).joined(separator: ","))")
                globalParts.append("[gdd] 后台任务 \(appr.runId) 等待人工审批（按钮：\(appr.approvalButtons.joined(separator: "/"))），请先转交用户拍板再调用 continue(approve)。")
            }
            if !global.backgroundCompletedRuns.isEmpty || global.unharvestedDoneRuns > 0 {
                let ids = global.backgroundCompletedRuns.map(\.runId)
                let count = max(ids.count, global.unharvestedDoneRuns)
                digestParts.append("global-done:\(ids.joined(separator: ","))")
                globalParts.append("[gdd] 离线期间后台已完成 \(count) 个槽位任务（\(ids.joined(separator: ", "))）待验收，请调用 inspect/continue 查看结果。")
            }
            if !globalParts.isEmpty {
                globalDigest = digestParts.joined(separator: "+")
                globalHint = globalParts.joined(separator: " ")
            }
        }

        var hint: String? = nil
        var digestKey = ""
        var stickyDirty = cls.hasAtG

        if let appr = attention.approvalRuns.first {
            digestKey = "approval:\(appr.runId)"
            hint = "[gdd] 桌面端任务 \(appr.runId) 等待人工审批（按钮：\(appr.approvalButtons.joined(separator: "/"))），请先转交用户拍板再调用 continue(approve)。"
        } else if attention.unharvestedDoneRuns > 0 {
            digestKey = "unharvested:\(attention.unharvestedDoneRuns)"
            hint = "[gdd] 桌面端有 \(attention.unharvestedDoneRuns) 个已完成槽位产物待回收，请调用 inspect/continue 读取验收。"
        } else if cls.hasAtG {
            sticky.stickyActive = true
            sticky.phase = cls.hasGrillMe ? "explore" : "build"
            sticky.updatedAt = now
            if cls.hasSwarm {
                digestKey = "atg-swarm:\(fnv1a64Hex(userInput)):\(idleSlots):\(totalSlots):\(queuedCount)"
                hint = "[gdd] 检测到 @g + /swarm（桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)，\(profile.rawValue) 档）。请将独立重活分片优先直调 dispatch 映射到桌面端本地槽位（满槽自动排队），勿全开云端蜂群空烧；严禁私传 Hydrogen/low。"
            } else if cls.hasGrillMe {
                digestKey = "atg-grill:\(fnv1a64Hex(userInput)):\(idleSlots):\(totalSlots):\(queuedCount)"
                hint = "[gdd] 检测到 @g + /grill-me（桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)，\(profile.rawValue) 档）。先收敛关键拍板问题，定稿后直调 dispatch 整包入槽交付，严禁私传 Hydrogen/low。"
            } else {
                digestKey = "atg:\(fnv1a64Hex(userInput)):\(idleSlots):\(totalSlots):\(queuedCount)"
                hint = "[gdd] 桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)（\(profile.rawValue) 档，免建子代理直调 dispatch）。限 2 步定界后整包入槽/并发派单（满槽自动入队），严禁私传 Hydrogen/low 降档。"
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
                digestKey = "sticky-heavy:\(fnv1a64Hex(userInput)):\(idleSlots):\(totalSlots):\(queuedCount)"
                hint = "[gdd] 本会话已启用桌面端协同且命中重活（空闲槽位 \(idleSlots)/\(totalSlots)\(queueNote)，\(profile.rawValue) 档）。请限 2 步定界后直调 dispatch 整包派发桌面端，勿私自降档。"
            } else if sticky.phase != "finalize" && !cls.isQuickExempt {
                digestKey = "sticky:\(sticky.lastRunId ?? "none"):\(idleSlots):\(totalSlots):\(queuedCount)"
                hint = "[gdd] 本会话已启用桌面端粘性协同（空闲槽位 \(idleSlots)/\(totalSlots)\(queueNote)），重活与多轮迭代请继续直调 dispatch 优先派发桌面端，勿私自降档。"
            }
        } else if proactiveEnabled && cls.isHeavy && idleSlots > 0 {
            digestKey = "heavy:\(fnv1a64Hex(userInput)):\(idleSlots):\(totalSlots):\(queuedCount)"
            hint = "[gdd] 命中重活且桌面端有 \(idleSlots)/\(totalSlots) 空闲槽位\(queueNote)（\(profile.rawValue) 档）。免建子代理，限 2 步定界后优先直调 dispatch 整包派发；若确不适合外包，须先用一句话说明原因。"
        }

        let shouldEmitGlobal = (globalHint != nil && !globalDigest.isEmpty && sticky.lastGlobalDigest != globalDigest)
        let shouldEmitLocal = (hint != nil && !digestKey.isEmpty && sticky.lastDigest != digestKey)
        var emittedParts: [String] = []
        if shouldEmitGlobal, let gHint = globalHint {
            emittedParts.append(gHint)
            sticky.lastGlobalDigest = globalDigest
            if hint == nil {
                sticky.lastDigest = globalDigest
            }
            stickyDirty = true
        }
        if shouldEmitLocal, let lHint = hint {
            emittedParts.append(lHint)
            sticky.lastDigest = digestKey
            stickyDirty = true
        }

        // Lazy RW upgrade ONLY when recording human turn intent or sticky state transitions.
        if hasExplicitTurnIntent || stickyDirty {
            if let rw = writableLedger(for: ledger, stateDir: stateDir) {
                try? rw.upsertTurnIntent(TurnIntentRecord(
                    conversationId: convId,
                    allowDowngrade: bracket.allowDowngrade,
                    explicitModel: bracket.model,
                    explicitLevel: bracket.level,
                    updatedAt: now,
                    expiresAt: now + 600
                ))
                if stickyDirty {
                    sticky.updatedAt = now
                    try? rw.upsertStickySession(sticky)
                }
            }
        }

        if !emittedParts.isEmpty {
            return injectSystemMessage(emittedParts.joined(separator: " "))
        }
        return encodeJSON(.object([:]))
    }

    private static func handleCodexUserPrompt(
        sessionId: String,
        prompt: String,
        ledger: LedgerStore
    ) -> Data {
        let now = Date().timeIntervalSince1970
        let bracket = CommandParser.extractHumanBracketOverride(from: prompt)
        try? ledger.upsertTurnIntent(TurnIntentRecord(
            conversationId: sessionId,
            allowDowngrade: bracket.allowDowngrade,
            explicitModel: bracket.model,
            explicitLevel: bracket.level,
            updatedAt: now,
            expiresAt: now + 1800
        ))
        return encodeJSON(.object([:]))
    }

    /// Precision Codex Stop hook:
    /// 1. Intercepts `needs_approval` and unharvested `done` slot runs (including live `STATUS.json` peek).
    /// 2. Intercepts partial-batch abandonment: when THIS exact Codex `session_id` has >=1 completed sibling
    ///    AND >=1 still-running/queued sibling (same `batch_id` within 45m, or dual-dispatch within 30m),
    ///    blocks early stop and directs Codex to finish waiting via a single long MCP `continue(wait)` call.
    /// 3. Never blocks when 0 tasks in the session have finished yet (allows intentional background detach chat)
    ///    and respects `stop_hook_active` + digest deduplication so it can never loop.
    /// Pure `SQLITE_OPEN_READONLY` WAL status inspection helper (zero socket, zero AppKit, zero AX).
    public static func inspectReadOnlySummary(
        stateDir: URL? = nil,
        sessionId: String? = nil
    ) -> QuickAttentionSummary {
        guard let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
            return QuickAttentionSummary(approvalRuns: [], unharvestedDoneRuns: 0)
        }
        return ro.quickAttentionSummary(sessionId: sessionId)
    }

    private static func writableLedger(for ledger: LedgerStore?, stateDir: URL?) -> LedgerStore? {
        if let ledger, !ledger.isReadOnly { return ledger }
        return try? LedgerStore.persistent(stateDir: stateDir, busyTimeoutMs: 50)
    }

    private static func handleCodexStop(
        sessionId: String,
        ledger: LedgerStore,
        stateDir: URL?,
        slotsRoot: URL?
    ) -> Data {
        let now = Date().timeIntervalSince1970
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)

        // 1. Check strictly session-scoped runs (`session_id = ?`, zero cross-client leakage).
        let recent = ledger.recentSessionRuns(sessionId: sessionId, sinceEpoch: now - 2700, limit: 24)
        guard !recent.isEmpty else {
            return encodeJSON(.object([:]))
        }

        // Peek live STATUS.json (<0.2ms) for running slot tasks belonging to this Codex session.
        var virtualCompletedIds: Set<String> = []
        var attentionRecord: RunRecord? = recent.first {
            !$0.notifiedStop && ($0.status == .needsApproval || ($0.status == .done && $0.strategy.usesSlot && (!$0.harvested || $0.backgroundCompleted)))
        }

        if attentionRecord == nil {
            for r in recent where r.status == .running && r.strategy.usesSlot {
                guard let folder = r.folder,
                      let beacon = ws.readValidBeacon(slotPath: folder, expectedNonce: r.runNonce),
                      let st = beacon.status?.lowercased(),
                      st == "done" || st == "needs_approval" || st == "blocked" else {
                    continue
                }
                if st == "done" {
                    virtualCompletedIds.insert(r.runId)
                }
                var virtualRec = r
                virtualRec.status = (st == "done") ? .done : .needsApproval
                if st != "done" {
                    virtualRec.approvalButtons = beacon.blockingIssues ?? []
                }
                attentionRecord = virtualRec
                break
            }
        }

        var sticky = ledger.getStickySession(sessionId) ?? SessionStickyRecord(
            conversationId: sessionId, stickyActive: true, lastRunId: recent.first?.runId, lastSlotId: recent.first?.slotId,
            lastDigest: nil, lastStopDigest: nil, phase: "build", midTurnKey: nil, updatedAt: now
        )

        if let first = attentionRecord {
            let digest = "codex:\(first.runId):\(first.status.rawValue):\(first.harvested)"
            if sticky.lastStopDigest == digest {
                return encodeJSON(.object([:]))
            }
            sticky.lastStopDigest = digest
            sticky.updatedAt = now
            guard let rw = writableLedger(for: ledger, stateDir: stateDir),
                  (try? rw.upsertStickySession(sticky)) != nil else {
                // Fail-open when 50ms write lock times out so dedup failure can never cause repeated stop blocks.
                return encodeJSON(.object([:]))
            }
            _ = try? rw.mutateRun(first.runId) { $0.notifiedStop = true }

            let reason: String
            if first.status == .needsApproval {
                reason = "桌面端任务 \(first.runId) 触发了人工审批（按钮：\(first.approvalButtons.joined(separator: "/"))），请先将审批内容与选项转交用户确认后再结束。"
            } else {
                reason = "桌面端槽位任务 \(first.runId) 已完成但尚未验收回收，请调用 continue(action: \"harvest\", job_id: \"\(first.runId)\") 读取产物并核对后再回复用户。"
            }
            return encodeJSON(.object([
                "decision": .string("block"),
                "reason": .string(reason),
            ]))
        }

        // 2. Precision partial-batch sibling check:
        //    Block ONLY when >=1 sibling already finished AND >=1 sibling is still running/queued.
        var pendingIds: [String] = []
        var completedCount = 0

        // Check grouped batches first (within 45m window).
        let byBatch = Dictionary(grouping: recent.filter { $0.batchId != nil }, by: { $0.batchId! })
        for (_, group) in byBatch {
            let active = group.filter { ($0.status == .running || $0.status == .queued) && !virtualCompletedIds.contains($0.runId) }
            let finished = group.filter { $0.status == .done || $0.status == .failed || virtualCompletedIds.contains($0.runId) }
            if !active.isEmpty && !finished.isEmpty {
                completedCount += finished.count
                for a in active where !pendingIds.contains(a.runId) {
                    pendingIds.append(a.runId)
                }
            }
        }

        // Also cover separate parallel `dispatch` calls launched together within <=60s of each other
        // (avoids falsely blocking an unrelated quick Ask sent minutes after a detached build).
        if pendingIds.isEmpty {
            let windowRuns = recent.filter { $0.createdAt >= (now - 1800) || $0.updatedAt >= (now - 1800) }
            let active = windowRuns.filter { ($0.status == .running || $0.status == .queued) && !virtualCompletedIds.contains($0.runId) }
            let doneRuns = windowRuns.filter { $0.status == .done || virtualCompletedIds.contains($0.runId) }
            let pairedActive = active.filter { act in
                doneRuns.contains { done in abs(act.createdAt - done.createdAt) <= 60.0 }
            }
            if !pairedActive.isEmpty {
                let pairedDone = doneRuns.filter { done in
                    pairedActive.contains { act in abs(act.createdAt - done.createdAt) <= 60.0 }
                }
                completedCount = pairedDone.count
                pendingIds = pairedActive.map(\.runId)
            }
        }

        guard !pendingIds.isEmpty else {
            return encodeJSON(.object([:]))
        }

        let sortedPending = pendingIds.sorted()
        let digest = "codex-partial:\(completedCount):\(sortedPending.joined(separator: ","))"
        if sticky.lastStopDigest == digest {
            return encodeJSON(.object([:]))
        }
        sticky.lastStopDigest = digest
        sticky.updatedAt = now
        guard let rw = writableLedger(for: ledger, stateDir: stateDir),
              (try? rw.upsertStickySession(sticky)) != nil else {
            return encodeJSON(.object([:]))
        }

        let quoted = sortedPending.map { "\"\($0)\"" }.joined(separator: ", ")
        let reason = "本会话多路并发任务尚未全部完成：已有 \(completedCount) 路结束，但仍有 \(sortedPending.count) 路正在运行/排队（\(sortedPending.joined(separator: ", "))）。请先调用单条 MCP 工具 `continue(action: \"wait\", job_ids: [\(quoted)], wait_mode: \"all\", wait_seconds: 1500)` 零轮询一口气等齐全部并发路（直到 `all_terminal: true`），汇总比对全部结果后再回复用户，勿提前结束会话。"
        return encodeJSON(.object([
            "decision": .string("block"),
            "reason": .string(reason),
        ]))
    }

    private static func handleStop(_ input: [String: JSONValue], ledger: LedgerStore, stateDir: URL?, slotsRoot: URL?) -> Data {
        let convId = input["conversationId"]?.stringValue ?? "default"
        // Strictly isolate Stop hook attention queries to the current conversationId.
        var attention = ledger.unnotifiedAttentionRuns(sessionId: convId)

        // Peek `STATUS.json` (<0.2ms) for detached running slot runs of this session
        // so completed or needs_approval slots surface even before `continue` or `gdd wait` runs.
        if attention.isEmpty {
            let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)
            for runningSlot in ledger.runningSlotRuns(sessionId: convId) {
                guard let folder = runningSlot.folder,
                      let beacon = ws.readValidBeacon(slotPath: folder, expectedNonce: runningSlot.runNonce),
                      let st = beacon.status?.lowercased(),
                      st == "done" || st == "needs_approval" || st == "blocked" else {
                    continue
                }
                var virtualRec = runningSlot
                virtualRec.status = (st == "done") ? .done : .needsApproval
                if st != "done" {
                    virtualRec.approvalButtons = beacon.blockingIssues ?? []
                }
                attention.append(virtualRec)
                break
            }
        }
        guard let first = attention.first else {
            return encodeJSON(.object(["decision": .string("stop")]))
        }

        let digest = "\(first.runId):\(first.status.rawValue):\(first.harvested)"
        var sticky = ledger.getStickySession(convId) ?? SessionStickyRecord(
            conversationId: convId, stickyActive: true, lastRunId: first.runId, lastSlotId: first.slotId,
            lastDigest: nil, lastStopDigest: nil, phase: "build", midTurnKey: nil, updatedAt: Date().timeIntervalSince1970
        )
        if sticky.lastStopDigest == digest {
            return encodeJSON(.object(["decision": .string("stop")]))
        }

        sticky.lastStopDigest = digest
        sticky.updatedAt = Date().timeIntervalSince1970
        guard let rw = writableLedger(for: ledger, stateDir: stateDir),
              (try? rw.upsertStickySession(sticky)) != nil else {
            // Fail-open when 50ms write lock times out so host never enters an unrecorded repeat-intercept loop.
            return encodeJSON(.object(["decision": .string("stop")]))
        }
        _ = try? rw.mutateRun(first.runId) { $0.notifiedStop = true }

        let msg: String
        if first.status == .needsApproval {
            msg = "桌面端任务 \(first.runId) 触发了人工审批（按钮：\(first.approvalButtons.joined(separator: "/"))），请先将审批内容与选项转交用户确认后再结束。"
        } else {
            msg = "桌面端槽位任务 \(first.runId) 已完成且尚未验收回收，请调用 inspect/continue 核查产物后回复用户。"
        }
        return encodeJSON(.object([
            "decision": .string("continue"),
            "reason": .string(msg),
        ]))
    }

    private static func injectSystemMessage(_ text: String) -> Data {
        encodeJSON(.object([
            "injectSteps": .array([
                .object([
                    "systemMessage": .object([
                        "systemMessage": .string(text),
                    ]),
                ]),
            ]),
        ]))
    }

    private static func fnv1a64Hex(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for b in text.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }

    private static func encodeJSON(_ value: JSONValue) -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard var data = try? enc.encode(value) else { return Data("{}\n".utf8) }
        data.append(0x0A)
        return data
    }
}
