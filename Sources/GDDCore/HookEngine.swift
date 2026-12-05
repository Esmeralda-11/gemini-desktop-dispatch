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

        let resolvedEvent = (inputObj["hookEventName"]?.stringValue ?? eventName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Execute zero-DB fast-exit checks before opening SQLite.
        switch resolvedEvent {
        case "pretooluse", "pre_tool_use":
            return encodeJSON(.object(["decision": .string("ask")]))

        case "preinvocation", "pre_invocation":
            let invNum = inputObj["invocationNum"]?.intValue ?? 0
            guard invNum == 0 || invNum == 4 else { return encodeJSON(.object([:])) }
            let userInput = (inputObj["lastUserInput"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !userInput.isEmpty else { return encodeJSON(.object([:])) }
            guard let ledger = try? LedgerStore.persistent(stateDir: stateDir, busyTimeoutMs: 50) else {
                return encodeJSON(.object([:]))
            }
            return handlePreInvocation(inputObj, invNum: invNum, userInput: userInput, ledger: ledger, stateDir: stateDir, slotsRoot: slotsRoot)

        case "stop":
            if inputObj["continuationActive"]?.boolValue == true {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            let reason = (inputObj["terminationReason"]?.stringValue ?? "").uppercased()
            if reason == "USER_CANCELED" || reason == "ERROR" || reason == "MAX_INVOCATIONS" || reason == "MAX_FORCED_INVOCATIONS" {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            guard let ledger = try? LedgerStore.persistent(stateDir: stateDir, busyTimeoutMs: 50) else {
                return encodeJSON(.object(["decision": .string("stop")]))
            }
            return handleStop(inputObj, ledger: ledger, slotsRoot: slotsRoot)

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
        ledger: LedgerStore,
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

        let ws = WorkspaceEngine(ledger: ledger, slotsRoot: slotsRoot ?? GDDPaths.defaultSlotsRootURL)
        let idleSlots = ws.idleSlotCount()

        var sticky = ledger.getStickySession(convId) ?? SessionStickyRecord(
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
            guard proactiveEnabled && !cls.isFinalize && !cls.isQuickExempt && idleSlots > 0 else {
                return encodeJSON(.object([:]))
            }
            if ledger.hasRecentRun(sessionId: convId, sinceEpoch: now - 600) {
                return encodeJSON(.object([:]))
            }
            // Deterministic FNV-1a prompt hash guarantees one mid-turn reminder per unique user prompt.
            let turnKey = "mid:\(fnv1a64Hex(userInput))"
            guard sticky.midTurnKey != turnKey else { return encodeJSON(.object([:])) }
            sticky.midTurnKey = turnKey
            sticky.updatedAt = now
            try? ledger.upsertStickySession(sticky)
            let midHint = "[gdd] 本轮已连续执行 5 步且桌面端 \(idleSlots)/4 槽位空闲（\(profile.rawValue) 档）。若后续仍需写长报告/原型/多文件改造或深度盲审，请立即免建子代理直调 dispatch 整包转交桌面端。"
            return injectSystemMessage(midHint)
        }

        // MARK: Stage 1 — First Model Step (`invocationNum == 0`)
        let bracket = CommandParser.extractHumanBracketOverride(from: userInput)
        try? ledger.upsertTurnIntent(TurnIntentRecord(
            conversationId: convId,
            allowDowngrade: bracket.allowDowngrade,
            explicitModel: bracket.model,
            explicitLevel: bracket.level,
            updatedAt: now,
            expiresAt: now + 600
        ))

        // Session-scoped SQL aggregate check (avoids deserializing historical run rows).
        let attention = ledger.quickAttentionSummary(sessionId: convId)

        var hint: String? = nil
        var digestKey = ""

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
                digestKey = "atg-swarm:\(fnv1a64Hex(userInput)):\(idleSlots)"
                hint = "[gdd] 检测到 @g + /swarm（桌面端 \(idleSlots)/4 槽位空闲，\(profile.rawValue) 档）。请将独立重活分片优先直调 dispatch 映射到桌面端本地槽位，勿全开云端蜂群空烧；严禁私传 Hydrogen/low。"
            } else if cls.hasGrillMe {
                digestKey = "atg-grill:\(fnv1a64Hex(userInput)):\(idleSlots)"
                hint = "[gdd] 检测到 @g + /grill-me（桌面端 \(idleSlots)/4 槽位空闲，\(profile.rawValue) 档）。先收敛关键拍板问题，定稿后直调 dispatch 整包入槽交付，严禁私传 Hydrogen/low。"
            } else {
                digestKey = "atg:\(fnv1a64Hex(userInput)):\(idleSlots)"
                hint = "[gdd] 桌面端 \(idleSlots)/4 槽位空闲（\(profile.rawValue) 档，免建子代理直调 dispatch）。限 2 步定界后整包入槽/并发派单，严禁私传 Hydrogen/low 降档。"
            }
        } else if sticky.stickyActive {
            if cls.isFinalize && !cls.isHeavy {
                sticky.phase = "finalize"
                sticky.updatedAt = now
                try? ledger.upsertStickySession(sticky)
                return encodeJSON(.object([:]))
            } else if cls.isHeavy {
                sticky.phase = "build"
                sticky.updatedAt = now
                digestKey = "sticky-heavy:\(fnv1a64Hex(userInput)):\(idleSlots)"
                hint = "[gdd] 本会话已启用桌面端协同且命中重活（空闲槽位 \(idleSlots)/4，\(profile.rawValue) 档）。请限 2 步定界后直调 dispatch 整包派发桌面端，勿私自降档。"
            } else if sticky.phase != "finalize" && !cls.isQuickExempt {
                digestKey = "sticky:\(sticky.lastRunId ?? "none"):\(idleSlots)"
                hint = "[gdd] 本会话已启用桌面端粘性协同（空闲槽位 \(idleSlots)/4），重活与多轮迭代请继续直调 dispatch 优先派发桌面端，勿私自降档。"
            }
        } else if proactiveEnabled && cls.isHeavy && idleSlots > 0 {
            digestKey = "heavy:\(fnv1a64Hex(userInput)):\(idleSlots)"
            hint = "[gdd] 命中重活且桌面端有 \(idleSlots)/4 空闲槽位（\(profile.rawValue) 档）。免建子代理，限 2 步定界后优先直调 dispatch 整包派发；若确不适合外包，须先用一句话说明原因。"
        }

        if let hint, digestKey != sticky.lastDigest {
            sticky.lastDigest = digestKey
            sticky.updatedAt = now
            try? ledger.upsertStickySession(sticky)
            return injectSystemMessage(hint)
        }

        if cls.hasAtG { try? ledger.upsertStickySession(sticky) }
        return encodeJSON(.object([:]))
    }

    private static func handleStop(_ input: [String: JSONValue], ledger: LedgerStore, slotsRoot: URL?) -> Data {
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
        try? ledger.upsertStickySession(sticky)
        _ = try? ledger.mutateRun(first.runId) { $0.notifiedStop = true }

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
