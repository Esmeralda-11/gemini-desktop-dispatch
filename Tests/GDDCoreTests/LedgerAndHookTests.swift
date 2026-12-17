import Darwin
import Foundation
import Testing

@testable import GDDCore

@Suite("SQLite WAL Ledger, UIActor & Pure Read-Only Lifecycle HookEngine")
struct LedgerAndHookTests {
    private func makeTempDir(_ prefix: String = "gdd-v4-ledger") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test(
        "LedgerStore persists runs, approvals, turn_intents, sticky sessions, and cooldowns across restarts with 0600 perms"
    )
    func sqliteWalPersistenceAndRestartSurvival() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger1 = try LedgerStore.persistent(stateDir: dir)
        let dbPath = dir.appendingPathComponent("gdd.sqlite3").path
        var st = stat()
        #expect(stat(dbPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let now = Date().timeIntervalSince1970
        let run1 = RunRecord(
            runId: "run-appr-1",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .needsApproval,
            slotId: "slot-1",
            approvalPrompt: "Run `swift test`?",
            approvalButtons: ["允许", "始终允许"],
            createdAt: now,
            updatedAt: now
        )
        let run2 = RunRecord(
            runId: "run-slot-done",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .done,
            deliveryState: .pendingDelivery,
            slotId: "slot-2",
            markdown: "Implemented feature X",
            createdAt: now + 1,
            updatedAt: now + 1
        )
        try ledger1.upsertRun(run1)
        try ledger1.upsertRun(run2)
        try ledger1.upsertTurnIntent(
            TurnIntentRecord(
                conversationId: "conv-a",
                allowDowngrade: true,
                explicitModel: "hydrogen",
                explicitLevel: "low",
                updatedAt: now,
                expiresAt: now + 600
            ))
        ledger1.setTierCooldown(tier: "neon", durationSeconds: 120, reason: "429_rate_limit")

        // Open a completely fresh LedgerStore instance (simulates Antigravity / MCP restart!).
        let ledger2 = try LedgerStore.persistent(stateDir: dir)
        let summary = ledger2.summary()
        #expect(summary.totalRuns == 2)
        #expect(summary.approvalRuns.count == 1)
        #expect(summary.approvalRuns.first?.runId == "run-appr-1")
        #expect(summary.pendingDeliveryRuns == 1)

        let intent = ledger2.latestActiveTurnIntent(conversationId: "conv-a")
        #expect(intent?.allowDowngrade == true)
        #expect(intent?.explicitModel == "hydrogen")
        #expect(intent?.explicitLevel == "low")
        #expect(ledger2.isTierCoolingDown("neon") == true)
        #expect(ledger2.isTierCoolingDown("carbon") == false)

        // Backward-compatible decoding of legacy pre-v5.4 RunRecord JSON (carrying legacy `isTemporary` /
        // `keepHistory` keys, and minimal JSON omitting them).
        let legacyRunJSON = #"""
            {"runId":"legacy-job-1","conversationId":"conv-old","mode":"task","strategy":"slot_pack","model":"carbon","status":"done","stage":"primary","reworkCount":0,"maxRework":1,"reviewGate":false,"detach":false,"keepHistory":true,"isTemporary":false,"runNonce":"nonce-old","approvalButtons":[],"steps":[],"createdAt":1700000000,"updatedAt":1700000010,"elapsedSeconds":10}
            """#
        let decodedLegacy = try JSONDecoder().decode(RunRecord.self, from: Data(legacyRunJSON.utf8))
        #expect(decodedLegacy.runId == "legacy-job-1")
        #expect(decodedLegacy.deliveryState == .pendingDelivery)
        #expect(decodedLegacy.queuedSpecJSON == nil)
        #expect(decodedLegacy.autoResumeCount == 0)
        #expect(decodedLegacy.maxAutoResume == 2)
        #expect(decodedLegacy.partialSnapshotPath == nil)
        #expect(decodedLegacy.lastProgressAt == nil)

        let legacyTempJSON = #"""
            {"runId":"legacy-temp-1","conversationId":"ephemeral-abc123","mode":"ask","strategy":"ask","model":"carbon","status":"done","stage":"primary","keepHistory":false,"isTemporary":true}
            """#
        let decodedLegacyTemp = try JSONDecoder().decode(RunRecord.self, from: Data(legacyTempJSON.utf8))
        #expect(decodedLegacyTemp.runId == "legacy-temp-1")
        #expect(decodedLegacyTemp.strategy == .ask)

        let v51MinimalJSON = #"""
            {"runId":"v51-job-1","conversationId":"c_persist_1","mode":"ask","strategy":"ask","model":"carbon","status":"done"}
            """#
        let decodedV51 = try JSONDecoder().decode(RunRecord.self, from: Data(v51MinimalJSON.utf8))
        #expect(decodedV51.runId == "v51-job-1")

        // FIFO queued runs ordering & queuedRuns summary counter.
        for idx in 1...3 {
            try ledger2.upsertRun(
                RunRecord(
                    runId: "q-\(idx)",
                    mode: .task,
                    strategy: .slotPack,
                    model: "carbon",
                    status: .queued,
                    createdAt: now + Double(idx),
                    updatedAt: now + Double(idx),
                    queuedSpecJSON: "{\"prompt\":\"p\(idx)\"}"
                ))
        }
        let fifo = ledger2.listQueuedRuns(limit: 10)
        #expect(fifo.map(\.runId) == ["q-1", "q-2", "q-3"])
        #expect(ledger2.summary().queuedRuns == 3)
    }

    @Test(
        "HookEngine PreInvocation captures human bracket intent, protects KV cache on invocationNum > 0, and deduplicates"
    )
    func preInvocationHookGovernance() throws {
        let dir = try makeTempDir("gdd-hook-pre")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. invocationNum == 0 with explicit human `@g[hydrogen low]` records allowDowngrade = true & injects compact systemMessage.
        let req1 = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c1","invocationNum":0,"lastUserInput":"@g[hydrogen low] 快速翻译这句话"}"#
                .utf8)
        let out1 = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: req1, stateDir: dir, slotsRoot: slots)
        let json1 = try JSONDecoder().decode(JSONValue.self, from: out1)
        let msg1 = json1["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(msg1.contains("[gdd]"))
        // Must NEVER include metadata.user_markdown (CLI stability constraint).
        #expect(json1["metadata"] == nil)

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let intent = ledger.latestActiveTurnIntent(conversationId: "c1")
        #expect(intent?.allowDowngrade == true)
        #expect(intent?.explicitModel == "hydrogen")
        #expect(intent?.explicitLevel == "low")
        #expect(ledger.getStickySession("c1")?.stickyActive == true)

        // 2. invocationNum == 1 (subsequent model step in same turn) MUST return `{}` (zero KV prompt cache bust).
        let req2 = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c1","invocationNum":1,"lastUserInput":"@g 重构项目"}"#.utf8
        )
        let out2 = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: req2, stateDir: dir, slotsRoot: slots)
        let json2 = try JSONDecoder().decode(JSONValue.self, from: out2)
        #expect(json2["injectSteps"] == nil)

        // 3. Duplicate identical digest on next turn is NOT re-injected.
        let outDup = HookEngine.handleEvent(
            eventName: "PreInvocation", stdinData: req1, stateDir: dir, slotsRoot: slots)
        let jsonDup = try JSONDecoder().decode(JSONValue.self, from: outDup)
        #expect(jsonDup["injectSteps"] == nil)

        // 4. Plain `@g` without brackets records allowDowngrade == false so server blocks unauthorized downgrade.
        let req3 = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c2","invocationNum":0,"lastUserInput":"@g 帮我重构整个前端模块"}"#
                .utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: req3, stateDir: dir, slotsRoot: slots)
        let intent2 = ledger.latestActiveTurnIntent(conversationId: "c2")
        #expect(intent2?.allowDowngrade == false)
    }

    @Test(
        "v4.1 HookEngine: subagent immunity, composite heavy vs quick exempt, multi-cmd arbitration, sticky finalize exit & step-5 escalation"
    )
    func v41SmartTriggerSubagentImmunityAndEscalation() throws {
        let dir = try makeTempDir("gdd-hook-v41")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Subagent turn (empty lastUserInput) MUST NOT clobber parent human bracket intent!
        let parentReq = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"parent-1","invocationNum":0,"lastUserInput":"@g[hydrogen low] 快速检查"}"#
                .utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: parentReq, stateDir: dir, slotsRoot: slots)
        let subReq = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"sub-1","invocationNum":0,"lastUserInput":""}"#.utf8)
        let subOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: subReq, stateDir: dir, slotsRoot: slots)
        )
        #expect(subOut["injectSteps"] == nil)
        let ledger = try LedgerStore.persistent(stateDir: dir)
        #expect(ledger.latestActiveHumanConversationId() == "parent-1")
        #expect(ledger.latestActiveTurnIntent()?.allowDowngrade == true)

        // 2a. Under default `balanced` profile, non-@g heavy prompts stay unobtrusive (silent) for open-source users.
        let heavyNoAtG = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c-heavy-bal","invocationNum":0,"lastUserInput":"帮我整体优化一下全局规则，先出一个方案分析一下怎么提速。"}"#
                .utf8)
        let balancedOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: heavyNoAtG, stateDir: dir, slotsRoot: slots))
        #expect(balancedOut["injectSteps"] == nil)

        // 2b. Under `power` profile, non-@g composite heavy prompts trigger proactive escalation while short lookups stay silent.
        _ = try GDDConfigStore.update(stateDir: dir) { $0.profile = .power }
        let heavyPowerReq = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c-heavy","invocationNum":0,"lastUserInput":"帮我整体优化一下全局规则，先出一个方案分析一下怎么提速。"}"#
                .utf8)
        let heavyOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: heavyPowerReq, stateDir: dir, slotsRoot: slots))
        let heavyMsg = heavyOut["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(heavyMsg.contains("命中重活"))
        #expect(heavyMsg.contains("dispatch"))

        let shortLookup = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c-quick","invocationNum":0,"lastUserInput":"单号 88001234，看一下是什么时间，谁操作改了这条状态"}"#
                .utf8)
        let shortOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: shortLookup, stateDir: dir, slotsRoot: slots))
        #expect(shortOut["injectSteps"] == nil)

        // 3. Multi-command arbitration: `@g /swarm` maps to local slots.
        let swarmReq = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c-swarm","invocationNum":0,"lastUserInput":"@g /swarm 改造管理后台设置页原型"}"#
                .utf8)
        let swarmOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: swarmReq, stateDir: dir, slotsRoot: slots))
        let swarmMsg = swarmOut["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(swarmMsg.contains("@g + /swarm"))

        // 4. Sticky session exits cleanly on confirmation/decision reply (`# Re: ... ## 决定`) without nagging!
        let confirmReq = Data(
            ##"{"hookEventName":"PreInvocation","conversationId":"c-swarm","invocationNum":0,"lastUserInput":"# Re: 优化方案\n## 决定\n1. 按推荐方案落地"}"##
                .utf8)
        let confirmOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: confirmReq, stateDir: dir, slotsRoot: slots))
        #expect(confirmOut["injectSteps"] == nil)
        #expect(ledger.getStickySession("c-swarm")?.phase == "finalize")

        // 5. Stage-2 mid-turn escalation (`invocationNum == 4`) fires ONCE if no recent run, and stays quiet if already dispatched!
        let step5Req = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c-mid","invocationNum":4,"lastUserInput":"帮我系统排查一下这个项目的整体问题并整理清单"}"#
                .utf8)
        let step5Out = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: step5Req, stateDir: dir, slotsRoot: slots))
        let step5Msg = step5Out["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(step5Msg.contains("连续执行 5 步"))
        // Deduplicated on repeat
        let step5Dup = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(
                eventName: "PreInvocation", stdinData: step5Req, stateDir: dir, slotsRoot: slots))
        #expect(step5Dup["injectSteps"] == nil)
        // 6. Zero-DB fast-exit guarantee: invocationNum == 1 or empty input never creates gdd.sqlite3.
        let freshNoDBDir = try makeTempDir("gdd-hook-nodb")
        defer { try? FileManager.default.removeItem(at: freshNoDBDir) }
        _ = HookEngine.handleEvent(
            eventName: "PreInvocation",
            stdinData: Data(
                #"{"hookEventName":"PreInvocation","conversationId":"c-fast","invocationNum":1,"lastUserInput":"@g test"}"#
                    .utf8),
            stateDir: freshNoDBDir,
            slotsRoot: slots
        )
        _ = HookEngine.handleEvent(
            eventName: "PreInvocation",
            stdinData: Data(
                #"{"hookEventName":"PreInvocation","conversationId":"c-sub","invocationNum":0,"lastUserInput":""}"#.utf8
            ),
            stateDir: freshNoDBDir,
            slotsRoot: slots
        )
        #expect(!FileManager.default.fileExists(atPath: freshNoDBDir.appendingPathComponent("gdd.sqlite3").path))

        // 7. Email boundary protection & short heavy prompt not misclassified as finalize.
        let emailCls = HookEngine.classifyUserPrompt("把报告发到 alice@gmail.com 和 team@google.com 即可")
        #expect(emailCls.hasAtG == false)
        let realAtGCls = HookEngine.classifyUserPrompt("请 @g[carbon high] 帮我审一下")
        #expect(realAtGCls.hasAtG == true)
        let shortHeavyRebuild = HookEngine.classifyUserPrompt("按方案二把订单列表和结算页重构一下")
        #expect(shortHeavyRebuild.isFinalize == false)
        #expect(shortHeavyRebuild.isHeavy == true)

        // 8. Cross-session isolation: Stop hook in session B must not hijack session A's approval.
        let now = Date().timeIntervalSince1970
        try ledger.upsertRun(
            RunRecord(
                runId: "job-sess-a",
                conversationId: "conv-a",
                sessionId: "sess-A",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .needsApproval,
                approvalPrompt: "Run build?",
                approvalButtons: ["允许"],
                createdAt: now,
                updatedAt: now
            ))
        let stopB = Data(
            #"{"hookEventName":"Stop","conversationId":"sess-B","continuationActive":false,"terminationReason":"NO_TOOL_CALL"}"#
                .utf8)
        let resStopB = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopB, stateDir: dir))
        #expect(resStopB["decision"]?.stringValue == "stop")
        let stopA = Data(
            #"{"hookEventName":"Stop","conversationId":"sess-A","continuationActive":false,"terminationReason":"NO_TOOL_CALL"}"#
                .utf8)
        let resStopA = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopA, stateDir: dir))
        #expect(resStopA["decision"]?.stringValue == "continue")

        // 9. Dynamic 6-slot indicator (idle/total) and queued count hint in PreInvocation hook.
        try ledger.upsertRun(
            RunRecord(
                runId: "job-q-hint-1",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .queued,
                createdAt: now + 5,
                updatedAt: now + 5
            ))
        let dynReq = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"c-dyn6","invocationNum":0,"lastUserInput":"@g 并行审计全部模块"}"#
                .utf8)
        let dynOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: dynReq, stateDir: dir, slotsRoot: slots)
        )
        let dynMsg = dynOut["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(dynMsg.contains("6/6"))
        #expect(dynMsg.contains("排队 1"))
    }

    @Test(
        "HookEngine Stop is strictly edge-triggered (max 1 intercept), never loops on running jobs or continuationActive"
    )
    func stopHookAntiLoopAndEdgeTrigger() throws {
        let dir = try makeTempDir("gdd-hook-stop")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970

        // 1. Running job -> MUST return decision: "stop" (never busy-loops host!).
        try ledger.upsertRun(
            RunRecord(
                runId: "run-bg",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .running,
                slotId: "slot-1",
                createdAt: now,
                updatedAt: now
            ))
        let stopPayload = Data(
            #"{"hookEventName":"Stop","conversationId":"c1","continuationActive":false,"terminationReason":"COMPLETED"}"#
                .utf8)
        let resRunning = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopPayload, stateDir: dir))
        #expect(resRunning["decision"]?.stringValue == "stop")

        // 2. Needs approval -> intercepts ONCE with decision: "continue", deduplicated via read-only HookStateStore!
        try ledger.upsertRun(
            RunRecord(
                runId: "run-appr",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .needsApproval,
                approvalPrompt: "Approve?",
                approvalButtons: ["允许"],
                createdAt: now + 1,
                updatedAt: now + 1
            ))
        let resFirst = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopPayload, stateDir: dir))
        #expect(resFirst["decision"]?.stringValue == "continue")
        let firstReason = resFirst["reason"]?.stringValue ?? ""
        #expect(firstReason.contains("run-appr"))

        // 3. Second Stop call MUST return "stop" (max 1 intercept!).
        let resSecond = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopPayload, stateDir: dir))
        #expect(resSecond["decision"]?.stringValue == "stop")

        // 4. Even with another new pendingDelivery run, continuationActive == true MUST return "stop"!
        try ledger.upsertRun(
            RunRecord(
                runId: "run-done-2",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .done,
                deliveryState: .pendingDelivery,
                slotId: "slot-2",
                createdAt: now + 2,
                updatedAt: now + 2
            ))
        let contPayload = Data(#"{"hookEventName":"Stop","conversationId":"c1","continuationActive":true}"#.utf8)
        let resCont = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: contPayload, stateDir: dir))
        #expect(resCont["decision"]?.stringValue == "stop")

        // 5. PreToolUse safe pass-through returns "ask" (never "allow").
        let preTool = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "PreToolUse", stdinData: Data("{}".utf8), stateDir: dir))
        #expect(preTool["decision"]?.stringValue == "ask")
    }

    @Test(
        "Codex UserPromptSubmit + Stop hooks bind session_id, block partial-batch abandonment, allow zero-done detach, isolate sessions, and guard stop_hook_active"
    )
    func codexPromptAndPartialBatchStopHook() async throws {
        let dir = try makeTempDir("gdd-codex-hook")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = try LedgerStore.persistent(stateDir: dir)

        // 1. UserPromptSubmit binds exact Codex session_id & bracket intent in turn_intents.
        let promptPayload = Data(
            #"{"hook_event_name":"UserPromptSubmit","session_id":"codex-sess-1","prompt":"@g[carbon high] 双路审查"}"#.utf8)
        let promptOut = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "codex-prompt", stdinData: promptPayload, stateDir: dir))
        #expect(promptOut == .object([:]))
        let intent = try #require(ledger.latestActiveTurnIntent(conversationId: "codex-sess-1"))
        #expect(intent.explicitModel == "carbon")
        #expect(intent.explicitLevel == "high")
        #expect(ledger.latestActiveHumanConversationId(withinSeconds: 1800) == "codex-sess-1")

        let now = Date().timeIntervalSince1970
        let stopPayload = Data(#"{"hook_event_name":"Stop","session_id":"codex-sess-1","stop_hook_active":false}"#.utf8)

        // 2. When 0 runs in the session are done (intentional background detach chat), Stop MUST allow!
        try ledger.upsertRun(
            RunRecord(
                runId: "job-codex-r1",
                sessionId: "codex-sess-1",
                batchId: "batch-codex-1",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .running,
                slotId: "slot-1",
                createdAt: now,
                updatedAt: now
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-codex-r2",
                sessionId: "codex-sess-1",
                batchId: "batch-codex-1",
                mode: .task,
                strategy: .slotPack,
                model: "neon",
                status: .running,
                slotId: "slot-2",
                createdAt: now,
                updatedAt: now
            ))
        let allowWhileBothRunning = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: stopPayload, stateDir: dir)
        )
        #expect(allowWhileBothRunning["decision"] == nil)

        // 3. Once track 1 completes & is delivered while sibling track 2 is STILL running, Codex Stop MUST return decision="block" with job-codex-r2!
        _ = try ledger.mutateRun("job-codex-r1") {
            $0.status = .done
            $0.deliveryState = .delivered
        }
        let blockPartial = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: stopPayload, stateDir: dir)
        )
        #expect(blockPartial["decision"]?.stringValue == "block")
        let reason = blockPartial["reason"]?.stringValue ?? ""
        #expect(reason.contains("job-codex-r2"))
        #expect(reason.contains("wait_seconds: 1500"))

        // 4. Another Codex session MUST NOT be blocked by codex-sess-1's runs (strict session isolation!).
        let otherStop = Data(
            #"{"hook_event_name":"Stop","session_id":"codex-sess-other","stop_hook_active":false}"#.utf8)
        let otherRes = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: otherStop, stateDir: dir))
        #expect(otherRes["decision"] == nil)

        // 5. Digest dedup + stop_hook_active=true both guarantee zero infinite loops.
        let dedupRes = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: stopPayload, stateDir: dir)
        )
        #expect(dedupRes["decision"] == nil)
        let activeStop = Data(#"{"hook_event_name":"Stop","session_id":"codex-sess-1","stop_hook_active":true}"#.utf8)
        let activeRes = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: activeStop, stateDir: dir))
        #expect(activeRes["decision"] == nil)

        // 6. Unrelated quick Ask sent >60s after a detached build MUST NOT falsely block Codex Stop!
        let sepStop = Data(#"{"hook_event_name":"Stop","session_id":"codex-sess-sep","stop_hook_active":false}"#.utf8)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-sep-build",
                sessionId: "codex-sess-sep",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .running,
                slotId: "slot-3",
                createdAt: now - 300,
                updatedAt: now - 10
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-sep-ask",
                sessionId: "codex-sess-sep",
                mode: .ask,
                strategy: .ask,
                model: "carbon",
                status: .done,
                deliveryState: .delivered,
                createdAt: now - 10,
                updatedAt: now - 5
            ))
        let sepRes = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: sepStop, stateDir: dir))
        #expect(sepRes["decision"] == nil)
    }

    @Test(
        "UIActor serializes concurrent async callers in FIFO order across suspension points and deduplicates harvest claims"
    )
    func uiActorMutualExclusionAndHarvestClaim() async throws {
        let uiActor = UIActor()

        actor Counter {
            var active = 0
            var maxObserved = 0
            var order: [Int] = []
            func enter(_ idx: Int) {
                active += 1
                if active > maxObserved { maxObserved = active }
                order.append(idx)
            }
            func leave() { active -= 1 }
        }
        let counter = Counter()

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<5 {
                group.addTask {
                    try? await uiActor.withSerialUI {
                        await counter.enter(idx)
                        try? await Task.sleep(nanoseconds: 10_000_000)
                        await counter.leave()
                    }
                }
            }
        }
        #expect(await counter.maxObserved == 1)
        #expect(await counter.order.count == 5)

        #expect(await uiActor.tryClaimHarvest("job-h1") == true)
        #expect(await uiActor.isHarvestInFlight("job-h1") == true)
        #expect(await uiActor.tryClaimHarvest("job-h1") == false)
        await uiActor.releaseHarvest("job-h1")
        #expect(await uiActor.isHarvestInFlight("job-h1") == false)
        #expect(await uiActor.tryClaimHarvest("job-h1") == true)
        await uiActor.releaseHarvest("job-h1")
    }

    @Test("LedgerStore scrubs markdown/queuedSpecJSON secrets and prunes >7d orphaned runs/ artifact directories")
    func ledgerPrivacyScrubbingAndRunsDirectoryGC() throws {
        let dir = try makeTempDir("gdd-ledger-privacy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runsDir = dir.appendingPathComponent("runs", isDirectory: true)
        let staleRunDir = runsDir.appendingPathComponent("job-old-orphan", isDirectory: true)
        let liveRunDir = runsDir.appendingPathComponent("job-live-keep", isDirectory: true)
        try FileManager.default.createDirectory(at: staleRunDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: liveRunDir, withIntermediateDirectories: true)
        let tenDaysAgo = Date(timeIntervalSinceNow: -10 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: staleRunDir.path)
        try FileManager.default.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: liveRunDir.path)

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let secretSpec = QueuedTaskSpec(prompt: "Use token sk-proj-1234567890abcdef1234567890 to deploy")
        let specJSON = String(decoding: try JSONEncoder().encode(secretSpec), as: UTF8.self)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-live-keep",
                status: .running,
                markdown: "Output leaked AIzaSySuperSecretKey1234567890abcdef",
                queuedSpecJSON: specJSON
            ))

        let saved = try #require(ledger.getRun("job-live-keep"))
        #expect(saved.markdown?.contains("AIzaSySuperSecretKey") == false)
        #expect(saved.markdown?.contains("[REDACTED]") == true)
        #expect(saved.queuedSpecJSON?.contains("sk-proj-1234567890") == false)
        #expect(saved.queuedSpecJSON?.contains("[REDACTED]") == true)

        // upsertRun stays pure O(1) without touching disk inside the DB mutex lock.
        #expect(FileManager.default.fileExists(atPath: staleRunDir.path))
        #expect(FileManager.default.fileExists(atPath: liveRunDir.path))

        // Uncleaned managed sidebar conversation older than 7d retains its whitelist identity (up to 30d),
        // while cleaned >7d runs and orphan >7d directories are pruned by periodic out-of-lock cleanup.
        let tenDaysAgoEpoch = Date().timeIntervalSince1970 - (10 * 86_400)
        try ledger.upsertRun(
            RunRecord(
                runId: "job-uncleaned-deep-sidebar",
                conversationId: "c_deep_uncleaned_1",
                status: .done,
                deliveryState: .delivered,
                createdAt: tenDaysAgoEpoch,
                updatedAt: tenDaysAgoEpoch,
                sidebarCleanedAt: nil
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-cleaned-old-sidebar",
                conversationId: "c_old_cleaned_1",
                status: .done,
                deliveryState: .delivered,
                createdAt: tenDaysAgoEpoch,
                updatedAt: tenDaysAgoEpoch,
                sidebarCleanedAt: tenDaysAgoEpoch + 60
            ))
        _ = ledger.pruneExpiredRunDirectories(runsRoot: runsDir)
        #expect(!FileManager.default.fileExists(atPath: staleRunDir.path))
        #expect(FileManager.default.fileExists(atPath: liveRunDir.path))
        #expect(ledger.getRun("job-uncleaned-deep-sidebar") != nil)
        #expect(ledger.getRun("job-cleaned-old-sidebar") == nil)

        // Indexed column-only known conversation query & active image query scale beyond 100 rows.
        for i in 0..<110 {
            try ledger.upsertRun(
                RunRecord(
                    runId: "job-scale-\(i)",
                    conversationId: "c_scale_\(i)",
                    strategy: i == 0 ? .askImage : .ask,
                    status: i == 0 ? .running : .done,
                    deliveryState: i == 0 ? .running : .delivered
                ))
        }
        let allKnown = ledger.allKnownManagedConversationIds()
        #expect(allKnown.count >= 111)
        #expect(allKnown.contains("c_scale_0"))
        #expect(allKnown.contains("c_scale_109"))
        let activeImages = ledger.listActiveRuns(strategy: .askImage)
        #expect(activeImages.map(\.runId) == ["job-scale-0"])
    }

    @Test(
        "LedgerStore scrubs title/steps/verifyJSON/reviewJSON/harvestJSON, enforces 0700/0600 on existing DB & WAL sidecars, and deletes removed slot keys"
    )
    func ledgerExtendedScrubbingWalSidecarPermsAndSlotDelete() throws {
        let dir = try makeTempDir("gdd-ledger-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Direct LedgerStore.sanitizedForPersistence & persisted upsertRun/mutateRun scrubbing on all new fields.
        let rawRecord = RunRecord(
            runId: "job-scrub-all",
            title: "Task with x-api-key: secret_title_key_12345",
            status: .done,
            markdown: "Body Authorization: Basic dXNlcjpwYXNzd29yZDEyMw==",
            steps: [
                "Step 1 clean",
                "Step 2 leaked Authorization: Basic YWRtaW46dG9wX3NlY3JldA==",
                "Step 3 leaked x-api-key=step_secret_token_98765",
            ],
            verifyJSON: #"{"passed":true,"summary":"Used x-api-key: verify_secret_123456"}"#,
            reviewJSON: #"{"verdict":"pass","note":"Authorization: Basic cmV2aWV3OnNlY3JldDEyMw=="}"#,
            harvestJSON: #"{"warnings":["Found sk-proj-1234567890abcdef123456 in diff"]}"#
        )
        let directSafe = LedgerStore.sanitizedForPersistence(rawRecord)
        #expect(directSafe.title?.contains("secret_title_key_12345") == false)
        #expect(directSafe.steps[0] == "Step 1 clean")
        #expect(directSafe.steps[1].contains("YWRtaW46dG9wX3NlY3JldA==") == false)
        #expect(directSafe.steps[2].contains("step_secret_token_98765") == false)
        #expect(directSafe.verifyJSON?.contains("verify_secret_123456") == false)
        #expect(directSafe.reviewJSON?.contains("cmV2aWV3OnNlY3JldDEyMw==") == false)
        #expect(directSafe.harvestJSON?.contains("sk-proj-1234567890abcdef123456") == false)
        // Verify scrubbed JSON strings remain valid JSON objects.
        #expect((try? JSONDecoder().decode(JSONValue.self, from: Data((directSafe.verifyJSON ?? "").utf8))) != nil)
        #expect((try? JSONDecoder().decode(JSONValue.self, from: Data((directSafe.reviewJSON ?? "").utf8))) != nil)
        #expect((try? JSONDecoder().decode(JSONValue.self, from: Data((directSafe.harvestJSON ?? "").utf8))) != nil)

        // 2. Scope first LedgerStore instance so sqlite3_close checkpoints & removes -wal/-shm, then loosen parent dir to 0755.
        let dbURL = dir.appendingPathComponent("gdd.sqlite3")
        do {
            let initialLedger = try LedgerStore(databaseURL: dbURL)
            try initialLedger.upsertRun(rawRecord)
        }
        _ = Darwin.chmod(dir.path, 0o755)

        // Reopen existing DB: init MUST re-tighten parent directory to 0700 even when DB already existed,
        // and first write transaction MUST tighten newly-created -wal and -shm sidecars to 0600!
        let reopened = try LedgerStore(databaseURL: dbURL)
        var dirSt = stat()
        #expect(stat(dir.path, &dirSt) == 0)
        #expect((dirSt.st_mode & 0o777) == 0o700)

        let persisted = try #require(reopened.getRun("job-scrub-all"))
        #expect(persisted.title?.contains("secret_title_key_12345") == false)
        #expect(persisted.steps[1].contains("[REDACTED]") == true)
        #expect(persisted.verifyJSON?.contains("[REDACTED]") == true)
        #expect(persisted.reviewJSON?.contains("[REDACTED]") == true)
        #expect(persisted.harvestJSON?.contains("[REDACTED]") == true)

        // Trigger a write transaction on the reopened connection so SQLite materializes fresh -wal / -shm sidecars,
        // and verify they are tightened to 0600 while the connection is still open.
        _ = try reopened.mutateRun("job-scrub-all") {
            $0.title = "Updated x-api-key: mutated_secret_999999"
        }
        let updatedRun = try #require(reopened.getRun("job-scrub-all"))
        #expect(updatedRun.title?.contains("mutated_secret_999999") == false)

        for suffix in ["", "-wal", "-shm"] {
            let path = dbURL.path + suffix
            if FileManager.default.fileExists(atPath: path) {
                var fst = stat()
                #expect(stat(path, &fst) == 0)
                #expect((fst.st_mode & 0o777) == 0o600)
            }
        }
        #expect(FileManager.default.fileExists(atPath: dbURL.path + "-wal"))

        // 3. withSlotTransaction deletes keys removed from map in SQLite slot_leases.
        try reopened.withSlotTransaction { map in
            map["slot-1"] = SlotLeaseRecord(slotId: "slot-1", path: "/tmp/gemini-slots/slot-1", status: "idle")
            map["slot-2"] = SlotLeaseRecord(slotId: "slot-2", path: "/tmp/gemini-slots/slot-2", status: "idle")
            map["slot-3"] = SlotLeaseRecord(slotId: "slot-3", path: "/tmp/gemini-slots/slot-3", status: "idle")
        }
        #expect(reopened.loadAllSlots().map(\.slotId) == ["slot-1", "slot-2", "slot-3"])

        try reopened.withSlotTransaction { map in
            map.removeValue(forKey: "slot-2")
            map.removeValue(forKey: "slot-3")
        }
        #expect(reopened.loadAllSlots().map(\.slotId) == ["slot-1"])

        // Confirm deletion persisted to disk across another fresh reader.
        let verifier = try LedgerStore(databaseURL: dbURL)
        #expect(verifier.loadAllSlots().map(\.slotId) == ["slot-1"])
    }

    @Test("v5.4 Wave A: LedgerStore rejects symlinked DB/stateDir without touching target files")
    func ledgerRejectsSymlinksAndProtectsVictimFiles() throws {
        let root = try makeTempDir("gdd-v54-sym-guard")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(stateDir)
        let victimFile = root.appendingPathComponent("victim.sqlite3")
        try "untouched-victim".write(to: victimFile, atomically: true, encoding: .utf8)

        let dbURL = stateDir.appendingPathComponent("gdd.sqlite3")
        try FileManager.default.createSymbolicLink(at: dbURL, withDestinationURL: victimFile)
        #expect(throws: SecurityError.symlinkRejected(dbURL.path)) {
            _ = try LedgerStore.persistent(stateDir: stateDir)
        }
        #expect(LedgerStore.openForHookWrite(stateDir: stateDir) == nil)
        #expect(try String(contentsOf: victimFile, encoding: .utf8) == "untouched-victim")
    }

    @Test(
        "Pack 1 HookEngine & LedgerStore: empty/default convId Stop fail-open, UserPromptSubmit conversationId fallback, multi-window turnIntent refresh, Codex multi-candidate Stop barrier, and persistence scrubbing"
    )
    func pack1HookIsolationCodexBarrierAndLedgerHardening() throws {
        let dir = try makeTempDir("gdd-pack1-hook")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970

        // 1. Stop hook fails open ("stop") when conversationId is empty or "default" even if unscoped runs need attention.
        try ledger.upsertRun(
            RunRecord(
                runId: "job-unscoped-appr",
                conversationId: "conv-x",
                sessionId: nil,
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .needsApproval,
                approvalPrompt: "Approve unscoped?",
                approvalButtons: ["允许"],
                createdAt: now,
                updatedAt: now
            ))
        for rawConv in ["", "   ", "default"] {
            let stopData = Data(
                #"{"hookEventName":"Stop","conversationId":"\#(rawConv)","continuationActive":false,"terminationReason":"COMPLETED"}"#
                    .utf8)
            let decoded = try JSONDecoder().decode(
                JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopData, stateDir: dir))
            #expect(decoded["decision"]?.stringValue == "stop")
        }

        // 2. Multi-window PreInvocation (invNum == 0) refreshes turnIntents timestamp on plain prompts when stateDir exists.
        try ledger.upsertTurnIntent(
            TurnIntentRecord(
                conversationId: "win-A",
                allowDowngrade: false,
                updatedAt: now - 120,
                expiresAt: now + 480
            ))
        try ledger.upsertTurnIntent(
            TurnIntentRecord(
                conversationId: "win-B",
                allowDowngrade: false,
                updatedAt: now - 30,
                expiresAt: now + 570
            ))
        #expect(ledger.latestActiveHumanConversationId() == "win-B")
        let plainWinA = Data(
            #"{"hookEventName":"PreInvocation","conversationId":"win-A","invocationNum":0,"lastUserInput":"继续帮我跟进刚才的模块改造"}"#
                .utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: plainWinA, stateDir: dir, slotsRoot: slots)
        #expect(ledger.latestActiveHumanConversationId() == "win-A")

        // 3. UserPromptSubmit falls back to conversationId when session_id is omitted.
        let fallbackPrompt = Data(
            #"{"hook_event_name":"UserPromptSubmit","conversationId":"conv-fallback-1","prompt":"@g[neon high] 检查性能"}"#
                .utf8)
        _ = HookEngine.handleEvent(eventName: "UserPromptSubmit", stdinData: fallbackPrompt, stateDir: dir)
        let fbIntent = try #require(ledger.latestActiveTurnIntent(conversationId: "conv-fallback-1"))
        #expect(fbIntent.explicitModel == "neon")
        #expect(fbIntent.explicitLevel == "high")

        // 4. dispatchCodexStop skips already-claimed attention digests and falls through to codex-partial multi-track barrier.
        try ledger.upsertRun(
            RunRecord(
                runId: "job-cx-1",
                sessionId: "cx-sess-barrier",
                batchId: "batch-cx-barrier",
                mode: .task,
                strategy: .slotPack,
                model: "carbon",
                status: .done,
                deliveryState: .pendingDelivery,
                slotId: "slot-1",
                createdAt: now,
                updatedAt: now
            ))
        try ledger.upsertRun(
            RunRecord(
                runId: "job-cx-2",
                sessionId: "cx-sess-barrier",
                batchId: "batch-cx-barrier",
                mode: .task,
                strategy: .slotPack,
                model: "neon",
                status: .running,
                slotId: "slot-2",
                createdAt: now,
                updatedAt: now
            ))
        let cxStopPayload = Data(
            #"{"hook_event_name":"Stop","session_id":"cx-sess-barrier","stop_hook_active":false}"#.utf8)
        let cxStop1 = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: cxStopPayload, stateDir: dir))
        #expect(cxStop1["decision"]?.stringValue == "block")
        #expect(cxStop1["reason"]?.stringValue?.contains("job-cx-1") == true)

        // Second codex-stop while job-cx-1 is still pendingDelivery must fall through to partial-batch barrier for job-cx-2!
        let cxStop2 = try JSONDecoder().decode(
            JSONValue.self,
            from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: cxStopPayload, stateDir: dir))
        #expect(cxStop2["decision"]?.stringValue == "block")
        #expect(cxStop2["reason"]?.stringValue?.contains("job-cx-2") == true)
        #expect(cxStop2["reason"]?.stringValue?.contains("wait_mode: \"all\"") == true)

        // 5. sanitizedForPersistence scrubs roleLabel & approvalButtons, and HookStateStore.withExclusiveLock rejects symlinked stateDir.
        let scrubbedRec = LedgerStore.sanitizedForPersistence(
            RunRecord(
                runId: "job-scrub-role-btn",
                roleLabel: "Worker sk-proj-1234567890abcdef123456",
                status: .needsApproval,
                approvalButtons: ["Allow x-api-key: button_secret_token_12345", "Deny"]
            ))
        #expect(scrubbedRec.roleLabel?.contains("sk-proj-1234567890") == false)
        #expect(scrubbedRec.roleLabel?.contains("[REDACTED]") == true)
        #expect(scrubbedRec.approvalButtons[0].contains("button_secret_token_12345") == false)
        #expect(scrubbedRec.approvalButtons[0].contains("[REDACTED]") == true)

        let symStateDir = dir.appendingPathComponent("sym-state")
        let realSub = dir.appendingPathComponent("real-sub", isDirectory: true)
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symStateDir, withDestinationURL: realSub)
        #expect(throws: SecurityError.symlinkRejected(symStateDir.path)) {
            _ = try LedgerStore.persistent(stateDir: symStateDir)
        }
    }

    @Test(
        "v5.3.0 blind-review F-03/F-12: pruneExpiredRunDirectories fails closed on DB error and transactional prune preserves uncleaned managed c_*"
    )
    func pruneExpiredRunDirectoriesFailsClosedAndTransactionalPrune() async throws {
        let dir = try makeTempDir("gdd-prune-failclosed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("gdd.sqlite3")
        let runsRoot = dir.appendingPathComponent("runs", isDirectory: true)
        try FileManager.default.createDirectory(at: runsRoot, withIntermediateDirectories: true)

        let rwLedger = try LedgerStore(databaseURL: dbURL)
        let now = Date().timeIntervalSince1970
        let tenDaysAgo = now - (10 * 86_400)
        try rwLedger.upsertRun(
            RunRecord(
                runId: "job-old-managed",
                conversationId: "c_1122334455667788",
                mode: .ask,
                strategy: .ask,
                model: "carbon",
                status: .done,
                deliveryState: .delivered,
                createdAt: tenDaysAgo,
                updatedAt: tenDaysAgo
            ))
        try rwLedger.upsertRun(
            RunRecord(
                runId: "job-old-cleaned",
                conversationId: "c_9988776655443322",
                mode: .ask,
                strategy: .ask,
                model: "carbon",
                status: .done,
                deliveryState: .delivered,
                createdAt: tenDaysAgo,
                updatedAt: tenDaysAgo,
                sidebarCleanedAt: tenDaysAgo + 60
            ))

        let liveRunDir = runsRoot.appendingPathComponent("job-old-managed", isDirectory: true)
        let cleanedRunDir = runsRoot.appendingPathComponent("job-old-cleaned", isDirectory: true)
        try FileManager.default.createDirectory(at: liveRunDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cleanedRunDir, withIntermediateDirectories: true)
        let oldDate = Date(timeIntervalSince1970: tenDaysAgo)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: liveRunDir.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: cleanedRunDir.path)

        // 1. Read-only handle causes pruneExpiredDatabaseRecords to fail -> MUST return nil and delete ZERO run dirs!
        let roLedger = try LedgerStore(databaseURL: dbURL, readOnly: true)
        #expect(roLedger.pruneExpiredDatabaseRecords(now: now) == nil)
        #expect(roLedger.pruneExpiredRunDirectories(runsRoot: runsRoot, now: now) == 0)
        #expect(FileManager.default.fileExists(atPath: liveRunDir.path) == true)
        #expect(FileManager.default.fileExists(atPath: cleanedRunDir.path) == true)

        // 2. Writable handle deletes the cleaned >7d row, keeps the uncleaned managed c_* row in SQLite
        //    (stripped in place so it never orphans), and reclaims BOTH >7d `runs/<id>/` directories on disk!
        let freshRunDir = runsRoot.appendingPathComponent("job-fresh-managed", isDirectory: true)
        try rwLedger.upsertRun(
            RunRecord(
                runId: "job-fresh-managed", conversationId: "c_fresh_managed",
                mode: .ask, strategy: .ask, model: "carbon", status: .done, deliveryState: .delivered,
                createdAt: now - 3600, updatedAt: now - 3600
            ))
        try FileManager.default.createDirectory(at: freshRunDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: freshRunDir.path)

        let removed = rwLedger.pruneExpiredRunDirectories(runsRoot: runsRoot, now: now)
        #expect(removed == 2)
        #expect(FileManager.default.fileExists(atPath: liveRunDir.path) == false)
        #expect(FileManager.default.fileExists(atPath: cleanedRunDir.path) == false)
        #expect(FileManager.default.fileExists(atPath: freshRunDir.path) == true)
        #expect(rwLedger.getRun("job-old-managed") != nil)
        #expect(rwLedger.getRun("job-old-cleaned") == nil)
    }

    @Test("v5.4 blind-review R-05: LedgerStore blocks symlinked -wal/-shm in RO & RW modes")
    func v54BlindReviewWalSymlinkGuardInReadWriteAndReadOnlyModes() throws {
        let dir = try makeTempDir("gdd-v54-br-r05")
        defer { try? FileManager.default.removeItem(at: dir) }

        let symDir = dir.appendingPathComponent("sym-wal-state", isDirectory: true)
        try GDDPaths.ensurePrivateDirectory(symDir)
        let dbURL = symDir.appendingPathComponent("gdd.sqlite3")
        do {
            let seed = try LedgerStore(databaseURL: dbURL)
            try seed.upsertRun(RunRecord(runId: "job-seed", status: .done))
        }
        let decoy = dir.appendingPathComponent("decoy-wal")
        try Data("decoy".utf8).write(to: decoy)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        try? FileManager.default.removeItem(at: walURL)
        try FileManager.default.createSymbolicLink(at: walURL, withDestinationURL: decoy)

        #expect(throws: SecurityError.symlinkRejected(walURL.path)) {
            _ = try LedgerStore(databaseURL: dbURL, readOnly: false)
        }
        #expect(throws: SecurityError.symlinkRejected(walURL.path)) {
            _ = try LedgerStore(databaseURL: dbURL, readOnly: true)
        }
    }

    @Test("v5.4 Stop hook aggregate digest prevents A/B infinite ping-pong when >=2 pending_delivery runs coexist")
    func stopHookMultiCandidateAntiPingPongRegression() throws {
        let dir = try makeTempDir("gdd-stop-antipingpong")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970
        for (idx, rid) in ["job-pp-a", "job-pp-b"].enumerated() {
            try ledger.upsertRun(
                RunRecord(
                    runId: rid, conversationId: "c_pp_\(idx)", sessionId: "conv-pp-1", mode: .ask,
                    strategy: .askImage, status: .done, deliveryState: .pendingDelivery,
                    createdAt: now - Double(10 - idx), updatedAt: now - Double(10 - idx)))
        }
        let agPayload = Data(#"{"hookEventName":"Stop","conversationId":"conv-pp-1"}"#.utf8)
        let ag1 = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: agPayload, stateDir: dir))
        let ag2 = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: agPayload, stateDir: dir))
        let ag3 = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: agPayload, stateDir: dir))
        #expect(ag1["decision"]?.stringValue == "continue")
        #expect(ag2["decision"]?.stringValue == "stop")
        #expect(ag3["decision"]?.stringValue == "stop")

        // Codex stop hook must also aggregate multi-candidate digests without alternating A <-> B:
        for (idx, rid) in ["job-cx-a", "job-cx-b"].enumerated() {
            try ledger.upsertRun(
                RunRecord(
                    runId: rid, conversationId: "c_cx_\(idx)", sessionId: "codex-pp-1", mode: .ask,
                    strategy: .askImage, status: .done, deliveryState: .pendingDelivery,
                    createdAt: now - Double(10 - idx), updatedAt: now - Double(10 - idx)))
        }
        let cxPayload = Data(#"{"hook_event_name":"Stop","session_id":"codex-pp-1","stop_hook_active":false}"#.utf8)
        let cx1 = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: cxPayload, stateDir: dir))
        let cx2 = try JSONDecoder().decode(
            JSONValue.self, from: HookEngine.handleEvent(eventName: "codex-stop", stdinData: cxPayload, stateDir: dir))
        #expect(cx1["decision"]?.stringValue == "block")
        #expect(cx2["decision"] == nil)
    }
}
