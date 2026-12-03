import Foundation
import Testing
@testable import GDDCore

private actor MockDriverState {
    var doctorReport: DoctorReport
    var submittedRequests: [SubmitRequest] = []
    var turnScript: [String: [TurnState]] = [:]
    var convCounter = 0

    init(doctorReport: DoctorReport) {
        self.doctorReport = doctorReport
    }

    func setTurnScript(convId: String, states: [TurnState]) {
        turnScript[convId] = states
    }

    func nextSubmit(_ req: SubmitRequest) -> SubmitResult {
        submittedRequests.append(req)
        let conv: ConversationRef
        if let existing = req.conversation {
            conv = existing
        } else {
            convCounter += 1
            conv = ConversationRef(id: "conv-\(convCounter)", title: "Test", isTemporary: !req.keepHistory)
        }
        return SubmitResult(
            conversation: conv,
            appliedModel: req.model,
            appliedLevel: req.level,
            note: nil
        )
    }

    func nextRead(_ conv: ConversationRef) -> TurnState {
        guard var list = turnScript[conv.id], !list.isEmpty else {
            return .done(markdown: "Mock answer for \(conv.id)", steps: [])
        }
        let head = list.removeFirst()
        if list.isEmpty {
            turnScript[conv.id] = [head]
        } else {
            turnScript[conv.id] = list
        }
        return head
    }
}

private struct MockDriver: GeminiDriving {
    let state: MockDriverState

    init(
        availableModels: [String] = ["auto", "hydrogen", "neon", "carbon"],
        availableLevelsByModel: [String: [String]] = [
            "auto": [],
            "hydrogen": ["low", "medium", "high"],
            "neon": ["low", "medium", "high"],
            "carbon": ["low", "medium", "high"],
        ]
    ) {
        self.state = MockDriverState(
            doctorReport: DoctorReport(
                ok: true,
                appInstalled: true,
                appRunning: true,
                axTrusted: true,
                availableModels: availableModels,
                availableLevelsByModel: availableLevelsByModel,
                notes: []
            )
        )
    }

    func doctor(includeModels: Bool) async -> DoctorReport {
        await state.doctorReport
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        await state.nextSubmit(req)
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        await state.nextRead(conv)
    }
}

@Suite("MCPServer JSON-RPC and 4 Tools Validation")
struct MCPServerAndToolsTests {
    @Test("JSON-RPC initialize, ping, tools/list, notifications, and error codes")
    func jsonRpcLifecycle() async throws {
        let driver = MockDriver()
        let executor = ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000)
        let server = MCPServer(executor: executor)

        // 1. initialize
        let initRespRaw = await server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#)
        let initResp = try #require(initRespRaw)
        let initData = try #require(initResp.data(using: .utf8))
        let initRPC = try JSONDecoder().decode(RPCResponse.self, from: initData)
        #expect(initRPC.id == .int(1))
        #expect(initRPC.error == nil)
        #expect(initRPC.result?["serverInfo"]?["name"]?.stringValue == "gemini-desktop-dispatch")

        // 2. notification (no id -> nil response)
        let notifResp = await server.handleLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(notifResp == nil)

        // 3. ping
        let pingRespRaw = await server.handleLine(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#)
        let pingRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(#require(pingRespRaw).utf8))
        #expect(pingRPC.id == .string("p1"))
        #expect(pingRPC.result == .object([:]))

        // 4. tools/list exposes exactly ask, wait, reply, status
        let listRespRaw = await server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let listRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(#require(listRespRaw).utf8))
        let tools = listRPC.result?["tools"]?.arrayValue ?? []
        let names = tools.compactMap { $0["name"]?.stringValue }
        #expect(names == ["ask", "wait", "reply", "status"])

        // 5. unknown method -> -32601
        let unknownRaw = await server.handleLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/bogus"}"#)
        let unknownRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(#require(unknownRaw).utf8))
        #expect(unknownRPC.error?.code == RPCCode.methodNotFound)

        // 6. malformed JSON -> -32700
        let parseErrRaw = await server.handleLine("{bad json")
        let parseErrRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(#require(parseErrRaw).utf8))
        #expect(parseErrRPC.error?.code == RPCCode.parseError)
    }

    @Test("MCPServer streams newline-delimited JSON-RPC over Pipe and exits cleanly on EOF")
    func stdioPipeRoundTripAndEOF() async throws {
        let driver = MockDriver()
        let server = MCPServer(executor: ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000))

        let inPipe = Pipe()
        let outPipe = Pipe()

        let serverTask = Task {
            await server.run(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
            try? outPipe.fileHandleForWriting.close()
        }

        let requests = [
            #"{"jsonrpc":"2.0","id":10,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"status","arguments":{"include_models":true}}}"#,
        ].joined(separator: "\n") + "\n"

        inPipe.fileHandleForWriting.write(Data(requests.utf8))
        try inPipe.fileHandleForWriting.close()

        await serverTask.value

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let outText = String(decoding: outData, as: UTF8.self)
        let lines = outText.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)

        let resp1 = try JSONDecoder().decode(RPCResponse.self, from: Data(lines[0].utf8))
        #expect(resp1.id == .int(10))

        let resp2 = try JSONDecoder().decode(RPCResponse.self, from: Data(lines[1].utf8))
        #expect(resp2.id == .int(11))
        #expect(resp2.result?["isError"]?.boolValue == false)
        let text = resp2.result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("hydrogen"))
    }

    @Test("MCPServer responds immediately over open Pipe without waiting for stdin EOF")
    func streamingPipeBeforeEOF() async throws {
        let driver = MockDriver()
        let server = MCPServer(executor: ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000))

        let inPipe = Pipe()
        let outPipe = Pipe()

        let serverTask = Task {
            await server.run(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
            try? outPipe.fileHandleForWriting.close()
        }

        // Send initialize WITHOUT closing stdin
        let initReq = #"{"jsonrpc":"2.0","id":101,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"# + "\n"
        inPipe.fileHandleForWriting.write(Data(initReq.utf8))

        let line1 = try await readSingleLineWithTimeout(from: outPipe.fileHandleForReading, timeoutSeconds: 2.0)
        let rpc1 = try JSONDecoder().decode(RPCResponse.self, from: Data(line1.utf8))
        #expect(rpc1.id == .int(101))
        #expect(rpc1.result?["serverInfo"]?["name"]?.stringValue == "gemini-desktop-dispatch")

        // Send second request while stdin is STILL open
        let pingReq = #"{"jsonrpc":"2.0","id":102,"method":"ping"}"# + "\n"
        inPipe.fileHandleForWriting.write(Data(pingReq.utf8))

        let line2 = try await readSingleLineWithTimeout(from: outPipe.fileHandleForReading, timeoutSeconds: 2.0)
        let rpc2 = try JSONDecoder().decode(RPCResponse.self, from: Data(line2.utf8))
        #expect(rpc2.id == .int(102))
        #expect(rpc2.result == .object([:]))

        // Now close stdin -> server exits cleanly
        try inPipe.fileHandleForWriting.close()
        await serverTask.value
    }

    private func readSingleLineWithTimeout(from handle: FileHandle, timeoutSeconds: TimeInterval) async throws -> String {
        let fd = handle.fileDescriptor
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date().addingTimeInterval(timeoutSeconds)
                var lineBytes: [UInt8] = []
                var byte: UInt8 = 0
                while Date() < deadline {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let remainingMs = max(1, Int32(deadline.timeIntervalSinceNow * 1000))
                    let pollRes = Darwin.poll(&pfd, 1, remainingMs)
                    if pollRes > 0 {
                        let n = Darwin.read(fd, &byte, 1)
                        if n == 1 {
                            if byte == 0x0A {
                                continuation.resume(returning: String(decoding: lineBytes, as: UTF8.self))
                                return
                            }
                            lineBytes.append(byte)
                        } else if n == 0 {
                            continuation.resume(returning: String(decoding: lineBytes, as: UTF8.self))
                            return
                        } else if errno != EINTR {
                            continuation.resume(throwing: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
                            return
                        }
                    } else if pollRes == 0 {
                        break
                    } else if errno != EINTR {
                        continuation.resume(throwing: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
                        return
                    }
                }
                continuation.resume(throwing: NSError(domain: "TestTimeout", code: 1))
            }
        }
    }

    @Test("4 tools validation: NUL rejection, strict vs degraded level, compare, wait, approval+reply, output_file")
    func toolsExecutionAndValidation() async throws {
        let driver = MockDriver(
            availableModels: ["auto", "hydrogen", "neon", "carbon"],
            availableLevelsByModel: [
                "auto": [],
                "hydrogen": ["low"],
                "neon": ["low", "medium"],
                "carbon": ["low", "medium", "high"],
            ]
        )
        let jobStore = JobStore()
        let executor = ToolExecutor(
            driver: driver,
            jobStore: jobStore,
            pollIntervalNanoseconds: 1_000_000,
            deadlineOverrideSeconds: 0.05
        )

        // 1. NUL byte rejection
        let nulOutcome = await executor.execute(name: "ask", arguments: .object(["prompt": .string("hi\0there")]))
        #expect(nulOutcome.isError == true)

        // 2. Preset degradation when level unavailable (think requests neon + high, neon only has [low, medium])
        // Defaults to Task mode (keepHistory == true, temporary_chat == false, footer ends with `task`)
        let degraded = await executor.execute(name: "ask", arguments: .object(["prompt": .string("@g2 think why?")]))
        #expect(degraded.isError == false)
        #expect(degraded.payload["level"]?.stringValue == "medium")
        #expect(degraded.payload["note"]?.stringValue == "high unavailable → medium")
        #expect(degraded.payload["mode"]?.stringValue == "task")
        #expect(degraded.payload["temporary_chat"]?.boolValue == false)
        #expect(degraded.payload["footer"]?.stringValue?.hasSuffix("· task") == true)
        let firstSubmitted = await driver.state.submittedRequests.first
        #expect(firstSubmitted?.mode == .task)
        #expect(firstSubmitted?.keepHistory == true)

        // 3. Strict manual override fails with English error listing available options
        let strictFail = await executor.execute(name: "ask", arguments: .object(["prompt": .string("@g2[neon high] why?")]))
        #expect(strictFail.isError == true)
        let errText = strictFail.payload["error"]?.stringValue ?? ""
        #expect(errText.contains("low, medium"))

        // 4. Parallel compare (>4 rejected, 2 succeeds and forces keepHistory == true)
        let tooMany = await executor.execute(
            name: "ask",
            arguments: .object(["tasks": .array(["1", "2", "3", "4", "5"].map(JSONValue.string))])
        )
        #expect(tooMany.isError == true)

        let compareOk = await executor.execute(
            name: "ask",
            arguments: .object(["prompt": .string("@g2 compare Redis vs SQLite")])
        )
        #expect(compareOk.isError == false)
        #expect(compareOk.payload["parallel"]?.boolValue == true)
        let compareResults = compareOk.payload["results"]?.arrayValue ?? []
        #expect(compareResults.count == 2)
        for item in compareResults {
            #expect(item["temporary_chat"]?.boolValue == false)
            if let jid = item["job_id"]?.stringValue {
                let job = await jobStore.getJob(jid)
                #expect(job?.keepHistory == true)
            }
        }
        let submittedReqs = await driver.state.submittedRequests
        #expect(submittedReqs.suffix(2).allSatisfy { $0.keepHistory == true })

        // Task mode also forces keepHistory == true
        let taskModeAsk = await executor.execute(
            name: "ask",
            arguments: .object(["prompt": .string("inspect files"), "mode": .string("task")])
        )
        #expect(taskModeAsk.isError == false)
        #expect(taskModeAsk.payload["temporary_chat"]?.boolValue == false)
        let taskReqs = await driver.state.submittedRequests
        #expect(taskReqs.last?.keepHistory == true)

        // 5. wait on running job + approval card + reply
        // Pre-seed script for the next conversation (conv-5)
        await driver.state.setTurnScript(
            convId: "conv-5",
            states: [
                .running(elapsed: 0.1),
                .running(elapsed: 0.2),
            ]
        )
        let runningAsk = await executor.execute(
            name: "ask",
            arguments: .object(["prompt": .string("@g2 code edit config")])
        )
        #expect(runningAsk.payload["status"]?.stringValue == "running")
        let jobId = try #require(runningAsk.payload["job_id"]?.stringValue)

        // Now driver requests approval
        await driver.state.setTurnScript(
            convId: "conv-5",
            states: [.needsApproval(prompt: "Run swift test?", buttons: ["Allow", "Deny"])]
        )
        let waitedApproval = await executor.execute(
            name: "wait",
            arguments: .object(["job_id": .string(jobId)])
        )
        #expect(waitedApproval.payload["status"]?.stringValue == "needs_approval")
        #expect(waitedApproval.payload["approval_buttons"]?.arrayValue?.map(\.stringValue) == ["Allow", "Deny"])

        // Reply clicking Allow -> done, plus explicit output_file write
        await driver.state.setTurnScript(
            convId: "conv-5",
            states: [.done(markdown: "All checks passed.", steps: ["Ran swift test"])]
        )
        let outFile = "/tmp/gdd-tool-out-\(UUID().uuidString)/ans.md"
        defer { try? FileManager.default.removeItem(atPath: (outFile as NSString).deletingLastPathComponent) }

        let replied = await executor.execute(
            name: "reply",
            arguments: .object([
                "job_id": .string(jobId),
                "approve_button": .string("Allow"),
                "output_file": .string(outFile),
            ])
        )
        #expect(replied.isError == false)
        #expect(replied.payload["status"]?.stringValue == "done")
        #expect(replied.payload["markdown"]?.stringValue == "All checks passed.")
        let writtenText = try String(contentsOfFile: outFile, encoding: .utf8)
        #expect(writtenText.contains("All checks passed."))
        #expect(writtenText.contains("— Gemini ·"))

        // 6. status shows recorded turns in session metrics
        let statusOutcome = await executor.execute(name: "status", arguments: .object(["include_models": .bool(true)]))
        #expect(statusOutcome.isError == false)
        let recorded = statusOutcome.payload["session_metrics"]?["recordedTurnsCount"]?.intValue ?? 0
        #expect(recorded >= 1)

        // 7. Explicit mode: "ask" remains available as opt-in escape hatch
        let explicitAsk = await executor.execute(
            name: "ask",
            arguments: .object(["prompt": .string("quick chat"), "mode": .string("ask")])
        )
        #expect(explicitAsk.isError == false)
        #expect(explicitAsk.payload["mode"]?.stringValue == "ask")
        #expect(explicitAsk.payload["temporary_chat"]?.boolValue == true)
        #expect(explicitAsk.payload["footer"]?.stringValue?.hasSuffix("· temporary chat") == true)

        // 8. Reply by unknown conversation_id (e.g., cross-session) defaults to Task mode
        let replyByConv = await executor.execute(
            name: "reply",
            arguments: .object(["conversation_id": .string("c_external_task"), "prompt": .string("follow up")])
        )
        #expect(replyByConv.isError == false)
        #expect(replyByConv.payload["mode"]?.stringValue == "task")
        #expect(replyByConv.payload["footer"]?.stringValue?.hasSuffix("· task") == true)
    }
}
