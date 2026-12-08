import Foundation
import Testing
@testable import GDDCore

@Suite("Cross-Session Cmd+Q Reconnect PreInvocation Broadcast & Stop Isolation")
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

    @Test("Cmd+Q new conversationId receives 1-line PreInvocation broadcast for offline backgroundCompleted runs, deduplicates via sticky.lastDigest, and silences after continue() consumption")
    func crossSessionOfflineCompletedBroadcastDedupAndClear() async throws {
        let dir = try makeTempDir("gdd-reconnect-done")
        let slots = dir.appendingPathComponent("slots", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ledger = try LedgerStore.persistent(stateDir: dir)
        let now = Date().timeIntervalSince1970

        // 1. Seed offline background-completed slot runs from `sess-before-quit`, plus a normal Ask run and a >24h old run (both must be ignored!).
        try ledger.upsertRun(RunRecord(
            runId: "job-offline-1",
            conversationId: "conv-1",
            sessionId: "sess-before-quit",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            markdown: "Report 1 ready",
            harvested: true,
            notifiedStop: false,
            createdAt: now - 300,
            updatedAt: now - 120,
            backgroundCompleted: true
        ))
        try ledger.upsertRun(RunRecord(
            runId: "job-offline-2",
            conversationId: "conv-2",
            sessionId: "sess-before-quit",
            mode: .task,
            strategy: .slotGit,
            status: .done,
            markdown: "Patch 2 ready",
            harvested: true,
            notifiedStop: false,
            createdAt: now - 280,
            updatedAt: now - 60,
            backgroundCompleted: true
        ))
        // Normal Ask run (harvested == false, backgroundCompleted == false) MUST NOT trigger slot broadcast!
        try ledger.upsertRun(RunRecord(
            runId: "job-normal-ask",
            conversationId: "conv-ask",
            sessionId: "sess-before-quit",
            mode: .ask,
            strategy: .ephemeralAsk,
            status: .done,
            markdown: "Quick answer",
            harvested: false,
            notifiedStop: false,
            createdAt: now - 50,
            updatedAt: now - 40
        ))
        // Stale >24h background run MUST NOT trigger 24h fallback broadcast!
        try ledger.upsertRun(RunRecord(
            runId: "job-stale-48h",
            conversationId: "conv-old",
            sessionId: "sess-ancient",
            mode: .task,
            strategy: .slotPack,
            status: .done,
            harvested: true,
            notifiedStop: false,
            createdAt: now - 172_800,
            updatedAt: now - 172_800,
            backgroundCompleted: true
        ))

        // 2. Reopen Antigravity with brand-new `conversationId: "sess-after-reopen"` -> Turn 1 emits exact 1-line notice!
        let preTurn1 = Data(#"{"hookEventName":"PreInvocation","conversationId":"sess-after-reopen","invocationNum":0,"lastUserInput":"刚重开窗口，看一下刚才的进展"}"#.utf8)
        let rawMsg1 = try extractInjectedMessage(
            HookEngine.handleEvent(eventName: "PreInvocation", stdinData: preTurn1, stateDir: dir, slotsRoot: slots)
        )
        let msg1 = try #require(rawMsg1)
        #expect(!msg1.contains("\n"))
        #expect(msg1.contains("[gdd] 离线期间后台已完成 2 个槽位任务"))
        #expect(msg1.contains("job-offline-2"))
        #expect(msg1.contains("job-offline-1"))
        #expect(!msg1.contains("job-normal-ask"))
        #expect(!msg1.contains("job-stale-48h"))
        #expect(ledger.getStickySession("sess-after-reopen")?.lastDigest == "global-done:job-offline-2,job-offline-1")

        // 3. Turn 2 in the SAME session (`sess-after-reopen`) MUST NOT repeat the broadcast (`sticky.lastDigest` dedup!).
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

        // 5. Host agent consumes results via `ToolExecutor.execute(name: "continue", ...)` -> clears `backgroundCompleted` so a 3rd fresh session stays silent!
        actor NoopDriver: GeminiDriving {
            func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
                DoctorReport(ok: true, appInstalled: true, appRunning: true, axTrusted: true)
            }
            func submit(_ req: SubmitRequest) async throws -> SubmitResult { throw DriverError.notImplemented("unused") }
            func read(_ conv: ConversationRef) async throws -> TurnState { .done(markdown: "ok", steps: []) }
        }
        let exec = try ToolExecutor(
            driver: NoopDriver(),
            uiLock: UILock(lockFilePath: dir.appendingPathComponent("ui.lock").path),
            ledger: ledger,
            profileStateDir: dir,
            slotsRoot: slots
        )
        let consumed = await exec.execute(name: "continue", arguments: .object([
            "action": .string("wait"),
            "job_ids": .array([.string("job-offline-1"), .string("job-offline-2")]),
        ]))
        #expect(consumed.isError == false)
        #expect(ledger.getRun("job-offline-1")?.backgroundCompleted == false)
        #expect(ledger.getRun("job-offline-2")?.backgroundCompleted == false)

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
            notifiedStop: false,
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
}
