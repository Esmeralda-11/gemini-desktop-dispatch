import Darwin
import Foundation
import Testing
@testable import GDDCore

@Suite("SQLite WAL Ledger, UILock & Lifecycle HookEngine")
struct LedgerAndHookTests {
    private func makeTempDir(_ prefix: String = "gdd-v4-ledger") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("LedgerStore persists runs, approvals, turn_intents, sticky sessions, and cooldowns across restarts with 0600 perms")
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
            slotId: "slot-2",
            markdown: "Implemented feature X",
            harvested: false,
            createdAt: now + 1,
            updatedAt: now + 1
        )
        try ledger1.upsertRun(run1)
        try ledger1.upsertRun(run2)
        try ledger1.upsertTurnIntent(TurnIntentRecord(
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
        #expect(summary.unharvestedDoneRuns == 1)

        let intent = ledger2.latestActiveTurnIntent(conversationId: "conv-a")
        #expect(intent?.allowDowngrade == true)
        #expect(intent?.explicitModel == "hydrogen")
        #expect(intent?.explicitLevel == "low")
        #expect(ledger2.isTierCoolingDown("neon") == true)
        #expect(ledger2.isTierCoolingDown("carbon") == false)
    }

    @Test("HookEngine PreInvocation captures human bracket intent, protects KV cache on invocationNum > 0, and deduplicates")
    func preInvocationHookGovernance() throws {
        let dir = try makeTempDir("gdd-hook-pre")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. invocationNum == 0 with explicit human `@g[hydrogen low]` records allowDowngrade = true & injects compact systemMessage.
        let req1 = Data(#"{"hookEventName":"PreInvocation","conversationId":"c1","invocationNum":0,"lastUserInput":"@g[hydrogen low] 快速翻译这句话"}"#.utf8)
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
        let req2 = Data(#"{"hookEventName":"PreInvocation","conversationId":"c1","invocationNum":1,"lastUserInput":"@g 重构项目"}"#.utf8)
        let out2 = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: req2, stateDir: dir, slotsRoot: slots)
        let json2 = try JSONDecoder().decode(JSONValue.self, from: out2)
        #expect(json2["injectSteps"] == nil)

        // 3. Duplicate identical digest on next turn is NOT re-injected.
        let outDup = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: req1, stateDir: dir, slotsRoot: slots)
        let jsonDup = try JSONDecoder().decode(JSONValue.self, from: outDup)
        #expect(jsonDup["injectSteps"] == nil)

        // 4. Plain `@g` without brackets records allowDowngrade == false so server blocks unauthorized downgrade.
        let req3 = Data(#"{"hookEventName":"PreInvocation","conversationId":"c2","invocationNum":0,"lastUserInput":"@g 帮我重构整个前端模块"}"#.utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: req3, stateDir: dir, slotsRoot: slots)
        let intent2 = ledger.latestActiveTurnIntent(conversationId: "c2")
        #expect(intent2?.allowDowngrade == false)
    }

    @Test("v4.1 HookEngine: subagent immunity, composite heavy vs quick exempt, multi-cmd arbitration, sticky finalize exit & step-5 escalation")
    func v41SmartTriggerSubagentImmunityAndEscalation() throws {
        let dir = try makeTempDir("gdd-hook-v41")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Subagent turn (empty lastUserInput) MUST NOT clobber parent human bracket intent!
        let parentReq = Data(#"{"hookEventName":"PreInvocation","conversationId":"parent-1","invocationNum":0,"lastUserInput":"@g[hydrogen low] 快速检查"}"#.utf8)
        _ = HookEngine.handleEvent(eventName: "PreInvocation", stdinData: parentReq, stateDir: dir, slotsRoot: slots)
        let subReq = Data(#"{"hookEventName":"PreInvocation","conversationId":"sub-1","invocationNum":0,"lastUserInput":""}"#.utf8)
        let subOut = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: subReq, stateDir: dir, slotsRoot: slots))
        #expect(subOut["injectSteps"] == nil)
        let ledger = try LedgerStore.persistent(stateDir: dir)
        #expect(ledger.latestActiveHumanConversationId() == "parent-1")
        #expect(ledger.latestActiveTurnIntent()?.allowDowngrade == true)

        // 2a. Under default `balanced` profile, non-@g heavy prompts stay unobtrusive (silent) for open-source users.
        let heavyNoAtG = Data(#"{"hookEventName":"PreInvocation","conversationId":"c-heavy-bal","invocationNum":0,"lastUserInput":"帮我整体优化一下全局规则，先出一个方案分析一下怎么提速。"}"#.utf8)
        let balancedOut = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: heavyNoAtG, stateDir: dir, slotsRoot: slots))
        #expect(balancedOut["injectSteps"] == nil)

        // 2b. Under `power` profile, non-@g composite heavy prompts trigger proactive escalation while short lookups stay silent.
        try ProfileStore.save(.power, stateDir: dir)
        let heavyPowerReq = Data(#"{"hookEventName":"PreInvocation","conversationId":"c-heavy","invocationNum":0,"lastUserInput":"帮我整体优化一下全局规则，先出一个方案分析一下怎么提速。"}"#.utf8)
        let heavyOut = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: heavyPowerReq, stateDir: dir, slotsRoot: slots))
        let heavyMsg = heavyOut["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(heavyMsg.contains("命中重活"))
        #expect(heavyMsg.contains("dispatch"))

        let shortLookup = Data(#"{"hookEventName":"PreInvocation","conversationId":"c-quick","invocationNum":0,"lastUserInput":"单号 88001234，看一下是什么时间，谁操作改了这条状态"}"#.utf8)
        let shortOut = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: shortLookup, stateDir: dir, slotsRoot: slots))
        #expect(shortOut["injectSteps"] == nil)

        // 3. Multi-command arbitration: `@g /swarm` maps to local slots.
        let swarmReq = Data(#"{"hookEventName":"PreInvocation","conversationId":"c-swarm","invocationNum":0,"lastUserInput":"@g /swarm 改造管理后台设置页原型"}"#.utf8)
        let swarmOut = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: swarmReq, stateDir: dir, slotsRoot: slots))
        let swarmMsg = swarmOut["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(swarmMsg.contains("@g + /swarm"))

        // 4. Sticky session exits cleanly on confirmation/decision reply (`# Re: ... ## 决定`) without nagging!
        let confirmReq = Data(##"{"hookEventName":"PreInvocation","conversationId":"c-swarm","invocationNum":0,"lastUserInput":"# Re: 优化方案\n## 决定\n1. 按推荐方案落地"}"##.utf8)
        let confirmOut = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: confirmReq, stateDir: dir, slotsRoot: slots))
        #expect(confirmOut["injectSteps"] == nil)
        #expect(ledger.getStickySession("c-swarm")?.phase == "finalize")

        // 5. Stage-2 mid-turn escalation (`invocationNum == 4`) fires ONCE if no recent run, and stays quiet if already dispatched!
        let step5Req = Data(#"{"hookEventName":"PreInvocation","conversationId":"c-mid","invocationNum":4,"lastUserInput":"帮我系统排查一下这个项目的整体问题并整理清单"}"#.utf8)
        let step5Out = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: step5Req, stateDir: dir, slotsRoot: slots))
        let step5Msg = step5Out["injectSteps"]?.arrayValue?.first?["systemMessage"]?["systemMessage"]?.stringValue ?? ""
        #expect(step5Msg.contains("连续执行 5 步"))
        // Deduplicated on repeat
        let step5Dup = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreInvocation", stdinData: step5Req, stateDir: dir, slotsRoot: slots))
        #expect(step5Dup["injectSteps"] == nil)
        // 6. Zero-DB fast-exit guarantee: invocationNum == 1 or empty input never creates gdd.sqlite3.
        let freshNoDBDir = try makeTempDir("gdd-hook-nodb")
        defer { try? FileManager.default.removeItem(at: freshNoDBDir) }
        _ = HookEngine.handleEvent(
            eventName: "PreInvocation",
            stdinData: Data(#"{"hookEventName":"PreInvocation","conversationId":"c-fast","invocationNum":1,"lastUserInput":"@g test"}"#.utf8),
            stateDir: freshNoDBDir,
            slotsRoot: slots
        )
        _ = HookEngine.handleEvent(
            eventName: "PreInvocation",
            stdinData: Data(#"{"hookEventName":"PreInvocation","conversationId":"c-sub","invocationNum":0,"lastUserInput":""}"#.utf8),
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
        try ledger.upsertRun(RunRecord(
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
        let stopB = Data(#"{"hookEventName":"Stop","conversationId":"sess-B","continuationActive":false,"terminationReason":"NO_TOOL_CALL"}"#.utf8)
        let resStopB = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopB, stateDir: dir))
        #expect(resStopB["decision"]?.stringValue == "stop")
        let stopA = Data(#"{"hookEventName":"Stop","conversationId":"sess-A","continuationActive":false,"terminationReason":"NO_TOOL_CALL"}"#.utf8)
        let resStopA = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopA, stateDir: dir))
        #expect(resStopA["decision"]?.stringValue == "continue")
    }

    @Test("HookEngine Stop is strictly edge-triggered (max 1 intercept), never loops on running jobs or continuationActive")
    func stopHookAntiLoopAndEdgeTrigger() throws {
        let dir = try makeTempDir("gdd-hook-stop")
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970

        // 1. Running job -> MUST return decision: "stop" (never busy-loops host!).
        try ledger.upsertRun(RunRecord(
            runId: "run-bg",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .running,
            slotId: "slot-1",
            createdAt: now,
            updatedAt: now
        ))
        let stopPayload = Data(#"{"hookEventName":"Stop","conversationId":"c1","continuationActive":false,"terminationReason":"COMPLETED"}"#.utf8)
        let resRunning = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopPayload, stateDir: dir))
        #expect(resRunning["decision"]?.stringValue == "stop")

        // 2. Needs approval -> intercepts ONCE with decision: "continue", then marks notifiedStop = true!
        try ledger.upsertRun(RunRecord(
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
        let resFirst = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopPayload, stateDir: dir))
        #expect(resFirst["decision"]?.stringValue == "continue")
        let firstReason = resFirst["reason"]?.stringValue ?? ""
        #expect(firstReason.contains("run-appr"))

        // 3. Second Stop call MUST return "stop" (max 1 intercept!).
        let resSecond = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: stopPayload, stateDir: dir))
        #expect(resSecond["decision"]?.stringValue == "stop")

        // 4. Even with another new unharvested run, continuationActive == true MUST return "stop"!
        try ledger.upsertRun(RunRecord(
            runId: "run-done-2",
            mode: .task,
            strategy: .slotPack,
            model: "carbon",
            status: .done,
            slotId: "slot-2",
            harvested: false,
            createdAt: now + 2,
            updatedAt: now + 2
        ))
        let contPayload = Data(#"{"hookEventName":"Stop","conversationId":"c1","continuationActive":true}"#.utf8)
        let resCont = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "Stop", stdinData: contPayload, stateDir: dir))
        #expect(resCont["decision"]?.stringValue == "stop")

        // 5. PreToolUse safe pass-through returns "ask" (never "allow").
        let preTool = try JSONDecoder().decode(JSONValue.self, from: HookEngine.handleEvent(eventName: "PreToolUse", stdinData: Data("{}".utf8), stateDir: dir))
        #expect(preTool["decision"]?.stringValue == "ask")
    }

    @Test("UILock serializes concurrent async callers without overlapping critical sections")
    func uiLockMutualExclusion() async throws {
        let dir = try makeTempDir("gdd-uilock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = UILock(lockFilePath: dir.appendingPathComponent("ui.lock").path)

        actor Counter {
            var active = 0
            var maxObserved = 0
            func enter() { active += 1; if active > maxObserved { maxObserved = active } }
            func leave() { active -= 1 }
        }
        let counter = Counter()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try? await lock.withLock {
                        await counter.enter()
                        try? await Task.sleep(nanoseconds: 15_000_000)
                        await counter.leave()
                    }
                }
            }
        }
        #expect(await counter.maxObserved == 1)

        // Verify bounded timeout prevents infinite hang when lock is held.
        try await lock.acquire()
        defer { Task { await lock.release() } }
        await #expect(throws: UILockError.self) {
            try await lock.acquire(timeoutSeconds: 0.08)
        }
    }
}
