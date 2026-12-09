import Foundation

/// Pure read-only WAL fast-path lifecycle hook engine (`gdd hook <event>`):
/// - 3~5ms exit, zero socket connection, zero AppKit loading, zero AX calls.
/// - Strictly `SQLITE_OPEN_READONLY` on `gdd.sqlite3` (single-writer WAL principle: `gdd hook` NEVER writes to SQLite!).
/// - Deduplicates hints/stop intercepts and records human `@g[...]` bracket intents via lightweight independent `hook_state.json`.
public enum HookEngine {
    private static let quickExemptCues: [String] = [
        "什么时间", "谁操作", "查一下", "看一下状态", "翻译这句", "什么意思", "怎么读", "状态", "看板",
    ]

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
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        switch resolvedEvent {
        case "pretooluse", "pre_tool_use":
            return encodeJSON(.object(["decision": .string("ask")]))

        case "codex-prompt", "codex_prompt", "userpromptsubmit", "user_prompt_submit":
            let sessionId = (inputObj["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sessionId.isEmpty else { return encodeJSON(.object([:])) }
            let promptText = (inputObj["prompt"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let now = Date().timeIntervalSince1970
            let bracket = CommandParser.extractHumanBracketOverride(from: promptText)
            HookStateStore.mutate(stateDir: stateDir, now: now) { state in
                state.turnIntents[sessionId] = TurnIntentRecord(
                    conversationId: sessionId,
                    allowDowngrade: bracket.allowDowngrade,
                    explicitModel: bracket.model,
                    explicitLevel: bracket.level,
                    updatedAt: now,
                    expiresAt: now + 1800
                )
            }
            return encodeJSON(.object([:]))

        case "preinvocation", "pre_invocation":
            let invNum = inputObj["invocationNum"]?.intValue ?? 0
            guard invNum == 0 || invNum == 4 else { return encodeJSON(.object([:])) }
            let userInput = (inputObj["lastUserInput"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !userInput.isEmpty else { return encodeJSON(.object([:])) }
            let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50)
            if invNum == 4 && roLedger == nil { return encodeJSON(.object([:])) }
            return handlePreInvocation(inputObj, invNum: invNum, userInput: userInput, ledger: roLedger, stateDir: stateDir)

        case "codex-stop", "codex_stop":
            if inputObj["stop_hook_active"]?.boolValue == true { return encodeJSON(.object([:])) }
            let sessionId = (inputObj["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sessionId.isEmpty,
                  let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
                return encodeJSON(.object([:]))
            }
            return handleCodexStop(sessionId: sessionId, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)

        case "stop":
            if isCodexSchema {
                if inputObj["stop_hook_active"]?.boolValue == true { return encodeJSON(.object([:])) }
                let sessionId = (inputObj["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sessionId.isEmpty,
                      let roLedger = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
                    return encodeJSON(.object([:]))
                }
                return handleCodexStop(sessionId: sessionId, ledger: roLedger, stateDir: stateDir, slotsRoot: slotsRoot)
            }
            if inputObj["continuationActive"]?.boolValue == true {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            let reason = (inputObj["terminationReason"]?.stringValue ?? "").uppercased()
            if ["USER_CANCELED", "ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS"].contains(reason) {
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

    public static func inspectReadOnlySummary(stateDir: URL? = nil, sessionId: String? = nil) -> QuickAttentionSummary {
        guard let ro = LedgerStore.openReadOnlyIfPresent(stateDir: stateDir, busyTimeoutMs: 50) else {
            return QuickAttentionSummary(approvalRuns: [], pendingDeliveryRuns: 0)
        }
        return ro.quickAttentionSummary(sessionId: sessionId)
    }

    internal static func classifyUserPrompt(_ userInput: String) -> (
        hasAtG: Bool, hasSwarm: Bool, hasGrillMe: Bool,
        isFinalize: Bool, isQuickExempt: Bool, isHeavy: Bool
    ) {
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let hasAtG = RouteCompiler.containsStandaloneAtG(trimmed)
        let hasSwarm = lower.contains("/swarm")
        let hasGrillMe = lower.contains("/grill-me")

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
        let isFinalize = !hasAtG && (isDecisionReply || (isShortConfirm && !directHit && !compositeHit))
        let isQuickExempt = !hasAtG && !directHit && !delivHit && trimmed.count < 80
            && (quickExemptCues.contains { lower.contains($0) } || trimmed.count < 24)
        let isLongNonConfirm = trimmed.count > 220 && !isFinalize && (actionHit || delivHit || directHit)
        let isHeavy = !trimmed.isEmpty && !isQuickExempt && !isFinalize && (directHit || compositeHit || isLongNonConfirm)
        return (hasAtG, hasSwarm, hasGrillMe, isFinalize, isQuickExempt, isHeavy)
    }

    private static func loadMergedSticky(convId: String, ledger: LedgerStore?, stateDir: URL?, now: Double) -> SessionStickyRecord {
        if let ledger, let s = ledger.getStickySession(convId) { return s }
        if let s = HookStateStore.load(stateDir: stateDir).stickySessions[convId] { return s }
        return SessionStickyRecord(conversationId: convId, stickyActive: false, phase: "explore", updatedAt: now)
    }

    private static func handlePreInvocation(
        _ input: [String: JSONValue],
        invNum: Int,
        userInput: String,
        ledger: LedgerStore?,
        stateDir: URL?
    ) -> Data {
        let now = Date().timeIntervalSince1970
        let convId = input["conversationId"]?.stringValue ?? "default"
        let profile = ProfileStore.load(stateDir: stateDir)
        let envProactive = ProcessInfo.processInfo.environment["GDD_PROACTIVE_HOOK"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proactiveEnabled = (envProactive == "1" || envProactive?.lowercased() == "true")
            || (envProactive != "0" && envProactive?.lowercased() != "false" && profile == .power)
        let cls = classifyUserPrompt(userInput)

        let loadedSlots = ledger?.loadAllSlots() ?? []
        let totalSlots = loadedSlots.isEmpty ? WorkspaceEngine.defaultSlotCount : max(1, loadedSlots.count)
        let idleSlots = loadedSlots.isEmpty
            ? WorkspaceEngine.defaultSlotCount
            : loadedSlots.filter { $0.status == "idle" || $0.isExpired(at: now) }.count
        let queuedCount = ledger?.queuedRunCount() ?? 0
        let queueNote = queuedCount > 0 ? "，排队 \(queuedCount)" : ""

        var sticky = loadMergedSticky(convId: convId, ledger: ledger, stateDir: stateDir, now: now)
        if sticky.stickyActive && (now - sticky.updatedAt) > 1800 && !cls.hasAtG {
            sticky.stickyActive = false
            sticky.phase = "explore"
        }

        if invNum == 4 {
            guard let roLedger = ledger,
                  proactiveEnabled && !cls.isFinalize && !cls.isQuickExempt && idleSlots > 0,
                  !roLedger.hasRecentRun(sessionId: convId, sinceEpoch: now - 600) else {
                return encodeJSON(.object([:]))
            }
            let turnKey = "mid:\(fnv1a64Hex(userInput))"
            guard sticky.midTurnKey != turnKey else { return encodeJSON(.object([:])) }
            sticky.midTurnKey = turnKey
            sticky.updatedAt = now
            let frozenSticky = sticky
            HookStateStore.mutate(stateDir: stateDir, now: now) { $0.stickySessions[convId] = frozenSticky }
            return injectSystemMessage("[gdd] 本轮已连续执行 5 步且桌面端 \(idleSlots)/\(totalSlots) 槽位空闲\(queueNote)（\(profile.rawValue) 档）。若后续仍需写长报告/原型/多文件改造或深度盲审，请立即免建子代理直调 dispatch 整包转交桌面端。")
        }

        let bracket = CommandParser.extractHumanBracketOverride(from: userInput)
        let hasExplicitTurnIntent = cls.hasAtG || bracket.allowDowngrade || bracket.model != nil || bracket.level != nil

        let attention = ledger?.quickAttentionSummary(sessionId: convId) ?? QuickAttentionSummary(approvalRuns: [], pendingDeliveryRuns: 0)
        var globalHint: String?
        var globalDigest = ""
        if let roLedger = ledger, attention.approvalRuns.isEmpty && attention.pendingDeliveryRuns == 0 {
            let global = roLedger.pendingAttentionRuns(sessionId: nil, sinceEpoch: now - 86_400, limit: 5)
            var globalParts: [String] = [], digestParts: [String] = []
            if let appr = global.approvalRuns.first {
                digestParts.append("global-approval:\(global.approvalRuns.map(\.runId).joined(separator: ","))")
                globalParts.append("[gdd] 后台任务 \(appr.runId) 等待人工审批（按钮：\(appr.approvalButtons.joined(separator: "/"))），请先转交用户拍板再调用 continue(approve)。")
            }
            if !global.pendingDeliveryRuns.isEmpty {
                let ids = global.pendingDeliveryRuns.map(\.runId)
                digestParts.append("global-done:\(ids.joined(separator: ","))")
                globalParts.append("[gdd] 离线期间后台已完成 \(ids.count) 个任务（\(ids.joined(separator: ", "))）待验收，请调用 inspect/continue 查看结果。")
            }
            if !globalParts.isEmpty {
                globalDigest = digestParts.joined(separator: "+")
                globalHint = globalParts.joined(separator: " ")
            }
        }

        var hint: String?
        var digestKey = ""
        var stickyDirty = cls.hasAtG

        if let appr = attention.approvalRuns.first {
            digestKey = "approval:\(appr.runId)"
            hint = "[gdd] 桌面端任务 \(appr.runId) 等待人工审批（按钮：\(appr.approvalButtons.joined(separator: "/"))），请先转交用户拍板再调用 continue(approve)。"
        } else if attention.pendingDeliveryRuns > 0 {
            digestKey = "pending:\(attention.pendingDeliveryRuns)"
            hint = "[gdd] 桌面端有 \(attention.pendingDeliveryRuns) 个已完成产物待交付验收，请调用 inspect/continue 读取结果。"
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

        var emittedParts: [String] = []
        if let gHint = globalHint, !globalDigest.isEmpty, sticky.lastGlobalDigest != globalDigest {
            emittedParts.append(gHint)
            sticky.lastGlobalDigest = globalDigest
            if hint == nil { sticky.lastDigest = globalDigest }
            stickyDirty = true
        }
        if let lHint = hint, !digestKey.isEmpty, sticky.lastDigest != digestKey {
            emittedParts.append(lHint)
            sticky.lastDigest = digestKey
            stickyDirty = true
        }

        if hasExplicitTurnIntent || stickyDirty {
            sticky.updatedAt = now
            let frozenSticky = sticky
            HookStateStore.mutate(stateDir: stateDir, now: now) { state in
                state.turnIntents[convId] = TurnIntentRecord(
                    conversationId: convId,
                    allowDowngrade: bracket.allowDowngrade,
                    explicitModel: bracket.model,
                    explicitLevel: bracket.level,
                    updatedAt: now,
                    expiresAt: now + 600
                )
                if stickyDirty {
                    state.stickySessions[convId] = frozenSticky
                }
            }
        }

        return emittedParts.isEmpty ? encodeJSON(.object([:])) : injectSystemMessage(emittedParts.joined(separator: " "))
    }

    private static func peekSlotBeaconRecord(for r: RunRecord, ws: WorkspaceEngine) -> (record: RunRecord, isDone: Bool)? {
        guard r.status == .running, r.strategy.usesSlot, let folder = r.folder,
              let beacon = ws.readValidBeacon(slotPath: folder, expectedNonce: r.runNonce),
              let st = beacon.status?.lowercased(),
              st == "done" || st == "needs_approval" || st == "blocked" else {
            return nil
        }
        var virtualRec = r
        if st == "done" {
            virtualRec.status = .done
            virtualRec.deliveryState = .pendingDelivery
            return (virtualRec, true)
        }
        virtualRec.status = .needsApproval
        virtualRec.approvalButtons = beacon.blockingIssues ?? []
        return (virtualRec, false)
    }

    private static func handleCodexStop(sessionId: String, ledger: LedgerStore, stateDir: URL?, slotsRoot: URL?) -> Data {
        let now = Date().timeIntervalSince1970
        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)
        let recent = ledger.recentSessionRuns(sessionId: sessionId, sinceEpoch: now - 2700, limit: 24)
        guard !recent.isEmpty else { return encodeJSON(.object([:])) }

        var virtualCompletedIds: Set<String> = []
        var attentionRecord: RunRecord? = recent.first {
            $0.status == .needsApproval || ($0.status == .done && $0.deliveryState == .pendingDelivery)
        }
        if attentionRecord == nil {
            for r in recent {
                if let peeked = peekSlotBeaconRecord(for: r, ws: ws) {
                    if peeked.isDone { virtualCompletedIds.insert(r.runId) }
                    attentionRecord = peeked.record
                    break
                }
            }
        }

        var sticky = loadMergedSticky(convId: sessionId, ledger: ledger, stateDir: stateDir, now: now)
        sticky.stickyActive = true

        if let first = attentionRecord {
            let digest = "codex:\(first.runId):\(first.status.rawValue):\(first.deliveryState.rawValue)"
            guard sticky.lastStopDigest != digest else { return encodeJSON(.object([:])) }
            sticky.lastStopDigest = digest
            sticky.updatedAt = now
            let frozenSticky = sticky
            HookStateStore.mutate(stateDir: stateDir, now: now) { $0.stickySessions[sessionId] = frozenSticky }

            let reason = (first.status == .needsApproval)
                ? "桌面端任务 \(first.runId) 触发了人工审批（按钮：\(first.approvalButtons.joined(separator: "/"))），请先将审批内容与选项转交用户确认后再结束。"
                : "桌面端任务 \(first.runId) 已完成待交付，请调用 continue(action: \"harvest\", job_id: \"\(first.runId)\") 读取结果并核对后再回复用户。"
            return encodeJSON(.object(["decision": .string("block"), "reason": .string(reason)]))
        }

        var pendingIds: [String] = []
        var completedCount = 0
        let byBatch = Dictionary(grouping: recent.filter { $0.batchId != nil }, by: { $0.batchId! })
        for (_, group) in byBatch {
            let active = group.filter { ($0.status == .running || $0.status == .queued) && !virtualCompletedIds.contains($0.runId) }
            let finished = group.filter { $0.status == .done || $0.status == .failed || virtualCompletedIds.contains($0.runId) }
            if !active.isEmpty && !finished.isEmpty {
                completedCount += finished.count
                for a in active where !pendingIds.contains(a.runId) { pendingIds.append(a.runId) }
            }
        }
        if pendingIds.isEmpty {
            let windowRuns = recent.filter { $0.createdAt >= (now - 1800) || $0.updatedAt >= (now - 1800) }
            let active = windowRuns.filter { ($0.status == .running || $0.status == .queued) && !virtualCompletedIds.contains($0.runId) }
            let doneRuns = windowRuns.filter { $0.status == .done || virtualCompletedIds.contains($0.runId) }
            let pairedActive = active.filter { act in doneRuns.contains { abs(act.createdAt - $0.createdAt) <= 60.0 } }
            if !pairedActive.isEmpty {
                completedCount = doneRuns.filter { d in pairedActive.contains { abs($0.createdAt - d.createdAt) <= 60.0 } }.count
                pendingIds = pairedActive.map(\.runId)
            }
        }

        guard !pendingIds.isEmpty else { return encodeJSON(.object([:])) }
        let sortedPending = pendingIds.sorted()
        let digest = "codex-partial:\(completedCount):\(sortedPending.joined(separator: ","))"
        guard sticky.lastStopDigest != digest else { return encodeJSON(.object([:])) }
        sticky.lastStopDigest = digest
        sticky.updatedAt = now
        let frozenSticky = sticky
        HookStateStore.mutate(stateDir: stateDir, now: now) { $0.stickySessions[sessionId] = frozenSticky }

        let quoted = sortedPending.map { "\"\($0)\"" }.joined(separator: ", ")
        let reason = "本会话多路并发任务尚未全部完成：已有 \(completedCount) 路结束，但仍有 \(sortedPending.count) 路正在运行/排队（\(sortedPending.joined(separator: ", "))）。请先调用单条 MCP 工具 `continue(action: \"wait\", job_ids: [\(quoted)], wait_mode: \"all\", wait_seconds: 1500)` 零轮询一口气等齐全部并发路（直到 `all_terminal: true`），汇总比对全部结果后再回复用户，勿提前结束会话。"
        return encodeJSON(.object(["decision": .string("block"), "reason": .string(reason)]))
    }

    private static func handleStop(_ input: [String: JSONValue], ledger: LedgerStore, stateDir: URL?, slotsRoot: URL?) -> Data {
        let now = Date().timeIntervalSince1970
        let convId = input["conversationId"]?.stringValue ?? "default"
        let attn = ledger.pendingAttentionRuns(sessionId: convId, includeUnscopedNullSession: true, sinceEpoch: now - 3600, limit: 10)
        var candidates = attn.approvalRuns + attn.pendingDeliveryRuns

        if candidates.isEmpty {
            let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)
            for runningSlot in ledger.runningSlotRuns(sessionId: convId) {
                if let peeked = peekSlotBeaconRecord(for: runningSlot, ws: ws) {
                    candidates.append(peeked.record)
                    break
                }
            }
        }
        guard let first = candidates.first else {
            return encodeJSON(.object(["decision": .string("stop")]))
        }

        var sticky = loadMergedSticky(convId: convId, ledger: ledger, stateDir: stateDir, now: now)
        sticky.stickyActive = true
        let digest = "\(first.runId):\(first.status.rawValue):\(first.deliveryState.rawValue)"
        if sticky.lastStopDigest == digest {
            return encodeJSON(.object(["decision": .string("stop")]))
        }

        sticky.lastStopDigest = digest
        sticky.updatedAt = now
        let frozenSticky = sticky
        HookStateStore.mutate(stateDir: stateDir, now: now) { $0.stickySessions[convId] = frozenSticky }

        let msg = (first.status == .needsApproval)
            ? "桌面端任务 \(first.runId) 触发了人工审批（按钮：\(first.approvalButtons.joined(separator: "/"))），请先将审批内容与选项转交用户确认后再结束。"
            : "桌面端任务 \(first.runId) 已完成待交付，请调用 inspect/continue 核查结果后回复用户。"
        return encodeJSON(.object(["decision": .string("continue"), "reason": .string(msg)]))
    }

    private static func injectSystemMessage(_ text: String) -> Data {
        encodeJSON(.object(["injectSteps": .array([.object(["systemMessage": .object(["systemMessage": .string(text)])])])]))
    }

    private static func fnv1a64Hex(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for b in text.utf8 { hash ^= UInt64(b); hash = hash &* 1_099_511_628_211 }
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
