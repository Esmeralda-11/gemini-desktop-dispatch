import Darwin
import Foundation
import Testing
@testable import GDDCore

private actor MockDriverState {
    var doctorReport: DoctorReport
    var doctorCalls: [(includeModels: Bool, includeFolders: Bool)] = []
    var submittedRequests: [SubmitRequest] = []
    var waitSignalCalls: [(convId: String, maxWait: TimeInterval)] = []
    var turnScript: [String: [TurnState]] = [:]
    var submitError: DriverError? = nil
    var readErrorByConv: [String: DriverError] = [:]
    var convCounter = 0

    init(doctorReport: DoctorReport) {
        self.doctorReport = doctorReport
    }

    func recordDoctor(includeModels: Bool, includeFolders: Bool) -> DoctorReport {
        doctorCalls.append((includeModels: includeModels, includeFolders: includeFolders))
        var rep = doctorReport
        if !includeModels {
            rep.availableModels = []
            rep.availableLevelsByModel = [:]
        }
        if !includeFolders {
            rep.authorizedFolders = []
        }
        return rep
    }

    func recordWaitSignal(convId: String, maxWait: TimeInterval) {
        waitSignalCalls.append((convId: convId, maxWait: maxWait))
    }

    func clearLogs() {
        doctorCalls.removeAll()
        submittedRequests.removeAll()
        waitSignalCalls.removeAll()
    }

    func setTurnScript(convId: String, states: [TurnState]) {
        turnScript[convId] = states
    }

    func setSubmitError(_ err: DriverError?) {
        submitError = err
    }

    func setReadError(convId: String, error: DriverError?) {
        readErrorByConv[convId] = error
    }

    func nextSubmit(_ req: SubmitRequest) throws -> SubmitResult {
        if let err = submitError {
            throw err
        }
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
            appliedMode: req.mode,
            appliedFolder: req.folder,
            note: nil
        )
    }

    func nextRead(_ conv: ConversationRef) throws -> TurnState {
        if let err = readErrorByConv[conv.id] {
            throw err
        }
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
        ],
        authorizedFolders: [AuthorizedFolderEntry] = [
            AuthorizedFolderEntry(path: "/private/tmp/slot-1", name: "slot-1"),
            AuthorizedFolderEntry(path: "/private/tmp/slot-2", name: "slot-2"),
        ]
    ) {
        self.state = MockDriverState(
            doctorReport: DoctorReport(
                ok: true,
                version: "3.0.0",
                appInstalled: true,
                appRunning: true,
                axTrusted: true,
                focusPreserved: true,
                availableModels: availableModels,
                availableLevelsByModel: availableLevelsByModel,
                authorizedFolders: authorizedFolders,
                notes: []
            )
        )
    }

    func doctor(includeModels: Bool, includeFolders: Bool) async -> DoctorReport {
        await state.recordDoctor(includeModels: includeModels, includeFolders: includeFolders)
    }

    func submit(_ req: SubmitRequest) async throws -> SubmitResult {
        try await state.nextSubmit(req)
    }

    func read(_ conv: ConversationRef) async throws -> TurnState {
        try await state.nextRead(conv)
    }

    func waitForTurnSignal(_ conv: ConversationRef, maxWait: TimeInterval) async {
        await state.recordWaitSignal(convId: conv.id, maxWait: maxWait)
        let quickNs = UInt64(min(0.002, max(0.0005, maxWait)) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: quickNs)
    }
}

private actor MockToolsApiState {
    var authenticated: Bool
    var calls: [(action: String, args: [String: JSONValue])] = []

    init(authenticated: Bool) {
        self.authenticated = authenticated
    }

    func handle(_ args: [String: JSONValue]) -> ToolCallOutcome {
        let action = (args["action"]?.stringValue ?? "").lowercased()
        calls.append((action: action, args: args))
        switch action {
        case "status":
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "installed": .bool(true),
                "authenticated": .bool(authenticated),
                "default_model": .string("gemini-4-hydrogen"),
            ]))
        case "route":
            let engine = (args["engine"]?.stringValue ?? "auto").lowercased()
            let chosen = (engine == "api" || (engine == "auto" && authenticated)) ? "api" : "desktop"
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "engine": .string(chosen),
                "ready": .bool(chosen == "desktop" || authenticated),
                "reason": .string("mock-route-\(chosen)"),
            ]))
        case "run":
            let prompt = args["prompt"]?.stringValue ?? ""
            return ToolCallOutcome(payload: .object([
                "ok": .bool(true),
                "engine": .string("api"),
                "model": .string(args["model"]?.stringValue ?? "gemini-4-hydrogen"),
                "text": .string("API reply for: \(prompt)"),
                "interaction_id": .string("inter-mock-\(calls.count)"),
            ]))
        default:
            return .error("Unsupported mock api action '\(action)'.")
        }
    }
}

private struct MockToolsApiModule: NativeToolModule {
    let state: MockToolsApiState

    func execute(args: [String: JSONValue]) async -> ToolCallOutcome {
        await state.handle(args)
    }
}

@Suite("MCPServer JSON-RPC and v3 Diamond Tools Validation")
struct MCPServerAndToolsTests {
    @Test("JSON-RPC initialize (v3.0.0), ping, tools/list (EXACTLY 3 Diamond tools < 7500B), notifications, and error codes")
    func jsonRpcLifecycle() async throws {
        let driver = MockDriver()
        let executor = ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000)
        let server = MCPServer(executor: executor)

        // 1. initialize
        let initRespRaw = await server.handleLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#)
        let initResp = try #require(initRespRaw)
        let initRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(initResp.utf8))
        #expect(initRPC.id == .int(1))
        #expect(initRPC.error == nil)
        #expect(initRPC.result?["serverInfo"]?["name"]?.stringValue == "gemini-desktop-dispatch")
        #expect(initRPC.result?["serverInfo"]?["version"]?.stringValue == "3.0.0")

        // 2. notification (no id -> nil response)
        let notifResp = await server.handleLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(notifResp == nil)

        // 3. ping
        let pingRespRaw = await server.handleLine(#"{"jsonrpc":"2.0","id":"p1","method":"ping"}"#)
        let pingRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(#require(pingRespRaw).utf8))
        #expect(pingRPC.id == .string("p1"))
        #expect(pingRPC.result == .object([:]))

        // 4. tools/list exposes EXACTLY 3 compact Diamond tools (< 7500 bytes, < 7 KB target)
        let listRespRaw = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let listBytes = listRespRaw.utf8.count
        #expect(listBytes < 7000, "Expected compact tools/list schema < 7000 bytes, got \(listBytes)")
        let listRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(listRespRaw.utf8))
        let tools = listRPC.result?["tools"]?.arrayValue ?? []
        let names = tools.compactMap { $0["name"]?.stringValue }
        #expect(names == ["dispatch", "continue", "inspect"])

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
            #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"gemini_desktop_doctor","arguments":{"include_models":true,"list_folders":true}}}"#,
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
        #expect(text.contains("authorized_folders"))
        #expect(text.contains("authorized_folder_paths"))
        #expect(text.contains("focus_preserved"))
        #expect(text.contains("3.0.0"))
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

        let initReq = #"{"jsonrpc":"2.0","id":101,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"# + "\n"
        inPipe.fileHandleForWriting.write(Data(initReq.utf8))

        let line1 = try await readSingleLineWithTimeout(from: outPipe.fileHandleForReading, timeoutSeconds: 2.0)
        let rpc1 = try JSONDecoder().decode(RPCResponse.self, from: Data(line1.utf8))
        #expect(rpc1.id == .int(101))

        let pingReq = #"{"jsonrpc":"2.0","id":102,"method":"ping"}"# + "\n"
        inPipe.fileHandleForWriting.write(Data(pingReq.utf8))

        let line2 = try await readSingleLineWithTimeout(from: outPipe.fileHandleForReading, timeoutSeconds: 2.0)
        let rpc2 = try JSONDecoder().decode(RPCResponse.self, from: Data(line2.utf8))
        #expect(rpc2.id == .int(102))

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

    @Test("Plain prompt honors explicit MCP preset (think/code/review/compare) instead of clobbering with hydrogen/low")
    func presetHonoredWithPlainPrompt() async throws {
        let driver = MockDriver()
        let executor = ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000)

        let thinkRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("why does cache invalidate?"), "preset": .string("think")])
        )
        #expect(thinkRes.isError == false)
        #expect(thinkRes.payload["model"]?.stringValue == "neon")
        #expect(thinkRes.payload["level"]?.stringValue == "high")
        #expect(thinkRes.payload["mode"]?.stringValue == "ask")
        #expect(thinkRes.payload["temporary_chat"]?.boolValue == true)
        #expect(thinkRes.payload["footer"]?.stringValue?.hasSuffix("· temporary chat") == true)

        let codeRes = await executor.execute(
            name: "ask",
            arguments: .object(["prompt": .string("write merge sort"), "preset": .string("code")])
        )
        #expect(codeRes.isError == false)
        #expect(codeRes.payload["model"]?.stringValue == "carbon")
        #expect(codeRes.payload["level"]?.stringValue == "medium")

        let reviewRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("review this design"), "preset": .string("review")])
        )
        #expect(reviewRes.isError == false)
        #expect(reviewRes.payload["model"]?.stringValue == "carbon")
        #expect(reviewRes.payload["level"]?.stringValue == "high")

        // Model=auto without explicit level must not produce a bogus `low unavailable -> none` note
        let autoRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("hello"), "model": .string("auto")])
        )
        #expect(autoRes.isError == false)
        #expect(autoRes.payload["model"]?.stringValue == "auto")
        #expect(autoRes.payload["level"] == .null)
        #expect(autoRes.payload["note"] == nil)
    }

    @Test("Default Ask mode vs auto-Task mode with folder, overlap blocking, and cross-session followup mode")
    func askDefaultFolderAutoTaskAndOverlapGuard() async throws {
        let base = "/tmp/gdd-tools-folders-\(UUID().uuidString)"
        let slot1 = "\(base)/slot-1"
        let slot1Child = "\(base)/slot-1/sub"
        let slot2 = "\(base)/slot-2"
        try FileManager.default.createDirectory(atPath: slot1Child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: slot2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }

        let driver = MockDriver()
        let jobStore = JobStore()
        let executor = ToolExecutor(driver: driver, jobStore: jobStore, pollIntervalNanoseconds: 1_000_000)

        // 1. Default @g prompt -> Ask mode + temporary chat
        let askRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("@g explain actors")])
        )
        #expect(askRes.isError == false)
        #expect(askRes.payload["mode"]?.stringValue == "ask")
        #expect(askRes.payload["temporary_chat"]?.boolValue == true)
        #expect(askRes.payload["conversation_id"]?.stringValue == askRes.payload["conv_id"]?.stringValue)
        #expect(askRes.payload["version"]?.stringValue == "3.0.0")

        // 2. Providing folder auto-switches to Task mode + keep_history=true
        let taskRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("refactor"), "folder": .string(slot1)])
        )
        #expect(taskRes.isError == false)
        #expect(taskRes.payload["mode"]?.stringValue == "task")
        #expect(taskRes.payload["temporary_chat"]?.boolValue == false)
        #expect(taskRes.payload["footer"]?.stringValue?.hasSuffix("· task") == true)
        let taskJobId = try #require(taskRes.payload["job_id"]?.stringValue)

        // 3. Concurrent tasks with overlapping folders (parent/child or identical) are rejected!
        let overlapParentChild = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object([
                "tasks": .array([
                    .object(["prompt": .string("task A"), "folder": .string(slot1)]),
                    .object(["prompt": .string("task B"), "folder": .string(slot1Child)]),
                ]),
            ])
        )
        #expect(overlapParentChild.isError == true)
        let overlapErr = overlapParentChild.payload["error"]?.stringValue ?? ""
        #expect(overlapErr.contains("overlapping folders"))

        let overlapSharedTopFolder = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object([
                "tasks": .array([.string("task A"), .string("task B")]),
                "folder": .string(slot1),
            ])
        )
        #expect(overlapSharedTopFolder.isError == true)

        // 4. Concurrent tasks with distinct non-overlapping folders succeed!
        let distinctFolders = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object([
                "tasks": .array([
                    .object(["title": .string("Slot 1"), "prompt": .string("work 1"), "folder": .string(slot1)]),
                    .object(["title": .string("Slot 2"), "prompt": .string("work 2"), "folder": .string(slot2)]),
                ]),
            ])
        )
        #expect(distinctFolders.isError == false)
        #expect(distinctFolders.payload["results"]?.arrayValue?.count == 2)
        #expect(distinctFolders.payload["tasks"]?.arrayValue?.count == 2)

        // 5. Followup on known Task job preserves Task mode
        let followupTask = await executor.execute(
            name: "gemini_desktop_followup",
            arguments: .object(["job_id": .string(taskJobId), "prompt": .string("also add tests")])
        )
        #expect(followupTask.isError == false)
        #expect(followupTask.payload["mode"]?.stringValue == "task")
        #expect(followupTask.payload["footer"]?.stringValue?.hasSuffix("· task") == true)

        // 6. Cross-session followup via `conv_id` (not in JobStore) does NOT mislabel as Task
        let crossSession = await executor.execute(
            name: "gemini_desktop_followup",
            arguments: .object(["conv_id": .string("sidebar.conversation.c_ext_ask"), "prompt": .string("continue")])
        )
        #expect(crossSession.isError == false)
        #expect(crossSession.payload["mode"]?.stringValue == "ask")
        #expect(crossSession.payload["conv_id"]?.stringValue == "sidebar.conversation.c_ext_ask")
        #expect(crossSession.payload["conversation_id"]?.stringValue == "sidebar.conversation.c_ext_ask")
        #expect(crossSession.payload["footer"]?.stringValue?.hasSuffix("· kept") == true)
    }

    @Test("output_file persists across wait and needs_approval resumes cleanly via wait")
    func outputFilePersistsAcrossWaitAndNeedsApprovalResumes() async throws {
        let stateDir = URL(fileURLWithPath: "/tmp/gdd-out-wait-\(UUID().uuidString)", isDirectory: true)
        let outFile = "/tmp/gdd-deferred-out-\(UUID().uuidString)/report.md"
        defer {
            try? FileManager.default.removeItem(at: stateDir)
            try? FileManager.default.removeItem(atPath: (outFile as NSString).deletingLastPathComponent)
        }

        let driver = MockDriver()
        await driver.state.setTurnScript(
            convId: "conv-1",
            states: [.running(elapsed: 0.1), .running(elapsed: 0.2)]
        )

        // Process 1: batch returns `running` with output_file stored on JobState (and disk)
        let store1 = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs"))
        let exec1 = ToolExecutor(
            driver: driver,
            jobStore: store1,
            pollIntervalNanoseconds: 1_000_000,
            deadlineOverrideSeconds: 0.03
        )
        let started = await exec1.execute(
            name: "gemini_desktop_batch",
            arguments: .object([
                "prompt": .string("generate report"),
                "mode": .string("task"),
                "output_file": .string(outFile),
            ])
        )
        #expect(started.isError == false)
        #expect(started.payload["status"]?.stringValue == "running")
        #expect(!FileManager.default.fileExists(atPath: outFile))
        let jobId = try #require(started.payload["job_id"]?.stringValue)

        // Process 2: wait sees `needs_approval` with `approval_required` array
        await driver.state.setTurnScript(
            convId: "conv-1",
            states: [.needsApproval(prompt: "Allow edit?", buttons: ["Allow", "Deny"])]
        )
        let store2 = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs"))
        let exec2 = ToolExecutor(
            driver: driver,
            jobStore: store2,
            pollIntervalNanoseconds: 1_000_000,
            deadlineOverrideSeconds: 0.2
        )
        let approvalRes = await exec2.execute(
            name: "gemini_desktop_wait",
            arguments: .object(["job_id": .string(jobId)])
        )
        #expect(approvalRes.isError == false)
        #expect(approvalRes.payload["status"]?.stringValue == "needs_approval")
        let approvalReqArr = try #require(approvalRes.payload["approval_required"]?.arrayValue)
        #expect(approvalReqArr.count == 1)
        #expect(approvalReqArr[0]["approval_prompt"]?.stringValue == "Allow edit?")

        // Process 3: user clicked Allow in Gemini.app -> wait resumes (does NOT short-circuit!) -> done -> writes output_file!
        await driver.state.setTurnScript(
            convId: "conv-1",
            states: [
                .running(elapsed: 0.5),
                .done(markdown: "Deferred final report body.", steps: ["Wrote report"]),
            ]
        )
        let store3 = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs"))
        let exec3 = ToolExecutor(
            driver: driver,
            jobStore: store3,
            pollIntervalNanoseconds: 1_000_000,
            deadlineOverrideSeconds: 0.5
        )
        let doneRes = await exec3.execute(
            name: "gemini_desktop_wait",
            arguments: .object(["job_id": .string(jobId)])
        )
        #expect(doneRes.isError == false)
        #expect(doneRes.payload["status"]?.stringValue == "done")
        #expect(doneRes.payload["output_file"]?.stringValue != nil)
        #expect(doneRes.payload["saved_to"]?.stringValue == doneRes.payload["output_file"]?.stringValue)

        let diskText = try String(contentsOfFile: outFile, encoding: .utf8)
        #expect(diskText.contains("Deferred final report body."))
        #expect(diskText.contains("— Gemini ·"))
    }

    @Test("DriverError transientWindowLost surfaces recoverable:true + WINDOW_NOT_FOUND, unauthorizedFolder surfaces FOLDER_NOT_AUTHORIZED")
    func driverErrorCodesAndRecoverable() async throws {
        let driver = MockDriver()
        let executor = ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000)

        // 1. unauthorizedFolder on submit
        await driver.state.setSubmitError(.unauthorizedFolder("Folder '/tmp/unauth' is not authorized in Gemini.app."))
        let unauthRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("test")])
        )
        #expect(unauthRes.isError == true)
        #expect(unauthRes.payload["ok"]?.boolValue == false)
        #expect(unauthRes.payload["error_code"]?.stringValue == "FOLDER_NOT_AUTHORIZED")
        #expect(unauthRes.payload["recoverable"] == nil)

        // 2. transientWindowLost on wait
        await driver.state.setSubmitError(nil)
        await driver.state.setTurnScript(convId: "conv-1", states: [.running(elapsed: 0.1)])
        let runningExec = ToolExecutor(driver: driver, pollIntervalNanoseconds: 1_000_000, deadlineOverrideSeconds: 0.02)
        let started = await runningExec.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("work")])
        )
        let jobId = try #require(started.payload["job_id"]?.stringValue)

        await driver.state.setReadError(convId: "conv-1", error: .transientWindowLost("Gemini window temporarily unavailable"))
        let lostRes = await runningExec.execute(
            name: "gemini_desktop_wait",
            arguments: .object(["job_id": .string(jobId)])
        )
        #expect(lostRes.isError == true)
        #expect(lostRes.payload["ok"]?.boolValue == false)
        #expect(lostRes.payload["recoverable"]?.boolValue == true)
        #expect(lostRes.payload["error_code"]?.stringValue == "WINDOW_NOT_FOUND")
    }

    @Test("In-process native ToolExecutor and MCPServer wire slot, factory, and api tools cleanly without subprocesses")
    func nativeInProcessSlotFactoryAndApiTools() async throws {
        let tmpBase = URL(fileURLWithPath: "/tmp/gdd-native-wire-\(UUID().uuidString)", isDirectory: true)
        let stateDir = tmpBase.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = tmpBase.appendingPathComponent("slots", isDirectory: true)
        let factoryStateDir = stateDir.appendingPathComponent("factory", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: slotsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let driver = MockDriver()
        let uiLock = UILock(lockFilePath: stateDir.appendingPathComponent("ui.lock").path)
        let jobStore = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs", isDirectory: true))
        let slotModule = SlotManager(defaultSlotsRoot: slotsRoot, defaultStateDir: stateDir)
        let apiModule = ApiPool(
            binaryOverride: "/nonexistent/gemini-api",
            stateDirOverride: stateDir,
            envOverride: ["PATH": "/usr/bin:/bin"]
        )
        let factoryModule = FactoryScheduler(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            stateDirOverride: factoryStateDir,
            slotsRootOverride: slotsRoot
        )
        let executor = ToolExecutor(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            factoryModule: factoryModule,
            pollIntervalNanoseconds: 1_000_000
        )
        let server = MCPServer(executor: executor)

        // 1. tools/list exposes ONLY the 3 Diamond tools while legacy tools remain 100% callable in-process
        let listRaw = try #require(await server.handleLine(#"{"jsonrpc":"2.0","id":20,"method":"tools/list"}"#))
        let listRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(listRaw.utf8))
        let listedNames = (listRPC.result?["tools"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        #expect(listedNames == ["dispatch", "continue", "inspect"])
        #expect(listRaw.utf8.count < 7500)

        // 2. gemini_desktop_slot init + status directly in-process via MCPServer JSON-RPC
        let slotInitRaw = try #require(await server.handleLine(
            #"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"gemini_desktop_slot","arguments":{"action":"init","count":2}}}"#
        ))
        let slotInitRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(slotInitRaw.utf8))
        #expect(slotInitRPC.result?["isError"]?.boolValue == false)
        let slotInitText = try #require(slotInitRPC.result?["content"]?.arrayValue?.first?["text"]?.stringValue)
        let slotInitJSON = try JSONDecoder().decode(JSONValue.self, from: Data(slotInitText.utf8))
        #expect(slotInitJSON["ok"]?.boolValue == true)
        #expect(slotInitJSON["slots"]?.arrayValue?.count == 2)

        let slotStatus = await executor.execute(
            name: "gemini_desktop_slot",
            arguments: .object(["action": .string("status")])
        )
        #expect(slotStatus.isError == false)
        #expect(slotStatus.payload["ok"]?.boolValue == true)
        #expect(slotStatus.payload["total"]?.intValue == 2)
        #expect(slotStatus.payload["idle"]?.intValue == 2)

        // 3. NUL byte rejection still triggers before module dispatch
        let nulRes = await executor.execute(
            name: "gemini_desktop_slot",
            arguments: .object(["action": .string("status\0evil")])
        )
        #expect(nulRes.isError == true)

        // 4. gemini_desktop_factory enqueue + status + graceful dashboard deprecation in-process
        let enqRes = await executor.execute(
            name: "gemini_desktop_factory",
            arguments: .object([
                "action": .string("enqueue"),
                "title": .string("Native Swift Wire Smoke"),
                "prompt": .string("Summarize architecture"),
                "engine": .string("desktop"),
                "slot_mode": .string("none"),
                "qc": .string("none"),
            ])
        )
        #expect(enqRes.isError == false)
        #expect(enqRes.payload["ok"]?.boolValue == true)

        let factoryStatusRaw = try #require(await server.handleLine(
            #"{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"gemini_desktop_factory","arguments":{"action":"status"}}}"#
        ))
        let factoryStatusRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(factoryStatusRaw.utf8))
        #expect(factoryStatusRPC.result?["isError"]?.boolValue == false)
        let factoryStatusText = try #require(factoryStatusRPC.result?["content"]?.arrayValue?.first?["text"]?.stringValue)
        let factoryStatusJSON = try JSONDecoder().decode(JSONValue.self, from: Data(factoryStatusText.utf8))
        #expect(factoryStatusJSON["ok"]?.boolValue == true)
        #expect(factoryStatusJSON["counts"]?["queued"]?.intValue == 1)

        let deprecatedDash = await executor.execute(
            name: "gemini_desktop_factory",
            arguments: .object(["action": .string("dashboard")])
        )
        #expect(deprecatedDash.isError == false)
        #expect(deprecatedDash.payload["ok"]?.boolValue == true)
        let dashNote = deprecatedDash.payload["note"]?.stringValue ?? ""
        #expect(dashNote.contains("HTML dashboard"))

        // 5. gemini_api_run status + route directly in-process via MCPServer JSON-RPC
        let apiStatusRaw = try #require(await server.handleLine(
            #"{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"gemini_api_run","arguments":{"action":"status"}}}"#
        ))
        let apiStatusRPC = try JSONDecoder().decode(RPCResponse.self, from: Data(apiStatusRaw.utf8))
        #expect(apiStatusRPC.result?["isError"]?.boolValue == false)
        let apiStatusText = try #require(apiStatusRPC.result?["content"]?.arrayValue?.first?["text"]?.stringValue)
        let apiStatusJSON = try JSONDecoder().decode(JSONValue.self, from: Data(apiStatusText.utf8))
        #expect(apiStatusJSON["ok"]?.boolValue == true)
        #expect(apiStatusJSON["installed"]?.boolValue == false)
        #expect(apiStatusJSON["authenticated"]?.boolValue == false)

        let apiRoute = await executor.execute(
            name: "gemini_api_run",
            arguments: .object([
                "action": .string("route"),
                "engine": .string("auto"),
                "slot_mode": .string("git"),
            ])
        )
        #expect(apiRoute.isError == false)
        #expect(apiRoute.payload["engine"]?.stringValue == "desktop")
    }

    @Test("Preset degradation, strict override error, compare keepHistory, and no_wait non-blocking launch")
    func presetDegradationStrictCompareAndNoWait() async throws {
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

        // 1. Preset degradation when level unavailable (`@g think` requests neon/high, degrades to medium)
        let degraded = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("@g think why?")])
        )
        #expect(degraded.isError == false)
        #expect(degraded.payload["level"]?.stringValue == "medium")
        #expect(degraded.payload["note"]?.stringValue == "high unavailable → medium")
        #expect(degraded.payload["mode"]?.stringValue == "ask")
        #expect(degraded.payload["temporary_chat"]?.boolValue == true)

        // 2. Strict bracket override fails listing available options
        let strictFail = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("@g[neon high] why?")])
        )
        #expect(strictFail.isError == true)
        let strictErr = strictFail.payload["error"]?.stringValue ?? ""
        #expect(strictErr.contains("low, medium"))

        // 3. Compare splits into 2 parallel Ask chats and forces keep_history = true
        let cmp = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object(["prompt": .string("@g2 compare Redis vs SQLite")])
        )
        #expect(cmp.isError == false)
        #expect(cmp.payload["parallel"]?.boolValue == true)
        let cmpResults = cmp.payload["results"]?.arrayValue ?? []
        #expect(cmpResults.count == 2)
        for item in cmpResults {
            #expect(item["mode"]?.stringValue == "ask")
            #expect(item["temporary_chat"]?.boolValue == false)
        }

        // 4. Non-blocking `no_wait: true` returns immediately with status=running (for native FactoryScheduler)
        let noWaitRes = await executor.execute(
            name: "gemini_desktop_batch",
            arguments: .object([
                "tasks": .array([.object(["title": .string("Async Slot"), "prompt": .string("build"), "mode": .string("task")])]),
                "no_wait": .bool(true),
            ])
        )
        #expect(noWaitRes.isError == false)
        #expect(noWaitRes.payload["status"]?.stringValue == "running")
        let noWaitJobId = try #require(noWaitRes.payload["job_id"]?.stringValue)
        let waitedDone = await executor.execute(
            name: "gemini_desktop_wait",
            arguments: .object(["job_id": .string(noWaitJobId)])
        )
        #expect(waitedDone.isError == false)
        #expect(waitedDone.payload["status"]?.stringValue == "done")
    }

    @Test("Doctor returns authorized_folders, authorized_folder_paths, focus_preserved, and version 3.0.0")
    func doctorCompatibilityFields() async throws {
        let driver = MockDriver()
        let executor = ToolExecutor(driver: driver)

        let docRes = await executor.execute(
            name: "gemini_desktop_doctor",
            arguments: .object(["include_models": .bool(true), "list_folders": .bool(true)])
        )
        #expect(docRes.isError == false)
        #expect(docRes.payload["ok"]?.boolValue == true)
        #expect(docRes.payload["version"]?.stringValue == "3.0.0")
        #expect(docRes.payload["focus_preserved"]?.boolValue == true)

        let folders = try #require(docRes.payload["authorized_folders"]?.arrayValue)
        #expect(folders.count == 2)
        #expect(folders[0]["path"]?.stringValue == "/private/tmp/slot-1")
        #expect(folders[0]["name"]?.stringValue == "slot-1")

        let folderPaths = try #require(docRes.payload["authorized_folder_paths"]?.arrayValue)
        #expect(folderPaths.compactMap(\.stringValue) == ["/private/tmp/slot-1", "/private/tmp/slot-2"])
    }

    // MARK: - v3 Diamond MCP Surface Tests

    @Test("v3 dispatch: brainstorm 3-way, review 2-way, Task level==nil with zero capability popover, and @g[carbon high] override")
    func v3DispatchSmartRoutingAndManualOverrides() async throws {
        let tmpDir = URL(fileURLWithPath: "/tmp/gdd-v3-dispatch-\(UUID().uuidString)", isDirectory: true)
        let folderDir = tmpDir.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: folderDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let driver = MockDriver()
        let apiModule = MockToolsApiModule(state: MockToolsApiState(authenticated: false))
        let executor = ToolExecutor(
            driver: driver,
            apiModule: apiModule,
            pollIntervalNanoseconds: 1_000_000,
            profileStateDir: tmpDir
        )

        // 1. Brainstorm 3-way heterogeneous expansion (Chinese prompt -> 3 Chinese lenses)
        let brainstorm = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("给我多方案对比一下 Redis 和 SQLite 选型"),
                "intent": .string("brainstorm"),
            ])
        )
        #expect(brainstorm.isError == false)
        #expect(brainstorm.payload["version"]?.stringValue == "3.0.0")
        #expect(brainstorm.payload["parallel"]?.boolValue == true)
        #expect(brainstorm.payload["routing"]?["intent"]?.stringValue == "brainstorm")
        #expect(brainstorm.payload["routing"]?["profile"]?.stringValue == "balanced")
        #expect(brainstorm.payload["routing"]?["mode"]?.stringValue == "ask")
        #expect(brainstorm.payload["routing"]?["track_count"]?.intValue == 3)
        let bRoles = brainstorm.payload["routing"]?["roles"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(bRoles.count == 3)
        #expect(bRoles[0].contains("最小成本"))
        let bResults = brainstorm.payload["results"]?.arrayValue ?? []
        #expect(bResults.count == 3)
        #expect(bResults[0]["role"]?.stringValue == bRoles[0])

        // 2. Review 2-way heterogeneous blind review (carbon/high + neon/high)
        await driver.state.clearLogs()
        let review = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Review this concurrency design for bugs"),
                "intent": .string("review"),
            ])
        )
        #expect(review.isError == false)
        #expect(review.payload["routing"]?["intent"]?.stringValue == "review")
        #expect(review.payload["routing"]?["track_count"]?.intValue == 2)
        let reviewSubmits = await driver.state.submittedRequests
        #expect(reviewSubmits.count == 2)
        #expect(reviewSubmits[0].model == "carbon")
        #expect(reviewSubmits[0].level == "high")
        #expect(reviewSubmits[1].model == "neon")
        #expect(reviewSubmits[1].level == "high")

        // 3. Task mode (folder + explicit model="carbon" + level="high") ALWAYS forces level == nil
        //    and makes ZERO doctor(includeModels: true) calls (no Ask-mode popover before Task switch)!
        await driver.state.clearLogs()
        let taskRes = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Refactor the scheduler"),
                "mode": .string("task"),
                "model": .string("carbon"),
                "level": .string("high"),
                "folder": .string(folderDir.path),
            ])
        )
        #expect(taskRes.isError == false)
        #expect(taskRes.payload["mode"]?.stringValue == "task")
        #expect(taskRes.payload["model"]?.stringValue == "carbon")
        #expect(taskRes.payload["level"] == .null)
        #expect(taskRes.payload["routing"]?["mode"]?.stringValue == "task")
        #expect(taskRes.payload["note"]?.stringValue?.contains("skipped") == true)
        let taskSubmits = await driver.state.submittedRequests
        #expect(taskSubmits.count == 1)
        #expect(taskSubmits[0].mode == .task)
        #expect(taskSubmits[0].model == "carbon")
        #expect(taskSubmits[0].level == nil)
        let taskDoctorCalls = await driver.state.doctorCalls
        #expect(taskDoctorCalls.filter(\.includeModels).isEmpty)

        // 4. Manual @g[carbon high] override in Ask mode
        await driver.state.clearLogs()
        let manual = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("@g[carbon high] explain Swift actors"),
            ])
        )
        #expect(manual.isError == false)
        #expect(manual.payload["model"]?.stringValue == "carbon")
        #expect(manual.payload["level"]?.stringValue == "high")
        #expect(manual.payload["mode"]?.stringValue == "ask")
        let manualSubmits = await driver.state.submittedRequests
        #expect(manualSubmits.count == 1)
        #expect(manualSubmits[0].prompt == "explain Swift actors")
        #expect(manualSubmits[0].model == "carbon")
        #expect(manualSubmits[0].level == "high")
    }

    @Test("v3 dispatch: build→factory delegation (enqueue+tick, level==nil) and API routing (explicit & auto)")
    func v3DispatchFactoryAndApiDelegation() async throws {
        let tmpBase = URL(fileURLWithPath: "/tmp/gdd-v3-deleg-\(UUID().uuidString)", isDirectory: true)
        let stateDir = tmpBase.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = tmpBase.appendingPathComponent("slots", isDirectory: true)
        let factoryStateDir = stateDir.appendingPathComponent("factory", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: slotsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let driver = MockDriver()
        let uiLock = UILock()
        let jobStore = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs", isDirectory: true))
        let slotModule = SlotManager(defaultSlotsRoot: slotsRoot, defaultStateDir: stateDir)
        let apiState = MockToolsApiState(authenticated: true)
        let apiModule = MockToolsApiModule(state: apiState)
        let factoryModule = FactoryScheduler(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            stateDirOverride: factoryStateDir,
            slotsRootOverride: slotsRoot,
            profileStateDirOverride: stateDir
        )
        let executor = ToolExecutor(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            factoryModule: factoryModule,
            pollIntervalNanoseconds: 1_000_000,
            profileStateDir: stateDir
        )

        // 1. slot_mode=pack delegates seamlessly to factoryModule (enqueue + tick), Task mode level==nil, 0 capability probes
        let factoryRes = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Build a release landing page"),
                "intent": .string("build"),
                "slot_mode": .string("pack"),
                "qc": .string("none"),
            ])
        )
        #expect(factoryRes.isError == false)
        #expect(factoryRes.payload["version"]?.stringValue == "3.0.0")
        #expect(factoryRes.payload["delegated_to"]?.stringValue == "factory")
        #expect(factoryRes.payload["routing"]?["engine"]?.stringValue == "factory")
        let taskIds = factoryRes.payload["task_ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(taskIds.count == 1)
        let submits = await driver.state.submittedRequests
        #expect(submits.count == 1)
        #expect(submits[0].mode == .task)
        #expect(submits[0].level == nil)
        #expect((await driver.state.doctorCalls).filter(\.includeModels).isEmpty)

        // 2. Auto-route to API when engine="auto" and API pool reports ready
        await driver.state.clearLogs()
        let autoApi = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Summarize this release note"),
            ])
        )
        #expect(autoApi.isError == false)
        #expect(autoApi.payload["delegated_to"]?.stringValue == "api")
        #expect(autoApi.payload["routing"]?["engine"]?.stringValue == "api")
        #expect(autoApi.payload["text"]?.stringValue?.contains("Summarize this release note") == true)
        #expect((await driver.state.submittedRequests).isEmpty)
        #expect((await driver.state.doctorCalls).isEmpty)

        // 3. Explicit engine="api" with model alias maps cleanly off UILock
        let explicitApi = await executor.execute(
            name: "dispatch",
            arguments: .object([
                "prompt": .string("Draft changelog"),
                "engine": .string("api"),
                "model": .string("neon"),
            ])
        )
        #expect(explicitApi.isError == false)
        #expect(explicitApi.payload["delegated_to"]?.stringValue == "api")
        #expect(explicitApi.payload["model"]?.stringValue == "gemini-4-neon")
        #expect((await driver.state.submittedRequests).isEmpty)
    }

    @Test("v3 continue: wait, reply, approve (never auto-approves), tick, and cancel")
    func v3ContinueAllActionsAndSafety() async throws {
        let tmpBase = URL(fileURLWithPath: "/tmp/gdd-v3-cont-\(UUID().uuidString)", isDirectory: true)
        let stateDir = tmpBase.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = tmpBase.appendingPathComponent("slots", isDirectory: true)
        let factoryStateDir = stateDir.appendingPathComponent("factory", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: slotsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let driver = MockDriver()
        let uiLock = UILock()
        let jobStore = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs", isDirectory: true))
        let slotModule = SlotManager(defaultSlotsRoot: slotsRoot, defaultStateDir: stateDir)
        let apiModule = MockToolsApiModule(state: MockToolsApiState(authenticated: false))
        let factoryModule = FactoryScheduler(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            stateDirOverride: factoryStateDir,
            slotsRootOverride: slotsRoot,
            profileStateDirOverride: stateDir
        )
        let executor = ToolExecutor(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            factoryModule: factoryModule,
            pollIntervalNanoseconds: 1_000_000,
            deadlineOverrideSeconds: 0.05,
            profileStateDir: stateDir
        )

        // Start a non-blocking job
        await driver.state.setTurnScript(convId: "conv-1", states: [.running(elapsed: 0.1), .done(markdown: "Done 1", steps: [])])
        let started = await executor.execute(
            name: "dispatch",
            arguments: .object(["prompt": .string("hello"), "no_wait": .bool(true)])
        )
        let jobId = try #require(started.payload["job_id"]?.stringValue)

        // 1. Default action with job_id -> wait
        let waited = await executor.execute(name: "continue", arguments: .object(["job_id": .string(jobId)]))
        #expect(waited.isError == false)
        #expect(waited.payload["status"]?.stringValue == "done")
        #expect(waited.payload["markdown"]?.stringValue == "Done 1")

        // 2. Default action with prompt -> reply
        await driver.state.setTurnScript(convId: "conv-1", states: [.done(markdown: "Reply answer", steps: [])])
        let replied = await executor.execute(
            name: "continue",
            arguments: .object(["job_id": .string(jobId), "prompt": .string("expand point 2")])
        )
        #expect(replied.isError == false)
        #expect(replied.payload["markdown"]?.stringValue == "Reply answer")

        // 3. Approve WITHOUT approve_button -> MUST fail safely (NEVER auto-approves!)
        let submitsBefore = (await driver.state.submittedRequests).count
        let badApprove = await executor.execute(
            name: "continue",
            arguments: .object(["action": .string("approve"), "job_id": .string(jobId)])
        )
        #expect(badApprove.isError == true)
        let badApproveErr = badApprove.payload["error"]?.stringValue ?? ""
        #expect(badApproveErr.contains("approve_button"))
        #expect((await driver.state.submittedRequests).count == submitsBefore)

        // 4. Default action with approve_button -> approve
        let goodApprove = await executor.execute(
            name: "continue",
            arguments: .object(["job_id": .string(jobId), "approve_button": .string("Allow")])
        )
        #expect(goodApprove.isError == false)
        #expect((await driver.state.submittedRequests).last?.approvalButton == "Allow")

        // 5. Enqueue factory task, then continue with empty args -> default tick, then cancel!
        let enq = await executor.execute(
            name: "gemini_desktop_factory",
            arguments: .object([
                "action": .string("enqueue"),
                "task_id": .string("ft-cont-1"),
                "prompt": .string("Build widget"),
                "slot_mode": .string("pack"),
            ])
        )
        #expect(enq.isError == false)

        let ticked = await executor.execute(name: "continue", arguments: .object(["max_wait_sec": .int(0)]))
        #expect(ticked.isError == false)
        #expect(ticked.payload["action"]?.stringValue == "tick")
        #expect(ticked.payload["counts"]?["running"]?.intValue == 1)

        let cancelled = await executor.execute(
            name: "continue",
            arguments: .object(["action": .string("cancel"), "task_id": .string("ft-cont-1")])
        )
        #expect(cancelled.isError == false)
        #expect(cancelled.payload["action"]?.stringValue == "cancel")
        #expect(cancelled.payload["slot_released"]?.boolValue == true)
        #expect(cancelled.payload["task"]?["status"]?.stringValue == "cancelled")
    }

    @Test("v3 inspect: 1-3ms summary hoisting approvals, profile set/get, doctor, slots, factory, and api scopes")
    func v3InspectAllScopes() async throws {
        let tmpBase = URL(fileURLWithPath: "/tmp/gdd-v3-insp-\(UUID().uuidString)", isDirectory: true)
        let stateDir = tmpBase.appendingPathComponent("state", isDirectory: true)
        let slotsRoot = tmpBase.appendingPathComponent("slots", isDirectory: true)
        let factoryStateDir = stateDir.appendingPathComponent("factory", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: slotsRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let driver = MockDriver()
        let uiLock = UILock()
        let jobStore = JobStore(persistenceDirectory: stateDir.appendingPathComponent("jobs", isDirectory: true))
        let slotModule = SlotManager(defaultSlotsRoot: slotsRoot, defaultStateDir: stateDir)
        let apiModule = MockToolsApiModule(state: MockToolsApiState(authenticated: false))
        let factoryModule = FactoryScheduler(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            stateDirOverride: factoryStateDir,
            slotsRootOverride: slotsRoot,
            profileStateDirOverride: stateDir
        )
        let executor = ToolExecutor(
            driver: driver,
            uiLock: uiLock,
            jobStore: jobStore,
            slotModule: slotModule,
            apiModule: apiModule,
            factoryModule: factoryModule,
            pollIntervalNanoseconds: 1_000_000,
            profileStateDir: stateDir
        )

        // 1. Profile read default -> set power -> read power
        let profGet1 = await executor.execute(name: "inspect", arguments: .object(["scope": .string("profile")]))
        #expect(profGet1.isError == false)
        #expect(profGet1.payload["profile"]?.stringValue == "balanced")
        #expect(profGet1.payload["default_concurrency"]?.intValue == 2)

        let profSet = await executor.execute(
            name: "inspect",
            arguments: .object(["scope": .string("profile"), "set_profile": .string("power")])
        )
        #expect(profSet.isError == false)
        #expect(profSet.payload["updated"]?.boolValue == true)
        #expect(profSet.payload["profile"]?.stringValue == "power")
        #expect(profSet.payload["default_concurrency"]?.intValue == 3)

        let profGet2 = await executor.execute(name: "inspect", arguments: .object(["scope": .string("profile")]))
        #expect(profGet2.payload["profile"]?.stringValue == "power")

        // 2. Slots scope (init + status) returns v3.0.0
        let slotInit = await executor.execute(
            name: "inspect",
            arguments: .object(["scope": .string("slots"), "slot_action": .string("init"), "args": .object(["count": .int(2)])])
        )
        #expect(slotInit.isError == false)
        #expect(slotInit.payload["version"]?.stringValue == "3.0.0")
        #expect(slotInit.payload["slot_count"]?.intValue == 2)

        // 3. Put a factory task into needs_approval so summary hoists it to top-level!
        _ = await executor.execute(
            name: "gemini_desktop_factory",
            arguments: .object([
                "action": .string("enqueue"),
                "task_id": .string("ft-approval-1"),
                "title": .string("Migration Gate"),
                "prompt": .string("Run DB migration"),
                "slot_mode": .string("pack"),
            ])
        )
        _ = await executor.execute(name: "continue", arguments: .object(["action": .string("tick"), "max_wait_sec": .int(0)]))
        await driver.state.setTurnScript(convId: "conv-1", states: [.needsApproval(prompt: "Run migration?", buttons: ["Allow", "Deny"])])
        _ = await executor.execute(name: "continue", arguments: .object(["action": .string("tick"), "max_wait_sec": .int(0)]))

        // 4. Summary scope: fast, zero doctor calls, hoists needs_approval_tasks, includes profile/slots/factory/api/session_metrics
        await driver.state.clearLogs()
        _ = await executor.execute(name: "inspect", arguments: .object([:]))
        var summary = await executor.execute(name: "inspect", arguments: .object([:]))
        var minElapsedMs = Double.infinity
        for _ in 0..<3 {
            let t0 = ContinuousClock.now
            summary = await executor.execute(name: "inspect", arguments: .object([:]))
            let elapsed = ContinuousClock.now - t0
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            minElapsedMs = min(minElapsedMs, ms)
        }
        #expect(summary.isError == false)
        #expect(summary.payload["ok"]?.boolValue == true)
        #expect(summary.payload["version"]?.stringValue == "3.0.0")
        #expect(summary.payload["scope"]?.stringValue == "summary")
        #expect(summary.payload["profile"]?["active"]?.stringValue == "power")
        let hoistedApprovals = summary.payload["needs_approval_tasks"]?.arrayValue ?? []
        #expect(hoistedApprovals.count == 1)
        #expect(hoistedApprovals[0]["task_id"]?.stringValue == "ft-approval-1")
        #expect(summary.payload["slots"]?["total"]?.intValue == 2)
        #expect(summary.payload["slots"]?["version"]?.stringValue == "3.0.0")
        #expect(summary.payload["factory"]?["counts"]?["needs_approval"]?.intValue == 1)
        #expect(summary.payload["api"]?["ok"]?.boolValue == true)
        #expect(summary.payload["session_metrics"] != nil)
        #expect((await driver.state.doctorCalls).isEmpty)
        #expect(minElapsedMs < 25.0, "Expected fast inspect summary (<25ms min of 3), got \(minElapsedMs)ms")

        // 5. doctor / factory / api scopes
        let docScope = await executor.execute(
            name: "inspect",
            arguments: .object(["scope": .string("doctor"), "include_models": .bool(true), "list_folders": .bool(true)])
        )
        #expect(docScope.isError == false)
        #expect(docScope.payload["scope"]?.stringValue == "doctor")
        #expect(docScope.payload["available_models"]?.arrayValue?.isEmpty == false)

        let facScope = await executor.execute(name: "inspect", arguments: .object(["scope": .string("factory")]))
        #expect(facScope.isError == false)
        #expect(facScope.payload["counts"]?["needs_approval"]?.intValue == 1)

        let apiScope = await executor.execute(name: "inspect", arguments: .object(["scope": .string("api")]))
        #expect(apiScope.isError == false)
        #expect(apiScope.payload["ok"]?.boolValue == true)
    }

    @Test("Adaptive JobWaiter invokes driver.waitForTurnSignal with 1x -> 2x -> 3x backoff capped at 1.5s")
    func adaptiveJobWaiterCallsWaitForTurnSignal() async throws {
        let driver = MockDriver()
        let jobStore = JobStore()
        let uiLock = UILock()

        let job = await jobStore.createJob(
            jobId: "job-signal-1",
            conversation: ConversationRef(id: "conv-signal-1", isTemporary: false),
            model: "carbon",
            level: "high",
            mode: .ask,
            keepHistory: true
        )
        await driver.state.setTurnScript(
            convId: "conv-signal-1",
            states: [
                .running(elapsed: 0.1),
                .running(elapsed: 0.2),
                .running(elapsed: 0.3),
                .running(elapsed: 0.4),
                .done(markdown: "Signal done!", steps: []),
            ]
        )

        let result = try await JobWaiter.waitForTurn(
            jobId: job.jobId,
            jobStore: jobStore,
            driver: driver,
            uiLock: uiLock,
            waitSeconds: 15,
            pollIntervalNanoseconds: 10_000_000, // 0.01s base -> 0.01, 0.02, 0.03, 0.03
            deadlineOverrideSeconds: 2.0
        )
        #expect(result.status == .done)
        #expect(result.markdown == "Signal done!")

        let signals = await driver.state.waitSignalCalls
        #expect(signals.count == 4)
        #expect(signals.allSatisfy { $0.convId == "conv-signal-1" })
        #expect(abs(signals[0].maxWait - 0.01) < 0.002)
        #expect(abs(signals[1].maxWait - 0.02) < 0.002)
        #expect(abs(signals[2].maxWait - 0.03) < 0.002)
        #expect(abs(signals[3].maxWait - 0.03) < 0.002)

        // Verify upper 1.5s cap with large poll interval (1.0s base -> 1.0, 1.5, 1.5)
        await driver.state.clearLogs()
        let job2 = await jobStore.createJob(
            jobId: "job-signal-cap",
            conversation: ConversationRef(id: "conv-signal-cap", isTemporary: false),
            model: "carbon",
            level: nil,
            mode: .task,
            keepHistory: true
        )
        await driver.state.setTurnScript(
            convId: "conv-signal-cap",
            states: [
                .running(elapsed: 0.1),
                .running(elapsed: 0.2),
                .running(elapsed: 0.3),
                .done(markdown: "Cap done!", steps: []),
            ]
        )
        let capRes = try await JobWaiter.waitForTurn(
            jobId: job2.jobId,
            jobStore: jobStore,
            driver: driver,
            uiLock: uiLock,
            waitSeconds: 15,
            pollIntervalNanoseconds: 1_000_000_000, // 1.0s base -> 1.0, 1.5, 1.5
            deadlineOverrideSeconds: 10.0
        )
        #expect(capRes.status == .done)
        let capSignals = await driver.state.waitSignalCalls
        #expect(capSignals.count == 3)
        #expect(abs(capSignals[0].maxWait - 1.0) < 0.05)
        #expect(abs(capSignals[1].maxWait - 1.5) < 0.05)
        #expect(abs(capSignals[2].maxWait - 1.5) < 0.05)
    }
}
