import Foundation
import Testing
@testable import GDDCore

@Suite("Cross-Session Cmd+Q Reconnect PreInvocation Broadcast, Pure Read-Only WAL & Stop Isolation")
struct HookReconnectTests {
    private func makeTempDir(_ prefix: String = "gdd-hook-reconnect") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func extractInjectedMessage(_ data: Data) throws -> String? {
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        return json["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue
    }

    @Test("Cmd+Q new conversationId receives 1-line PreInvocation broadcast for offline pendingDelivery runs, deduplicates via HookStateStore, and silences after continue() marks delivered")
    func crossSessionOfflineCompletedBroadcastDedupAndClear() async throws {
        let dir = try makeTempDir("gdd-reconnect-done")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970

        // 1. Seed offline pendingDelivery runs from `sess-before-quit`, plus an already-delivered Ask run and a >24h old run (both must be ignored!).
        try ledger.upsertRun(RunRecord(
            runId: "job-offline-1",
            conversationId: "conv-1",
            sessionId: "sess-before-quit",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            markdown: "Report 1 ready",
            createdAt: now - 300,
            updatedAt: now - 120
        ))
        try ledger.upsertRun(RunRecord(
            runId: "job-offline-2",
            conversationId: "conv-2",
            sessionId: "sess-before-quit",
            mode: .task,
            strategy: .slotGit,
            status: .done,
            deliveryState: .pendingDelivery,
            markdown: "Patch 2 ready",
            createdAt: now - 280,
            updatedAt: now - 60
        ))
        // Already-delivered Ask run (`deliveryState == .delivered`) MUST NOT trigger pending broadcast!
        try ledger.upsertRun(RunRecord(
            runId: "job-normal-ask",
            conversationId: "conv-ask",
            sessionId: "sess-before-quit",
            mode: .ask,
            strategy: .ask,
            status: .done,
            deliveryState: .delivered,
            markdown: "Quick answer",
            createdAt: now - 50,
            updatedAt: now - 40
        ))
        // Stale >24h pendingDelivery run MUST NOT trigger 24h fallback broadcast!
        try ledger.upsertRun(RunRecord(
            runId: "job-stale-48h",
            conversationId: "conv-old",
            sessionId: "sess-ancient",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            createdAt: now - 172_800,
            updatedAt: now - 172_800
        ))

        // 2. Reopen Antigravity with brand-new `conversationId: "sess-after-reopen"` -> Turn 1 emits exact 1-line notice!
        let preTurn1 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-after-reopen","invocationNum":0,"lastUserInput":"刚重开窗口，看一下刚才的进展"}"#.utf8)
        let rawMsg1 = try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preTurn1, stateDir: dir, slotsRoot: slots)
        )
        let msg1 = try #require(rawMsg1)
        #expect(!msg1.contains("\n"))
        #expect(msg1.contains("[gdd] 离线期间后台已完成 2 个任务"))
        #expect(msg1.contains("job-offline-2"))
        #expect(msg1.contains("job-offline-1"))
        #expect(!msg1.contains("job-normal-ask"))
        #expect(!msg1.contains("job-stale-48h"))
        #expect(ledger.getStickySession("sess-after-reopen")?.lastDigest == "global-done:job-offline-2,job-offline-1")

        // 3. Turn 2 in the SAME session (`sess-after-reopen`) MUST NOT repeat the broadcast (`HookStateStore` dedup!).
        let preTurn2 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-after-reopen","invocationNum":0,"lastUserInput":"顺便聊个普通小问题"}"#.utf8)
        let msg2 = try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preTurn2, stateDir: dir, slotsRoot: slots)
        )
        #expect(msg2 == nil)

        // 4. Stop hook in `sess-after-reopen` MUST remain strictly session-isolated (returns `decision: "stop"`, never hijacks!).
        let stopNewSess = Data(#"{"hookEventName":"Stop","conversationId":"sess-after-reopen","continuationActive":false,"terminationReason":"COMPLETED"}"#.utf8)
        let stopNewJSON = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopNewSess, stateDir: dir, slotsRoot: slots)
        )
        #expect(stopNewJSON["decision"]?.stringValue == "stop")

        // 5. Host agent consumes results via `ToolExecutor.execute(name: "continue", ...)` -> transitions `deliveryState` to `.delivered` so a 3rd fresh session stays silent!
        actor NoopDriver: GeminiDriving {
            func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
                DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
            }
            func submit(_ req: SubmitRequest) async throws -> SubmitResult { throw DriverError.notImplemented("unused") }
            func read(_ conv: ConversationRef) async throws -> TurnState { .done(markdown: "ok", steps: []) }
        }
        let exec = try ToolExecutor(
            driver: NoopDriver(),
            ledger: ledger,
            profileStateDir: dir,
            slotsRoot: slots
        )
        let consumed = await exec.execute(name: "continue", arguments: .object([
            "action": .string("wait"),
            "job_ids": .array([.string("job-offline-1"), .string("job-offline-2")]),
        ]))
        #expect(consumed.isError == false)
        #expect(ledger.getRun("job-offline-1")?.deliveryState == .delivered)
        #expect(ledger.getRun("job-offline-2")?.deliveryState == .delivered)

        let preSess3 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-third-clean","invocationNum":0,"lastUserInput":"你好"}"#.utf8)
        let msg3 = try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preSess3, stateDir: dir, slotsRoot: slots)
        )
        #expect(msg3 == nil)
    }

    @Test("Cross-session needs_approval surfaces 1-line PreInvocation approval prompt once on reconnect while Stop hook stays isolated to owning session")
    func crossSessionApprovalReconnectBroadcastAndStopIsolation() throws {
        let dir = try makeTempDir("gdd-reconnect-appr")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970
        try ledger.upsertRun(RunRecord(
            runId: "job-bg-appr-9",
            conversationId: "conv-appr-9",
            sessionId: "sess-old-owner",
            mode: .task,
            strategy: .slotPack,
            status: .needsApproval,
            slotId: "slot-2",
            approvalPrompt: "Allow network access?",
            approvalButtons: ["允许一次", "拒绝"],
            createdAt: now - 90,
            updatedAt: now - 30
        ))

        // 1. New session `sess-reconnected` PreInvocation surfaces 1-line cross-session approval alert once!
        let pre1 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-reconnected","invocationNum":0,"lastUserInput":"我回来了，看看后台状态"}"#.utf8)
        let rawAlert1 = try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: pre1, stateDir: dir, slotsRoot: slots)
        )
        let alert1 = try #require(rawAlert1)
        #expect(!alert1.contains("\n"))
        #expect(alert1 == "[gdd] 后台任务 job-bg-appr-9 等待人工审批（按钮：允许一次/拒绝），请先转交用户拍板再调用 continue(approve)。")

        // Deduplicated on Turn 2 of `sess-reconnected`!
        let pre2 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-reconnected","invocationNum":0,"lastUserInput":"好的稍等"}"#.utf8)
        #expect(try extractInjectedMessage(HookEngine.handleEvent(eventName: "PreInvocation", stdinData: pre2, stateDir: dir, slotsRoot: slots)) == nil)

        // 2. Stop hook in `sess-reconnected` MUST NOT intercept `sess-old-owner`'s approval!
        let stopOther = Data(#"{"hookEventName":"Stop","conversationId":"sess-reconnected","continuationActive":false,"terminationReason":"NO_TOOL_CALL"}"#.utf8)
        let stopOtherRes = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopOther, stateDir: dir, slotsRoot: slots)
        )
        #expect(stopOtherRes["decision"]?.stringValue == "stop")

        // 3. Owning session `sess-old-owner` Stop hook still intercepts once as expected!
        let stopOwner = Data(#"{"hookEventName":"Stop","conversationId":"sess-old-owner","continuationActive":false,"terminationReason":"NO_TOOL_CALL"}"#.utf8)
        let stopOwnerRes = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopOwner, stateDir: dir, slotsRoot: slots)
        )
        #expect(stopOwnerRes["decision"]?.stringValue == "continue")
        #expect(stopOwnerRes["reason"]?.stringValue?.contains("job-bg-appr-9") == true)
    }

    @Test("Background-harvested pendingDelivery Stop interception, sticky finalize preserving parallel globalHint, zero ping-pong via lastGlobalDigest, and inspect/no-arg continue delivery")
    func sameSessionStopAfterKeeperHarvestStickyFinalizeParallelGlobalHintAndNoPingPong() async throws {
        let dir = try makeTempDir("gdd-reconnect-wave2")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970

        // 1. Same-session Stop hook (Antigravity & Codex) intercepts background-harvested `.pendingDelivery` runs once via `lastStopDigest`!
        try ledger.upsertRun(RunRecord(
            runId: "job-same-sess-keeper",
            conversationId: "conv-same-1",
            sessionId: "sess-active-owner",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            markdown: "Keeper harvested result",
            createdAt: now - 120,
            updatedAt: now - 10
        ))
        #expect(ledger.quickAttentionSummary(sessionId: "sess-active-owner").pendingDeliveryRuns == 1)
        #expect(ledger.pendingAttentionRuns(sessionId: "sess-active-owner").pendingDeliveryRuns.map(\.runId) == ["job-same-sess-keeper"])

        let stopSame = Data(#"{"hookEventName":"Stop","conversationId":"sess-active-owner","continuationActive":false,"terminationReason":"COMPLETED"}"#.utf8)
        let stopSameJSON = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopSame, stateDir: dir, slotsRoot: slots)
        )
        #expect(stopSameJSON["decision"]?.stringValue == "continue")
        #expect(stopSameJSON["reason"]?.stringValue?.contains("job-same-sess-keeper") == true)
        // Deduplicated on immediate second Stop without modifying SQLite!
        let stopSameDup = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopSame, stateDir: dir, slotsRoot: slots)
        )
        #expect(stopSameDup["decision"]?.stringValue == "stop")

        // Codex Stop hook intercepts `.pendingDelivery` run first, then blocks partial-batch sibling once delivered!
        try ledger.upsertRun(RunRecord(
            runId: "job-codex-bg-done",
            conversationId: "conv-cx-1",
            sessionId: "codex-sess-1",
            batchId: "batch-cx-1",
            mode: .task,
            strategy: .slotGit,
            status: .done,
            deliveryState: .pendingDelivery,
            createdAt: now - 90,
            updatedAt: now - 15
        ))
        try ledger.upsertRun(RunRecord(
            runId: "job-codex-still-running",
            conversationId: "conv-cx-2",
            sessionId: "codex-sess-1",
            batchId: "batch-cx-1",
            mode: .task,
            strategy: .slotGit,
            status: .running,
            createdAt: now - 85,
            updatedAt: now - 5
        ))
        let codexStopIn = Data(#"{"session_id":"codex-sess-1","stop_hook_active":false}"#.utf8)
        let codexStopJSON = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: codexStopIn, stateDir: dir, slotsRoot: slots)
        )
        #expect(codexStopJSON["decision"]?.stringValue == "block")
        #expect(codexStopJSON["reason"]?.stringValue?.contains("job-codex-bg-done") == true)

        // 2. Sticky finalize reply ("好的") preserves globalHint; parallel approval + pendingDelivery notice;
        //    and `lastGlobalDigest` prevents Turn-3 ping-pong after Turn-2 `@g` hint!
        _ = try ledger.mutateRun("job-codex-bg-done") { $0.deliveryState = .delivered }
        _ = try ledger.mutateRun("job-same-sess-keeper") { $0.deliveryState = .delivered }

        try ledger.upsertRun(RunRecord(
            runId: "job-global-appr-live",
            conversationId: "conv-ga-1",
            sessionId: "sess-remote-1",
            mode: .task,
            strategy: .slotPack,
            status: .needsApproval,
            approvalPrompt: "Confirm deploy?",
            approvalButtons: ["确认", "取消"],
            createdAt: now - 60,
            updatedAt: now - 20
        ))
        try ledger.upsertRun(RunRecord(
            runId: "job-global-done-live",
            conversationId: "conv-gd-1",
            sessionId: "sess-remote-1",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            markdown: "Remote report done",
            createdAt: now - 80,
            updatedAt: now - 12
        ))
        try ledger.upsertStickySession(SessionStickyRecord(
            conversationId: "sess-sticky-pingpong",
            stickyActive: true,
            lastRunId: "job-old",
            lastSlotId: "slot-1",
            lastDigest: "sticky:old",
            lastStopDigest: nil,
            phase: "build",
            updatedAt: now - 30
        ))

        // Turn 1: Short finalize confirmation "好的" updates phase="finalize" AND emits combined approval + done globalHint!
        let preSticky1 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-sticky-pingpong","invocationNum":0,"lastUserInput":"好的"}"#.utf8)
        let stickyMsg1 = try #require(try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preSticky1, stateDir: dir, slotsRoot: slots)
        ))
        #expect(ledger.getStickySession("sess-sticky-pingpong")?.phase == "finalize")
        #expect(stickyMsg1.contains("job-global-appr-live"))
        #expect(stickyMsg1.contains("job-global-done-live"))

        // Turn 2: Local `@g` routing prompt overwrites `sticky.lastDigest` with `"atg:..."` while preserving `lastGlobalDigest`.
        let preSticky2 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-sticky-pingpong","invocationNum":0,"lastUserInput":"@g 帮我快速看下这段配置"}"#.utf8)
        let stickyMsg2 = try #require(try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preSticky2, stateDir: dir, slotsRoot: slots)
        ))
        #expect(stickyMsg2.contains("dispatch"))
        #expect(!stickyMsg2.contains("job-global-done-live"))
        #expect(ledger.getStickySession("sess-sticky-pingpong")?.lastDigest?.hasPrefix("atg:") == true)
        #expect(ledger.getStickySession("sess-sticky-pingpong")?.lastGlobalDigest?.contains("job-global-done-live") == true)

        // Turn 3: Plain chat MUST NOT ping-pong re-broadcast `globalHint`!
        let preSticky3 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-sticky-pingpong","invocationNum":0,"lastUserInput":"今天天气不错"}"#.utf8)
        let stickyMsg3 = try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preSticky3, stateDir: dir, slotsRoot: slots)
        )
        #expect(stickyMsg3 == nil)

        // 3. `inspect(scope: "summary")` exposes `pending_delivery` and no-arg `continue()` consumes `job-global-done-live`
        //    to `.delivered` immediately even while `job-codex-still-running` is still active!
        actor FastNoopDriver: GeminiDriving {
            func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
                DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
            }
            func submit(_ req: SubmitRequest) async throws -> SubmitResult { throw DriverError.notImplemented("unused") }
            func read(_ conv: ConversationRef) async throws -> TurnState { .running(elapsed: 1) }
        }
        let exec = try ToolExecutor(
            driver: FastNoopDriver(),
            ledger: ledger,
            pollIntervalNanoseconds: 10_000_000,
            profileStateDir: dir,
            slotsRoot: slots
        )
        let summaryRes = await exec.execute(name: "inspect", arguments: .object(["scope": .string("summary")]))
        #expect(summaryRes.isError == false)
        #expect(summaryRes.payload["counts"]?["pending_delivery"]?.intValue == 1)
        let recentEntry = summaryRes.payload["recent_runs"]?.arrayValue?.first { $0["job_id"]?.stringValue == "job-global-done-live" }
        #expect(recentEntry?["delivery_state"]?.stringValue == "pending_delivery")

        let noArgContinue = await exec.execute(name: "continue", arguments: .object([:]))
        #expect(noArgContinue.isError == false)
        #expect(noArgContinue.payload["job_id"]?.stringValue == "job-global-done-live")
        #expect(noArgContinue.payload["delivery_state"]?.stringValue == "delivered")
        #expect(ledger.getRun("job-global-done-live")?.deliveryState == .delivered)
        #expect(ledger.summary().pendingDeliveryRuns == 0)
    }

    @Test("Pending delivery never hijacks @g / sticky / proactive heavy hooks, >24h NULL-session rows are excluded, and ANTIGRAVITY_CONVERSATION_ID resolves session identity")
    func pendingDeliveryDoesNotSwallowRoutingAndAntigravityConversationIdResolves() throws {
        let dir = try makeTempDir("gdd-hook-priority")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        _ = try GDDConfigStore.update(stateDir: dir) { $0.profile = .power }
        let now = Date().timeIntervalSince1970

        // 1. Stale (>24h) NULL-session pending_delivery row MUST NOT pollute scoped quickAttentionSummary!
        try ledger.upsertRun(RunRecord(
            runId: "job-stale-null-48h",
            conversationId: "c_old_null",
            sessionId: nil,
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            createdAt: now - 172_800,
            updatedAt: now - 172_800
        ))
        #expect(ledger.quickAttentionSummary(sessionId: "sess-fresh-1", now: now).pendingDeliveryRuns == 0)

        // 2. Active same-session pending_delivery MUST NOT swallow `@g` or block activating `stickyActive`!
        try ledger.upsertRun(RunRecord(
            runId: "job-own-pending-1",
            conversationId: "c_own_1",
            sessionId: "sess-fresh-1",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            createdAt: now - 120,
            updatedAt: now - 30
        ))
        let atGInput = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-fresh-1","invocationNum":0,"lastUserInput":"@g 帮我重构这个模块"}"#.utf8)
        let msg1 = try #require(try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: atGInput, stateDir: dir, slotsRoot: slots)
        ))
        #expect(msg1.contains("待交付验收"))
        #expect(msg1.contains("直调 dispatch"))
        #expect(ledger.getStickySession("sess-fresh-1")?.stickyActive == true)

        // Turn 2 with another `@g` still emits dispatch hint while deduping pending notice!
        let atGInput2 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-fresh-1","invocationNum":0,"lastUserInput":"@g 再跑一轮盲审"}"#.utf8)
        let msg2 = try #require(try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: atGInput2, stateDir: dir, slotsRoot: slots)
        ))
        #expect(!msg2.contains("待交付验收"))
        #expect(msg2.contains("直调 dispatch"))

        // 2B. [Blind-Review P1-2] Delivering `job-own-pending-1` and later completing a brand-new `job-own-pending-2`
        //     in the same session MUST NOT be silenced by stale `lastGlobalDigest == "pending:1"`!
        _ = try ledger.mutateRun("job-own-pending-1") { $0.deliveryState = .delivered }
        let clearTurn = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-fresh-1","invocationNum":0,"lastUserInput":"好了"}"#.utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: clearTurn, stateDir: dir, slotsRoot: slots)
        #expect(ledger.getStickySession("sess-fresh-1")?.lastGlobalDigest == nil)

        try ledger.upsertRun(RunRecord(
            runId: "job-own-pending-2",
            conversationId: "c_own_2",
            sessionId: "sess-fresh-1",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            createdAt: now - 10,
            updatedAt: now
        ))
        let msg3 = try #require(try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: clearTurn, stateDir: dir, slotsRoot: slots)
        ))
        #expect(msg3.contains("待交付验收"))
        _ = try ledger.mutateRun("job-own-pending-2") { $0.deliveryState = .delivered }

        // 3. Recent NULL-session pending_delivery MUST NOT swallow proactive heavy hook in a fresh session!
        try ledger.upsertRun(RunRecord(
            runId: "job-recent-null",
            conversationId: "c_recent_null",
            sessionId: nil,
            mode: .task,
            strategy: .slotPack,
            status: .done,
            deliveryState: .pendingDelivery,
            createdAt: now - 60,
            updatedAt: now - 30
        ))
        let heavyInput = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-heavy-2","invocationNum":0,"lastUserInput":"帮我整体优化这个架构方案并重构核心模块"}"#.utf8)
        let msgHeavy = try #require(try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: heavyInput, stateDir: dir, slotsRoot: slots)
        ))
        #expect(msgHeavy.contains("命中重活"))
        #expect(msgHeavy.contains("直调 dispatch"))

        // 4. `ANTIGRAVITY_CONVERSATION_ID` resolves directly to `.antigravity`, stays isolated from `.codex`,
        //    beats global `CODEX_HOME`, and empty strings stay `.cli`!
        let agId = DaemonClientIdentity.resolved(environment: [
            "CODEX_HOME": "/Users/test/.codex",
            "ANTIGRAVITY_AGENT": "1",
            "ANTIGRAVITY_CONVERSATION_ID": "cec57c67-0730-498a-a683-0c33931f46f4",
        ])
        #expect(agId.clientKind == .antigravity)
        #expect(agId.sessionId == "cec57c67-0730-498a-a683-0c33931f46f4")
        #expect(agId.isSyntheticSession == false)

        let codexInAG = DaemonClientIdentity.resolved(
            environment: ["ANTIGRAVITY_CONVERSATION_ID": "ag-parent-conv"],
            clientName: "codex-cli",
            fallbackSessionId: "codex-own-session"
        )
        #expect(codexInAG.clientKind == .codex)
        #expect(codexInAG.sessionId == "codex-own-session")

        let emptyEnvCLI = DaemonClientIdentity.resolved(environment: ["ANTIGRAVITY_CONVERSATION_ID": "   "])
        #expect(emptyEnvCLI.clientKind == .cli)
        #expect(emptyEnvCLI.sessionId == "global")
    }
}
